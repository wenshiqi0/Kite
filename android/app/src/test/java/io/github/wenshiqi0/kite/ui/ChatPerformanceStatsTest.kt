package io.github.wenshiqi0.kite.ui

import androidx.compose.ui.Modifier
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatPerformanceStatsTest {

    @Test
    fun h1LayoutRingBufferComputesRecent120PercentilesOverBudgetAndOmitsFps() {
        val stats = ChatPerformanceStats()

        // H1: 140 x 8ms followed by 10 x 24ms -> recent 120 samples contain 110 x 8ms + 10 x 24ms.
        // Nearest-rank P50 (rank 60) = 8ms, P95 (rank 114) = 24ms, overBudgetCount (>16.7ms) = 10.
        repeat(140) { stats.recordLayout(durationNs = 8_000_000L, rows = 5_000) }
        repeat(10) { stats.recordLayout(durationNs = 24_000_000L, rows = 5_000) }

        assertEquals(ChatPerformanceStats.MAX_SAMPLES, stats.sampleCount)
        assertEquals(8.0, stats.p50LayoutMs, 0.001)
        assertEquals(24.0, stats.p95LayoutMs, 0.001)
        assertEquals(10, stats.overBudgetCount)
        assertEquals(5_000, stats.rows)

        // Strict H1: layout duration samples must NEVER synthesize rendering FPS or droppedFrames.
        assertEquals(0, stats.frameSampleCount)
        assertNull(stats.fps)
        assertNull(stats.p95FrameIntervalMs)
        assertNull(stats.droppedFrames)
        assertNull(stats.heapMiB)

        // Exact nearest-rank percentile sanity check on 1..100.
        val linear = (1..100).map(Int::toDouble)
        assertEquals(50.0, ChatPerformanceStats.percentile(linear, 0.50), 0.001)
        assertEquals(95.0, ChatPerformanceStats.percentile(linear, 0.95), 0.001)
    }

    @Test
    fun h1IndependentFrameTimestampsComputeFpsWithoutPollutingLayoutWindow() {
        var nowNs = 1_000_000_000L
        var clockReads = 0
        val stats = ChatPerformanceStats(
            clockNs = {
                clockReads++
                nowNs
            },
        )

        repeat(140) { stats.recordLayout(8_000_000L, rows = 20_000) }
        repeat(10) { stats.recordLayout(24_000_000L, rows = 20_000) }
        assertEquals("Layout recording with explicit duration must not read clock", 0, clockReads)

        // Baseline timestamp produces no interval or FPS yet.
        stats.recordFrameTimestamp()
        assertEquals(1, clockReads)
        assertEquals(0, stats.frameSampleCount)
        assertNull(stats.fps)
        assertNull(stats.droppedFrames)

        // 10 frames at 16ms (~62.5 Hz) + 2 dropped frames at 30ms (> 16.7ms).
        for (step in 0 until 12) {
            nowNs += if (step < 10) 16_000_000L else 30_000_000L
            stats.recordFrameTimestamp()
        }
        assertEquals(13, clockReads)
        assertEquals(12, stats.frameSampleCount)
        assertEquals(2, stats.droppedFrames)
        val fps = stats.fps
        assertNotNull(fps)
        assertTrue("Expected FPS between 45 and 65, got $fps", fps!! in 45.0..65.0)
        assertEquals(30.0, stats.p95FrameIntervalMs!!, 0.01)

        // Frame timestamps must NOT pollute layout window statistics.
        assertEquals(ChatPerformanceStats.MAX_SAMPLES, stats.sampleCount)
        assertEquals(8.0, stats.p50LayoutMs, 0.001)
        assertEquals(24.0, stats.p95LayoutMs, 0.001)
        assertEquals(10, stats.overBudgetCount)
    }

    @Test
    fun h1DisabledMetricsModifierAndSamplerPerformZeroClockReadsAndZeroWrapping() {
        var clockCalls = 0
        val countingClock = {
            clockCalls++
            123_456_789L
        }

        // Disabled Modifier.chatLayoutMetrics(null) must return the exact same Modifier instance.
        val unmodified = Modifier.chatLayoutMetrics(onSample = null, clockNs = countingClock)
        assertSame(Modifier, unmodified)
        assertEquals(0, clockCalls)

        // Disabled measure helper executes block directly with zero clock reads.
        val value = measureChatLayoutSample(onSample = null, clockNs = countingClock) { 42 }
        assertEquals(42, value)
        assertEquals(0, clockCalls)

        // Enabled Modifier wraps Modifier; enabled measure helper reads clock twice and reports elapsed ns.
        val recorded = mutableListOf<Long>()
        val wrapped = Modifier.chatLayoutMetrics(onSample = recorded::add, clockNs = countingClock)
        assertNotSame(Modifier, wrapped)
        assertEquals("Installing modifier alone must not read clock before layout runs", 0, clockCalls)

        var tick = 10_000_000L
        val steppedClock = {
            clockCalls++
            val current = tick
            tick += 9_500_000L
            current
        }
        val measured = measureChatLayoutSample(onSample = recorded::add, clockNs = steppedClock) { "ok" }
        assertEquals("ok", measured)
        assertEquals(2, clockCalls)
        assertEquals(listOf(9_500_000L), recorded)
    }

    @Test
    fun h1HeapPollingHandlesUnavailableValuesAndResetClearsAllState() {
        val stats = ChatPerformanceStats()
        repeat(20) { stats.recordLayout(18_000_000L, rows = 3_000) }
        stats.recordFrameTimestamp(1_000_000_000L)
        stats.recordFrameTimestamp(1_016_000_000L)

        // Valid heap reading populates heapMiB.
        assertEquals(128.5, stats.pollHeap { 128.5 }!!, 0.001)
        assertEquals(128.5, stats.heapMiB!!, 0.001)

        // Unavailable, zero, NaN, or throwing readers report null rather than 0.
        assertNull(stats.pollHeap { null })
        assertNull(stats.heapMiB)
        assertNull(stats.pollHeap { 0.0 })
        assertNull(stats.heapMiB)
        assertNull(stats.pollHeap { Double.NaN })
        assertNull(stats.heapMiB)
        assertNull(stats.pollHeap { error("proc unavailable") })
        assertNull(stats.heapMiB)

        // Real runtime heap check returns positive MiB on JVM.
        val runtimeHeap = stats.pollHeap()
        assertNotNull(runtimeHeap)
        assertTrue(runtimeHeap!! > 0.0)

        // reset() clears both layout and frame windows, row count, and heap occupancy.
        stats.reset()
        val snap = stats.snapshot()
        assertEquals(0, snap.sampleCount)
        assertEquals(0.0, snap.p50LayoutMs, 0.0)
        assertEquals(0.0, snap.p95LayoutMs, 0.0)
        assertEquals(0, snap.overBudgetCount)
        assertEquals(0, snap.rows)
        assertEquals(0, snap.frameSampleCount)
        assertNull(snap.fps)
        assertNull(snap.p95FrameIntervalMs)
        assertNull(snap.droppedFrames)
        assertNull(snap.heapMiB)

        // Subsequent first frame timestamp after reset re-establishes baseline rather than diffing stale timestamp.
        stats.recordFrameTimestamp(2_000_000_000L)
        assertEquals(0, stats.frameSampleCount)
        assertNull(stats.fps)
    }
}
