package io.github.wenshiqi0.kite.ui

import android.content.Context
import android.database.ContentObserver
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.platform.LocalContext
import java.text.BreakIterator
import kotlin.math.ceil

/**
 * Pure presentation-layer grapheme-safe streaming reveal pacer (§5.7).
 * Smoothly reveals bursty deltas from Rust Core at display frame cadence (~16ms) with
 * linear fixed-deadline catch-up (<= 200ms / <= 12-15 frames at 60Hz) while keeping
 * authoritative text untouched.
 */
internal const val STREAM_REVEAL_MIN_GRAPHEMES_PER_FRAME = 2
internal const val STREAM_REVEAL_MAX_LAG_MS = 200f
private const val NOMINAL_FRAME_MS = 16.67f

internal fun isSystemReduceMotionEnabled(context: Context): Boolean = runCatching {
    Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
}.getOrDefault(false)

/**
 * Adaptive per-frame grapheme advance using a linear catch-up deadline (`remainingBudgetMs`):
 * - Steady-state ~2 graphemes/frame so text glides smoothly character-by-character.
 * - Large bursts distribute linearly across `remainingBudgetMs` so ANY burst converges
 *   within <= 15 frames (<= 250ms at 60Hz) with zero exponential tail lag.
 */
internal fun computeStreamingRevealGraphemeStep(
    backlogGraphemes: Int,
    remainingBudgetMs: Float = STREAM_REVEAL_MAX_LAG_MS,
    frameDeltaMs: Float = NOMINAL_FRAME_MS,
): Int {
    if (backlogGraphemes <= 0) return 0
    val safeDt = frameDeltaMs.coerceIn(4f, 66.7f)
    val framesLeft = (remainingBudgetMs / safeDt).coerceAtLeast(1f)
    val deadlineStep = ceil(backlogGraphemes.toDouble() / framesLeft.toDouble()).toInt()
    val steadyStep = ceil(STREAM_REVEAL_MIN_GRAPHEMES_PER_FRAME * (safeDt / NOMINAL_FRAME_MS).toDouble()).toInt()
    return maxOf(steadyStep, deadlineStep).coerceIn(1, backlogGraphemes)
}

private fun isRegionalIndicatorCodePoint(cp: Int): Boolean = cp in 0x1F1E6..0x1F1FF

/**
 * Returns the maximum UTF-16 offset safe to display while actively streaming so an
 * incomplete UTF-16 surrogate, trailing ZWJ (`U+200D`), or odd trailing Regional Indicator
 * (half of a flag emoji split across two network chunks) is held back until the next chunk
 * completes it (or flushed immediately when `streaming == false`).
 */
internal fun safeStreamingRevealLimit(source: String, streaming: Boolean): Int {
    if (!streaming || source.isEmpty()) return source.length
    var end = source.length
    // Hold back a dangling trailing high surrogate.
    if (end > 0 && Character.isHighSurrogate(source[end - 1])) {
        end -= 1
    }
    // Hold back the entire incomplete trailing ZWJ cluster (e.g. `A👨\u200D` or `A👨‍👩\u200D` -> `A`)
    // so a standalone base emoji is never flashed before the ZWJ sequence completes.
    if (end > 0 && source[end - 1] == '\u200D') {
        val iterator = BreakIterator.getCharacterInstance()
        iterator.setText(if (end == source.length) source else source.substring(0, end))
        while (end > 0 && source[end - 1] == '\u200D') {
            val clusterStart = iterator.preceding(end)
            end = if (clusterStart == BreakIterator.DONE) 0 else clusterStart
        }
    }
    // Count consecutive Regional Indicator code points at `end`; an odd trailing RI is half a flag.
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

/**
 * Counts grapheme clusters in `source[fromIndex..limit)` running [BreakIterator] on the full
 * [source] string so preceding Unicode context (e.g. regional-indicator flag pairs & ZWJ) is preserved.
 */
internal fun countGraphemesBetween(source: String, fromIndex: Int, limit: Int = source.length): Int {
    val end = limit.coerceIn(0, source.length)
    val start = fromIndex.coerceIn(0, end)
    if (start >= end) return 0
    val iterator = BreakIterator.getCharacterInstance()
    iterator.setText(source)
    var pos = if (iterator.isBoundary(start)) start else iterator.following(start)
    if (pos == BreakIterator.DONE || pos >= end) return if (start < end) 1 else 0
    var count = 0
    while (pos != BreakIterator.DONE && pos < end) {
        val next = iterator.following(pos)
        count++
        if (next == BreakIterator.DONE || next >= end) break
        pos = next
    }
    return count
}

/**
 * Advances [fromIndex] forward by [graphemeSteps] Unicode grapheme clusters within [limit]
 * using full-document [BreakIterator] context. Never splits surrogate pairs, combining marks,
 * skin-tone modifiers, regional-indicator flags, or ZWJ emoji clusters.
 */
internal fun advanceOffsetByGraphemes(
    source: String,
    fromIndex: Int,
    graphemeSteps: Int,
    limit: Int = source.length,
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
        val next = iterator.following(pos)
        if (next == BreakIterator.DONE || next >= end) return end
        pos = next
        moved++
    }
    return pos.coerceAtMost(end)
}

/** Stateful pure-Kotlin pacer for deterministic unit tests and Compose frame loops. */
internal class StreamingRevealPacer(
    initialText: String = "",
    streaming: Boolean = false,
    reduceMotion: Boolean = false,
) {
    var targetText: String = initialText
        private set
    private var streamingActive: Boolean = streaming
    private var remainingCatchUpMs: Float = 0f

    // Initialize caught-up to whatever text is already present when binding a row/session so
    // switching into an active chat never replays existing text; only subsequent deltas are paced.
    var revealedOffset: Int = safeStreamingRevealLimit(initialText, streaming && !reduceMotion)
        private set

    private val effectiveLimit: Int
        get() = safeStreamingRevealLimit(targetText, streamingActive)

    val visibleText: String
        get() {
            val end = revealedOffset.coerceIn(0, targetText.length)
            return if (end >= targetText.length) targetText else targetText.substring(0, end)
        }

    val hasPendingReveal: Boolean
        get() = revealedOffset < effectiveLimit

    fun updateTarget(
        newText: String,
        streaming: Boolean,
        flushedByUser: Boolean,
        reduceMotion: Boolean,
    ): String {
        val prevTarget = targetText
        val wasStreaming = streamingActive
        val prevLimit = safeStreamingRevealLimit(prevTarget, wasStreaming)
        val hadPendingCatchUp = wasStreaming && revealedOffset < prevLimit
        targetText = newText
        streamingActive = streaming && !flushedByUser && !reduceMotion

        if (!streamingActive) {
            revealedOffset = newText.length
            remainingCatchUpMs = 0f
            return visibleText
        }

        val limit = effectiveLimit
        // Detect non-append rewrites or shrinks against the previous full authoritative targetText.
        val isPureAppend = newText.length >= prevTarget.length && newText.startsWith(prevTarget)
        if (!isPureAppend) {
            revealedOffset = limit
            remainingCatchUpMs = 0f
            return visibleText
        }

        // If a newly appended code unit completed a cluster that straddled revealedOffset
        // (e.g. ZWJ or combining mark), advance revealedOffset to the end of that cluster cleanly.
        if (revealedOffset > 0 && revealedOffset < limit) {
            val iterator = BreakIterator.getCharacterInstance()
            iterator.setText(newText)
            if (!iterator.isBoundary(revealedOffset)) {
                val nextBoundary = iterator.following(revealedOffset)
                revealedOffset = if (nextBoundary == BreakIterator.DONE) limit else nextBoundary.coerceAtMost(limit)
            }
        }

        if (revealedOffset < limit) {
            // Preserve the outstanding catch-up deadline while an earlier burst is still catching up
            // so mid-burst appends cannot push backlog completion past the 200ms/<=15-frame bound.
            if (!hadPendingCatchUp) {
                remainingCatchUpMs = STREAM_REVEAL_MAX_LAG_MS
            }
        } else {
            remainingCatchUpMs = 0f
        }
        revealedOffset = revealedOffset.coerceAtMost(newText.length)
        return visibleText
    }

    fun stepFrame(frameDeltaMs: Float = NOMINAL_FRAME_MS): String {
        val limit = effectiveLimit
        if (revealedOffset >= limit) {
            remainingCatchUpMs = 0f
            return visibleText
        }
        val safeDt = frameDeltaMs.coerceIn(4f, 66.7f)
        val backlog = countGraphemesBetween(targetText, revealedOffset, limit)
        val step = computeStreamingRevealGraphemeStep(backlog, remainingCatchUpMs, safeDt)
        if (step > 0) {
            revealedOffset = advanceOffsetByGraphemes(targetText, revealedOffset, step, limit)
        }
        remainingCatchUpMs = if (revealedOffset >= limit) 0f else (remainingCatchUpMs - safeDt).coerceAtLeast(0f)
        return visibleText
    }

    fun flush(): String {
        streamingActive = false
        revealedOffset = targetText.length
        remainingCatchUpMs = 0f
        return targetText
    }
}

@Composable
private fun rememberDynamicReduceMotion(override: Boolean?): Boolean {
    if (override != null) return override
    val context = LocalContext.current
    var reduced by remember(context) { mutableStateOf(isSystemReduceMotionEnabled(context)) }
    // Refresh synchronously on recomposition AND listen for live Settings changes.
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
internal fun rememberStreamingVisibleText(
    text: String,
    streaming: Boolean,
    flushedByUser: Boolean,
    itemKey: Any?,
    reduceMotionOverride: Boolean? = null,
): String {
    val reduceMotion = rememberDynamicReduceMotion(reduceMotionOverride)
    val pacer = remember(itemKey) {
        StreamingRevealPacer(initialText = text, streaming = streaming && !flushedByUser, reduceMotion = reduceMotion)
    }
    var visibleLength by remember(itemKey) { mutableIntStateOf(pacer.revealedOffset) }

    // Synchronously update target / flush on streaming end, selection, reduce-motion, or rewrite.
    pacer.updateTarget(text, streaming = streaming, flushedByUser = flushedByUser, reduceMotion = reduceMotion)
    if (visibleLength != pacer.revealedOffset) {
        visibleLength = pacer.revealedOffset
    }

    val latestTextState = rememberUpdatedState(text)
    // Persistent effect driven by snapshotFlow so deltas arriving right as a prior catch-up
    // completes can NEVER freeze the reveal loop.
    LaunchedEffect(pacer, streaming, flushedByUser, reduceMotion) {
        if (!streaming || flushedByUser || reduceMotion) return@LaunchedEffect
        snapshotFlow { latestTextState.value }.collect { latest ->
            pacer.updateTarget(latest, streaming = true, flushedByUser = false, reduceMotion = false)
            visibleLength = pacer.revealedOffset
            var lastFrameNanos = 0L
            while (pacer.hasPendingReveal) {
                val frameNanos = withFrameNanos { it }
                val dtMs = if (lastFrameNanos == 0L) {
                    NOMINAL_FRAME_MS
                } else {
                    ((frameNanos - lastFrameNanos) / 1_000_000f).coerceIn(4f, 66.7f)
                }
                lastFrameNanos = frameNanos
                val fresh = latestTextState.value
                if (fresh != pacer.targetText) {
                    pacer.updateTarget(fresh, streaming = true, flushedByUser = false, reduceMotion = false)
                }
                pacer.stepFrame(dtMs)
                visibleLength = pacer.revealedOffset
            }
        }
    }

    val currentText = latestTextState.value
    val clamped = visibleLength.coerceIn(0, currentText.length)
    return if (clamped >= currentText.length) currentText else currentText.substring(0, clamped)
}
