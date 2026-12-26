package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.layout
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import java.util.Locale
import kotlinx.coroutines.delay

/**
 * Measures layout pass duration when [onSample] is non-null.
 * When [onSample] is `null`, returns `this` unmodified with zero allocations, zero clock reads,
 * and zero layout modifier wrapping.
 */
fun Modifier.chatLayoutMetrics(onSample: ((Long) -> Unit)?): Modifier =
    chatLayoutMetrics(onSample, System::nanoTime)

internal fun Modifier.chatLayoutMetrics(
    onSample: ((Long) -> Unit)?,
    clockNs: () -> Long,
): Modifier {
    if (onSample == null) return this
    return this.layout { measurable, constraints ->
        val placeable = measureChatLayoutSample(onSample, clockNs) {
            measurable.measure(constraints)
        }
        layout(placeable.width, placeable.height) {
            placeable.place(0, 0)
        }
    }
}

/**
 * Opt-in floating developer performance HUD for the chat transcript.
 *
 * When [enabled] is `false`, returns immediately without launching heap polling coroutines or
 * rendering UI. Turning off or leaving composition cancels polling and resets [stats].
 * Does not install pointer or focus handlers, so scroll, selection, and navigation clicks pass through.
 */
@Composable
fun ChatPerformanceHud(
    enabled: Boolean,
    stats: ChatPerformanceStats,
    rowCount: Int,
    modifier: Modifier = Modifier,
    pollIntervalMs: Long = DEFAULT_HUD_POLL_INTERVAL_MS,
    heapReader: () -> Double? = ChatPerformanceStats::readRuntimeHeapMiB,
) {
    if (!enabled) return

    val currentRowCount = rememberUpdatedState(rowCount)
    val currentHeapReader = rememberUpdatedState(heapReader)
    var snapshot by remember(stats) { mutableStateOf(stats.snapshot()) }

    DisposableEffect(stats) {
        onDispose {
            stats.reset()
        }
    }

    LaunchedEffect(stats, pollIntervalMs) {
        val interval = pollIntervalMs.coerceAtLeast(MIN_HUD_POLL_INTERVAL_MS)
        while (true) {
            stats.updateRowCount(currentRowCount.value)
            stats.pollHeap(currentHeapReader.value)
            snapshot = stats.snapshot()
            delay(interval)
        }
    }

    val hudLabel = stringResource(R.string.chat_perf_toggle)
    val layoutText = stringResource(R.string.chat_perf_layout, snapshot.p50LayoutMs, snapshot.p95LayoutMs)
    val overText = stringResource(R.string.chat_perf_over, snapshot.overBudgetCount)
    val rowsText = stringResource(R.string.chat_perf_rows, snapshot.rows)
    val heapText = snapshot.heapMiB?.let { heap -> stringResource(R.string.chat_perf_heap, heap) }
    val fpsText = snapshot.fps?.let { fps ->
        val dropped = snapshot.droppedFrames ?: 0
        String.format(Locale.ROOT, "FPS %.0f · Drop %d", fps, dropped)
    }

    Surface(
        color = KiteColors.Surface.copy(alpha = 0.92f),
        shape = RoundedCornerShape(10.dp),
        border = BorderStroke(1.dp, KiteColors.Line),
        modifier = modifier.semantics { contentDescription = hudLabel },
    ) {
        Column(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = layoutText,
                color = if (snapshot.p95LayoutMs > ChatPerformanceStats.OVER_BUDGET_THRESHOLD_MS) {
                    KiteColors.Warning
                } else {
                    KiteColors.Text
                },
                fontFamily = FontFamily.Monospace,
                fontSize = 11.sp,
                fontWeight = FontWeight.Medium,
                maxLines = 1,
            )
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    text = overText,
                    color = if (snapshot.overBudgetCount > 0) KiteColors.Warning else KiteColors.Muted,
                    fontFamily = FontFamily.Monospace,
                    fontSize = 11.sp,
                    maxLines = 1,
                )
                Text(
                    text = rowsText,
                    color = KiteColors.Muted,
                    fontFamily = FontFamily.Monospace,
                    fontSize = 11.sp,
                    maxLines = 1,
                )
            }
            if (heapText != null) {
                Text(
                    text = heapText,
                    color = KiteColors.Muted,
                    fontFamily = FontFamily.Monospace,
                    fontSize = 11.sp,
                    maxLines = 1,
                )
            }
            if (fpsText != null) {
                Text(
                    text = fpsText,
                    color = if ((snapshot.droppedFrames ?: 0) > 0) KiteColors.Warning else KiteColors.Running,
                    fontFamily = FontFamily.Monospace,
                    fontSize = 11.sp,
                    maxLines = 1,
                )
            }
        }
    }
}

private const val DEFAULT_HUD_POLL_INTERVAL_MS: Long = 500L
private const val MIN_HUD_POLL_INTERVAL_MS: Long = 100L
