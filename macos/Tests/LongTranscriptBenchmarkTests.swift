import AppKit
import Darwin
import Foundation
import Observation
import QuartzCore
import SwiftUI
import XCTest
@testable import Kite

/// Deterministic fixed-seed SplitMix64 generator for reproducible long-transcript benchmarks.
struct SyntheticTranscriptGenerator {
    static let defaultSeed: UInt64 = 0x4B49_5445_2026_0001

    private struct SplitMix64 {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func nextInt(upperBound: Int) -> Int {
            guard upperBound > 1 else { return 0 }
            return Int(next() % UInt64(upperBound))
        }
    }

    private static let userPrompts: [String] = [
        "请排查长对话切换和向上翻页时的滚动锚点漂移，顺便核对 20k 行下的内存占用。",
        "Compare incremental Markdown layout time against full reparse during 400 chars/s streaming.",
        "帮我回归一遍中英文混排、代码块缩进与 GFM 表格在 1100x900 窗口中的布局表现。",
        "Verify that prepending older history pages keeps the top visible message anchored cleanly.",
        "检查最近一轮 CI 日志里的布局热点，汇总 P50 与 P95 帧间隔以及常驻内存。"
    ]

    private static let topics: [String] = [
        "视口虚拟化",
        "增量解析缓存",
        "行高估算收敛",
        "历史分页锚点",
        "流式尾行对齐"
    ]

    private static let toolNames: [(label: String, name: String)] = [
        ("Bash", "exec_command"),
        ("Read", "read_file"),
        ("Search", "search_code"),
        ("desktop_screenshot", "MCP Tool desktop_screenshot")
    ]

    /// Generates `count` deterministic mixed `ItemInfo` records (user, assistant Markdown,
    /// consecutive tool bursts, and periodic error records).
    static func makeItems(count: Int, seed: UInt64 = defaultSeed) -> [ItemInfo] {
        guard count > 0 else { return [] }
        var rng = SplitMix64(state: seed)
        var items: [ItemInfo] = []
        items.reserveCapacity(count)

        for index in 0..<count {
            let phase = index % 9
            if phase == 0 {
                let prompt = userPrompts[rng.nextInt(upperBound: userPrompts.count)]
                let text = "[Turn \(index / 9)] \(prompt)"
                items.append(ItemInfo(
                    id: String(format: "bench-item-%05d", index),
                    role: .user,
                    blocks: [.text(text: text)],
                    intermediate: false,
                    origin: nil
                ))
            } else if phase >= 1 && phase <= 3 {
                let spec = toolNames[rng.nextInt(upperBound: toolNames.count)]
                let failed = rng.nextInt(upperBound: 37) == 0
                let ms = 4 + rng.nextInt(upperBound: 42)
                let tool = ToolInfo(
                    label: spec.label,
                    summary: "Step \(index): inspect transcript batch",
                    name: spec.name,
                    arguments: "{\"cmd\":\"cargo test --bench step_\(index)\",\"cwd\":\"/workspace/Kite\"}",
                    output: failed
                        ? "exit status 1: transient check mismatch at item \(index)"
                        : "ok (\(ms) ms): verified batch \(index)",
                    complete: true,
                    failed: failed,
                    computer: false
                )
                items.append(ItemInfo(
                    id: String(format: "bench-item-%05d", index),
                    role: .tool,
                    blocks: [.tool(tool: tool)],
                    intermediate: false,
                    origin: nil
                ))
            } else if phase == 8 && rng.nextInt(upperBound: 16) == 0 {
                items.append(ItemInfo(
                    id: String(format: "turn-error-bench-%05d", index),
                    role: .error,
                    blocks: [.text(text: "server_overloaded: Synthetic transient overload at turn \(index).")],
                    intermediate: false,
                    origin: nil
                ))
            } else {
                let topic = topics[rng.nextInt(upperBound: topics.count)]
                let latencyMs = 2 + rng.nextInt(upperBound: 18)
                let hitRate = 60 + rng.nextInt(upperBound: 40)
                let rich = phase == 4 || phase == 7
                let body: String
                if rich {
                    body = """
                    ## \(topic)分析 #\(index)

                    已完成**基线采样。**以下汇总覆盖 `ChatTranscriptViewport` 与增量 Markdown 渲染：

                    - [x] 验证第 \(index) 条记录顺序与身份稳定
                    - [ ] 对比 P95 帧间隔（当前 `\(latencyMs)ms`，缓存命中 `\(hitRate)%`）

                    ```swift
                    let rowCount = timeline.entries.count
                    let revision = UInt64(\(index))
                    ```

                    | 指标 | 数值 | 状态 |
                    | :--- | ---: | :--- |
                    | 延迟 | \(latencyMs)ms | 通过 |
                    | 缓存 | \(hitRate)% | 稳定 |
                    """
                } else {
                    body = "第 \(index) 条补充说明：**\(topic)** 在增量更新下仅刷新受影响尾行，实测耗时 `\(latencyMs)ms`。"
                }
                items.append(ItemInfo(
                    id: String(format: "bench-item-%05d", index),
                    role: .assistant,
                    blocks: [.text(text: body)],
                    intermediate: phase == 5,
                    origin: nil
                ))
            }
        }
        return items
    }

    /// Generates deterministic `ItemInfo` records whose `ChatTimeline.project` output contains
    /// exactly `targetRowCount` rows (collapsing consecutive tool calls into `.work` groups),
    /// always ending with a plain assistant message row for tail-probing stability.
    static func makeItemsForExactRows(targetRowCount: Int, seed: UInt64 = defaultSeed) -> [ItemInfo] {
        guard targetRowCount > 0 else { return [] }
        // Each 9-item cycle produces 7 projected rows (1 user + 1 collapsed 3-tool work group + 5 assistant/error).
        let estimatedItems = ((targetRowCount * 9) / 7) + 32
        let raw = makeItems(count: estimatedItems, seed: seed)
        let projected = ChatTimeline.project(raw)
        let prefixEntries = Array(projected.prefix(max(0, targetRowCount - 1)))

        var items: [ItemInfo] = []
        items.reserveCapacity(estimatedItems)
        for entry in prefixEntries {
            switch entry {
            case .message(let item):
                items.append(item)
            case .work(let group):
                for call in group.calls {
                    items.append(ItemInfo(
                        id: call.id,
                        role: .tool,
                        blocks: [.tool(tool: call.tool)],
                        intermediate: false,
                        origin: nil
                    ))
                }
            }
        }
        items.append(ItemInfo(
            id: "bench-latest-row",
            role: .assistant,
            blocks: [.text(text: "## 基准尾行\n\n已完成 **\(targetRowCount) 行** 合成长对话装载与尾行对齐。")],
            intermediate: false,
            origin: nil
        ))
        return items
    }

    /// Generates a deterministic multi-section Markdown reply of ~`targetCharacters` characters
    /// containing headings, CJK prose, bold/inline code, task lists, fenced code blocks, and tables.
    static func makeStreamingMarkdown(targetCharacters: Int = 6_000, seed: UInt64 = defaultSeed) -> String {
        var rng = SplitMix64(state: seed ^ 0x5354_5245_414D)
        var sections: [String] = []
        var totalChars = 0
        var sectionIndex = 1

        while totalChars < targetCharacters {
            let topic = topics[rng.nextInt(upperBound: topics.count)]
            let p50 = 2 + rng.nextInt(upperBound: 6)
            let p95 = p50 + 3 + rng.nextInt(upperBound: 9)
            let rss = 180 + rng.nextInt(upperBound: 90)
            let section = """
            ## 第 \(sectionIndex) 节：\(topic)回归结论

            在 **20,000 行长对话。**持续滚动与流式输出场景下，通过分段缓存与增量行高刷新，可以把主线程单帧解析控制在可控范围内。以下为第 \(sectionIndex) 轮采样的结构化记录，涵盖 `ChatMarkdownDocument`、`ChatTranscriptViewport` 以及 `ChatTimeline` 三个核心路径。

            - [x] 已验证第 \(sectionIndex) 轮 CJK 标点规范化与未闭合加粗防抖
            - [x] 已核对折叠工具组在历史分页 prepend 后的身份稳定
            - [ ] 待与优化分支合流后复测 P95 与常驻内存基线

            ```swift
            struct BenchSample\(sectionIndex) {
                let p50Ms: Double = \(p50).0
                let p95Ms: Double = \(p95).0
                let rssMiB: Double = \(rss).0
                func withinBudget() -> Bool { p95Ms <= 16.7 }
            }
            ```

            | 阶段 | P50 (ms) | P95 (ms) | RSS (MiB) | 结论 |
            | :--- | ---: | ---: | ---: | :--- |
            | 首屏装载 #\(sectionIndex) | \(p50).2 | \(p95).4 | \(rss) | 达标 |
            | 流式追加 #\(sectionIndex) | \(p50).1 | \(p95).1 | \(rss + 4) | 稳定 |
            """
            sections.append(section)
            totalChars += section.count + 2
            sectionIndex += 1
        }
        return sections.joined(separator: "\n\n")
    }

    /// Splits a Markdown reply into `chunkCount` cumulative prefixes along valid Character boundaries.
    static func streamingPrefixes(of source: String, chunkCount: Int) -> [String] {
        guard chunkCount > 0, !source.isEmpty else { return [] }
        let characters = Array(source)
        let total = characters.count
        var prefixes: [String] = []
        prefixes.reserveCapacity(chunkCount)
        for step in 1...chunkCount {
            let end = min(total, max(1, (total * step + chunkCount - 1) / chunkCount))
            prefixes.append(String(characters[0..<end]))
        }
        return prefixes
    }
}

final class LongTranscriptBenchmarkTests: XCTestCase {
    // MARK: - Unit Checks (Generator, Memory Metrics, Performance Monitor)

    func testSyntheticTranscriptGeneratorIsDeterministicAndCoversAllRoles() {
        let first = SyntheticTranscriptGenerator.makeItems(count: 1_000)
        let second = SyntheticTranscriptGenerator.makeItems(count: 1_000)
        XCTAssertEqual(first, second, "Fixed-seed synthetic transcript must be deterministic across runs")

        let roles = Set(first.map(\.role))
        XCTAssertTrue(roles.contains(.user))
        XCTAssertTrue(roles.contains(.assistant))
        XCTAssertTrue(roles.contains(.tool))
        XCTAssertTrue(roles.contains(.error))

        let entries = ChatTimeline.project(first)
        XCTAssertLessThan(entries.count, first.count, "Consecutive tools must fold into .work groups")
        XCTAssertTrue(entries.contains { entry in
            if case .work(let group) = entry { return group.calls.count >= 2 }
            return false
        })
    }

    func testProcessMemoryMetricsReadsPositiveRSS() {
        let bytes = ProcessMemoryMetrics.residentBytes()
        XCTAssertNotNil(bytes)
        XCTAssertGreaterThan(bytes ?? 0, 0)
        XCTAssertGreaterThan(ProcessMemoryMetrics.residentMiB(), 1.0)
    }

    @MainActor
    func testPerformanceMonitorDisabledRecordsNothingAndRunsNoTask() {
        let monitor = ChatPerformanceMonitor()
        XCTAssertFalse(monitor.enabled)
        XCTAssertFalse(monitor.isSamplingTaskActive)

        for step in 0..<50 {
            monitor.recordLayoutSample(durationMs: Double(step + 1), rowCount: 5_000, cachedHeights: 200)
        }
        monitor.updateCounts(rowCount: 20_000, cachedHeights: 1_000)

        XCTAssertEqual(monitor.sampleCount, 0)
        XCTAssertEqual(monitor.fps, 0)
        XCTAssertEqual(monitor.p95FrameMs, 0)
        XCTAssertEqual(monitor.droppedFrames, 0)
        XCTAssertEqual(monitor.rowCount, 0)
        XCTAssertEqual(monitor.cachedHeights, 0)
        XCTAssertFalse(monitor.isSamplingTaskActive)
    }

    @MainActor
    func testPerformanceMonitorComputesP95DroppedFramesAndBoundedWindow() {
        let monitor = ChatPerformanceMonitor()
        monitor.start()
        defer { monitor.stop() }

        XCTAssertTrue(monitor.enabled)
        XCTAssertTrue(monitor.isSamplingTaskActive)
        XCTAssertGreaterThan(monitor.residentMiB, 1.0)

        // Push 150 samples (exceeding the 120-sample ring buffer); final 120 samples are 31..150,
        // mapped to durations: 110 fast frames (8.0 ms) + 10 slow frames (24.0 ms).
        for index in 0..<150 {
            let isSlow = index >= 140
            let duration = isSlow ? 24.0 : 8.0
            monitor.recordLayoutSample(durationMs: duration, rowCount: 5_000, cachedHeights: 1_250)
        }

        XCTAssertEqual(monitor.sampleCount, ChatPerformanceMonitor.maxSamples)
        XCTAssertEqual(monitor.droppedFrames, 10)
        XCTAssertEqual(monitor.p95FrameMs, 24.0, accuracy: 0.01)
        XCTAssertEqual(monitor.rowCount, 5_000)
        XCTAssertEqual(monitor.cachedHeights, 1_250)
        XCTAssertEqual(monitor.cacheCoveragePercent, 25)
        XCTAssertGreaterThan(monitor.fps, 60.0)

        // Exact percentile sanity check on 1...100.
        let linear = (1...100).map(Double.init)
        XCTAssertEqual(ChatPerformanceStats.percentile(linear, fraction: 0.50), 50.0, accuracy: 0.001)
        XCTAssertEqual(ChatPerformanceStats.percentile(linear, fraction: 0.95), 95.0, accuracy: 0.001)

        // Stopping cancels background sampling and ignores new samples.
        monitor.stop()
        XCTAssertFalse(monitor.enabled)
        XCTAssertFalse(monitor.isSamplingTaskActive)
        let frozenP95 = monitor.p95FrameMs
        monitor.recordLayoutSample(durationMs: 99.0, rowCount: 1, cachedHeights: 1)
        XCTAssertEqual(monitor.p95FrameMs, frozenP95, accuracy: 0.001)
    }

    @MainActor
    func testPerformanceHUDViewRendersOnlyWhenEnabled() {
        let monitor = ChatPerformanceMonitor()
        let disabledSize = NSHostingView(rootView: ChatPerformanceHUD(monitor: monitor)).fittingSize
        XCTAssertEqual(disabledSize.width, 0, accuracy: 0.5)
        XCTAssertEqual(disabledSize.height, 0, accuracy: 0.5)

        monitor.start()
        defer { monitor.stop() }
        monitor.recordLayoutSample(durationMs: 12.0, rowCount: 5_000, cachedHeights: 250)
        let enabledSize = NSHostingView(rootView: ChatPerformanceHUD(monitor: monitor)).fittingSize
        XCTAssertGreaterThan(enabledSize.width, 100)
        XCTAssertGreaterThan(enabledSize.height, 20)
    }

    // MARK: - Scenario 1: 20k Open & Timeline Projection (1100x900)

    @MainActor
    func testBenchmarkStress20kOpenAndTimeline() async throws {
        let targetRows = 20_000
        let items = SyntheticTranscriptGenerator.makeItemsForExactRows(targetRowCount: targetRows)

        let timelineStart = CACurrentMediaTime()
        let entries = ChatTimeline.project(items)
        let timelineMs = (CACurrentMediaTime() - timelineStart) * 1_000.0
        XCTAssertEqual(entries.count, targetRows)

        let fixture = BenchmarkTranscriptFixture(entries: entries, latestID: .message("bench-latest-row"))
        let openStart = CACurrentMediaTime()
        let (hosting, window) = presentBenchmarkWindow(
            BenchmarkTranscriptView(fixture: fixture),
            size: NSSize(width: 1_100, height: 900)
        )
        defer { closeBenchmarkWindow(window) }

        try await waitForBenchmarkCondition(
            hosting: hosting,
            window: window,
            timeoutSeconds: 15.0,
            describing: "Expected 20k transcript to settle at the latest row"
        ) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting),
                  let document = scroll.documentView,
                  let latest = nativeView(NSView.self, in: document, matching: {
                      $0.identifier == BenchmarkTranscriptFixture.latestProbe
                  }) else {
                return false
            }
            return transcriptAtLatest(scroll)
                && fixture.appeared.contains(.message("bench-latest-row"))
                && scroll.documentVisibleRect.intersects(latest.convert(latest.bounds, to: document))
        }
        let openMs = (CACurrentMediaTime() - openStart) * 1_000.0
        let rssMiB = ProcessMemoryMetrics.residentMiB()

        XCTAssertLessThan(
            fixture.appeared.count,
            targetRows / 50,
            "Offscreen rows in 20k transcript must stay lazy (appeared=\(fixture.appeared.count))"
        )
        XCTAssertGreaterThan(rssMiB, 0)

        emitBenchReport(
            scenario: "stress_20k_open_and_timeline",
            fields: [
                "items=\(items.count)",
                "rows=\(entries.count)",
                "appeared=\(fixture.appeared.count)",
                String(format: "timeline_ms=%.2f", timelineMs),
                String(format: "open_ms=%.2f", openMs),
                String(format: "rss_mb=%.1f", rssMiB)
            ]
        )
    }

    // MARK: - Scenario 2: History Prepend 300 -> 5,000 Rows with Reading Anchor

    @MainActor
    func testBenchmarkHistoryPrepend5kAnchor() async throws {
        let totalRows = 5_000
        let initialTailRows = 300
        let batchCount = 10
        let batchSize = (totalRows - initialTailRows) / batchCount // 470 rows per page

        let entries = ChatTimeline.project(
            SyntheticTranscriptGenerator.makeItemsForExactRows(targetRowCount: totalRows)
        )
        XCTAssertEqual(entries.count, totalRows)

        let model = PrependBenchmarkModel(allEntries: entries, startIndex: totalRows - initialTailRows)
        let (hosting, window) = presentBenchmarkWindow(
            PrependBenchmarkView(model: model),
            size: NSSize(width: 1_100, height: 900)
        )
        defer { closeBenchmarkWindow(window) }

        try await waitForBenchmarkCondition(
            hosting: hosting,
            window: window,
            timeoutSeconds: 10.0,
            describing: "Expected initial 300-row paginated transcript to settle at bottom"
        ) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }

        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)

        var prependDurationsMs: [Double] = []
        prependDurationsMs.reserveCapacity(batchCount)
        let totalStart = CACurrentMediaTime()

        for batch in 0..<batchCount {
            // Scroll to the top twice: first pass materializes & caches the top unmeasured rows,
            // second pass guarantees row 0 (.older) and row 1 are settled cleanly at the top edge.
            for _ in 0..<2 {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                window.layoutIfNeeded()
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                window.layoutIfNeeded()
                hosting.layoutSubtreeIfNeeded()
            }

            let oldStart = model.startIndex
            let visibleBefore = tableView.rows(in: scrollView.documentVisibleRect)
            XCTAssertGreaterThan(visibleBefore.length, 0, "Expected visible rows before prepend batch \(batch)")
            let oldAnchorRowIndex = max(1, visibleBefore.location)
            let expectedViewportY = tableView.rect(ofRow: oldAnchorRowIndex).minY - scrollView.documentVisibleRect.minY

            let isFinalBatch = batch == batchCount - 1
            let nextStart = isFinalBatch ? 0 : max(0, oldStart - batchSize)
            let prependedCount = oldStart - nextStart
            let expectedContentRows = (totalRows - nextStart) + (isFinalBatch ? 0 : 1)

            let stepStart = CACurrentMediaTime()
            model.startIndex = nextStart
            if isFinalBatch {
                model.hasOlder = false
            }

            try await waitForBenchmarkCondition(
                hosting: hosting,
                window: window,
                timeoutSeconds: 10.0,
                describing: "Expected prepend batch \(batch) to update table to \(expectedContentRows) rows"
            ) {
                tableView.numberOfRows == expectedContentRows + 1
            }
            await Task.yield()
            window.layoutIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            let stepMs = (CACurrentMediaTime() - stepStart) * 1_000.0
            prependDurationsMs.append(stepMs)

            let newAnchorRowIndex = oldAnchorRowIndex + prependedCount - (isFinalBatch ? 1 : 0)
            let afterViewportY = tableView.rect(ofRow: newAnchorRowIndex).minY - scrollView.documentVisibleRect.minY
            XCTAssertEqual(
                afterViewportY,
                expectedViewportY,
                accuracy: 6.0,
                "Prepend batch \(batch) drifted reading anchor (oldRow=\(oldAnchorRowIndex), newRow=\(newAnchorRowIndex)). \(transcriptGeometry(in: scrollView))"
            )
            XCTAssertFalse(
                transcriptAtLatest(scrollView),
                "Prepend batch \(batch) must not snap back to the bottom"
            )
        }

        let totalMs = (CACurrentMediaTime() - totalStart) * 1_000.0
        XCTAssertEqual(model.startIndex, 0)
        XCTAssertFalse(model.hasOlder)
        XCTAssertEqual(tableView.numberOfRows, totalRows + 1)

        let p50 = ChatPerformanceStats.percentile(prependDurationsMs, fraction: 0.50)
        let p95 = ChatPerformanceStats.percentile(prependDurationsMs, fraction: 0.95)
        let rssMiB = ProcessMemoryMetrics.residentMiB()

        emitBenchReport(
            scenario: "history_prepend_5k_anchor",
            fields: [
                "rows=\(totalRows)",
                "batches=\(batchCount)",
                String(format: "p50_ms=%.2f", p50),
                String(format: "p95_ms=%.2f", p95),
                String(format: "total_ms=%.2f", totalMs),
                String(format: "rss_mb=%.1f", rssMiB)
            ]
        )
    }

    // MARK: - Scenario 3: Streaming 6k-Character Markdown Growth (150 Chunks)

    @MainActor
    func testBenchmarkStreaming6kMarkdownGrowth() throws {
        let fullMarkdown = SyntheticTranscriptGenerator.makeStreamingMarkdown(targetCharacters: 6_000)
        XCTAssertGreaterThanOrEqual(fullMarkdown.count, 6_000)

        let chunkCount = 150
        let prefixes = SyntheticTranscriptGenerator.streamingPrefixes(of: fullMarkdown, chunkCount: chunkCount)
        XCTAssertEqual(prefixes.count, chunkCount)

        let hosting = NSHostingView(
            rootView: ChatMarkdown(source: prefixes[0], streaming: true, expandedSpacing: true)
                .frame(width: 620, alignment: .topLeading)
                .preferredColorScheme(.dark)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 660, height: 900),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.contentView = hosting
        window.orderBack(nil)
        defer { closeBenchmarkWindow(window) }

        var parseSamplesMs: [Double] = []
        var layoutSamplesMs: [Double] = []
        var frameSamplesMs: [Double] = []
        parseSamplesMs.reserveCapacity(chunkCount)
        layoutSamplesMs.reserveCapacity(chunkCount)
        frameSamplesMs.reserveCapacity(chunkCount)

        var lastDocument: ChatMarkdownDocument?
        let totalStart = CACurrentMediaTime()

        for prefix in prefixes {
            let parseStart = CACurrentMediaTime()
            let rawDisplay = normalizeChatMarkdown(prefix)
            let effectiveSource = effectiveChatMarkdownSource(prefix, streaming: true, normalized: rawDisplay)
            let document = ChatMarkdownDocument.cached(
                effectiveSource: effectiveSource,
                rawDisplaySource: rawDisplay,
                allowsAttachmentLinks: false,
                streaming: true
            )
            let parseMs = (CACurrentMediaTime() - parseStart) * 1_000.0
            lastDocument = document

            let layoutStart = CACurrentMediaTime()
            hosting.rootView = ChatMarkdown(source: prefix, streaming: true, expandedSpacing: true)
                .frame(width: 620, alignment: .topLeading)
                .preferredColorScheme(.dark)
            hosting.layoutSubtreeIfNeeded()
            _ = hosting.fittingSize
            let layoutMs = (CACurrentMediaTime() - layoutStart) * 1_000.0

            parseSamplesMs.append(parseMs)
            layoutSamplesMs.append(layoutMs)
            frameSamplesMs.append(parseMs + layoutMs)
        }

        let totalMs = (CACurrentMediaTime() - totalStart) * 1_000.0
        let finalDoc = try XCTUnwrap(lastDocument)
        XCTAssertGreaterThanOrEqual(finalDoc.sections.count, 3)
        XCTAssertGreaterThanOrEqual(finalDoc.blocks.count, 10)
        XCTAssertGreaterThan(hosting.fittingSize.height, 400)

        let parseP50 = ChatPerformanceStats.percentile(parseSamplesMs, fraction: 0.50)
        let parseP95 = ChatPerformanceStats.percentile(parseSamplesMs, fraction: 0.95)
        let frameP50 = ChatPerformanceStats.percentile(frameSamplesMs, fraction: 0.50)
        let frameP95 = ChatPerformanceStats.percentile(frameSamplesMs, fraction: 0.95)
        let rssMiB = ProcessMemoryMetrics.residentMiB()

        emitBenchReport(
            scenario: "streaming_6k_markdown_growth",
            fields: [
                "chunks=\(chunkCount)",
                "chars=\(fullMarkdown.count)",
                "sections=\(finalDoc.sections.count)",
                String(format: "parse_p50_ms=%.2f", parseP50),
                String(format: "parse_p95_ms=%.2f", parseP95),
                String(format: "frame_p50_ms=%.2f", frameP50),
                String(format: "frame_p95_ms=%.2f", frameP95),
                String(format: "total_ms=%.2f", totalMs),
                String(format: "rss_mb=%.1f", rssMiB)
            ]
        )
    }

    // MARK: - Scenario 4: Scroll Up Through 5,000-Row Long Transcript

    @MainActor
    func testBenchmarkScrollUpLongTranscript() async throws {
        let totalRows = 5_000
        let scrollSteps = 60
        let stepDelta: CGFloat = 140

        let entries = ChatTimeline.project(
            SyntheticTranscriptGenerator.makeItemsForExactRows(targetRowCount: totalRows)
        )
        XCTAssertEqual(entries.count, totalRows)

        let fixture = BenchmarkTranscriptFixture(entries: entries, latestID: .message("bench-latest-row"))
        let (hosting, window) = presentBenchmarkWindow(
            BenchmarkTranscriptView(fixture: fixture),
            size: NSSize(width: 1_100, height: 900)
        )
        defer { closeBenchmarkWindow(window) }

        try await waitForBenchmarkCondition(
            hosting: hosting,
            window: window,
            timeoutSeconds: 12.0,
            describing: "Expected 5,000-row transcript to settle at the bottom before scroll benchmark"
        ) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting),
                  let document = scroll.documentView,
                  let latest = nativeView(NSView.self, in: document, matching: {
                      $0.identifier == BenchmarkTranscriptFixture.latestProbe
                  }) else {
                return false
            }
            return transcriptAtLatest(scroll)
                && scroll.documentVisibleRect.intersects(latest.convert(latest.bounds, to: document))
        }

        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)
        let startOffset = scrollView.documentVisibleRect.minY
        XCTAssertGreaterThan(startOffset, 5_000, "Expected 5k transcript document to span many viewports")

        let monitor = ChatPerformanceMonitor()
        monitor.start()
        defer { monitor.stop() }

        var stepSamplesMs: [Double] = []
        stepSamplesMs.reserveCapacity(scrollSteps)

        for step in 0..<scrollSteps {
            let stepStart = CACurrentMediaTime()
            let currentY = scrollView.documentVisibleRect.minY
            let targetY = max(0, currentY - stepDelta)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            window.layoutIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            await Task.yield()
            window.layoutIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            let stepMs = (CACurrentMediaTime() - stepStart) * 1_000.0

            stepSamplesMs.append(stepMs)
            monitor.recordLayoutSample(
                durationMs: stepMs,
                rowCount: entries.count,
                cachedHeights: fixture.appeared.count
            )

            let visible = tableView.rows(in: tableView.visibleRect)
            XCTAssertGreaterThan(visible.length, 0, "Expected visible rows at scroll step \(step)")
        }

        XCTAssertLessThan(scrollView.documentVisibleRect.minY, startOffset - 2_000)
        XCTAssertFalse(transcriptAtLatest(scrollView))
        XCTAssertEqual(monitor.sampleCount, scrollSteps)

        let p50 = ChatPerformanceStats.percentile(stepSamplesMs, fraction: 0.50)
        let p95 = ChatPerformanceStats.percentile(stepSamplesMs, fraction: 0.95)
        let rssMiB = ProcessMemoryMetrics.residentMiB()
        XCTAssertGreaterThan(rssMiB, 0)

        emitBenchReport(
            scenario: "scroll_up_long_transcript",
            fields: [
                "rows=\(totalRows)",
                "steps=\(scrollSteps)",
                "appeared=\(fixture.appeared.count)",
                String(format: "p50_ms=%.2f", p50),
                String(format: "p95_ms=%.2f", p95),
                "dropped=\(monitor.droppedFrames)",
                String(format: "rss_mb=%.1f", rssMiB)
            ]
        )
    }

    // MARK: - Helpers

    private func emitBenchReport(scenario: String, fields: [String]) {
        let line = "[KITE-BENCH] scenario=\(scenario) " + fields.joined(separator: " ")
        print(line)
        fflush(stdout)
    }

    @MainActor
    private func presentBenchmarkWindow<Content: View>(
        _ content: Content,
        size: NSSize
    ) -> (NSView, NSWindow) {
        let hosting = NSHostingController(rootView: content.preferredColorScheme(.dark))
        hosting.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.ignoresMouseEvents = true
        window.contentViewController = hosting
        window.setContentSize(size)
        window.orderBack(nil)
        window.layoutIfNeeded()
        hosting.view.layoutSubtreeIfNeeded()
        return (hosting.view, window)
    }

    @MainActor
    private func closeBenchmarkWindow(_ window: NSWindow) {
        window.orderOut(nil)
        window.contentViewController = nil
        window.contentView = nil
        window.close()
    }

    @MainActor
    private func waitForBenchmarkCondition(
        hosting: NSView,
        window: NSWindow,
        timeoutSeconds: TimeInterval,
        describing failure: @autoclosure () -> String,
        file: StaticString = #filePath,
        line: UInt = #line,
        until condition: () -> Bool
    ) async throws {
        let deadline = CACurrentMediaTime() + timeoutSeconds
        while CACurrentMediaTime() < deadline {
            window.layoutIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(condition(), failure(), file: file, line: line)
    }
}

// MARK: - Benchmark Fixture Views

@MainActor @Observable
private final class BenchmarkTranscriptFixture {
    static let latestProbe = NSUserInterfaceItemIdentifier("long-bench-latest-probe")
    var entries: [ChatEntry]
    let latestID: ChatEntry.ID
    @ObservationIgnored var appeared: Set<ChatEntry.ID> = []

    init(entries: [ChatEntry], latestID: ChatEntry.ID) {
        self.entries = entries
        self.latestID = latestID
    }
}

private struct BenchmarkTranscriptView: View {
    let fixture: BenchmarkTranscriptFixture
    @State private var model = ClientModel()

    var body: some View {
        ChatTranscriptViewport(
            scope: ChatTranscriptScope(host: "bench", conversation: "long-transcript"),
            rows: fixture.entries,
            estimatedHeight: { entry, width in
                ChatRowHeightEstimator.estimateEntryHeight(entry, contentWidth: width)
            }
        ) { entry, hold in
            ChatEntryRow(model: model, entry: entry, inspect: hold)
                .background {
                    if entry.id == fixture.latestID {
                        TranscriptLayoutProbe(identifier: BenchmarkTranscriptFixture.latestProbe)
                    }
                }
                .onAppear {
                    fixture.appeared.insert(entry.id)
                }
        }
    }
}

@MainActor @Observable
private final class PrependBenchmarkModel {
    let allEntries: [ChatEntry]
    var startIndex: Int
    var hasOlder = true

    init(allEntries: [ChatEntry], startIndex: Int) {
        self.allEntries = allEntries
        self.startIndex = startIndex
    }
}

private struct PrependBenchmarkView: View {
    let model: PrependBenchmarkModel
    @State private var clientModel = ClientModel()

    private enum Row: Identifiable, Equatable {
        case older
        case entry(ChatEntry)

        enum ID: Hashable {
            case older
            case entry(ChatEntry.ID)
        }

        var id: ID {
            switch self {
            case .older: .older
            case .entry(let entry): .entry(entry.id)
            }
        }
    }

    var body: some View {
        var rows: [Row] = []
        rows.reserveCapacity((model.allEntries.count - model.startIndex) + 1)
        if model.hasOlder {
            rows.append(.older)
        }
        for index in model.startIndex..<model.allEntries.count {
            rows.append(.entry(model.allEntries[index]))
        }
        return ChatTranscriptViewport(
            scope: ChatTranscriptScope(host: "bench", conversation: "prepend-5k"),
            rows: rows,
            loadOlder: model.hasOlder ? {} : nil,
            estimatedHeight: { row, width in
                switch row {
                case .older:
                    ChatRowHeightEstimator.olderHistoryButtonHeight
                case .entry(let entry):
                    ChatRowHeightEstimator.estimateEntryHeight(entry, contentWidth: width)
                }
            }
        ) { row, hold in
            switch row {
            case .older:
                Text("Load older")
                    .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32)
            case .entry(let entry):
                ChatEntryRow(model: clientModel, entry: entry, inspect: hold)
            }
        }
    }
}
