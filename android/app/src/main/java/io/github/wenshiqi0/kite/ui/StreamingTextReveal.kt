package io.github.wenshiqi0.kite.ui

import android.content.Context
import android.database.ContentObserver
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import io.github.wenshiqi0.kite.core.BlockInfo
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeoutOrNull
import java.text.BreakIterator

/**
 * Pure presentation-layer strict single-grapheme streaming reveal pacer (§5.7).
 *
 * Hard invariant during active streaming:
 * `revealedGraphemes(frame N) - revealedGraphemes(frame N - 1) ∈ {0, 1}`.
 *
 * Liveness-over-pacing invariants (M5):
 * - Holdback applies ONLY to truly incomplete Unicode fragments (lone high surrogate, trailing `\r`,
 *   trailing ZWJ/ZWNJ, odd regional indicator, incomplete trailing attachment link) and briefly (100ms
 *   idle release) for trailing variation selectors. Ordinary 1-grapheme replies ("好", "✅") show within 1 frame.
 * - Watchdog: if backlog > 0 and visible for >= 500 ms without progress, flush to safe limit immediately.
 * - Offscreen -> onscreen reveals accumulated text immediately without replay, then paces new appends 1-by-1.
 * - Live -> persisted ID swap sharing a prefix carries over the revealed cursor monotonically with zero replay.
 */
internal const val STREAM_REVEAL_BASE_INTERVAL_MS = 24.0
internal const val STREAM_REVEAL_ACCEL_START_BACKLOG = 8
internal const val STREAM_REVEAL_ACCEL_SPAN = 56.0
internal const val STREAM_REVEAL_MAX_BACKLOG_PROBE = 64
internal const val STREAM_REVEAL_DEFAULT_FRAME_PERIOD_MS = 1000.0 / 60.0
internal const val STREAM_REVEAL_IDLE_RELEASE_MS = 100L
internal const val STREAM_REVEAL_WATCHDOG_MS = 500L

private val INLINE_ATTACHMENT_LINK_REGEX = Regex("""\[(?:\\.|[^\]\r\n])*\]\(kite-attachment:\d+\)""")
private val INCOMPLETE_TRAILING_ATTACHMENT_REGEX = Regex("""\[(?:\\.|[^\]\r\n])*(?:\](?:\((?:kite-attachment(?::\d*)?)?)?)?$""")

/**
 * Message-scoped frame + scoped committed-draw + sequential block + pacer-owning coordinator (§5.7).
 */
internal class StreamingMessageRevealCoordinator(
    val messageKey: Any?,
    private val initialMessageStartFromZero: Boolean = false,
) {
    private var lastRevealedFrameNanos: Long = Long.MIN_VALUE
    private var awaitingBlockIndex: Int = -1
    private var awaitingCursorOffset: Int = -1
    var committedDrawCount: Long = 0L
        private set

    private var seededInitialBlocks = false
    private val initialNonEmptyBlockIndices = HashSet<Int>()
    private val blockPendingState = LinkedHashMap<Int, Boolean>()
    private val blockVisibleState = HashMap<Int, Boolean>()
    private val blockOwners = HashMap<Int, Any>()
    private val pacers = HashMap<Int, StreamingRevealPacer>()

    // Message-wide active selection & modal inspection tracking (Blocker 9).
    private val activeSelectionBlocks = HashSet<Int>()
    private var activeModalInspectCount = 0
    var messageFlushedByUser by mutableStateOf(false)
        private set

    fun seedInitialBlocksIfNeeded(nonEmptyBlockIndices: List<Int>) {
        if (seededInitialBlocks) return
        seededInitialBlocks = true
        if (!initialMessageStartFromZero) {
            initialNonEmptyBlockIndices.addAll(nonEmptyBlockIndices)
        }
    }

    /** Returns true when a block must start from offset 0 (new message, newly appended block, or initially empty block). */
    fun shouldBlockStartFromZero(blockIndex: Int, initialText: String = ""): Boolean {
        if (initialMessageStartFromZero || initialText.isEmpty()) return true
        if (!seededInitialBlocks) return false
        return blockIndex !in initialNonEmptyBlockIndices
    }

    /** Snapshot of each block's currently revealed UTF-16 offset (used for live->persisted ID swap carryover, A-C5). */
    fun revealedOffsetsSnapshot(): Map<Int, Int> =
        pacers.mapValues { (_, pacer) -> pacer.revealedOffset }

    /** Seeds a pre-advanced pacer offset for [blockIndex] during live->persisted ID swap carryover (A-C5). */
    fun seedCarriedOverPacer(
        blockIndex: Int,
        initialText: String,
        carriedRevealedOffset: Int,
        atomicAttachmentLinks: Boolean,
    ) {
        val pacer = StreamingRevealPacer(
            initialText = initialText,
            streaming = true,
            reduceMotion = false,
            startFromZero = false,
            atomicAttachmentLinks = atomicAttachmentLinks,
        )
        pacer.restoreCarriedOffset(carriedRevealedOffset)
        pacers[blockIndex] = pacer
        seededInitialBlocks = true
        if (initialText.isNotBlank()) initialNonEmptyBlockIndices.add(blockIndex)
    }

    /**
     * Returns a stable message-scoped [StreamingRevealPacer] for [blockIndex], surviving composable
     * branch swaps (e.g. text-only run gaining an inline attachment).
     */
    fun getOrCreatePacer(
        blockIndex: Int,
        initialText: String,
        streaming: Boolean,
        reduceMotion: Boolean,
        atomicAttachmentLinks: Boolean,
        fallbackStartFromZero: Boolean,
    ): StreamingRevealPacer {
        val existing = pacers[blockIndex]
        if (existing != null) {
            existing.atomicAttachmentLinks = atomicAttachmentLinks
            return existing
        }
        val startZero = if (seededInitialBlocks || initialMessageStartFromZero || initialText.isEmpty()) {
            shouldBlockStartFromZero(blockIndex, initialText)
        } else {
            fallbackStartFromZero
        }
        return StreamingRevealPacer(
            initialText = initialText,
            streaming = streaming,
            reduceMotion = reduceMotion,
            startFromZero = startZero,
            atomicAttachmentLinks = atomicAttachmentLinks,
        ).also { pacers[blockIndex] = it }
    }

    fun setBlockSelectionActive(blockIndex: Int, active: Boolean) {
        if (active) activeSelectionBlocks.add(blockIndex) else activeSelectionBlocks.remove(blockIndex)
        refreshUserFlushState()
    }

    fun setModalInspectActive(active: Boolean) {
        activeModalInspectCount = (activeModalInspectCount + if (active) 1 else -1).coerceAtLeast(0)
        refreshUserFlushState()
    }

    private fun refreshUserFlushState() {
        val next = activeSelectionBlocks.isNotEmpty() || activeModalInspectCount > 0
        if (messageFlushedByUser != next) messageFlushedByUser = next
    }

    fun registerBlock(blockIndex: Int, ownerToken: Any, hasPending: Boolean, visible: Boolean = true) {
        blockOwners[blockIndex] = ownerToken
        blockPendingState[blockIndex] = hasPending
        blockVisibleState[blockIndex] = visible
        if (!visible) resetDrawGateForBlock(blockIndex)
    }

    fun updateBlockPending(blockIndex: Int, hasPending: Boolean) {
        blockPendingState[blockIndex] = hasPending
    }

    fun updateBlockVisibility(blockIndex: Int, visible: Boolean) {
        blockVisibleState[blockIndex] = visible
        if (!visible) resetDrawGateForBlock(blockIndex)
    }

    fun unregisterBlock(blockIndex: Int, ownerToken: Any) {
        if (blockOwners[blockIndex] !== ownerToken) return
        blockOwners.remove(blockIndex)
        removeBlock(blockIndex)
    }

    fun removeBlock(blockIndex: Int) {
        blockPendingState.remove(blockIndex)
        blockVisibleState.remove(blockIndex)
        activeSelectionBlocks.remove(blockIndex)
        if (awaitingBlockIndex == blockIndex) {
            awaitingBlockIndex = -1
            awaitingCursorOffset = -1
        }
        refreshUserFlushState()
    }

    /**
     * Ignores offscreen earlier blocks (`blockVisibleState[idx] == false`) so a scrolled-off
     * earlier block whose reveal loop paused can never starve visible later blocks.
     */
    fun isEarlierBlockPending(blockIndex: Int): Boolean {
        for ((idx, pending) in blockPendingState) {
            if (idx < blockIndex && pending && blockVisibleState[idx] != false) return true
        }
        return false
    }

    fun canRevealOnFrame(frameNanos: Long, blockIndex: Int = 0): Boolean {
        if (lastRevealedFrameNanos == frameNanos) return false
        if (awaitingBlockIndex >= 0) return false
        if (isEarlierBlockPending(blockIndex)) return false
        return true
    }

    fun markRevealedOnFrame(frameNanos: Long, blockIndex: Int, cursorOffset: Int) {
        lastRevealedFrameNanos = frameNanos
        awaitingBlockIndex = blockIndex
        awaitingCursorOffset = cursorOffset
    }

    fun notifyCommittedDraw(blockIndex: Int, cursorOffset: Int) {
        committedDrawCount += 1L
        if (awaitingBlockIndex == blockIndex && cursorOffset >= awaitingCursorOffset) {
            awaitingBlockIndex = -1
            awaitingCursorOffset = -1
        }
    }

    fun resetDrawGateForBlock(blockIndex: Int) {
        if (awaitingBlockIndex == blockIndex) {
            awaitingBlockIndex = -1
            awaitingCursorOffset = -1
        }
    }

    fun resetDrawGate() {
        awaitingBlockIndex = -1
        awaitingCursorOffset = -1
        lastRevealedFrameNanos = Long.MIN_VALUE
    }
}

/** Extracts markdown run texts keyed by run start index for live->persisted ID swap carryover (A-C5). */
internal fun extractMarkdownRunTexts(blocks: List<BlockInfo>): Map<Int, Pair<String, Boolean>> {
    val runs = itemContentRuns(blocks)
    val result = LinkedHashMap<Int, Pair<String, Boolean>>()
    for (run in runs) {
        val first = run.blocks.first()
        val isMarkdown = (first is BlockInfo.Text) || (first is BlockInfo.Attachment && isInlineFile(first.file))
        if (!isMarkdown) continue
        val hasInlineAttachments = run.blocks.any { it is BlockInfo.Attachment }
        result[run.start] = inlineFileMarkdown(run.blocks) to hasInlineAttachments
    }
    return result
}

internal fun commonPrefixLength(a: String, b: String): Int {
    val limit = minOf(a.length, b.length)
    var i = 0
    while (i < limit && a[i] == b[i]) i++
    // Avoid splitting a surrogate pair at the prefix boundary.
    if (i > 0 && i < a.length && Character.isHighSurrogate(a[i - 1]) && Character.isLowSurrogate(a[i])) {
        i--
    }
    return i
}

/**
 * When a trailing active streaming assistant message swaps its live temporary ID for a
 * canonical persisted ID sharing a prefix with the already-shown text (M5 / A-C5), creates
 * a carried-over [StreamingMessageRevealCoordinator] preserving each block's revealed offset
 * monotonically so visible text never blanks or replays from 0.
 */
internal fun carryOverStreamingCoordinatorOnIdSwap(
    previousCoordinator: StreamingMessageRevealCoordinator?,
    previousBlocks: List<BlockInfo>,
    nextMessageKey: Any?,
    nextBlocks: List<BlockInfo>,
): StreamingMessageRevealCoordinator? {
    if (previousCoordinator == null) return null
    val prevRuns = extractMarkdownRunTexts(previousBlocks)
    val nextRuns = extractMarkdownRunTexts(nextBlocks)
    if (prevRuns.isEmpty() || nextRuns.isEmpty()) return null
    val prevOffsets = previousCoordinator.revealedOffsetsSnapshot()

    val carried = StreamingMessageRevealCoordinator(
        messageKey = nextMessageKey,
        initialMessageStartFromZero = false,
    )
    var matchedAnyPrefix = false
    for ((blockIndex, nextPair) in nextRuns) {
        val (nextText, hasAttachments) = nextPair
        val prevText = prevRuns[blockIndex]?.first ?: continue
        val prevRevealed = prevOffsets[blockIndex] ?: continue
        if (prevRevealed <= 0) continue
        val prefix = commonPrefixLength(prevText, nextText)
        if (prefix <= 0) continue
        val preserved = minOf(prevRevealed, prefix)
        carried.seedCarriedOverPacer(
            blockIndex = blockIndex,
            initialText = nextText,
            carriedRevealedOffset = preserved,
            atomicAttachmentLinks = hasAttachments,
        )
        matchedAnyPrefix = true
    }
    return carried.takeIf { matchedAnyPrefix }
}

/** Per-message reveal coordinator provided by ChatMessageCard (§5.7). */
internal val LocalStreamingRevealCoordinator = compositionLocalOf<StreamingMessageRevealCoordinator?> { null }

/** Index of the current text run within the enclosing message (0-based), and whether it is the trailing run. */
internal val LocalStreamingBlockIndex = compositionLocalOf { 0 }
internal val LocalStreamingIsTrailingBlock = compositionLocalOf { true }

/** Explicit viewport visibility flag for offscreen streaming pause/resume (§5.7). */
internal val LocalStreamingRowVisible = compositionLocalOf { true }

/**
 * Indicates whether a newly mounted active streaming message should begin revealing from offset 0
 * (new message arriving while conversation is open) vs from the current snapshot (existing history
 * or opening an already-streaming thread, §5.7).
 */
internal val LocalStreamingStartFromZero = compositionLocalOf { false }

internal fun isSystemReduceMotionEnabled(context: Context): Boolean = runCatching {
    Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
}.getOrDefault(false)

/**
 * Unified §5.7 adaptive per-grapheme interval `T` (in ms) given pending safe backlog [backlogGraphemes]
 * and display refresh period [framePeriodMs].
 */
internal fun computeStreamingRevealIntervalMs(
    backlogGraphemes: Int,
    framePeriodMs: Double = STREAM_REVEAL_DEFAULT_FRAME_PERIOD_MS,
): Double {
    val safePeriod = framePeriodMs.coerceIn(4.0, 50.0)
    val baseInterval = maxOf(STREAM_REVEAL_BASE_INTERVAL_MS, safePeriod)
    val u = ((backlogGraphemes - STREAM_REVEAL_ACCEL_START_BACKLOG).toDouble() / STREAM_REVEAL_ACCEL_SPAN)
        .coerceIn(0.0, 1.0)
    val w = u * u * (3.0 - 2.0 * u)
    return baseInterval * (1.0 - w) + safePeriod * w
}

private fun isRegionalIndicatorCodePoint(cp: Int): Boolean = cp in 0x1F1E6..0x1F1FF

private fun isVariationSelectorCodePoint(cp: Int): Boolean =
    cp in 0xFE00..0xFE0F || cp in 0xE0100..0xE01EF

private fun isIncompleteAttachmentLinkTail(source: String, end: Int): Int {
    if (end <= 0) return end
    val slice = if (end == source.length) source else source.substring(0, end)
    val openBracket = slice.lastIndexOf('[')
    if (openBracket < 0) return end
    // Only hold back if this `[` starts an incomplete kite-attachment link tail (not a completed link or prose `[a]`).
    val tail = slice.substring(openBracket)
    if (tail.contains('\n') || tail.contains('\r')) return end
    if (INLINE_ATTACHMENT_LINK_REGEX.matches(tail)) return end
    if (tail.contains("](kite-attachment:") && INCOMPLETE_TRAILING_ATTACHMENT_REGEX.matches(tail)) {
        return openBracket
    }
    return end
}

/**
 * Computes the hard safety prefix length that NEVER exposes truly incomplete UTF-16/Unicode
 * fragments during active streaming (M5 / A-C4):
 * - lone trailing high surrogate
 * - trailing `\r`
 * - trailing ZWJ (`\u200D`) or ZWNJ (`\u200C`)
 * - odd trailing Regional Indicators (half flag)
 * - incomplete trailing `[name](kite-attachment:...` when [atomicAttachmentLinks] is true
 */
internal fun safeImmediateSnapshotLimit(
    source: String,
    atomicAttachmentLinks: Boolean = false,
): Int {
    if (source.isEmpty()) return 0
    var end = source.length
    if (end > 0 && Character.isHighSurrogate(source[end - 1])) {
        end -= 1
    }
    if (end > 0 && source[end - 1] == '\r') {
        end -= 1
    }
    if (end > 0 && (source[end - 1] == '\u200D' || source[end - 1] == '\u200C')) {
        val iterator = BreakIterator.getCharacterInstance()
        iterator.setText(if (end == source.length) source else source.substring(0, end))
        while (end > 0 && (source[end - 1] == '\u200D' || source[end - 1] == '\u200C')) {
            val clusterStart = iterator.preceding(end)
            end = if (clusterStart == BreakIterator.DONE) 0 else clusterStart
        }
    }
    var riCount = 0
    var cursor = end
    var lastRiStart = end
    while (cursor > 0) {
        val cp = Character.codePointBefore(source, cursor)
        if (!isRegionalIndicatorCodePoint(cp)) break
        val charCount = Character.charCount(cp)
        if (riCount == 0) lastRiStart = cursor - charCount
        riCount++
        cursor -= charCount
    }
    if ((riCount and 1) == 1) {
        end = lastRiStart
    }
    if (atomicAttachmentLinks && end > 0) {
        end = isIncompleteAttachmentLinkTail(source, end)
    }
    return end.coerceIn(0, source.length)
}

/**
 * Returns the maximum UTF-16 offset safe to reveal during streaming (M5 / A-C4):
 * - Always holds back truly incomplete clusters via [safeImmediateSnapshotLimit].
 * - When [holdTrailingVariationSelector] is true (within the 100 ms idle window), also holds back
 *   a trailing variation selector cluster (e.g. `1\uFE0F` awaiting `\u20E3` keycap combiner).
 * - Ordinary trailing clusters (such as 1-grapheme replies `"好"`, `"✅"`, `"1"`, `"Ok"`) are
 *   NEVER unconditionally held back, so 1-grapheme replies are visible within 1 frame of arrival.
 */
internal fun safeStreamingRevealLimit(
    source: String,
    streaming: Boolean,
    holdTrailingVariationSelector: Boolean = true,
    atomicAttachmentLinks: Boolean = false,
): Int {
    if (!streaming || source.isEmpty()) return source.length
    val baseEnd = safeImmediateSnapshotLimit(source, atomicAttachmentLinks)
    if (baseEnd == 0 || !holdTrailingVariationSelector) {
        return baseEnd
    }
    val trailingCp = Character.codePointBefore(source, baseEnd)
    if (!isVariationSelectorCodePoint(trailingCp)) {
        return baseEnd
    }
    val prefix = if (baseEnd == source.length) source else source.substring(0, baseEnd)
    val iterator = BreakIterator.getCharacterInstance()
    iterator.setText(prefix)
    val lastClusterStart = iterator.preceding(baseEnd)
    return if (lastClusterStart == BreakIterator.DONE || lastClusterStart < 0) baseEnd else lastClusterStart
}

private fun matchAtomicAttachmentLinkEnd(source: String, pos: Int, limit: Int): Int {
    if (pos >= limit || source[pos] != '[') return -1
    val match = INLINE_ATTACHMENT_LINK_REGEX.matchAt(source, pos) ?: return -1
    val end = match.range.last + 1
    return if (end <= limit) end else -1
}

internal fun countGraphemesBetween(
    source: String,
    fromIndex: Int,
    limit: Int = source.length,
    cap: Int = Int.MAX_VALUE,
    atomicAttachmentLinks: Boolean = false,
): Int {
    val end = limit.coerceIn(0, source.length)
    val start = fromIndex.coerceIn(0, end)
    if (start >= end || cap <= 0) return 0
    val iterator = BreakIterator.getCharacterInstance()
    iterator.setText(source)
    var pos = if (iterator.isBoundary(start)) start else iterator.following(start)
    if (pos == BreakIterator.DONE || pos >= end) return 1
    var count = 0
    while (pos != BreakIterator.DONE && pos < end && count < cap) {
        val linkEnd = if (atomicAttachmentLinks) matchAtomicAttachmentLinkEnd(source, pos, end) else -1
        val next = if (linkEnd > pos) linkEnd else iterator.following(pos)
        count++
        if (next == BreakIterator.DONE || next >= end) break
        pos = next
    }
    return count
}

internal fun advanceOffsetByGraphemes(
    source: String,
    fromIndex: Int,
    graphemeSteps: Int,
    limit: Int = source.length,
    atomicAttachmentLinks: Boolean = false,
): Int {
    val end = limit.coerceIn(0, source.length)
    val start = fromIndex.coerceIn(0, end)
    if (start >= end || graphemeSteps <= 0) return start
    val iterator = BreakIterator.getCharacterInstance()
    iterator.setText(source)
    var pos = if (iterator.isBoundary(start)) start else iterator.following(start)
    if (pos == BreakIterator.DONE || pos >= end) return end
    var moved = 0
    while (moved < graphemeSteps && pos < end) {
        val linkEnd = if (atomicAttachmentLinks) matchAtomicAttachmentLinkEnd(source, pos, end) else -1
        val next = if (linkEnd > pos) linkEnd else iterator.following(pos)
        if (next == BreakIterator.DONE || next >= end) return end
        pos = next
        moved++
    }
    return pos.coerceAtMost(end)
}

internal class StreamingRevealPacer(
    initialText: String = "",
    streaming: Boolean = false,
    reduceMotion: Boolean = false,
    startFromZero: Boolean = false,
    internal var atomicAttachmentLinks: Boolean = false,
) {
    var targetText: String = initialText
        private set
    private var streamingActive: Boolean = streaming && !reduceMotion
    private var holdTrailingVariationSelector: Boolean = true
    private var credit: Double = 0.0
    private var wasIdle: Boolean = true
    private var wasOffscreen: Boolean = false
    private var stalledSinceMs: Long = Long.MIN_VALUE
    var rewriteGeneration: Long = 0L
        private set

    var revealedOffset: Int = when {
        !streaming -> initialText.length
        !streamingActive -> safeImmediateSnapshotLimit(initialText, atomicAttachmentLinks)
        startFromZero -> 0
        else -> safeImmediateSnapshotLimit(initialText, atomicAttachmentLinks)
    }
        private set

    private val effectiveLimit: Int
        get() = safeStreamingRevealLimit(
            source = targetText,
            streaming = streamingActive,
            holdTrailingVariationSelector = holdTrailingVariationSelector,
            atomicAttachmentLinks = atomicAttachmentLinks,
        )

    /** True when a trailing variation selector is currently withheld awaiting the 100 ms idle release. */
    val hasIdleHoldback: Boolean
        get() = streamingActive &&
            holdTrailingVariationSelector &&
            effectiveLimit < safeImmediateSnapshotLimit(targetText, atomicAttachmentLinks)

    val visibleText: String
        get() {
            val end = revealedOffset.coerceIn(0, targetText.length)
            return if (end >= targetText.length) targetText else targetText.substring(0, end)
        }

    val hasPendingReveal: Boolean
        get() = streamingActive && revealedOffset < effectiveLimit

    fun pendingGraphemeCount(cap: Int = STREAM_REVEAL_MAX_BACKLOG_PROBE): Int =
        if (!hasPendingReveal) 0
        else countGraphemesBetween(targetText, revealedOffset, effectiveLimit, cap, atomicAttachmentLinks)

    internal fun restoreCarriedOffset(offset: Int) {
        val safeMax = safeImmediateSnapshotLimit(targetText, atomicAttachmentLinks)
        var clamped = offset.coerceIn(0, safeMax)
        if (clamped > 0 && clamped < safeMax) {
            val iterator = BreakIterator.getCharacterInstance()
            iterator.setText(targetText)
            if (!iterator.isBoundary(clamped)) {
                val next = iterator.following(clamped)
                clamped = if (next == BreakIterator.DONE) safeMax else next.coerceAtMost(safeMax)
            }
        }
        revealedOffset = clamped
        credit = 0.0
        wasIdle = true
        stalledSinceMs = Long.MIN_VALUE
    }

    /** Releases the 100 ms trailing variation-selector holdback when no new bytes arrived. */
    fun releaseIdleHoldback(): Boolean {
        if (!holdTrailingVariationSelector) return false
        holdTrailingVariationSelector = false
        return hasPendingReveal
    }

    /**
     * Handles viewport visibility transitions (M5):
     * - Becoming offscreen silently accumulates future text without running frame pacing.
     * - Returning onscreen immediately reveals all accumulated safe text at once (no replay),
     *   and subsequent appends resume single-grapheme pacing.
     */
    fun onVisibilityChanged(visible: Boolean): Boolean {
        if (!visible) {
            wasOffscreen = true
            credit = 0.0
            wasIdle = true
            stalledSinceMs = Long.MIN_VALUE
            return false
        }
        if (wasOffscreen) {
            wasOffscreen = false
            stalledSinceMs = Long.MIN_VALUE
            if (streamingActive) {
                val target = safeImmediateSnapshotLimit(targetText, atomicAttachmentLinks)
                if (target > revealedOffset) {
                    revealedOffset = target
                    credit = 0.0
                    wasIdle = true
                    return true
                }
            }
        }
        return false
    }

    /**
     * Liveness watchdog (M5): if visible with backlog > 0 and no grapheme was committed for
     * >= [STREAM_REVEAL_WATCHDOG_MS] (500 ms), flushes immediately to the safe reveal limit.
     */
    fun checkWatchdogFlush(nowMs: Long, visible: Boolean): Boolean {
        if (!visible || !hasPendingReveal) {
            stalledSinceMs = Long.MIN_VALUE
            return false
        }
        if (stalledSinceMs == Long.MIN_VALUE) {
            stalledSinceMs = nowMs
            return false
        }
        if (nowMs - stalledSinceMs >= STREAM_REVEAL_WATCHDOG_MS) {
            flushToSafeLimit()
            stalledSinceMs = Long.MIN_VALUE
            return true
        }
        return false
    }

    fun noteProgress(nowMs: Long) {
        stalledSinceMs = if (hasPendingReveal) nowMs else Long.MIN_VALUE
    }

    fun flushToSafeLimit(): String {
        val target = if (streamingActive) {
            safeImmediateSnapshotLimit(targetText, atomicAttachmentLinks)
        } else {
            targetText.length
        }
        if (target > revealedOffset) {
            revealedOffset = target
        }
        holdTrailingVariationSelector = false
        credit = 0.0
        wasIdle = true
        stalledSinceMs = Long.MIN_VALUE
        return visibleText
    }

    fun updateTarget(
        newText: String,
        streaming: Boolean,
        flushedByUser: Boolean,
        reduceMotion: Boolean,
        isTrailingBlock: Boolean = true,
    ): String {
        val prevTarget = targetText
        val wasStreaming = streamingActive
        targetText = newText
        if (newText != prevTarget) {
            holdTrailingVariationSelector = isTrailingBlock
        } else if (!isTrailingBlock) {
            holdTrailingVariationSelector = false
        }
        streamingActive = streaming && !flushedByUser && !reduceMotion

        if (!streamingActive) {
            val targetOffset = if (streaming) {
                safeImmediateSnapshotLimit(newText, atomicAttachmentLinks)
            } else {
                newText.length
            }
            if (targetOffset < revealedOffset) rewriteGeneration += 1L
            revealedOffset = targetOffset
            credit = 0.0
            wasIdle = true
            stalledSinceMs = Long.MIN_VALUE
            return visibleText
        }

        val limit = effectiveLimit
        val isPureAppend = newText.length >= prevTarget.length && newText.startsWith(prevTarget)
        if (!isPureAppend) {
            revealedOffset = safeImmediateSnapshotLimit(newText, atomicAttachmentLinks)
            rewriteGeneration += 1L
            credit = 0.0
            wasIdle = true
            stalledSinceMs = Long.MIN_VALUE
            return visibleText
        }

        if (!wasStreaming && newText == prevTarget) {
            revealedOffset = maxOf(
                revealedOffset,
                safeImmediateSnapshotLimit(newText, atomicAttachmentLinks),
            ).coerceAtMost(newText.length)
            credit = 0.0
            wasIdle = true
            stalledSinceMs = Long.MIN_VALUE
            return visibleText
        }

        if (revealedOffset > 0 && revealedOffset < limit) {
            val iterator = BreakIterator.getCharacterInstance()
            iterator.setText(newText)
            if (!iterator.isBoundary(revealedOffset)) {
                val nextBoundary = iterator.following(revealedOffset)
                revealedOffset = if (nextBoundary == BreakIterator.DONE) limit else nextBoundary.coerceAtMost(limit)
            }
        }

        revealedOffset = revealedOffset.coerceAtMost(newText.length)
        if (revealedOffset >= limit) {
            credit = 0.0
            wasIdle = true
            stalledSinceMs = Long.MIN_VALUE
        }
        return visibleText
    }

    fun stepFrame(
        elapsedMs: Double = STREAM_REVEAL_DEFAULT_FRAME_PERIOD_MS,
        framePeriodMs: Double = STREAM_REVEAL_DEFAULT_FRAME_PERIOD_MS,
    ): Boolean {
        val limit = effectiveLimit
        if (!streamingActive || revealedOffset >= limit) {
            credit = 0.0
            wasIdle = true
            return false
        }
        val safePeriod = framePeriodMs.coerceIn(4.0, 50.0)
        val effectiveElapsed = if (wasIdle) safePeriod else elapsedMs.coerceAtLeast(0.0)
        wasIdle = false

        val backlog = countGraphemesBetween(
            targetText,
            revealedOffset,
            limit,
            cap = STREAM_REVEAL_MAX_BACKLOG_PROBE,
            atomicAttachmentLinks = atomicAttachmentLinks,
        )
        if (backlog <= 0) {
            credit = 0.0
            wasIdle = true
            return false
        }
        val intervalMs = computeStreamingRevealIntervalMs(backlog, safePeriod)
        credit += minOf(1.0, effectiveElapsed / intervalMs)
        var advanced = false
        if (credit >= 1.0) {
            val nextOffset = advanceOffsetByGraphemes(
                targetText,
                revealedOffset,
                1,
                limit,
                atomicAttachmentLinks = atomicAttachmentLinks,
            )
            if (nextOffset > revealedOffset) {
                revealedOffset = nextOffset
                advanced = true
            }
            credit = (credit - 1.0).coerceIn(0.0, 0.999999)
        }
        if (revealedOffset >= limit) {
            credit = 0.0
            wasIdle = true
        }
        return advanced
    }

    fun flush(): String {
        streamingActive = false
        revealedOffset = targetText.length
        credit = 0.0
        wasIdle = true
        stalledSinceMs = Long.MIN_VALUE
        return targetText
    }
}

@Composable
internal fun rememberDynamicReduceMotion(override: Boolean?): Boolean {
    if (override != null) return override
    val context = LocalContext.current
    var reduced by remember(context) { mutableStateOf(isSystemReduceMotionEnabled(context)) }
    val current = isSystemReduceMotionEnabled(context)
    if (reduced != current) reduced = current
    DisposableEffect(context) {
        val resolver = context.contentResolver
        val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
            override fun onChange(selfChange: Boolean) {
                reduced = isSystemReduceMotionEnabled(context)
            }
        }
        runCatching {
            resolver.registerContentObserver(
                Settings.Global.getUriFor(Settings.Global.ANIMATOR_DURATION_SCALE),
                false,
                observer,
            )
        }
        onDispose {
            runCatching { resolver.unregisterContentObserver(observer) }
        }
    }
    return reduced
}

@Composable
internal fun rememberDisplayFramePeriodMs(): Double {
    val view = LocalView.current
    val rate = view.display?.refreshRate?.toDouble()?.takeIf { it in 20.0..240.0 } ?: 60.0
    return (1000.0 / rate).coerceIn(4.0, 50.0)
}

@Composable
internal fun rememberStreamingVisibleText(
    text: String,
    streaming: Boolean,
    flushedByUser: Boolean,
    itemKey: Any?,
    reduceMotionOverride: Boolean? = null,
    atomicAttachmentLinks: Boolean = false,
    coordinator: StreamingMessageRevealCoordinator? = LocalStreamingRevealCoordinator.current,
    blockIndex: Int = LocalStreamingBlockIndex.current,
    isTrailingBlock: Boolean = LocalStreamingIsTrailingBlock.current,
    isVisible: Boolean = LocalStreamingRowVisible.current,
): String {
    val reduceMotion = rememberDynamicReduceMotion(reduceMotionOverride)
    val startFromZeroFlag = LocalStreamingStartFromZero.current
    val framePeriodMs = rememberDisplayFramePeriodMs()
    val blockKey = remember(itemKey, blockIndex) { itemKey to blockIndex }
    val effectiveFlushed = flushedByUser || (coordinator?.messageFlushedByUser == true)

    val pacer = remember(blockKey, coordinator) {
        coordinator?.getOrCreatePacer(
            blockIndex = blockIndex,
            initialText = text,
            streaming = streaming && !effectiveFlushed,
            reduceMotion = reduceMotion,
            atomicAttachmentLinks = atomicAttachmentLinks,
            fallbackStartFromZero = startFromZeroFlag,
        ) ?: StreamingRevealPacer(
            initialText = text,
            streaming = streaming && !effectiveFlushed,
            reduceMotion = reduceMotion,
            startFromZero = startFromZeroFlag || text.isEmpty(),
            atomicAttachmentLinks = atomicAttachmentLinks,
        )
    }
    pacer.atomicAttachmentLinks = atomicAttachmentLinks
    val ownerToken = remember(blockKey, coordinator) { Any() }
    var visibleLength by remember(blockKey, pacer) { mutableIntStateOf(pacer.revealedOffset) }
    var lastRewriteGen by remember(blockKey, pacer) { mutableStateOf(pacer.rewriteGeneration) }

    pacer.updateTarget(
        newText = text,
        streaming = streaming,
        flushedByUser = effectiveFlushed,
        reduceMotion = reduceMotion,
        isTrailingBlock = isTrailingBlock,
    )
    if (pacer.onVisibilityChanged(isVisible)) {
        coordinator?.resetDrawGateForBlock(blockIndex)
    }
    if (pacer.rewriteGeneration != lastRewriteGen) {
        lastRewriteGen = pacer.rewriteGeneration
        coordinator?.resetDrawGateForBlock(blockIndex)
    }
    coordinator?.registerBlock(blockIndex, ownerToken, pacer.hasPendingReveal, visible = isVisible)
    if (visibleLength != pacer.revealedOffset) {
        visibleLength = pacer.revealedOffset
    }

    DisposableEffect(coordinator, blockIndex, ownerToken) {
        onDispose { coordinator?.unregisterBlock(blockIndex, ownerToken) }
    }

    val latestTextState = rememberUpdatedState(text)
    val latestPeriodState = rememberUpdatedState(framePeriodMs)
    val latestCoordinatorState = rememberUpdatedState(coordinator)
    val latestTrailingState = rememberUpdatedState(isTrailingBlock)

    LaunchedEffect(pacer, streaming, effectiveFlushed, reduceMotion, isVisible) {
        latestCoordinatorState.value?.updateBlockVisibility(blockIndex, isVisible)
        if (!streaming || effectiveFlushed || reduceMotion || !isVisible) return@LaunchedEffect
        latestCoordinatorState.value?.resetDrawGateForBlock(blockIndex)
        snapshotFlow { latestTextState.value to latestTrailingState.value }.collect { (latest, trailing) ->
            pacer.updateTarget(
                newText = latest,
                streaming = true,
                flushedByUser = false,
                reduceMotion = false,
                isTrailingBlock = trailing,
            )
            if (pacer.rewriteGeneration != lastRewriteGen) {
                lastRewriteGen = pacer.rewriteGeneration
                latestCoordinatorState.value?.resetDrawGateForBlock(blockIndex)
            }
            latestCoordinatorState.value?.updateBlockPending(blockIndex, pacer.hasPendingReveal)
            visibleLength = pacer.revealedOffset
            var lastFrameNanos = 0L
            pacer.noteProgress(System.nanoTime() / 1_000_000L)

            while (pacer.hasPendingReveal || pacer.hasIdleHoldback) {
                if (!pacer.hasPendingReveal && pacer.hasIdleHoldback) {
                    delay(STREAM_REVEAL_IDLE_RELEASE_MS)
                    if (latestTextState.value == pacer.targetText) {
                        pacer.releaseIdleHoldback()
                        latestCoordinatorState.value?.updateBlockPending(blockIndex, pacer.hasPendingReveal)
                        pacer.noteProgress(System.nanoTime() / 1_000_000L)
                    }
                    continue
                }

                val frameNanos = withTimeoutOrNull(STREAM_REVEAL_WATCHDOG_MS) {
                    withFrameNanos { it }
                }
                val nowMs = System.nanoTime() / 1_000_000L
                if (frameNanos == null) {
                    // 500 ms frame-starvation watchdog flush (M5).
                    latestCoordinatorState.value?.resetDrawGateForBlock(blockIndex)
                    pacer.flushToSafeLimit()
                    latestCoordinatorState.value?.updateBlockPending(blockIndex, pacer.hasPendingReveal)
                    visibleLength = pacer.revealedOffset
                    break
                }
                val periodMs = latestPeriodState.value
                val dtMs = if (lastFrameNanos == 0L) {
                    periodMs
                } else {
                    ((frameNanos - lastFrameNanos) / 1_000_000.0).coerceAtLeast(0.0)
                }
                lastFrameNanos = frameNanos
                val fresh = latestTextState.value
                val freshTrailing = latestTrailingState.value
                if (fresh != pacer.targetText || freshTrailing != trailing) {
                    pacer.updateTarget(
                        newText = fresh,
                        streaming = true,
                        flushedByUser = false,
                        reduceMotion = false,
                        isTrailingBlock = freshTrailing,
                    )
                    if (pacer.rewriteGeneration != lastRewriteGen) {
                        lastRewriteGen = pacer.rewriteGeneration
                        latestCoordinatorState.value?.resetDrawGateForBlock(blockIndex)
                    }
                }
                val coord = latestCoordinatorState.value
                coord?.updateBlockPending(blockIndex, pacer.hasPendingReveal)
                if (!pacer.hasPendingReveal) {
                    visibleLength = pacer.revealedOffset
                    continue
                }
                if (coord == null || coord.canRevealOnFrame(frameNanos, blockIndex)) {
                    if (pacer.stepFrame(elapsedMs = dtMs, framePeriodMs = periodMs)) {
                        val newCursor = pacer.revealedOffset
                        coord?.markRevealedOnFrame(frameNanos, blockIndex, newCursor)
                        coord?.updateBlockPending(blockIndex, pacer.hasPendingReveal)
                        pacer.noteProgress(nowMs)
                        visibleLength = newCursor
                    }
                } else if (pacer.checkWatchdogFlush(nowMs, visible = true)) {
                    // 500 ms draw-gate stall watchdog flush (M5).
                    coord.resetDrawGateForBlock(blockIndex)
                    coord.updateBlockPending(blockIndex, pacer.hasPendingReveal)
                    visibleLength = pacer.revealedOffset
                    break
                }
            }
        }
    }

    val currentText = latestTextState.value
    val clamped = visibleLength.coerceIn(0, currentText.length)
    return if (clamped >= currentText.length) currentText else currentText.substring(0, clamped)
}
