import Darwin
import Foundation
import Observation
import QuartzCore
import SwiftUI

enum ProcessMemoryMetrics {
    /// Current resident set size (RSS) of this process in bytes, or `nil` if Mach `task_info` fails.
    static func residentBytes() -> UInt64? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size
        )
        let status: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(
                    mach_task_self_,
                    task_flavor_t(MACH_TASK_BASIC_INFO),
                    intPtr,
                    &count
                )
            }
        }
        guard status == KERN_SUCCESS else { return nil }
        return UInt64(info.resident_size)
    }

    /// Current resident set size (RSS) of this process in MiB (1024 * 1024 bytes),
    /// or `nil` when Mach `task_info` fails.
    static func residentMiB() -> Double? {
        guard let bytes = residentBytes() else { return nil }
        return Double(bytes) / 1_048_576.0
    }
}

enum ChatPerformanceStats {
    /// Nearest-rank percentile for `fraction` in `[0, 1]`. Returns `0` when `samples` is empty.
    static func percentile(_ samples: [Double], fraction: Double) -> Double {
        guard !samples.isEmpty else { return 0 }
        let clamped = min(1.0, max(0.0, fraction))
        let sorted = samples.sorted()
        let rank = Int(ceil(clamped * Double(sorted.count)))
        let index = min(sorted.count - 1, max(0, rank - 1))
        return sorted[index]
    }
}

/// Opt-in transcript performance monitor. When `enabled` is `false`, no background task,
/// clock read, RSS poll, or sample recording runs. Layout durations and real display frame
/// timestamps are tracked in separate bounded windows; `fps` and `droppedFrames` remain `nil`
/// unless independent frame timestamps are injected.
@MainActor @Observable
final class ChatPerformanceMonitor {
    static let maxSamples = 120
    static let droppedFrameThresholdMs: Double = 16.7
    static let maxReportedFPS: Double = 120.0

    private(set) var enabled = false

    // Layout duration window (always independent from frame timestamps).
    private(set) var sampleCount: Int = 0
    private(set) var p50LayoutMs: Double = 0
    private(set) var p95LayoutMs: Double = 0
    private(set) var overBudgetPasses: Int = 0

    // Real frame timestamp window (`nil` when no independent frame source is connected).
    private(set) var frameSampleCount: Int = 0
    private(set) var fps: Double?
    private(set) var p95FrameIntervalMs: Double?
    private(set) var droppedFrames: Int?

    // Process memory and transcript row/cache coverage.
    private(set) var residentMiB: Double?
    private(set) var rowCount: Int = 0
    private(set) var cachedHeights: Int = 0

    var hasFrameTimestamps: Bool { frameSampleCount > 0 }

    var cacheHitRatio: Double {
        guard rowCount > 0 else { return 0 }
        return min(1.0, Double(max(0, cachedHeights)) / Double(rowCount))
    }

    var cacheCoveragePercent: Int {
        Int((cacheHitRatio * 100.0).rounded())
    }

    var isSamplingTaskActive: Bool {
        samplingTask != nil
    }

    @ObservationIgnored private let clock: @MainActor () -> CFTimeInterval
    @ObservationIgnored private let rssReader: @MainActor () -> Double?
    @ObservationIgnored private var layoutRingBuffer: [Double] = Array(repeating: 0, count: ChatPerformanceMonitor.maxSamples)
    @ObservationIgnored private var layoutWriteIndex = 0
    @ObservationIgnored private var layoutFilledCount = 0
    @ObservationIgnored private var frameRingBuffer: [Double] = Array(repeating: 0, count: ChatPerformanceMonitor.maxSamples)
    @ObservationIgnored private var frameWriteIndex = 0
    @ObservationIgnored private var frameFilledCount = 0
    @ObservationIgnored private var samplingTask: Task<Void, Never>?
    @ObservationIgnored private var lastFrameTimestamp: CFTimeInterval?

    init(
        enabled: Bool = false,
        clock: @escaping @MainActor () -> CFTimeInterval = { CACurrentMediaTime() },
        rssReader: @escaping @MainActor () -> Double? = { ProcessMemoryMetrics.residentMiB() }
    ) {
        self.clock = clock
        self.rssReader = rssReader
        if enabled {
            start()
        }
    }

    deinit {
        samplingTask?.cancel()
    }

    func start() {
        guard !enabled else { return }
        clearWindowsAndCounts()
        enabled = true
        residentMiB = rssReader()
        samplingTask?.cancel()
        samplingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, self.enabled else { break }
                self.residentMiB = self.rssReader()
            }
        }
    }

    func stop() {
        enabled = false
        lastFrameTimestamp = nil
        samplingTask?.cancel()
        samplingTask = nil
    }

    func toggle() {
        if enabled {
            stop()
        } else {
            start()
        }
    }

    func reset() {
        clearWindowsAndCounts()
        residentMiB = enabled ? rssReader() : nil
    }

    func updateCounts(rowCount: Int? = nil, cachedHeights: Int? = nil) {
        guard enabled else { return }
        if let rowCount {
            self.rowCount = max(0, rowCount)
        }
        if let cachedHeights {
            self.cachedHeights = max(0, cachedHeights)
        }
    }

    func recordLayoutSample(durationMs: Double, rowCount: Int, cachedHeights: Int) {
        guard enabled else { return }
        let clampedDuration = durationMs.isFinite ? max(0, durationMs) : 0
        layoutRingBuffer[layoutWriteIndex] = clampedDuration
        layoutWriteIndex = (layoutWriteIndex + 1) % Self.maxSamples
        if layoutFilledCount < Self.maxSamples {
            layoutFilledCount += 1
        }
        self.rowCount = max(0, rowCount)
        self.cachedHeights = max(0, cachedHeights)
        recomputeLayoutStats()
    }

    func recordFrameTimestamp(
        _ timestamp: CFTimeInterval? = nil,
        rowCount: Int? = nil,
        cachedHeights: Int? = nil
    ) {
        guard enabled else { return }
        let resolvedTimestamp = timestamp ?? clock()
        defer { lastFrameTimestamp = resolvedTimestamp }
        if let rowCount { self.rowCount = max(0, rowCount) }
        if let cachedHeights { self.cachedHeights = max(0, cachedHeights) }
        guard let previous = lastFrameTimestamp else {
            return
        }
        let rawDeltaMs = (resolvedTimestamp - previous) * 1_000.0
        let deltaMs = rawDeltaMs.isFinite ? max(0, rawDeltaMs) : 0
        frameRingBuffer[frameWriteIndex] = deltaMs
        frameWriteIndex = (frameWriteIndex + 1) % Self.maxSamples
        if frameFilledCount < Self.maxSamples {
            frameFilledCount += 1
        }
        recomputeFrameStats()
    }

    private func clearWindowsAndCounts() {
        layoutWriteIndex = 0
        layoutFilledCount = 0
        frameWriteIndex = 0
        frameFilledCount = 0
        lastFrameTimestamp = nil
        sampleCount = 0
        p50LayoutMs = 0
        p95LayoutMs = 0
        overBudgetPasses = 0
        frameSampleCount = 0
        fps = nil
        p95FrameIntervalMs = nil
        droppedFrames = nil
        rowCount = 0
        cachedHeights = 0
    }

    private func recomputeLayoutStats() {
        guard layoutFilledCount > 0 else {
            sampleCount = 0
            p50LayoutMs = 0
            p95LayoutMs = 0
            overBudgetPasses = 0
            return
        }
        let active = Array(layoutRingBuffer.prefix(layoutFilledCount))
        sampleCount = active.count
        p50LayoutMs = ChatPerformanceStats.percentile(active, fraction: 0.50)
        p95LayoutMs = ChatPerformanceStats.percentile(active, fraction: 0.95)
        overBudgetPasses = active.reduce(0) { count, sample in
            count + (sample > Self.droppedFrameThresholdMs ? 1 : 0)
        }
    }

    private func recomputeFrameStats() {
        guard frameFilledCount > 0 else {
            frameSampleCount = 0
            fps = nil
            p95FrameIntervalMs = nil
            droppedFrames = nil
            return
        }
        let active = Array(frameRingBuffer.prefix(frameFilledCount))
        frameSampleCount = active.count
        let sum = active.reduce(0, +)
        let meanMs = sum / Double(active.count)
        fps = meanMs > 0 ? min(Self.maxReportedFPS, 1_000.0 / meanMs) : Self.maxReportedFPS
        p95FrameIntervalMs = ChatPerformanceStats.percentile(active, fraction: 0.95)
        droppedFrames = active.reduce(0) { count, sample in
            count + (sample > Self.droppedFrameThresholdMs ? 1 : 0)
        }
    }
}

private struct ChatPerformanceMonitorKey: EnvironmentKey {
    static let defaultValue: ChatPerformanceMonitor? = nil
}

extension EnvironmentValues {
    var chatPerformanceMonitor: ChatPerformanceMonitor? {
        get { self[ChatPerformanceMonitorKey.self] }
        set { self[ChatPerformanceMonitorKey.self] = newValue }
    }
}

/// Compact floating HUD overlay for live transcript performance inspection (`⌥⌘P`).
struct ChatPerformanceHUD: View {
    let monitor: ChatPerformanceMonitor
    var rowCount: Int? = nil
    var cachedHeights: Int? = nil

    var body: some View {
        if monitor.enabled {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            HStack(spacing: 10) {
                if let fps = monitor.fps, let dropped = monitor.droppedFrames {
                    metricCell(
                        label: "FPS",
                        value: String(format: "%.0f", fps),
                        valueColor: fps >= 55 ? KitePalette.running : KitePalette.warning
                    )
                    divider
                    metricCell(
                        label: "Drop",
                        value: "\(dropped)",
                        valueColor: dropped > 0 ? KitePalette.warning : KitePalette.text
                    )
                    divider
                }
                metricCell(
                    label: "P50",
                    value: monitor.sampleCount > 0 ? String(format: "%.1fms", monitor.p50LayoutMs) : "--",
                    valueColor: monitor.p50LayoutMs > ChatPerformanceMonitor.droppedFrameThresholdMs
                        ? KitePalette.warning
                        : (monitor.sampleCount > 0 ? KitePalette.running : KitePalette.muted)
                )
                divider
                metricCell(
                    label: "P95",
                    value: monitor.sampleCount > 0 ? String(format: "%.1fms", monitor.p95LayoutMs) : "--",
                    valueColor: monitor.p95LayoutMs > ChatPerformanceMonitor.droppedFrameThresholdMs
                        ? KitePalette.warning
                        : KitePalette.text
                )
                divider
                metricCell(
                    label: "Over",
                    value: "\(monitor.overBudgetPasses)",
                    valueColor: monitor.overBudgetPasses > 0 ? KitePalette.warning : KitePalette.text
                )
                divider
                metricCell(
                    label: "RSS",
                    value: monitor.residentMiB.map { String(format: "%.0fMiB", $0) } ?? "--",
                    valueColor: monitor.residentMiB != nil ? KitePalette.text : KitePalette.muted
                )
                divider
                metricCell(
                    label: "Rows",
                    value: "\(monitor.rowCount)",
                    valueColor: KitePalette.text
                )
                divider
                metricCell(
                    label: "Cache",
                    value: "\(monitor.cacheCoveragePercent)%",
                    valueColor: monitor.cachedHeights > 0 ? KitePalette.running : KitePalette.muted
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(KitePalette.surface.opacity(0.94), in: shape)
            .overlay {
                shape.strokeBorder(KitePalette.line, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .allowsHitTesting(false)
            .onChange(of: rowCount, initial: true) { _, next in
                guard let next else { return }
                monitor.updateCounts(rowCount: next, cachedHeights: cachedHeights)
            }
            .onChange(of: cachedHeights, initial: true) { _, next in
                guard let next else { return }
                monitor.updateCounts(rowCount: rowCount, cachedHeights: next)
            }
            .accessibilityIdentifier("chat-performance-hud")
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(KitePalette.line)
            .frame(width: 1, height: 18)
    }

    private func metricCell(label: String, value: String, valueColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(KitePalette.muted)
            Text(value)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(valueColor)
        }
    }
}

private struct ChatPerformanceHUDModifier: ViewModifier {
    let monitor: ChatPerformanceMonitor
    let rowCount: Int?
    let cachedHeights: Int?
    let keyboardActive: Bool
    let stopOnDisappear: Bool

    func body(content: Content) -> some View {
        content
            .environment(\.chatPerformanceMonitor, monitor)
            .overlay(alignment: .topTrailing) {
                ChatPerformanceHUD(
                    monitor: monitor,
                    rowCount: rowCount,
                    cachedHeights: cachedHeights
                )
                .padding(.top, 10)
                .padding(.trailing, 12)
            }
            .background {
                Button(action: {
                    monitor.toggle()
                    if monitor.enabled {
                        monitor.updateCounts(rowCount: rowCount, cachedHeights: cachedHeights)
                    }
                }) {
                    EmptyView()
                }
                .buttonStyle(.plain)
                .focusable(false)
                .allowsHitTesting(false)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
                .keyboardShortcut(
                    keyboardActive ? KeyboardShortcut("p", modifiers: [.command, .option]) : nil
                )
            }
            .onDisappear {
                if stopOnDisappear {
                    monitor.stop()
                }
            }
    }
}

private struct OwnedChatPerformanceHUDModifier: ViewModifier {
    let rowCount: Int?
    let cachedHeights: Int?
    let keyboardActive: Bool
    @State private var monitor = ChatPerformanceMonitor()

    func body(content: Content) -> some View {
        content.modifier(
            ChatPerformanceHUDModifier(
                monitor: monitor,
                rowCount: rowCount,
                cachedHeights: cachedHeights,
                keyboardActive: keyboardActive,
                stopOnDisappear: true
            )
        )
    }
}

extension View {
    /// Attaches an opt-in performance HUD toggled via `⌥⌘P`, using an externally owned `ChatPerformanceMonitor`.
    func chatPerformanceHUD(
        monitor: ChatPerformanceMonitor,
        rowCount: Int? = nil,
        cachedHeights: Int? = nil,
        keyboardActive: Bool = true
    ) -> some View {
        modifier(
            ChatPerformanceHUDModifier(
                monitor: monitor,
                rowCount: rowCount,
                cachedHeights: cachedHeights,
                keyboardActive: keyboardActive,
                stopOnDisappear: false
            )
        )
    }

    /// Attaches an opt-in performance HUD toggled via `⌥⌘P` with a self-owned `ChatPerformanceMonitor`
    /// exposed to descendant views via `@Environment(\.chatPerformanceMonitor)`.
    func chatPerformanceHUD(
        rowCount: Int? = nil,
        cachedHeights: Int? = nil,
        keyboardActive: Bool = true
    ) -> some View {
        modifier(
            OwnedChatPerformanceHUDModifier(
                rowCount: rowCount,
                cachedHeights: cachedHeights,
                keyboardActive: keyboardActive
            )
        )
    }
}
