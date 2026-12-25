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

    /// Current resident set size (RSS) of this process in MiB (1024 * 1024 bytes).
    static func residentMiB() -> Double {
        guard let bytes = residentBytes() else { return 0 }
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

/// Opt-in transcript performance monitor. When `enabled` is `false`, no background task or timer runs
/// and all sample recording calls return immediately with zero allocation.
@MainActor @Observable
final class ChatPerformanceMonitor {
    static let maxSamples = 120
    static let droppedFrameThresholdMs: Double = 16.7
    static let maxReportedFPS: Double = 120.0

    private(set) var enabled = false
    private(set) var fps: Double = 0
    private(set) var p50LayoutMs: Double = 0
    private(set) var p95FrameMs: Double = 0
    private(set) var droppedFrames: Int = 0
    private(set) var hasFrameTimestamps = false
    private(set) var residentMiB: Double = 0
    private(set) var rowCount: Int = 0
    private(set) var cachedHeights: Int = 0
    private(set) var sampleCount: Int = 0

    var p95LayoutMs: Double { p95FrameMs }
    var overBudgetPasses: Int { droppedFrames }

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

    @ObservationIgnored private var ringBuffer: [Double] = Array(repeating: 0, count: ChatPerformanceMonitor.maxSamples)
    @ObservationIgnored private var writeIndex = 0
    @ObservationIgnored private var filledCount = 0
    @ObservationIgnored private var samplingTask: Task<Void, Never>?
    @ObservationIgnored private var lastFrameTimestamp: CFTimeInterval?

    init(enabled: Bool = false) {
        if enabled {
            start()
        }
    }

    deinit {
        samplingTask?.cancel()
    }

    func start() {
        guard !enabled else { return }
        enabled = true
        lastFrameTimestamp = nil
        residentMiB = ProcessMemoryMetrics.residentMiB()
        samplingTask?.cancel()
        samplingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, self.enabled else { break }
                self.residentMiB = ProcessMemoryMetrics.residentMiB()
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
        writeIndex = 0
        filledCount = 0
        lastFrameTimestamp = nil
        sampleCount = 0
        fps = 0
        p50LayoutMs = 0
        p95FrameMs = 0
        droppedFrames = 0
        hasFrameTimestamps = false
        if enabled {
            residentMiB = ProcessMemoryMetrics.residentMiB()
        }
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
        ringBuffer[writeIndex] = clampedDuration
        writeIndex = (writeIndex + 1) % Self.maxSamples
        if filledCount < Self.maxSamples {
            filledCount += 1
        }
        self.rowCount = max(0, rowCount)
        self.cachedHeights = max(0, cachedHeights)
        recomputeStats()
    }

    func recordFrameTimestamp(
        _ timestamp: CFTimeInterval = CACurrentMediaTime(),
        rowCount: Int? = nil,
        cachedHeights: Int? = nil
    ) {
        guard enabled else { return }
        defer { lastFrameTimestamp = timestamp }
        guard let previous = lastFrameTimestamp else {
            if let rowCount { self.rowCount = max(0, rowCount) }
            if let cachedHeights { self.cachedHeights = max(0, cachedHeights) }
            return
        }
        let deltaMs = max(0, (timestamp - previous) * 1_000.0)
        hasFrameTimestamps = true
        recordLayoutSample(
            durationMs: deltaMs,
            rowCount: rowCount ?? self.rowCount,
            cachedHeights: cachedHeights ?? self.cachedHeights
        )
    }

    private func recomputeStats() {
        guard filledCount > 0 else {
            sampleCount = 0
            fps = 0
            p50LayoutMs = 0
            p95FrameMs = 0
            droppedFrames = 0
            return
        }
        let active = Array(ringBuffer.prefix(filledCount))
        sampleCount = active.count
        let sum = active.reduce(0, +)
        let meanMs = sum / Double(active.count)
        fps = meanMs > 0 ? min(Self.maxReportedFPS, 1_000.0 / meanMs) : Self.maxReportedFPS
        p50LayoutMs = ChatPerformanceStats.percentile(active, fraction: 0.50)
        p95FrameMs = ChatPerformanceStats.percentile(active, fraction: 0.95)
        droppedFrames = active.reduce(0) { count, sample in
            count + (sample > Self.droppedFrameThresholdMs ? 1 : 0)
        }
    }
}

extension EnvironmentValues {
    @Entry var chatPerformanceMonitor: ChatPerformanceMonitor? = nil
}

/// Compact floating HUD overlay for live transcript performance inspection (`⌥⌘P`).
struct ChatPerformanceHUD: View {
    let monitor: ChatPerformanceMonitor

    var body: some View {
        if monitor.enabled {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            HStack(spacing: 10) {
                if monitor.hasFrameTimestamps {
                    metricCell(
                        label: "FPS",
                        value: monitor.sampleCount > 0 ? String(format: "%.0f", monitor.fps) : "--",
                        valueColor: fpsColor
                    )
                } else {
                    metricCell(
                        label: "P50",
                        value: monitor.sampleCount > 0 ? String(format: "%.1fms", monitor.p50LayoutMs) : "--",
                        valueColor: monitor.p50LayoutMs > ChatPerformanceMonitor.droppedFrameThresholdMs
                            ? KitePalette.warning
                            : (monitor.sampleCount > 0 ? KitePalette.running : KitePalette.muted)
                    )
                }
                divider
                metricCell(
                    label: "P95",
                    value: monitor.sampleCount > 0 ? String(format: "%.1fms", monitor.p95FrameMs) : "--",
                    valueColor: monitor.p95FrameMs > ChatPerformanceMonitor.droppedFrameThresholdMs
                        ? KitePalette.warning
                        : KitePalette.text
                )
                divider
                metricCell(
                    label: monitor.hasFrameTimestamps ? "Drop" : "Over",
                    value: "\(monitor.droppedFrames)",
                    valueColor: monitor.droppedFrames > 0 ? KitePalette.warning : KitePalette.text
                )
                divider
                metricCell(
                    label: "RSS",
                    value: String(format: "%.0fMiB", monitor.residentMiB),
                    valueColor: KitePalette.text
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
            .accessibilityIdentifier("chat-performance-hud")
        }
    }

    private var fpsColor: Color {
        guard monitor.sampleCount > 0 else { return KitePalette.muted }
        return monitor.fps >= 55 ? KitePalette.running : KitePalette.warning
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
                ChatPerformanceHUD(monitor: monitor)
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
            .onChange(of: rowCount) { _, next in
                guard monitor.enabled else { return }
                monitor.updateCounts(rowCount: next, cachedHeights: cachedHeights)
            }
            .onChange(of: cachedHeights) { _, next in
                guard monitor.enabled else { return }
                monitor.updateCounts(rowCount: rowCount, cachedHeights: next)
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
