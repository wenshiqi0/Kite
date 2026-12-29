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
import java.text.BreakIterator

/**
 * Pure presentation-layer strict single-grapheme streaming reveal pacer (§5.7).
 *
 * Hard invariant during active streaming:
 * `revealedGraphemes(frame N) - revealedGraphemes(frame N - 1) ∈ {0, 1}`.
 *
 * Tempo curve:
 * - Steady baseline: 24 ms / grapheme for backlog `B <= 8`.
 * - Smoothstep acceleration across `B ∈ [8, 64]` down to display frame period `P`.
 * - Fractional frame credit `credit += min(1, elapsedMs / T)` advances strictly 1 grapheme
 *   when `credit >= 1` and resets to 0 when `B == 0`. Dropped frames never cause multi-grapheme bursts.
 * - Scoped committed-draw gating `(blockIndex, cursorOffset)` ensures an actual painted
 *   `MarkdownTextView.onDraw` pass for the advancing block occurs between consecutive visible advances.
 */
internal const val STREAM_REVEAL_BASE_INTERVAL_MS = 24.0
internal const val STREAM_REVEAL_ACCEL_START_BACKLOG = 8
internal const val STREAM_REVEAL_ACCEL_SPAN = 56.0
internal const val STREAM_REVEAL_MAX_BACKLOG_PROBE = 64
internal const val STREAM_REVEAL_DEFAULT_FRAME_PERIOD_MS = 1000.0 / 60.0

private val INLINE_ATTACHMENT_LINK_REGEX = Regex("""\[(?:\\.|[^\]\r\n])*\]\(kite-attachment:\d+\)""")

/**
 * Message-scoped frame + scoped committed-draw + sequential block + pacer-owning coordinator (§5.7).
 * - Owns per-block [StreamingRevealPacer] instances above [ItemContent] so switching branches
 *   (e.g. adding an inline attachment to an active run, Blocker 8) never recreates a pacer.
 * - Scopes committed-draw gating strictly to `(blockIndex, cursorOffset)` of the advancing block (Blocker 7).
 * - Tracks message-wide selection & modal table inspection flush state so selection flushes the
 *   entire message and closing selection/modal resumes pacing on subsequent appends (Blocker 9).
 * - Seeds only non-empty initial blocks so initially empty blocks and newly appended blocks start at 0 (Blocker 8).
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

    /** Returns true when a block must start from offset 0 (new message, newly appended block, or initially empty block, Blocker 8). */
    fun shouldBlockStartFromZero(blockIndex: Int, initialText: String = ""): Boolean {
        if (initialMessageStartFromZero || initialText.isEmpty()) return true
        if (!seededInitialBlocks) return false
        return blockIndex !in initialNonEmptyBlockIndices
    }

    /**
     * Returns a stable message-scoped [StreamingRevealPacer] for [blockIndex], surviving composable
     * branch swaps (e.g. text-only run gaining an inline attachment, Blocker 8).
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
     * earlier block whose reveal loop paused can never starve visible later blocks (§5.7 Item 5).
     */
    fun isEarlierBlockPending(blockIndex: Int): Boolean {
        for ((idx, pending) in blockPendingState) {
            if (idx < blockIndex && pending && blockVisibleState[idx] != false) return true
        }
        return false
    }

    /**
     * Scoped committed-draw gate (§5.7 Blocker 7): allows revealing only when:
     * 1. No sibling block has already revealed on `frameNanos`,
     * 2. No earlier block is still pending, AND
     * 3. The exact `(awaitingBlockIndex, awaitingCursorOffset)` from the prior reveal has painted.
     */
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

    /**
     * Invoked by `MarkdownTextView.onDraw(canvas)` (or same-block unchanged effective plan).
     * Unlocks ONLY when `(blockIndex, cursorOffset)` matches the awaiting advance (Blocker 7).
     */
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

/** Per-message reveal coordinator provided by ChatMessageCard (§5.7). */
internal val LocalStreamingRevealCoordinator = compositionLocalOf<StreamingMessageRevealCoordinator?> { null }

/** Index of the current text run within the enclosing message (0-based), and whether it is the trailing run. */
internal val LocalStreamingBlockIndex = compositionLocalOf { 0 }
internal val LocalStreamingIsTrailingBlock = compositionLocalOf { true }

/** Explicit viewport visibility flag for offscreen streaming pause/resume (§5.7 Blocker 7). */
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

private fun isEmojiOrModifierBase(cp: Int): Boolean =
    cp >= 0x1F000 ||
        cp in 0x2300..0x27BF ||
        cp == 0x200D ||
        cp == 0xFE0E ||
        cp == 0xFE0F ||
        cp == 0x20E3

private fun isCombiningMark(cp: Int): Boolean = when (Character.getType(cp)) {
    Character.NON_SPACING_MARK.toInt(),
    Character.COMBINING_SPACING_MARK.toInt(),
    Character.ENCLOSING_MARK.toInt(),
    -> true
    else -> false
}

private fun isPotentiallyExtensibleTrailingCluster(
    source: String,
    clusterStart: Int,
    clusterEnd: Int,
    surrogateFollowerOnly: Boolean = false,
): Boolean {
    if (clusterStart >= clusterEnd) return false
    var i = clusterStart
    var hasCombiningOrModifier = false
    var firstCp = 0
    while (i < clusterEnd) {
        val cp = source.codePointAt(i)
        if (i == clusterStart) firstCp = cp
        if (isEmojiOrModifierBase(cp) || isRegionalIndicatorCodePoint(cp) || isCombiningMark(cp)) {
            hasCombiningOrModifier = true
        }
        i += Character.charCount(cp)
    }
    if (hasCombiningOrModifier) return true
    if (surrogateFollowerOnly) return false
    if (Character.isWhitespace(firstCp) || Character.isISOControl(firstCp)) return false
    val type = Character.getType(firstCp)
    return type == Character.UPPERCASE_LETTER.toInt() ||
        type == Character.LOWERCASE_LETTER.toInt() ||
        type == Character.TITLECASE_LETTER.toInt() ||
        type == Character.MODIFIER_LETTER.toInt()
}

internal fun safeImmediateSnapshotLimit(source: String): Int {
    if (source.isEmpty()) return 0
    var end = source.length
    if (end > 0 && Character.isHighSurrogate(source[end - 1])) {
        end -= 1
    }
    if (end > 0 && source[end - 1] == '\u200D') {
        val iterator = BreakIterator.getCharacterInstance()
        iterator.setText(if (end == source.length) source else source.substring(0, end))
        while (end > 0 && source[end - 1] == '\u200D') {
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
    return end.coerceIn(0, source.length)
}

internal fun safeStreamingRevealLimit(
    source: String,
    streaming: Boolean,
    holdTrailingExtensibleCluster: Boolean = true,
): Int {
    if (!streaming || source.isEmpty()) return source.length
    val hadTrailingHighSurrogate = Character.isHighSurrogate(source[source.length - 1])
    val baseEnd = safeImmediateSnapshotLimit(source)
    if (baseEnd == 0 || !holdTrailingExtensibleCluster) {
        return baseEnd
    }
    val strippedOnlyHighSurrogate = hadTrailingHighSurrogate && baseEnd == source.length - 1
    if (baseEnd < source.length && !strippedOnlyHighSurrogate) {
        return baseEnd
    }
    val prefix = if (baseEnd == source.length) source else source.substring(0, baseEnd)
    val iterator = BreakIterator.getCharacterInstance()
    iterator.setText(prefix)
    val lastClusterStart = iterator.preceding(baseEnd)
    if (lastClusterStart == BreakIterator.DONE || lastClusterStart < 0) return baseEnd
    return if (isPotentiallyExtensibleTrailingCluster(prefix, lastClusterStart, baseEnd, surrogateFollowerOnly = strippedOnlyHighSurrogate)) {
        lastClusterStart
    } else {
        baseEnd
    }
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
    private var holdTrailingExtensible: Boolean = true
    private var credit: Double = 0.0
    private var wasIdle: Boolean = true
    var rewriteGeneration: Long = 0L
        private set

    var revealedOffset: Int = when {
        !streaming -> initialText.length
        !streamingActive -> safeImmediateSnapshotLimit(initialText)
        startFromZero -> 0
        else -> safeImmediateSnapshotLimit(initialText)
    }
        private set

    private val effectiveLimit: Int
        get() = safeStreamingRevealLimit(targetText, streamingActive, holdTrailingExtensibleCluster = holdTrailingExtensible)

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
        holdTrailingExtensible = isTrailingBlock
        streamingActive = streaming && !flushedByUser && !reduceMotion

        if (!streamingActive) {
            // While streaming is still active (flushed by selection, modal inspection, or Reduced Motion),
            // flush strictly to `safeImmediateSnapshotLimit` so dangling surrogates, trailing ZWJ, or odd
            // regional indicators are never exposed and cursor stays aligned on dismissal (§5.7 Item 7).
            // Once streaming ends (`streaming == false`), expose 100% of authoritative text.
            val targetOffset = if (streaming) safeImmediateSnapshotLimit(newText) else newText.length
            if (targetOffset < revealedOffset) rewriteGeneration += 1L
            revealedOffset = targetOffset
            credit = 0.0
            wasIdle = true
            return visibleText
        }

        val limit = effectiveLimit
        val isPureAppend = newText.length >= prevTarget.length && newText.startsWith(prevTarget)
        if (!isPureAppend) {
            revealedOffset = safeImmediateSnapshotLimit(newText)
            rewriteGeneration += 1L
            credit = 0.0
            wasIdle = true
            return visibleText
        }

        if (!wasStreaming && newText == prevTarget) {
            revealedOffset = maxOf(revealedOffset, safeImmediateSnapshotLimit(newText)).coerceAtMost(newText.length)
            credit = 0.0
            wasIdle = true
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

    // Reuse coordinator-owned pacer when available so composable branch swaps (e.g. inline
    // attachment added to an active run) preserve cursor & credit without flashing (Blocker 8).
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
            while (pacer.hasPendingReveal) {
                val frameNanos = withFrameNanos { it }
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
                    break
                }
                if (coord == null || coord.canRevealOnFrame(frameNanos, blockIndex)) {
                    if (pacer.stepFrame(elapsedMs = dtMs, framePeriodMs = periodMs)) {
                        val newCursor = pacer.revealedOffset
                        coord?.markRevealedOnFrame(frameNanos, blockIndex, newCursor)
                        coord?.updateBlockPending(blockIndex, pacer.hasPendingReveal)
                        visibleLength = newCursor
                    }
                }
            }
        }
    }

    val currentText = latestTextState.value
    val clamped = visibleLength.coerceIn(0, currentText.length)
    return if (clamped >= currentText.length) currentText else currentText.substring(0, clamped)
}
