package io.github.wenshiqi0.kite.ui

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.roundToInt

internal const val ORCHESTRATION_SPLIT_MIN_WIDTH_DP = 840f

internal fun shouldSplitOrchestrationPane(availableWidthDp: Float): Boolean =
    availableWidthDp >= ORCHESTRATION_SPLIT_MIN_WIDTH_DP

internal fun computeSplitWidths(availableWidthDp: Float, fraction: Float): Pair<Float, Float> {
    val clamped = fraction.coerceIn(0f, 1f)
    val targetSecondary = (availableWidthDp * 0.46f).coerceIn(360f, 540f).coerceAtMost(availableWidthDp * 0.6f)
    val secondary = targetSecondary * clamped
    val main = (availableWidthDp - secondary).coerceAtLeast(1f)
    return main to secondary
}

internal fun resolveOrchestrationSnap(
    progress: Float,
    velocityPxPerSec: Float,
    wasOpen: Boolean,
): Boolean = when {
    velocityPxPerSec <= -650f -> true
    velocityPxPerSec >= 650f -> false
    !wasOpen -> progress >= 0.26f
    else -> progress > 0.74f
}

/**
 * Shared slide and split navigation for associated tasks and native Swarm panels.
 *
 * - Narrow screens (< 840dp): dragging the main chat panel left (or tapping the entry toggle)
 *   slides the main panel left and brings the right-side orchestration panel into view.
 * - Wide screens (>= 840dp): opening shifts the main chat panel left and expands a side-by-side
 *   orchestration pane on the right.
 */
@Composable
internal fun HarnessOrchestrationContainer(
    enabled: Boolean,
    open: Boolean,
    gestureAllowed: Boolean,
    onOpenChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
    mainContent: @Composable (Modifier) -> Unit,
    secondaryContent: @Composable (Modifier) -> Unit,
) {
    val showing = enabled && open
    val latestOpen by rememberUpdatedState(showing)
    val latestOnOpenChange by rememberUpdatedState(onOpenChange)
    val scope = rememberCoroutineScope()

    BoxWithConstraints(modifier.fillMaxSize().clipToBounds()) {
        val density = LocalDensity.current
        val widthDp: Dp = maxWidth
        val widthPx = with(density) { widthDp.toPx() }.coerceAtLeast(1f)
        val splitMode = shouldSplitOrchestrationPane(widthDp.value)

        if (splitMode) {
            val fraction by animateFloatAsState(
                targetValue = if (showing) 1f else 0f,
                animationSpec = spring(
                    dampingRatio = Spring.DampingRatioNoBouncy,
                    stiffness = Spring.StiffnessMediumLow,
                ),
                label = "orchestration-split-fraction",
            )
            val (mainW, secondaryW) = computeSplitWidths(widthDp.value, fraction)
            val swipeModifier = if (enabled && gestureAllowed) {
                Modifier.pointerInput(widthPx) {
                    val slop = viewConfiguration.touchSlop
                    awaitEachGesture {
                        val down = awaitFirstDown(requireUnconsumed = false)
                        var totalDx = 0f
                        var totalDy = 0f
                        var horizontal = false
                        while (true) {
                            val event = awaitPointerEvent()
                            val change = event.changes.firstOrNull { it.id == down.id } ?: break
                            if (!change.pressed) break
                            val delta = change.positionChange()
                            totalDx += delta.x
                            totalDy += delta.y
                            if (!horizontal) {
                                if (abs(totalDy) > slop && abs(totalDy) >= abs(totalDx)) break
                                if (abs(totalDx) > slop && abs(totalDx) > abs(totalDy) * 1.4f) {
                                    if ((!latestOpen && totalDx < 0f) || (latestOpen && totalDx > 0f)) {
                                        horizontal = true
                                    } else {
                                        break
                                    }
                                }
                            }
                            if (horizontal) change.consume()
                        }
                        if (horizontal) {
                            if (!latestOpen && totalDx < -slop * 3f) latestOnOpenChange(true)
                            else if (latestOpen && totalDx > slop * 3f) latestOnOpenChange(false)
                        }
                    }
                }
            } else {
                Modifier
            }
            Row(Modifier.fillMaxSize().then(swipeModifier)) {
                Box(Modifier.width(mainW.dp).fillMaxHeight()) {
                    mainContent(Modifier.fillMaxSize())
                }
                if (secondaryW >= 1f) {
                    Box(Modifier.width(1.dp).fillMaxHeight().background(KiteColors.Line))
                    Box(Modifier.width((secondaryW - 1f).coerceAtLeast(0f).dp).fillMaxHeight().clipToBounds()) {
                        secondaryContent(Modifier.fillMaxSize())
                    }
                }
            }
            return@BoxWithConstraints
        }

        // Narrow screen: interactive left-slide pager between Main Chat (0f) and Right Secondary Panel (1f).
        val progress = remember { Animatable(if (showing) 1f else 0f) }
        LaunchedEffect(showing) {
            val target = if (showing) 1f else 0f
            if (abs(progress.value - target) > 0.001f) {
                progress.animateTo(
                    targetValue = target,
                    animationSpec = spring(
                        dampingRatio = Spring.DampingRatioNoBouncy,
                        stiffness = Spring.StiffnessMediumLow,
                    ),
                )
            }
        }

        val dragModifier = if (enabled && gestureAllowed) {
            Modifier.pointerInput(widthPx) {
                val slop = viewConfiguration.touchSlop
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false)
                    val velocityTracker = VelocityTracker()
                    velocityTracker.addPosition(down.uptimeMillis, down.position)
                    var totalDx = 0f
                    var totalDy = 0f
                    var dragging = false
                    var startProgress = progress.value
                    while (true) {
                        val event = awaitPointerEvent()
                        val change = event.changes.firstOrNull { it.id == down.id } ?: break
                        if (!change.pressed) break
                        val delta = change.positionChange()
                        totalDx += delta.x
                        totalDy += delta.y
                        velocityTracker.addPosition(change.uptimeMillis, change.position)
                        if (!dragging) {
                            if (abs(totalDy) > slop && abs(totalDy) >= abs(totalDx)) break
                            if (abs(totalDx) > slop && abs(totalDx) > abs(totalDy) * 1.4f) {
                                val canSlideLeft = progress.value < 0.99f && totalDx < 0f
                                val canSlideRight = progress.value > 0.01f && totalDx > 0f
                                if (canSlideLeft || canSlideRight) {
                                    dragging = true
                                    startProgress = progress.value
                                    scope.launch { progress.stop() }
                                } else {
                                    break
                                }
                            }
                        }
                        if (dragging) {
                            change.consume()
                            val next = (startProgress - totalDx / widthPx).coerceIn(0f, 1f)
                            scope.launch { progress.snapTo(next) }
                        }
                    }
                    if (dragging) {
                        val velocityX = velocityTracker.calculateVelocity().x
                        val targetOpen = resolveOrchestrationSnap(progress.value, velocityX, latestOpen)
                        latestOnOpenChange(targetOpen)
                        scope.launch {
                            progress.animateTo(
                                targetValue = if (targetOpen) 1f else 0f,
                                animationSpec = spring(
                                    dampingRatio = Spring.DampingRatioNoBouncy,
                                    stiffness = Spring.StiffnessMediumLow,
                                ),
                            )
                        }
                    }
                }
            }
        } else {
            Modifier
        }

        val current = progress.value.coerceIn(0f, 1f)
        val mainOffsetPx = (-widthPx * current).roundToInt()
        val secondaryOffsetPx = (widthPx * (1f - current)).roundToInt()

        Box(Modifier.fillMaxSize().then(dragModifier)) {
            // Keep the native chat views and history anchor alive throughout a round trip.
            Box(
                Modifier.fillMaxSize().offset { IntOffset(mainOffsetPx, 0) }
                    .then(if (current >= 0.999f) Modifier.clearAndSetSemantics {} else Modifier),
            ) {
                mainContent(Modifier.fillMaxSize())
            }
            if (current > 0.001f) {
                Box(
                    Modifier
                        .fillMaxSize()
                        .offset { IntOffset(secondaryOffsetPx, 0) }
                        .background(KiteColors.Surface),
                ) {
                    secondaryContent(Modifier.fillMaxSize())
                    // Subtle left-edge depth shadow during slide transition.
                    if (current < 0.99f) {
                        Box(
                            Modifier
                                .width(10.dp)
                                .fillMaxHeight()
                                .background(
                                    Brush.horizontalGradient(
                                        listOf(Color.Black.copy(alpha = 0.28f * (1f - current)), Color.Transparent),
                                    ),
                                ),
                        )
                    }
                }
            }
        }
    }
}
