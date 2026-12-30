package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.platform.LocalDensity

/**
 * Smooth §5.8 bottom auto-follow & explicit return-to-latest driver:
 * - Initial conversation open (`entering`): aligns atomically to true bottom.
 * - Explicit return (`回到最新` / confirmed send): `<= min(320dp, V)` animates with 180 ms cubic
 *   ease-out `1 - (1 - t)^3`; larger or unmeasured distances jump atomically; Reduced Motion always jumps.
 * - Steady-state attached growth: frame-paced 64 ms exponential smoothing capped at `min(e, 96dp)`
 *   and `dt <= 33⅓ ms`, using exact measured penultimate/tail distance (`chatTailMeasurementPx`),
 *   snapping cleanly at `<= 0.5 px`, immediately cancelled on any user input, and immediately pinned
 *   when Reduced Motion is enabled.
 */
@Composable
internal fun ChatTailFollow(
    state: LazyListState,
    context: String,
    explicitReturnToken: Long = 0L,
    reduceMotionOverride: Boolean? = null,
    onProgrammaticScroll: (Boolean) -> Unit = {},
    enabled: () -> Boolean,
) {
    val currentEnabled by rememberUpdatedState(enabled)
    val currentOnProgrammatic by rememberUpdatedState(onProgrammaticScroll)
    val reduceMotion = rememberDynamicReduceMotion(reduceMotionOverride ?: LocalStreamingReduceMotionOverride.current)
    val currentReduceMotion by rememberUpdatedState(reduceMotion)
    val framePeriodMs = rememberDisplayFramePeriodMs()
    val currentFramePeriodMs by rememberUpdatedState(framePeriodMs)
    val density = LocalDensity.current.density
    val active = enabled()
    var lastHandledReturnToken by remember(state, context) { mutableLongStateOf(explicitReturnToken) }
    var initializedForContext by remember(state, context) { mutableLongStateOf(0L) }

    fun measureTailNow(): ChatTailMeasurement? {
        val layout = state.layoutInfo
        val last = layout.visibleItemsInfo.lastOrNull() ?: return null
        return chatTailMeasurementPx(
            lastIndex = last.index,
            totalItems = layout.totalItemsCount,
            lastBottomPx = last.offset + last.size,
            viewportEndPx = layout.viewportEndOffset,
            afterPaddingPx = layout.afterContentPadding,
            density = density,
        )
    }

    suspend fun snapToMeasuredBottom() {
        val layout = state.layoutInfo
        val count = layout.totalItemsCount
        if (count <= 0) return
        currentOnProgrammatic(true)
        try {
            val last = layout.visibleItemsInfo.lastOrNull()
            if (last == null || last.index < count - 1) {
                state.scrollToItem(count - 1)
            }
            val after = state.layoutInfo
            val afterLast = after.visibleItemsInfo.lastOrNull()
            if (afterLast != null && afterLast.index == after.totalItemsCount - 1) {
                val overflow = afterLast.offset + afterLast.size + after.afterContentPadding - after.viewportEndOffset
                if (overflow > 0) {
                    state.scrollBy(overflow.toFloat())
                }
            }
        } finally {
            currentOnProgrammatic(false)
        }
    }

    LaunchedEffect(state, context, active, explicitReturnToken, reduceMotion) {
        if (!active) return@LaunchedEffect

        val isExplicitReturn = explicitReturnToken != lastHandledReturnToken
        if (isExplicitReturn) {
            lastHandledReturnToken = explicitReturnToken
        }

        // 1. Explicit return (`回到最新` / confirmed send) when already initialized for this conversation.
        if (isExplicitReturn && initializedForContext != 0L) {
            val layout = state.layoutInfo
            val viewportPx = (layout.viewportEndOffset - layout.viewportStartOffset).coerceAtLeast(0)
            val viewportDp = viewportPx / density
            val measurement = measureTailNow()
            val tailDp = measurement?.tailDistanceDp
            if (shouldUseSmoothExplicitReturn(tailDp, viewportDp, currentReduceMotion)) {
                val totalDistancePx = (tailDp!! * density).toDouble()
                var appliedPx = 0.0
                var startNanos = 0L
                while (currentEnabled() && !state.isScrollInProgress) {
                    if (currentReduceMotion) {
                        snapToMeasuredBottom()
                        break
                    }
                    val frameNanos = withFrameNanos { it }
                    if (!currentEnabled() || state.isScrollInProgress) break
                    if (startNanos == 0L) startNanos = frameNanos
                    val elapsedMs = (frameNanos - startNanos) / 1_000_000.0
                    val progress = computeExplicitReturnProgress(elapsedMs)
                    val desiredPx = totalDistancePx * progress
                    val stepPx = (desiredPx - appliedPx).coerceAtLeast(0.0)
                    if (stepPx > 0.0) {
                        currentOnProgrammatic(true)
                        try {
                            state.scrollBy(stepPx.toFloat())
                        } finally {
                            currentOnProgrammatic(false)
                        }
                        appliedPx += stepPx
                    }
                    if (progress >= 1.0) break
                }
            } else if (layout.totalItemsCount > 0 && currentEnabled() && !state.isScrollInProgress) {
                snapToMeasuredBottom()
            }
        }

        // 2. Continuous observation of measured tail growth.
        snapshotFlow {
            val layout = state.layoutInfo
            val last = layout.visibleItemsInfo.lastOrNull()
            TailLayout(
                count = layout.totalItemsCount,
                lastIndex = last?.index,
                overflowPx = last?.let { it.offset + it.size + layout.afterContentPadding - layout.viewportEndOffset } ?: 0,
                viewportPx = layout.viewportEndOffset - layout.viewportStartOffset,
                scrolling = state.isScrollInProgress,
            )
        }.collect { initialTail ->
            if (!currentEnabled() || initialTail.scrolling || initialTail.lastIndex == null || initialTail.viewportPx <= 0 || initialTail.count <= 0) {
                return@collect
            }
            val firstOpen = initializedForContext == 0L
            initializedForContext = 1L
            if (firstOpen) {
                if (initialTail.lastIndex < initialTail.count - 1 || initialTail.overflowPx > 0) {
                    snapToMeasuredBottom()
                }
                return@collect
            }

            if (currentReduceMotion) {
                if (initialTail.lastIndex < initialTail.count - 1 || initialTail.overflowPx > CHAT_FOLLOW_ARRIVAL_TOLERANCE_PX) {
                    snapToMeasuredBottom()
                }
                return@collect
            }

            var lastFrameNanos = 0L
            while (currentEnabled() && !state.isScrollInProgress) {
                val beforeMeasure = measureTailNow() ?: break
                val beforeTailPx = beforeMeasure.tailDistancePx
                if (beforeTailPx != null && beforeTailPx <= CHAT_FOLLOW_ARRIVAL_TOLERANCE_PX) {
                    if (beforeTailPx > 0) {
                        currentOnProgrammatic(true)
                        try {
                            state.scrollBy(beforeTailPx.toFloat())
                        } finally {
                            currentOnProgrammatic(false)
                        }
                    }
                    break
                }

                if (currentReduceMotion) {
                    snapToMeasuredBottom()
                    break
                }

                val frameNanos = withFrameNanos { it }
                if (!currentEnabled() || state.isScrollInProgress) break
                val elapsedMs = if (lastFrameNanos == 0L) {
                    currentFramePeriodMs
                } else {
                    ((frameNanos - lastFrameNanos) / 1_000_000.0).coerceAtLeast(0.0)
                }
                lastFrameNanos = frameNanos

                val freshMeasure = measureTailNow() ?: break
                val freshTailPx = freshMeasure.tailDistancePx
                if (freshTailPx != null && freshTailPx <= CHAT_FOLLOW_ARRIVAL_TOLERANCE_PX) {
                    if (freshTailPx > 0) {
                        currentOnProgrammatic(true)
                        try {
                            state.scrollBy(freshTailPx.toFloat())
                        } finally {
                            currentOnProgrammatic(false)
                        }
                    }
                    break
                }

                // §5.8 Blocker 5: Use exact measured tailDistanceDp for BOTH final spacer AND
                // penultimate row (so D = 36 dp advances 8.25 dp, never clamped up to 96 dp!).
                val remainingDp = freshMeasure.tailDistanceDp?.toDouble()
                    ?: maxOf(freshMeasure.lowerBoundDp.toDouble(), CHAT_FOLLOW_MAX_ERROR_DP)
                val advanceDp = computeSmoothFollowAdvanceDp(
                    remainingDp = remainingDp,
                    elapsedMs = elapsedMs,
                    density = density,
                    reduceMotion = currentReduceMotion,
                )
                val advancePx = (advanceDp * density).toFloat()
                if (advancePx <= 0f) break
                val clampedAdvancePx = if (freshTailPx != null) minOf(advancePx, freshTailPx.toFloat()) else advancePx
                currentOnProgrammatic(true)
                try {
                    val consumed = state.scrollBy(clampedAdvancePx)
                    if (consumed <= 0.01f) break
                } finally {
                    currentOnProgrammatic(false)
                }
            }
        }
    }
}

private data class TailLayout(
    val count: Int,
    val lastIndex: Int?,
    val overflowPx: Int,
    val viewportPx: Int,
    val scrolling: Boolean,
)
