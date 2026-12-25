package io.github.wenshiqi0.kite.ui

import kotlin.math.ceil

/** Immutable point-in-time metrics read by [ChatPerformanceHud] without mutating Compose state during layout. */
data class ChatPerformanceSnapshot(
    val sampleCount: Int = 0,
    val p50LayoutMs: Double = 0.0,
    val p95LayoutMs: Double = 0.0,
    val overBudgetCount: Int = 0,
    val rows: Int = 0,
    val frameSampleCount: Int = 0,
    val fps: Double? = null,
    val p95FrameIntervalMs: Double? = null,
    val droppedFrames: Int? = null,
    val heapMiB: Double? = null,
)

/**
 * Pure-Kotlin bounded performance statistics aggregator for the opt-in chat performance HUD.
 *
 * Invariants (H1):
 * - Layout durations and independent frame timestamps live in completely separate 120-sample ring buffers.
 * - `fps`, `p95FrameIntervalMs`, and `droppedFrames` remain `null` unless real frame timestamps are injected;
 *   rendering FPS is never synthesized from layout pass durations.
 * - `heapMiB` is only populated when explicitly polled while the HUD is enabled, reporting `null` when unavailable.
 * - Thread-safe and Compose-state-free so layout callbacks never trigger same-pass remeasurement.
 */
class ChatPerformanceStats(
    private val clockNs: () -> Long = System::nanoTime,
) {
    companion object {
        const val MAX_SAMPLES: Int = 120
        const val OVER_BUDGET_THRESHOLD_MS: Double = 16.7
        const val MAX_REPORTED_FPS: Double = 120.0
        private const val NS_PER_MS: Double = 1_000_000.0
        private const val BYTES_PER_MIB: Double = 1_048_576.0

        /** Nearest-rank percentile (`ceil(p * n)`) for `fraction` in `[0.0, 1.0]`. Returns `0.0` when empty. */
        fun percentile(samples: List<Double>, fraction: Double): Double {
            if (samples.isEmpty()) return 0.0
            val copy = DoubleArray(samples.size) { samples[it] }
            return percentile(copy, copy.size, fraction)
        }

        /** Nearest-rank percentile (`ceil(p * n)`) over the first `count` entries of [samples]. */
        fun percentile(samples: DoubleArray, count: Int, fraction: Double): Double {
            if (count <= 0) return 0.0
            val active = samples.copyOf(count)
            active.sort()
            val clamped = fraction.coerceIn(0.0, 1.0)
            val rank = ceil(clamped * count.toDouble()).toInt()
            val index = (rank - 1).coerceIn(0, count - 1)
            return active[index]
        }

        /** Reads managed JVM/ART heap occupancy in MiB, or `null` when unavailable. */
        fun readRuntimeHeapMiB(): Double? = runCatching {
            val runtime = Runtime.getRuntime()
            val usedBytes = (runtime.totalMemory() - runtime.freeMemory()).coerceAtLeast(0L)
            if (usedBytes <= 0L) null else usedBytes.toDouble() / BYTES_PER_MIB
        }.getOrNull()
    }

    private val lock = Any()

    // Independent layout pass duration window (milliseconds).
    private val layoutRing = DoubleArray(MAX_SAMPLES)
    private var layoutWriteIndex = 0
    private var layoutFilledCount = 0

    // Independent real frame-interval window (milliseconds).
    private val frameRing = DoubleArray(MAX_SAMPLES)
    private var frameWriteIndex = 0
    private var frameFilledCount = 0
    private var lastFrameTimestampNs: Long? = null

    private var currentSnapshot = ChatPerformanceSnapshot()

    val sampleCount: Int get() = synchronized(lock) { currentSnapshot.sampleCount }
    val p50LayoutMs: Double get() = synchronized(lock) { currentSnapshot.p50LayoutMs }
    val p95LayoutMs: Double get() = synchronized(lock) { currentSnapshot.p95LayoutMs }
    val overBudgetCount: Int get() = synchronized(lock) { currentSnapshot.overBudgetCount }
    val rows: Int get() = synchronized(lock) { currentSnapshot.rows }
    val frameSampleCount: Int get() = synchronized(lock) { currentSnapshot.frameSampleCount }
    val fps: Double? get() = synchronized(lock) { currentSnapshot.fps }
    val p95FrameIntervalMs: Double? get() = synchronized(lock) { currentSnapshot.p95FrameIntervalMs }
    val droppedFrames: Int? get() = synchronized(lock) { currentSnapshot.droppedFrames }
    val heapMiB: Double? get() = synchronized(lock) { currentSnapshot.heapMiB }

    fun snapshot(): ChatPerformanceSnapshot = synchronized(lock) { currentSnapshot }

    /** Records one measured layout pass duration in nanoseconds and the current timeline row count. */
    fun recordLayout(durationNs: Long, rows: Int) {
        val durationMs = durationNs.coerceAtLeast(0L).toDouble() / NS_PER_MS
        val boundedRows = rows.coerceAtLeast(0)
        synchronized(lock) {
            layoutRing[layoutWriteIndex] = durationMs
            layoutWriteIndex = (layoutWriteIndex + 1) % MAX_SAMPLES
            if (layoutFilledCount < MAX_SAMPLES) {
                layoutFilledCount += 1
            }
            val p50 = percentile(layoutRing, layoutFilledCount, 0.50)
            val p95 = percentile(layoutRing, layoutFilledCount, 0.95)
            var over = 0
            for (i in 0 until layoutFilledCount) {
                if (layoutRing[i] > OVER_BUDGET_THRESHOLD_MS) over++
            }
            currentSnapshot = currentSnapshot.copy(
                sampleCount = layoutFilledCount,
                p50LayoutMs = p50,
                p95LayoutMs = p95,
                overBudgetCount = over,
                rows = boundedRows,
            )
        }
    }

    /**
     * Records an independent display frame timestamp in nanoseconds without affecting the layout window.
     * The first timestamp only establishes a baseline; FPS becomes available starting with the second frame.
     */
    fun recordFrameTimestamp(timestampNs: Long? = null) {
        val resolvedNs = timestampNs ?: clockNs()
        synchronized(lock) {
            val previous = lastFrameTimestampNs
            lastFrameTimestampNs = resolvedNs
            if (previous == null) return
            val deltaMs = (resolvedNs - previous).coerceAtLeast(0L).toDouble() / NS_PER_MS
            frameRing[frameWriteIndex] = deltaMs
            frameWriteIndex = (frameWriteIndex + 1) % MAX_SAMPLES
            if (frameFilledCount < MAX_SAMPLES) {
                frameFilledCount += 1
            }
            var sum = 0.0
            var dropped = 0
            for (i in 0 until frameFilledCount) {
                val sample = frameRing[i]
                sum += sample
                if (sample > OVER_BUDGET_THRESHOLD_MS) dropped++
            }
            val meanMs = sum / frameFilledCount.toDouble()
            val computedFps = if (meanMs > 0.0) {
                minOf(MAX_REPORTED_FPS, 1_000.0 / meanMs)
            } else {
                MAX_REPORTED_FPS
            }
            currentSnapshot = currentSnapshot.copy(
                frameSampleCount = frameFilledCount,
                fps = computedFps,
                p95FrameIntervalMs = percentile(frameRing, frameFilledCount, 0.95),
                droppedFrames = dropped,
            )
        }
    }

    fun updateRowCount(rows: Int) {
        val boundedRows = rows.coerceAtLeast(0)
        synchronized(lock) {
            if (currentSnapshot.rows != boundedRows) {
                currentSnapshot = currentSnapshot.copy(rows = boundedRows)
            }
        }
    }

    fun updateHeapMiB(value: Double?) {
        val sanitized = value?.takeIf { it.isFinite() && it > 0.0 }
        synchronized(lock) {
            currentSnapshot = currentSnapshot.copy(heapMiB = sanitized)
        }
    }

    fun pollHeap(heapReader: () -> Double? = ::readRuntimeHeapMiB): Double? {
        val sample = runCatching { heapReader() }.getOrNull()?.takeIf { it.isFinite() && it > 0.0 }
        updateHeapMiB(sample)
        return sample
    }

    fun reset() {
        synchronized(lock) {
            layoutRing.fill(0.0)
            layoutWriteIndex = 0
            layoutFilledCount = 0
            frameRing.fill(0.0)
            frameWriteIndex = 0
            frameFilledCount = 0
            lastFrameTimestampNs = null
            currentSnapshot = ChatPerformanceSnapshot()
        }
    }
}

/** Measures [block] with [clockNs] only when [onSample] is non-null; performs zero clock reads when null. */
internal inline fun <T> measureChatLayoutSample(
    noinline onSample: ((Long) -> Unit)?,
    clockNs: () -> Long = System::nanoTime,
    block: () -> T,
): T {
    if (onSample == null) return block()
    val start = clockNs()
    val result = block()
    onSample((clockNs() - start).coerceAtLeast(0L))
    return result
}
