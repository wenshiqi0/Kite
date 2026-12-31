import Foundation
import SwiftUI
import XCTest
@testable import Kite

final class ChatTurnNavigationAndFindTests: XCTestCase {
    // MARK: - ChatTurnIndex

    func testTurnIndexHandlesEmptyAndNonTurnEntries() {
        XCTAssertEqual(ChatTurnIndex.build(from: []), [])

        let globalEnvelope = "# AGENTS.md instructions\n\n<INSTRUCTIONS>\n全局规则\n</INSTRUCTIONS>"
        let entries = ChatTimeline.project([
            item("global", .user, [.text(text: globalEnvelope)]),
            item("skill-only", .user, [.skillContext(name: "review", path: "SKILL.md", content: "Details")]),
            item("user-tool-only", .user, [.tool(tool: tool(name: "bash", output: "ok"))]),
            item("blank-user", .user, [.text(text: "   \n\t  ")]),
            call("standalone-tool", output: "done"),
            item("orphan-assistant", .assistant, [.text(text: "Greeting before any user prompt")]),
            item("err", .error, [.text(text: "Connection reset")])
        ])

        XCTAssertEqual(ChatTurnIndex.build(from: entries), [])
    }

    func testTurnIndexFiltersNoiseAndPrefersFinalAssistantAnswerOverIntermediateProgress() {
        let globalEnvelope = "# AGENTS.md instructions\n\n<INSTRUCTIONS>\n规则\n</INSTRUCTIONS>"
        let entries = ChatTimeline.project([
            item("global", .user, [.text(text: globalEnvelope)]),
            item("u1", .user, [
                .skillContext(name: "perf", path: "skills/perf/SKILL.md", content: "ignored context"),
                .text(text: "  第一轮问题：\n请排查长对话卡顿原因  ")
            ]),
            item("a1-progress", .assistant, [.text(text: "正在读取日志和性能剖析数据...")], intermediate: true),
            call("t1", output: "profile complete"),
            call("t2", output: "metrics parsed"),
            item("a1-early", .assistant, [.text(text: "初步看到 Markdown 解析耗时偏高。")]),
            item("a1-final", .assistant, [.text(text: "最终结论：已定位到主线程同步布局与未缓存解析。")]),
            item("a1-trailing-intermediate", .assistant, [.text(text: "补充收尾状态")], intermediate: true),
            item("u2", .user, [.text(text: "第二轮：如何验证修复生效？")]),
            item("a2-only-intermediate", .assistant, [.text(text: "正在执行回归测试...")], intermediate: true),
            item("u3", .user, [.questionReply(reply: QuestionReplyInfo(
                id: "q1",
                question: "是否保留兼容接口？",
                answer: "保留现有初始化签名"
            ))]),
            call("t3", output: "verified"),
            item("a3-tool-only", .assistant, [
                .tool(tool: tool(name: "check-a", output: "ok")),
                .tool(tool: tool(name: "check-b", output: "ok"))
            ]),
            item("a3-final", .assistant, [.text(text: "已确认所有调用方保持兼容。")]),
            item("u4", .user, [.attachment(file: attachment("trace-log.txt", "text/plain"))])
        ])

        let stops = ChatTurnIndex.build(from: entries)
        XCTAssertEqual(stops.map(\.id), [.message("u1"), .message("u2"), .message("u3"), .message("u4")])
        XCTAssertEqual(stops.map(\.ordinal), [1, 2, 3, 4])

        XCTAssertEqual(stops[0].questionPreview, "第一轮问题： 请排查长对话卡顿原因")
        XCTAssertEqual(stops[0].answerPreview, "最终结论：已定位到主线程同步布局与未缓存解析。")

        XCTAssertEqual(stops[1].questionPreview, "第二轮：如何验证修复生效？")
        XCTAssertEqual(stops[1].answerPreview, "正在执行回归测试...")

        XCTAssertEqual(stops[2].questionPreview, "保留现有初始化签名")
        XCTAssertEqual(stops[2].answerPreview, "已确认所有调用方保持兼容。")

        XCTAssertEqual(stops[3].questionPreview, "trace-log.txt")
        XCTAssertEqual(stops[3].answerPreview, "")

        XCTAssertEqual(ChatTurnIndex.turnID(containing: .message("global"), in: entries, stops: stops), nil)
        XCTAssertEqual(ChatTurnIndex.turnID(containing: .work("t1"), in: entries, stops: stops), .message("u1"))
        XCTAssertEqual(ChatTurnIndex.turnID(containing: .message("a1-final"), in: entries, stops: stops), .message("u1"))
        XCTAssertEqual(ChatTurnIndex.turnID(containing: .message("a3-final"), in: entries, stops: stops), .message("u3"))
    }

    func testTurnIndexTruncatesLongSingleLinePreviews() {
        let longQuestion = String(repeating: "问题片段 ", count: 40)
        let longAnswer = "第一行\n\n" + String(repeating: "详细回复内容", count: 40)
        let entries = ChatTimeline.project([
            item("u1", .user, [.text(text: longQuestion)]),
            item("a1", .assistant, [.text(text: longAnswer)])
        ])

        let stops = ChatTurnIndex.build(from: entries)
        XCTAssertEqual(stops.count, 1)
        XCTAssertTrue(stops[0].questionPreview.hasSuffix("…"))
        XCTAssertFalse(stops[0].questionPreview.contains("\n"))
        XCTAssertLessThanOrEqual(stops[0].questionPreview.count, ChatTurnIndex.maxQuestionPreviewLength + 1)

        XCTAssertTrue(stops[0].answerPreview.hasSuffix("…"))
        XCTAssertFalse(stops[0].answerPreview.contains("\n"))
        XCTAssertLessThanOrEqual(stops[0].answerPreview.count, ChatTurnIndex.maxAnswerPreviewLength + 1)
    }

    func testTurnPreviewsStripMarkdownSyntaxToPlainText() {
        let markdownQuestion = "> - 请核对 **顶栏密度** 与 `ChatPane.swift`（详见 [规范](docs/spec/client-interaction.md)）"
        let markdownAnswer = """
        ### 根因定位
        1. `ChatPane.swift` 把 **ChatTurnRail** 叠在 `ChatTranscriptViewport` 上，保留 `chat_turn_rail`。
        """
        let entries = ChatTimeline.project([
            item("u1", .user, [.text(text: markdownQuestion)]),
            item("a1", .assistant, [.text(text: markdownAnswer)])
        ])
        let stops = ChatTurnIndex.build(from: entries)
        XCTAssertEqual(stops.count, 1)

        let q = stops[0].questionPreview
        XCTAssertEqual(q, "请核对 顶栏密度 与 ChatPane.swift（详见 规范）")
        for token in ["`", "**", "> ", "- ", "](", "docs/spec"] {
            XCTAssertFalse(q.contains(token), "Question preview must not contain raw Markdown '\(token)': \(q)")
        }

        let a = stops[0].answerPreview
        XCTAssertTrue(a.contains("根因定位"))
        XCTAssertTrue(a.contains("ChatPane.swift"))
        XCTAssertTrue(a.contains("ChatTurnRail"))
        XCTAssertTrue(a.contains("chat_turn_rail"), "Intraword underscores in snake_case identifiers must be preserved")
        for token in ["###", "`", "**", "1. "] {
            XCTAssertFalse(a.contains(token), "Answer preview must not contain raw Markdown '\(token)': \(a)")
        }

        // Also verify emphasis, strikethrough, quotes, links, images, and code fences via collapsedPreview.
        let rich = """
        > - [x] *斜体*、~~删除线~~ 与 _下划线斜体_
        > 参考 [交互规范](https://example.com/spec) 与 ![截图](shot.png)
        ```swift
        let x = 1
        ```
        """
        let plain = ChatTurnIndex.collapsedPreview(rich, maxLength: 200)
        XCTAssertEqual(plain, "斜体、删除线 与 下划线斜体 参考 交互规范 与 截图 let x = 1")
        for token in [">", "- [x]", "*", "~~", "_", "https://example.com", "shot.png", "```"] {
            XCTAssertFalse(plain.contains(token), "Plain preview must not contain raw Markdown '\(token)': \(plain)")
        }
    }

    func testTurnPreviewSanitizerPreservesTurnBoundariesNestedLinksLiteralMathAndAttachmentsInBoundedTime() {
        // 1. Turn boundary preservation: image-only prompt `![](img.png)` sanitizes to empty text
        //    but MUST keep its own turn stop and NOT attach its reply to turn 1 (both full build & incremental).
        let baseEntries = ChatTimeline.project([
            item("u1", .user, [.text(text: "第一轮提问")]),
            item("a1", .assistant, [.text(text: "第一轮回答")]),
            item("u2", .user, [.text(text: "![](img.png)")]),
            item("a2", .assistant, [.text(text: "第二轮图片分析结果")])
        ])
        let stops = ChatTurnIndex.build(from: baseEntries)
        XCTAssertEqual(stops.map(\.id), [.message("u1"), .message("u2")])
        XCTAssertEqual(stops[0].answerPreview, "第一轮回答")
        XCTAssertEqual(stops[1].questionPreview, "")
        XCTAssertEqual(stops[1].answerPreview, "第二轮图片分析结果")

        // Incremental updateTrailingTurn must also detect the `![](img.png)` turn boundary after u1.
        let initialTurnOneOnly = [stops[0]]
        let rebuiltFromTrailing = ChatTurnIndex.updateTrailingTurn(initialTurnOneOnly, for: baseEntries)
        XCTAssertEqual(rebuiltFromTrailing, stops)

        // 2. Nested linked image, balanced URL parentheses, and truncated link destination.
        XCTAssertEqual(ChatTurnIndex.collapsedPreview("[![Build](a.svg)](ci)", maxLength: 120), "Build")
        XCTAssertEqual(
            ChatTurnIndex.collapsedPreview("See [Swift](https://en.wikipedia.org/wiki/Swift_(programming_language)) docs", maxLength: 120),
            "See Swift docs"
        )
        XCTAssertEqual(
            ChatTurnIndex.collapsedPreview("[Report](https://example.com/very-long-unclosed-url", maxLength: 120),
            "Report"
        )

        // 3. Literal math operators (`2 * 3`, `a * b * c`), unmatched `*`, and literal attachment `__init__.py`.
        XCTAssertEqual(ChatTurnIndex.collapsedPreview("Compute 2 * 3 and a * b * c with *unclosed", maxLength: 120), "Compute 2 * 3 and a * b * c with *unclosed")
        let attachmentEntries = ChatTimeline.project([
            item("u-att", .user, [.attachment(file: attachment("__init__.py", "text/x-python"))]),
            item("a-att", .assistant, [.attachment(file: attachment("__main__.py", "text/x-python"))])
        ])
        let attStops = ChatTurnIndex.build(from: attachmentEntries)
        XCTAssertEqual(attStops.count, 1)
        XCTAssertEqual(attStops[0].questionPreview, "__init__.py")
        XCTAssertEqual(attStops[0].answerPreview, "__main__.py")

        // 4. Bounded prefix slicing on huge input completes fast without scanning full string.
        let huge = "**Prefix** " + String(repeating: "x", count: 500_000)
        let hugeEntries = ChatTimeline.project([
            item("u-huge", .user, [.text(text: huge)]),
            item("a-huge", .assistant, [.text(text: huge)])
        ])
        let hugeStops = ChatTurnIndex.build(from: hugeEntries)
        XCTAssertEqual(hugeStops.count, 1)
        XCTAssertTrue(hugeStops[0].questionPreview.hasPrefix("Prefix "))
        XCTAssertTrue(hugeStops[0].questionPreview.hasSuffix("…"))
        XCTAssertLessThanOrEqual(hugeStops[0].questionPreview.count, ChatTurnIndex.maxQuestionPreviewLength + 1)

        // 5. Multiline paired emphasis, inline triple-backtick code span, reference link definitions,
        //    and linear unmatched bracket handling (#54).
        XCTAssertEqual(ChatTurnIndex.collapsedPreview("**first\nsecond**", maxLength: 120), "first second")
        XCTAssertEqual(ChatTurnIndex.collapsedPreview("```ChatPane.swift```", maxLength: 120), "ChatPane.swift")
        XCTAssertEqual(
            ChatTurnIndex.collapsedPreview("[Guide][id]\n\n[id]: https://host/path \"Spec\"", maxLength: 120),
            "Guide"
        )
        let repeatedBrackets = String(repeating: "[", count: 600) + "tail"
        XCTAssertTrue(ChatTurnIndex.collapsedPreview(repeatedBrackets, maxLength: 80).hasPrefix("[[["))
    }

    func testSampleStopsBoundsTickCountAndPreservesPinnedTurnsInOrder() {
        let stops = (1...60).map { ordinal in
            ChatTurnStop(
                id: .message("u-\(ordinal)"),
                ordinal: ordinal,
                questionPreview: "Question \(ordinal)",
                answerPreview: "Answer \(ordinal)"
            )
        }
        let pinned: Set<ChatEntry.ID> = [.message("u-7"), .message("u-33"), .message("u-58")]
        let sampled = ChatTurnIndex.sampleStops(stops, limit: 24, prioritizing: pinned)

        XCTAssertEqual(sampled.count, 24)
        XCTAssertEqual(sampled.first?.ordinal, 1)
        XCTAssertEqual(sampled.last?.ordinal, 60)
        XCTAssertEqual(Set(sampled.map(\.id)).count, 24)
        XCTAssertTrue(sampled.map(\.ordinal) == sampled.map(\.ordinal).sorted())
        for id in pinned {
            XCTAssertTrue(sampled.contains(where: { $0.id == id }), "Expected pinned stop \(id) to stay visible")
        }

        let short = Array(stops.prefix(10))
        XCTAssertEqual(ChatTurnIndex.sampleStops(short, limit: 24), short)
    }

    func testTurnRailVisibilityThresholds() {
        XCTAssertFalse(ChatTurnRail.shouldDisplay(stopCount: 2, viewportSize: CGSize(width: 480, height: 500)))
        XCTAssertFalse(ChatTurnRail.shouldDisplay(stopCount: 5, viewportSize: CGSize(width: 399, height: 500)))
        XCTAssertFalse(ChatTurnRail.shouldDisplay(stopCount: 5, viewportSize: CGSize(width: 419, height: 500), currentlyShown: false))
        XCTAssertTrue(ChatTurnRail.shouldDisplay(stopCount: 5, viewportSize: CGSize(width: 410, height: 500), currentlyShown: true))
        XCTAssertFalse(ChatTurnRail.shouldDisplay(stopCount: 5, viewportSize: CGSize(width: 480, height: 239)))
        XCTAssertTrue(ChatTurnRail.shouldDisplay(stopCount: 3, viewportSize: CGSize(width: 444, height: 400)))
    }

    func testTurnRailDynamicStopLimitFitsAvailableHeightWithoutOverflow() {
        // At minimum viewport height (240pt) minus 60pt vertical chrome (top 12 + bottom 48), availableHeight = 180pt.
        let minAvailable = ChatTurnRail.minimumViewportHeight - ChatTurnRail.defaultVerticalChromeInset
        let minLimit = ChatTurnRail.maxVisibleStops(forAvailableHeight: minAvailable)
        XCTAssertGreaterThanOrEqual(minLimit, ChatTurnRail.minimumTurns)

        for height in [CGFloat(42), 70, 120, 180, 252, 420] {
            let limit = ChatTurnRail.maxVisibleStops(forAvailableHeight: height)
            let metrics = ChatTurnRail.tickMetrics(forStopCount: limit, availableHeight: height)
            let renderedHeight = ChatTurnRail.railVerticalPadding
                + CGFloat(limit) * metrics.hitHeight
                + CGFloat(max(0, limit - 1)) * metrics.spacing
            XCTAssertLessThanOrEqual(
                renderedHeight,
                height + 0.01,
                "Turn rail height \(renderedHeight) overflowed availableHeight \(height) for limit \(limit)"
            )
        }
        XCTAssertEqual(ChatTurnRail.maxVisibleStops(forAvailableHeight: 420), ChatTurnIndex.maxVisibleStops)
        XCTAssertEqual(ChatTurnRail.tickMetrics(forStopCount: 10, availableHeight: 300).hitHeight, 10)
        XCTAssertEqual(ChatTurnRail.tickMetrics(forStopCount: 15, availableHeight: 300).hitHeight, 7)
    }

    func testTurnRailZeroOverlapGeometrySweep400To1400AndHysteresis() {
        // Hysteresis verification around 400..420 (§4.2).
        var visibility = ChatTurnRailVisibility()
        XCTAssertFalse(visibility.update(stopCount: 6, viewportSize: CGSize(width: 390, height: 500)))
        XCTAssertFalse(visibility.update(stopCount: 6, viewportSize: CGSize(width: 410, height: 500)))
        XCTAssertEqual(ChatTurnRailVisibility.trailingContentInset(railShown: visibility.isShown), 16)
        XCTAssertTrue(visibility.update(stopCount: 6, viewportSize: CGSize(width: 420, height: 500)))
        XCTAssertEqual(ChatTurnRailVisibility.trailingContentInset(railShown: visibility.isShown), 44)
        // Shrinking to 405 keeps rail shown until < 400.
        XCTAssertTrue(visibility.update(stopCount: 6, viewportSize: CGSize(width: 405, height: 500)))
        XCTAssertTrue(visibility.update(stopCount: 6, viewportSize: CGSize(width: 400, height: 500)))
        XCTAssertFalse(visibility.update(stopCount: 6, viewportSize: CGSize(width: 399, height: 500)))
        XCTAssertEqual(ChatTurnRailVisibility.trailingContentInset(railShown: visibility.isShown), 16)
        // Growing back to 415 stays hidden until >= 420.
        XCTAssertFalse(visibility.update(stopCount: 6, viewportSize: CGSize(width: 415, height: 500)))
        XCTAssertTrue(visibility.update(stopCount: 6, viewportSize: CGSize(width: 420, height: 500)))

        // Sweep 400...1400 step 20 asserting rail.minX - max(content.maxX) >= 12 across bubbles & tool cards (§8).
        for width in stride(from: CGFloat(400), through: 1400, by: 20) {
            let shownWhenActive = ChatTurnRailVisibility.shouldDisplay(
                stopCount: 8,
                viewportSize: CGSize(width: width, height: 500),
                currentlyShown: true
            )
            XCTAssertTrue(shownWhenActive, "Expected rail shown at width \(width) when already shown")
            let layout = ChatTurnRailVisibility.horizontalLayout(viewportWidth: width, railShown: true)
            let railMinX = ChatTurnRailVisibility.railMinX(inViewportWidth: width)
            let maxUserBubbleWidth = min(340, floor(layout.contentWidth * 0.85))
            let maxAssistantBubbleWidth = min(640, layout.contentWidth)
            let userBubbleMaxX = layout.originX + layout.contentWidth
            let assistantBubbleMaxX = layout.originX + maxAssistantBubbleWidth
            let toolCardMaxX = layout.contentMaxX

            XCTAssertGreaterThanOrEqual(
                railMinX - max(userBubbleMaxX, max(assistantBubbleMaxX, toolCardMaxX)),
                12.0,
                "Bubble/tool card overlapped turn rail gutter at width \(width)"
            )
            XCTAssertLessThanOrEqual(layout.contentWidth, ChatTurnRailVisibility.maxContentWidth)
            XCTAssertGreaterThanOrEqual(layout.contentWidth - maxUserBubbleWidth, layout.contentWidth * 0.15 - 1)
        }
    }

    func testTurnRailTickStylesAndPreviewGeometryAlignment() {
        let normalIdle = ChatTurnTickStyle.resolve(isHovered: false, isActive: false, isBookmarked: false, railHovered: false)
        let normalHover = ChatTurnTickStyle.resolve(isHovered: false, isActive: false, isBookmarked: false, railHovered: true)
        let bookmarked = ChatTurnTickStyle.resolve(isHovered: false, isActive: false, isBookmarked: true, railHovered: false)
        let active = ChatTurnTickStyle.resolve(isHovered: false, isActive: true, isBookmarked: false, railHovered: false)
        let activeBookmarked = ChatTurnTickStyle.resolve(isHovered: false, isActive: true, isBookmarked: true, railHovered: false)
        let hovered = ChatTurnTickStyle.resolve(isHovered: true, isActive: false, isBookmarked: false, railHovered: true)

        XCTAssertEqual(normalIdle.width, 8)
        XCTAssertEqual(normalIdle.color, KitePalette.outline)
        XCTAssertEqual(normalHover.color, KitePalette.muted)
        XCTAssertEqual(bookmarked.width, 12)
        XCTAssertEqual(bookmarked.color, KitePalette.link)
        XCTAssertNotEqual(bookmarked.color, KitePalette.action, "Bookmarks must use Link color, never Action orange")
        XCTAssertEqual(active.width, 16)
        XCTAssertEqual(active.color, KitePalette.text)
        XCTAssertEqual(activeBookmarked.width, 16)
        XCTAssertEqual(activeBookmarked.color, KitePalette.link)
        XCTAssertEqual(hovered.width, 16)
        XCTAssertEqual(hovered.color, KitePalette.text)

        // Preview card centers on hovered tick midY when unclamped and clamps inside 8pt edges (§4.4 & §8).
        let viewport = CGSize(width: 444, height: 500)
        let railMinX = ChatTurnRailVisibility.railMinX(inViewportWidth: viewport.width)
        let mid = ChatTurnPreviewGeometry.layout(viewportSize: viewport, railMinX: railMinX, tickMidY: 220, cardHeight: 112)
        XCTAssertEqual(mid.centerY, 220, accuracy: 0.5)
        XCTAssertEqual(mid.maxX, railMinX - 8, accuracy: 0.5)
        XCTAssertEqual(mid.width, 280, accuracy: 0.5)
        XCTAssertFalse(mid.clampedTop)
        XCTAssertFalse(mid.clampedBottom)

        let topClamped = ChatTurnPreviewGeometry.layout(viewportSize: viewport, railMinX: railMinX, tickMidY: 20, cardHeight: 112)
        XCTAssertTrue(topClamped.clampedTop)
        XCTAssertGreaterThanOrEqual(topClamped.minY, 8)

        let bottomClamped = ChatTurnPreviewGeometry.layout(viewportSize: viewport, railMinX: railMinX, tickMidY: 485, cardHeight: 112)
        XCTAssertTrue(bottomClamped.clampedBottom)
        XCTAssertLessThanOrEqual(bottomClamped.maxY, viewport.height - 8)
    }

    @MainActor
    func testTurnPreviewControllerTiming120msOpenAnd200msCloseAndImmediateSwitch() async throws {
        let controller = ChatTurnPreviewController(
            openDelayNanoseconds: 120_000_000,
            closeDelayNanoseconds: 200_000_000
        )

        // Hover < 120ms must NOT open preview.
        controller.hoverTick(.message("u1"))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(controller.displayedStopID)
        controller.setRailHovered(false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(controller.displayedStopID)

        // Hover >= 120ms opens preview.
        controller.hoverTick(.message("u1"))
        try await waitUntil { controller.displayedStopID == .message("u1") }

        // Switching to adjacent tick while open happens immediately (0ms).
        controller.hoverTick(.message("u2"))
        XCTAssertEqual(controller.displayedStopID, .message("u2"))

        // Leaving rail and returning within 200ms keeps preview open.
        controller.setRailHovered(false)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(controller.displayedStopID, .message("u2"))
        controller.setCardHovered(true)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(controller.displayedStopID, .message("u2"))

        // Leaving both rail and card closes after 200ms.
        controller.setCardHovered(false)
        try await waitUntil { controller.displayedStopID == nil }

        // Immediate dismissal (scroll / Esc / click).
        controller.hoverTick(.message("u3"))
        try await waitUntil { controller.displayedStopID == .message("u3") }
        controller.dismissImmediately()
        XCTAssertNil(controller.displayedStopID)
    }

    // MARK: - ChatTranscriptSearcher

    func testSearcherBlankQueryAndCaseInsensitiveChineseMatchesLatestFirst() {
        let globalEnvelope = "# AGENTS.md instructions\n\n<INSTRUCTIONS>\nNeedle 关键字不应命中\n</INSTRUCTIONS>"
        let entries = ChatTimeline.project([
            item("global", .user, [.text(text: globalEnvelope)]),
            item("u1", .user, [.text(text: "First NEEDLE and needle in one message")]),
            item("a1", .assistant, [.text(text: "这里包含性能优化的关键字测试")]),
            item("u2", .user, [.questionReply(reply: QuestionReplyInfo(
                id: "q-search",
                question: "是否启用 Needle 索引？",
                answer: "启用性能优化索引"
            ))]),
            item("a2", .assistant, [.text(text: "Latest needle hit")])
        ])

        XCTAssertEqual(ChatTranscriptSearcher.search(query: "", in: entries), [])
        XCTAssertEqual(ChatTranscriptSearcher.search(query: "   \n\t ", in: entries), [])

        let asciiMatches = ChatTranscriptSearcher.search(query: "needle", in: entries)
        XCTAssertEqual(asciiMatches.map(\.entryID), [.message("a2"), .message("u2"), .message("u1")])
        XCTAssertEqual(asciiMatches.map(\.matchCount), [1, 1, 2])
        XCTAssertTrue(asciiMatches[0].preview.localizedCaseInsensitiveContains("needle"))

        let chineseMatches = ChatTranscriptSearcher.search(query: "性能优化", in: entries)
        XCTAssertEqual(chineseMatches.map(\.entryID), [.message("u2"), .message("a1")])
        XCTAssertEqual(chineseMatches.map(\.matchCount), [1, 1])

        // Global instructions must remain excluded even when includeTools is enabled.
        let globalOnly = ChatTranscriptSearcher.search(
            query: "关键字不应命中",
            in: entries,
            options: ChatTranscriptSearchOptions(includeTools: true)
        )
        XCTAssertEqual(globalOnly, [])
    }

    func testSearcherIncludeToolsToggleCoversToolMetadataArgumentsAndOutput() {
        let workTool = tool(
            kind: .run,
            intent: "Inspect build artifacts",
            name: "shell_exec",
            arguments: "cargo test --filter diagnostic_token",
            output: "DIAGNOSTIC_TOKEN passed"
        )
        let inlineTool = tool(
            kind: .screenshot,
            intent: "Capture workspace",
            name: "desktop_screenshot",
            arguments: "{\"target\":\"diagnostic_token\"}",
            output: "captured"
        )
        let entries = ChatTimeline.project([
            item("u1", .user, [.text(text: "Run checks")]),
            item("w1", .tool, [.tool(tool: workTool)]),
            item("a1", .assistant, [
                .text(text: "Checked workspace."),
                .tool(tool: inlineTool)
            ]),
            item("u2", .user, [.text(text: "Mention diagnostic_token in prose")])
        ])

        let withoutTools = ChatTranscriptSearcher.search(
            query: "diagnostic_token",
            in: entries,
            options: ChatTranscriptSearchOptions(includeTools: false)
        )
        XCTAssertEqual(withoutTools.map(\.entryID), [.message("u2")])
        XCTAssertEqual(withoutTools.map(\.matchCount), [1])

        let withTools = ChatTranscriptSearcher.search(
            query: "diagnostic_token",
            in: entries,
            options: ChatTranscriptSearchOptions(includeTools: true)
        )
        XCTAssertEqual(withTools.map(\.entryID), [.message("u2"), .message("a1"), .work("w1")])
        XCTAssertEqual(withTools.map(\.matchCount), [1, 1, 2])

        let byToolName = ChatTranscriptSearcher.search(
            query: "shell_exec",
            in: entries,
            options: ChatTranscriptSearchOptions(includeTools: true)
        )
        XCTAssertEqual(byToolName.map(\.entryID), [.work("w1")])
        XCTAssertEqual(byToolName.map(\.matchCount), [1])

        let byToolSummary = ChatTranscriptSearcher.search(
            query: "build artifacts",
            in: entries,
            options: ChatTranscriptSearchOptions(includeTools: true)
        )
        XCTAssertEqual(byToolSummary.map(\.entryID), [.work("w1")])
    }

    func testSearcherCyclicSteppingWrapsInBothDirections() {
        XCTAssertNil(ChatTranscriptSearcher.steppedIndex(current: nil, count: 0, forward: true))
        XCTAssertNil(ChatTranscriptSearcher.steppedIndex(current: 0, count: 0, forward: false))

        XCTAssertEqual(ChatTranscriptSearcher.steppedIndex(current: nil, count: 3, forward: true), 0)
        XCTAssertEqual(ChatTranscriptSearcher.steppedIndex(current: nil, count: 3, forward: false), 2)

        XCTAssertEqual(ChatTranscriptSearcher.steppedIndex(current: 0, count: 3, forward: true), 1)
        XCTAssertEqual(ChatTranscriptSearcher.steppedIndex(current: 1, count: 3, forward: true), 2)
        XCTAssertEqual(ChatTranscriptSearcher.steppedIndex(current: 2, count: 3, forward: true), 0)

        XCTAssertEqual(ChatTranscriptSearcher.steppedIndex(current: 0, count: 3, forward: false), 2)
        XCTAssertEqual(ChatTranscriptSearcher.steppedIndex(current: 2, count: 3, forward: false), 1)
        XCTAssertEqual(ChatTranscriptSearcher.steppedIndex(current: 1, count: 3, forward: false), 0)
    }

    // MARK: - ChatTurnBookmarkStore

    func testBookmarkStoreIsolatesConversationsPersistsAndEnforcesBounds() throws {
        let suiteName = "kite.tests.turnBookmarks.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ChatTurnBookmarkStore(
            defaults: defaults,
            storageKey: "test.bookmarks",
            maxConversations: 2,
            maxBookmarksPerConversation: 2
        )

        XCTAssertFalse(store.toggle(.message("u1"), in: ""))
        XCTAssertEqual(store.bookmarks(for: ""), [])

        // Opaque Rust `conversationContext` values already include host identity and must be used verbatim.
        let contextA = ChatTurnBookmarkStore.conversationKey(conversationContext: "host-1/conv-shared")
        let contextB = ChatTurnBookmarkStore.conversationKey(conversationContext: "host-2/conv-shared")
        XCTAssertEqual(contextA, "host-1/conv-shared")
        XCTAssertEqual(contextB, "host-2/conv-shared")
        XCTAssertNotEqual(contextA, contextB)

        XCTAssertTrue(store.toggle(.message("u1"), in: contextA))
        XCTAssertTrue(store.toggle(.message("u2"), in: contextA))
        XCTAssertTrue(store.contains(.message("u1"), in: contextA))
        XCTAssertFalse(store.contains(.message("u1"), in: contextB))

        // Per-conversation bound evicts oldest bookmark ("u1") when adding a third ("u3").
        XCTAssertTrue(store.toggle(.message("u3"), in: contextA))
        XCTAssertEqual(store.bookmarks(for: contextA), [.message("u2"), .message("u3")])

        // Toggle off removes only the targeted bookmark.
        XCTAssertFalse(store.toggle(.message("u2"), in: contextA))
        XCTAssertEqual(store.bookmarks(for: contextA), [.message("u3")])

        // Separate conversation stays isolated and survives reload from UserDefaults.
        XCTAssertTrue(store.toggle(.message("b1"), in: contextB))
        let reloaded = ChatTurnBookmarkStore(
            defaults: defaults,
            storageKey: "test.bookmarks",
            maxConversations: 2,
            maxBookmarksPerConversation: 2
        )
        XCTAssertEqual(reloaded.bookmarks(for: contextA), [.message("u3")])
        XCTAssertEqual(reloaded.bookmarks(for: contextB), [.message("b1")])

        // Conversation capacity bound (2) evicts the oldest conversation (contextA) when adding contextC.
        let contextC = ChatTurnBookmarkStore.conversationKey(conversationContext: "host-3/conv-c")
        XCTAssertTrue(reloaded.toggle(.message("c1"), in: contextC))
        XCTAssertEqual(reloaded.bookmarks(for: contextA), [])
        XCTAssertEqual(reloaded.bookmarks(for: contextB), [.message("b1")])
        XCTAssertEqual(reloaded.bookmarks(for: contextC), [.message("c1")])

        reloaded.clear(conversation: contextB)
        XCTAssertEqual(reloaded.bookmarks(for: contextB), [])
        XCTAssertEqual(reloaded.bookmarks(for: contextC), [.message("c1")])
    }

    func testBookmarkStoreReadsAndMigratesLegacyHostJoinedKeysWithoutDataLoss() throws {
        let suiteName = "kite.tests.turnBookmarks.legacy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let contextA = "host-1/shared-session"
        let contextB = "host-2/shared-session"
        let legacyKeyA = try XCTUnwrap(ChatTurnBookmarkStore.legacyConversationKey(host: "host-1", conversation: contextA))
        let legacyColonKeyB = "host-2::\(contextB)"

        // Pre-populate legacy format directly in UserDefaults with valid JSON escaping for U+001F.
        let legacyObject: [String: Any] = [
            "conversations": [
                ["conversation": legacyKeyA, "entryKeys": ["m:u1"]],
                ["conversation": legacyColonKeyB, "entryKeys": ["m:u1", "m:u2"]]
            ]
        ]
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        defaults.set(legacyData, forKey: "legacy.bookmarks")

        let store = ChatTurnBookmarkStore(defaults: defaults, storageKey: "legacy.bookmarks")
        XCTAssertEqual(store.bookmarks(for: contextA, legacyHost: "host-1"), [.message("u1")])
        XCTAssertEqual(store.bookmarks(for: contextA), [.message("u1")])
        XCTAssertEqual(store.bookmarks(for: contextB, legacyHost: "host-2"), [.message("u1"), .message("u2")])

        // Toggling migrates the legacy record into the canonical opaque conversationContext key.
        XCTAssertTrue(store.toggle(.message("u3"), in: contextA, legacyHost: "host-1"))
        let reopened = ChatTurnBookmarkStore(defaults: defaults, storageKey: "legacy.bookmarks")
        XCTAssertEqual(reopened.bookmarks(for: contextA), [.message("u1"), .message("u3")])
        XCTAssertEqual(reopened.bookmarks(for: contextB), [.message("u1"), .message("u2")])
    }

    // MARK: - ChatFindController Async Execution

    @MainActor
    func testFindControllerSearchesAsynchronouslyNavigatesAndContinuesAfterLoadingOlderHistory() async throws {
        let controller = ChatFindController()
        var timeline = ChatTimeline()
        XCTAssertTrue(timeline.apply(delta(1, reset: true, items: [
            item("u2", .user, [.text(text: "Second turn alpha")]),
            item("a2", .assistant, [.text(text: "Reply beta")]),
            item("u3", .user, [.text(text: "Third turn alpha")])
        ]), changingConversation: true))

        var navigated: [ChatEntry.ID] = []
        controller.open()
        XCTAssertTrue(controller.isPresented)
        XCTAssertTrue(controller.requestsFocus)

        controller.query = "alpha"
        controller.scheduleSearch(in: timeline.entries, debounceNanoseconds: 0) { id in
            navigated.append(id)
        }
        try await waitUntil { !controller.isSearching && controller.matches.count == 2 }
        XCTAssertEqual(controller.matches.map(\.entryID), [.message("u3"), .message("u2")])
        XCTAssertEqual(controller.selectedIndex, 0)
        XCTAssertEqual(navigated, [.message("u3")])

        controller.step(forward: true) { navigated.append($0) }
        XCTAssertEqual(controller.selectedIndex, 1)
        XCTAssertEqual(navigated.last, .message("u2"))

        controller.step(forward: true) { navigated.append($0) }
        XCTAssertEqual(controller.selectedIndex, 0)
        XCTAssertEqual(navigated.last, .message("u3"))

        // Simulate loading older history containing an even older match and continuing search.
        let baseVersion = timeline.version
        let intent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: baseVersion))
        XCTAssertTrue(controller.pendingLoadOlderSearch)
        XCTAssertEqual(intent.baseVersion, baseVersion)

        XCTAssertTrue(timeline.apply(delta(2, at: 0, removing: 0, items: [
            item("u1", .user, [.text(text: "Older turn alpha")])
        ])))
        controller.scheduleSearch(
            in: timeline.entries,
            debounceNanoseconds: 0,
            preserveSelection: true,
            mode: .passive,
            timelineChange: timeline.changeSince(intent.baseVersion)
        ) { id in
            navigated.append(id)
        }
        try await waitUntil { !controller.isSearching && controller.matches.count == 3 }
        XCTAssertFalse(controller.pendingLoadOlderSearch)
        XCTAssertEqual(controller.currentMatch?.entryID, .message("u1"))
        XCTAssertEqual(navigated.last, .message("u1"))

        controller.includeTools = true
        controller.reset(clearOptions: true)
        XCTAssertFalse(controller.isPresented)
        XCTAssertEqual(controller.query, "")
        XCTAssertEqual(controller.matches, [])
        XCTAssertNil(controller.selectedIndex)
        XCTAssertFalse(controller.includeTools)
    }

    @MainActor
    func testPassiveRefreshFromZeroMatchesDoesNotHijackReadingPosition() async throws {
        let controller = ChatFindController()
        let initialEntries = ChatTimeline.project([
            item("u1", .user, [.text(text: "First question")]),
            item("a1", .assistant, [.text(text: "Initial answer")])
        ])

        var navigated: [ChatEntry.ID] = []
        controller.open()
        controller.query = "needle"
        controller.scheduleSearch(
            in: initialEntries,
            debounceNanoseconds: 0,
            preserveSelection: false,
            mode: .userInitiated
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching }
        XCTAssertTrue(controller.matches.isEmpty)
        XCTAssertNil(controller.selectedIndex)
        XCTAssertTrue(navigated.isEmpty)

        // 1. Streaming tail delta brings the first match while the user is reading older history.
        let withStreamMatch = ChatTimeline.project([
            item("u1", .user, [.text(text: "First question")]),
            item("a1", .assistant, [.text(text: "Initial answer now contains needle")])
        ])
        controller.scheduleSearch(
            in: withStreamMatch,
            debounceNanoseconds: 0,
            preserveSelection: true,
            mode: .passive
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching && controller.matches.count == 1 }
        XCTAssertEqual(controller.matches.map(\.entryID), [.message("a1")])
        XCTAssertEqual(controller.selectedIndex, 0)
        XCTAssertTrue(
            navigated.isEmpty,
            "Passive refresh transitioning from 0 matches to 1 via streaming must not navigate"
        )

        // 2. Normal upward pagination brings a match from older history without clicking "Load older & continue".
        controller.query = "older-only"
        controller.scheduleSearch(
            in: initialEntries,
            debounceNanoseconds: 0,
            preserveSelection: false,
            mode: .userInitiated
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching && controller.matches.isEmpty }
        let withNormalOlderPage = ChatTimeline.project([
            item("u0", .user, [.text(text: "History containing older-only")]),
            item("u1", .user, [.text(text: "First question")]),
            item("a1", .assistant, [.text(text: "Initial answer")])
        ])
        controller.scheduleSearch(
            in: withNormalOlderPage,
            debounceNanoseconds: 0,
            preserveSelection: true,
            mode: .passive
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching && controller.matches.count == 1 }
        XCTAssertTrue(
            navigated.isEmpty,
            "Passive refresh after normal upward scroll pagination must not hijack reading position"
        )
    }

    @MainActor
    func testN2ManualStepDuringInFlightScanIsPreservedAndStaleSteppingIsDisabledDuringDebounce() async throws {
        let controller = ChatFindController()
        let baseEntries = ChatTimeline.project([
            item("u1", .user, [.text(text: "First alpha")]),
            item("u2", .user, [.text(text: "Second alpha")]),
            item("u3", .user, [.text(text: "Third alpha")])
        ])

        var navigated: [ChatEntry.ID] = []
        controller.open()
        controller.query = "alpha"
        controller.scheduleSearch(in: baseEntries, debounceNanoseconds: 0) { navigated.append($0) }
        try await waitUntil { !controller.isSearching && controller.matches.count == 3 }
        XCTAssertEqual(controller.currentMatch?.entryID, .message("u3"))
        XCTAssertTrue(controller.canStepMatches)

        // Install a controlled suspension hook for an in-flight passive refresh.
        var enteredScan = false
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        controller.searchExecutor = { query, entries, options in
            enteredScan = true
            for await _ in release.stream { break }
            return ChatTranscriptSearcher.search(query: query, in: entries, options: options)
        }

        let updatedEntries = ChatTimeline.project([
            item("u0", .user, [.text(text: "Zero alpha")]),
            item("u1", .user, [.text(text: "First alpha")]),
            item("u2", .user, [.text(text: "Second alpha")]),
            item("u3", .user, [.text(text: "Third alpha")])
        ])
        controller.scheduleSearch(
            in: updatedEntries,
            debounceNanoseconds: 0,
            preserveSelection: true,
            mode: .passive
        ) { navigated.append($0) }
        try await waitUntil { enteredScan }

        // User steps manually WHILE the passive scan is suspended: moves from u3 -> u2.
        controller.step(forward: true) { navigated.append($0) }
        XCTAssertEqual(controller.currentMatch?.entryID, .message("u2"))
        let navigatedBeforeCommit = navigated

        // Release the scan: commit must re-anchor to the live selection (`u2`) instead of reverting to `u3`.
        release.continuation.finish()
        try await waitUntil { !controller.isSearching && controller.matches.count == 4 }
        XCTAssertEqual(controller.currentMatch?.entryID, .message("u2"))
        XCTAssertEqual(navigated, navigatedBeforeCommit, "Passive commit must not emit extra navigation")

        // Changing query disables stepping stale results while the debounce window is active.
        controller.searchExecutor = nil
        controller.query = "beta"
        XCTAssertFalse(controller.canStepMatches)
        controller.scheduleSearch(
            in: updatedEntries,
            debounceNanoseconds: 300_000_000,
            preserveSelection: false,
            mode: .userInitiated
        ) { navigated.append($0) }
        controller.step(forward: true) { navigated.append($0) }
        XCTAssertEqual(navigated, navigatedBeforeCommit, "Stale stepping during query debounce must be ignored")
        controller.cancelSearch()
    }

    @MainActor
    func testLoadOlderContinueIgnoresStreamingTailMatchUntilOlderPagePrepends() async throws {
        let controller = ChatFindController()
        var timeline = ChatTimeline()
        XCTAssertTrue(timeline.apply(delta(1, reset: true, items: [
            item("u2", .user, [.text(text: "Second question")]),
            item("a2", .assistant, [.text(text: "Working on it...")])
        ]), changingConversation: true))

        var navigated: [ChatEntry.ID] = []
        controller.open()
        controller.query = "target-token"
        controller.scheduleSearch(
            in: timeline.entries,
            debounceNanoseconds: 0,
            preserveSelection: false,
            mode: .userInitiated
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching && controller.matches.isEmpty }

        // User explicitly clicks "Load older & continue".
        let intent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))
        XCTAssertTrue(controller.pendingLoadOlderSearch)

        // A streaming tail update arrives FIRST with a matching token before the older page lands.
        XCTAssertTrue(timeline.apply(delta(2, at: 1, removing: 1, items: [
            item("a2", .assistant, [.text(text: "Working on it... found target-token at tail")])
        ])))
        controller.scheduleSearch(
            in: timeline.entries,
            debounceNanoseconds: 0,
            preserveSelection: true,
            mode: .passive,
            timelineChange: timeline.changeSince(intent.baseVersion)
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching && controller.matches.count == 1 }
        XCTAssertTrue(
            controller.pendingLoadOlderSearch,
            "Tail streaming delta must not prematurely consume continueIntent"
        )
        XCTAssertTrue(
            navigated.isEmpty,
            "Tail streaming match must not steal navigation from pending load-older search"
        )

        // Now the actual older page prepends before `u2` with an older match.
        XCTAssertTrue(timeline.apply(delta(3, at: 0, removing: 0, items: [
            item("u1", .user, [.text(text: "Earlier discussion of target-token")])
        ])))
        controller.scheduleSearch(
            in: timeline.entries,
            debounceNanoseconds: 0,
            preserveSelection: true,
            mode: .passive,
            timelineChange: timeline.changeSince(intent.baseVersion)
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching && controller.matches.count == 2 }
        XCTAssertFalse(controller.pendingLoadOlderSearch)
        XCTAssertEqual(controller.currentMatch?.entryID, .message("u1"))
        XCTAssertEqual(navigated, [.message("u1")])
    }

    @MainActor
    func testN3CrossPageMergedToolGroupAllFourCombinationsAndNewestPrependedSelection() async throws {
        // Test all 4 match combinations when [a, b] merges into leading work:c [c, d] (0 net new rows!):
        // (bMatches, cMatches, includeTools, expectedNavigation)
        let matrix: [(name: String, bHit: Bool, cHit: Bool, includeTools: Bool, shouldJump: Bool)] = [
            ("only-new-b-hits", true, false, true, true),
            ("only-old-c-hits", false, true, true, false),
            ("both-new-b-and-old-c-hit", true, true, true, true),
            ("neither-hits", false, false, true, false),
            ("tools-disabled-ignores-group", true, true, false, false)
        ]

        for scenario in matrix {
            let controller = ChatFindController()
            var timeline = ChatTimeline()
            XCTAssertTrue(timeline.apply(delta(1, reset: true, items: [
                call("c", output: scenario.cHit ? "needle in old c" : "old c"),
                call("d", output: "old d"),
                item("a-tail", .assistant, [.text(text: "Streaming...")])
            ]), changingConversation: true))

            var navigated: [ChatEntry.ID] = []
            controller.open()
            controller.includeTools = scenario.includeTools
            controller.query = "needle"
            controller.scheduleSearch(in: timeline.entries, debounceNanoseconds: 0) { navigated.append($0) }
            try await waitUntil { !controller.isSearching }
            navigated.removeAll()

            let intent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))

            // Trailing streaming hit arrives first: must NOT consume intent or jump.
            XCTAssertTrue(timeline.apply(delta(2, at: 2, removing: 1, items: [
                item("a-tail", .assistant, [.text(text: "Streaming tail needle")])
            ])))
            controller.scheduleSearch(
                in: timeline.entries,
                debounceNanoseconds: 0,
                preserveSelection: true,
                mode: .passive,
                timelineChange: timeline.changeSince(intent.baseVersion)
            ) { navigated.append($0) }
            try await waitUntil { !controller.isSearching }
            XCTAssertTrue(controller.pendingLoadOlderSearch, "Tail hit must not consume intent (\(scenario.name))")
            XCTAssertTrue(navigated.isEmpty, "Tail hit must not jump (\(scenario.name))")

            // Prepend [a, b] merging into existing work:c with 0 net added rows.
            let rowCountBefore = timeline.entries.count
            XCTAssertTrue(timeline.apply(delta(3, at: 0, removing: 0, items: [
                call("a", output: "new a"),
                call("b", output: scenario.bHit ? "needle in new b" : "new b")
            ])))
            XCTAssertEqual(timeline.entries.count, rowCountBefore, "Merged tool page adds 0 net rows")
            guard case .work(let merged) = timeline.entries[0] else {
                return XCTFail("Expected merged work:c at index 0")
            }
            XCTAssertEqual(merged.anchor, "c")
            XCTAssertEqual(merged.calls.map(\.id), ["a", "b", "c", "d"])

            controller.scheduleSearch(
                in: timeline.entries,
                debounceNanoseconds: 0,
                preserveSelection: true,
                mode: .passive,
                timelineChange: timeline.changeSince(intent.baseVersion)
            ) { navigated.append($0) }
            try await waitUntil { !controller.isSearching && !controller.pendingLoadOlderSearch }

            if scenario.shouldJump {
                XCTAssertEqual(navigated, [.work("c")], "Expected single jump to work:c for \(scenario.name)")
                XCTAssertEqual(controller.currentMatch?.entryID, .work("c"))
            } else {
                XCTAssertTrue(navigated.isEmpty, "Expected zero jumps for \(scenario.name), got \(navigated)")
            }
        }

        // When [u0, a, b] prepends before [c, d] and both u0 and b match:
        // - with includeTools=true, newest prepended hit is work:c;
        // - with includeTools=false, tool group is ignored so u0 is chosen.
        for includeTools in [true, false] {
            let controller = ChatFindController()
            var timeline = ChatTimeline()
            XCTAssertTrue(timeline.apply(delta(1, reset: true, items: [
                call("c", output: "old c"),
                call("d", output: "old d")
            ]), changingConversation: true))

            var navigated: [ChatEntry.ID] = []
            controller.open()
            controller.includeTools = includeTools
            controller.query = "needle"
            controller.scheduleSearch(in: timeline.entries, debounceNanoseconds: 0) { navigated.append($0) }
            try await waitUntil { !controller.isSearching }
            navigated.removeAll()

            let intent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))
            XCTAssertTrue(timeline.apply(delta(2, at: 0, removing: 0, items: [
                item("u0", .user, [.text(text: "Earlier prompt needle")]),
                call("a", output: "new a"),
                call("b", output: "needle in new b")
            ])))
            controller.scheduleSearch(
                in: timeline.entries,
                debounceNanoseconds: 0,
                preserveSelection: true,
                mode: .passive,
                timelineChange: timeline.changeSince(intent.baseVersion)
            ) { navigated.append($0) }
            try await waitUntil { !controller.isSearching && !controller.pendingLoadOlderSearch }

            let expected: ChatEntry.ID = includeTools ? .work("c") : .message("u0")
            XCTAssertEqual(navigated, [expected], "Unexpected newest prepended hit for includeTools=\(includeTools)")
        }
    }

    @MainActor
    func testN4ContinueIntentLifecycleClearsOnInvalidationsAndWaitsWhenStatusPrecedesBody() async throws {
        let controller = ChatFindController()
        var timeline = ChatTimeline()
        XCTAssertTrue(timeline.apply(delta(1, reset: true, items: [
            item("u2", .user, [.text(text: "Current turn")]),
            item("a2", .assistant, [.text(text: "Reply")])
        ]), changingConversation: true))

        var navigated: [ChatEntry.ID] = []
        controller.open()

        // 1. Blank query disables & rejects continue intent.
        controller.query = "   "
        XCTAssertFalse(controller.canLoadOlderAndContinue(hasOlderHistory: true, historyLoading: false))
        XCTAssertNil(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))

        // 2. Active request disables duplicate click.
        controller.query = "needle"
        XCTAssertTrue(controller.canLoadOlderAndContinue(hasOlderHistory: true, historyLoading: false))
        XCTAssertFalse(controller.canLoadOlderAndContinue(hasOlderHistory: true, historyLoading: true))
        let firstIntent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))
        XCTAssertFalse(controller.canLoadOlderAndContinue(hasOlderHistory: true, historyLoading: false))
        XCTAssertNil(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))

        // 3. Query change clears intent immediately.
        controller.query = "other"
        XCTAssertNil(controller.continueIntent)
        XCTAssertFalse(controller.pendingLoadOlderSearch)

        // 4. Toggling includeTools clears intent immediately.
        _ = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))
        controller.includeTools.toggle()
        XCTAssertNil(controller.continueIntent)

        // 5. Failure and disconnect clear intent immediately (and stale generation cannot clear a newer intent).
        let failIntent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))
        controller.finishLoadOlder(requestGeneration: firstIntent.requestGeneration, outcome: .failed)
        XCTAssertEqual(controller.continueIntent, failIntent, "Stale generation must not clear active intent")
        controller.finishLoadOlder(requestGeneration: failIntent.requestGeneration, outcome: .failed)
        XCTAssertNil(controller.continueIntent)

        let discIntent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))
        controller.finishLoadOlder(requestGeneration: discIntent.requestGeneration, outcome: .disconnected)
        XCTAssertNil(controller.continueIntent)

        // 6. Authoritative reset clears intent immediately with zero navigation.
        let resetIntent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))
        XCTAssertTrue(timeline.apply(delta(2, reset: true, items: [
            item("u1", .user, [.text(text: "other after reset")]),
            item("u2", .user, [.text(text: "Current turn")]),
            item("a2", .assistant, [.text(text: "Reply")])
        ])))
        controller.scheduleSearch(
            in: timeline.entries,
            debounceNanoseconds: 0,
            preserveSelection: true,
            mode: .passive,
            timelineChange: timeline.changeSince(resetIntent.baseVersion)
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching }
        XCTAssertNil(controller.continueIntent)
        XCTAssertTrue(navigated.isEmpty, "Reset must clear continueIntent without navigating")

        // 7. Middle-hole splice does NOT count as a head prepend; completing status clears intent with 0 jumps.
        controller.query = "middle-only"
        let midIntent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))
        XCTAssertTrue(timeline.apply(delta(3, at: 1, removing: 0, items: [
            item("mid", .assistant, [.text(text: "middle-only fill")])
        ])))
        let midChange = timeline.changeSince(midIntent.baseVersion)
        XCTAssertTrue(midChange.prepended.isEmpty)
        controller.scheduleSearch(
            in: timeline.entries,
            debounceNanoseconds: 0,
            preserveSelection: true,
            mode: .passive,
            timelineChange: midChange
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching }
        controller.noteLoadOlderStatusCompleted(
            requestGeneration: midIntent.requestGeneration,
            currentChange: midChange,
            graceNanoseconds: 0
        )
        XCTAssertNil(controller.continueIntent)
        XCTAssertTrue(navigated.isEmpty, "Middle-hole splice must not trigger continue navigation")

        // 8. Status arrives BEFORE body: grace window keeps intent alive until delayed prepend arrives.
        controller.query = "delayed-older"
        let delayedIntent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))
        controller.noteLoadOlderStatusCompleted(
            requestGeneration: delayedIntent.requestGeneration,
            currentChange: timeline.changeSince(delayedIntent.baseVersion),
            graceNanoseconds: 500_000_000
        )
        XCTAssertTrue(controller.pendingLoadOlderSearch, "Status arriving before body must wait for matching page")
        XCTAssertTrue(timeline.apply(delta(4, at: 0, removing: 0, items: [
            item("u0", .user, [.text(text: "delayed-older hit")])
        ])))
        controller.scheduleSearch(
            in: timeline.entries,
            debounceNanoseconds: 0,
            preserveSelection: true,
            mode: .passive,
            timelineChange: timeline.changeSince(delayedIntent.baseVersion)
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching && !controller.pendingLoadOlderSearch }
        XCTAssertEqual(navigated, [.message("u0")])
        navigated.removeAll()

        // 9. Empty/no-progress return expires cleanly so a later normal upward scroll never inherits the intent.
        controller.query = "later-normal"
        let emptyIntent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))
        controller.noteLoadOlderStatusCompleted(
            requestGeneration: emptyIntent.requestGeneration,
            currentChange: timeline.changeSince(emptyIntent.baseVersion),
            graceNanoseconds: 25_000_000
        )
        try await waitUntil { !controller.pendingLoadOlderSearch }
        XCTAssertTrue(timeline.apply(delta(5, at: 0, removing: 0, items: [
            item("u-normal", .user, [.text(text: "later-normal hit")])
        ])))
        controller.scheduleSearch(
            in: timeline.entries,
            debounceNanoseconds: 0,
            preserveSelection: true,
            mode: .passive,
            timelineChange: timeline.lastChange
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching && controller.matches.count == 1 }
        XCTAssertTrue(navigated.isEmpty, "Expired continueIntent must never leak to subsequent normal pagination")
    }

    @MainActor
    func testB4ManualStepAndTurnJumpSupersedePendingAndInFlightContinueSearch() async throws {
        // Timing A: beginLoadOlderAndContinue -> step(forward: true) before older page returns -> older page commits.
        do {
            let controller = ChatFindController()
            var timeline = ChatTimeline()
            XCTAssertTrue(timeline.apply(delta(1, reset: true, items: [
                item("u2", .user, [.text(text: "Second turn alpha")]),
                item("u3", .user, [.text(text: "Third turn alpha")])
            ]), changingConversation: true))

            var navigated: [ChatEntry.ID] = []
            controller.open()
            controller.query = "alpha"
            controller.scheduleSearch(in: timeline.entries, debounceNanoseconds: 0) { navigated.append($0) }
            try await waitUntil { !controller.isSearching && controller.matches.count == 2 }
            XCTAssertEqual(controller.currentMatch?.entryID, .message("u3"))
            XCTAssertEqual(navigated, [.message("u3")])

            let intent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))
            XCTAssertTrue(controller.pendingLoadOlderSearch)

            // User steps to the next match before the older page returns.
            controller.step(forward: true) { navigated.append($0) }
            XCTAssertEqual(controller.currentMatch?.entryID, .message("u2"))
            XCTAssertFalse(controller.pendingLoadOlderSearch)
            let navigatedAfterStep = navigated
            XCTAssertEqual(navigatedAfterStep, [.message("u3"), .message("u2")])

            // Older page returns containing a new hit `u1` and triggers passive refresh.
            var enteredScan = false
            let release = AsyncStream<Void>.makeStream()
            defer { release.continuation.finish() }
            controller.searchExecutor = { query, entries, options in
                enteredScan = true
                for await _ in release.stream { break }
                return ChatTranscriptSearcher.search(query: query, in: entries, options: options)
            }

            XCTAssertTrue(timeline.apply(delta(2, at: 0, removing: 0, items: [
                item("u1", .user, [.text(text: "Older turn alpha")])
            ])))
            controller.scheduleSearch(
                in: timeline.entries,
                debounceNanoseconds: 0,
                preserveSelection: true,
                mode: .passive,
                timelineChange: timeline.changeSince(intent.baseVersion)
            ) { navigated.append($0) }
            try await waitUntil { enteredScan }
            release.continuation.finish()
            try await waitUntil { !controller.isSearching && controller.matches.count == 3 }

            XCTAssertEqual(navigated, navigatedAfterStep, "Timing A must emit zero extra jumps after manual step")
            XCTAssertEqual(controller.currentMatch?.entryID, .message("u2"))
            XCTAssertEqual(controller.matches.map(\.entryID), [.message("u3"), .message("u2"), .message("u1")])
            XCTAssertFalse(controller.pendingLoadOlderSearch)
        }

        // Timing B: beginLoadOlderAndContinue -> older page arrives and starts suspended continue scan ->
        // step(forward: true) while scan is suspended -> scan resumes and commits passively.
        do {
            let controller = ChatFindController()
            var timeline = ChatTimeline()
            XCTAssertTrue(timeline.apply(delta(1, reset: true, items: [
                item("u2", .user, [.text(text: "Second turn alpha")]),
                item("u3", .user, [.text(text: "Third turn alpha")])
            ]), changingConversation: true))

            var navigated: [ChatEntry.ID] = []
            controller.open()
            controller.query = "alpha"
            controller.scheduleSearch(in: timeline.entries, debounceNanoseconds: 0) { navigated.append($0) }
            try await waitUntil { !controller.isSearching && controller.matches.count == 2 }
            XCTAssertEqual(controller.currentMatch?.entryID, .message("u3"))

            let intent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))
            XCTAssertTrue(controller.pendingLoadOlderSearch)

            var enteredContinueScan = false
            let release = AsyncStream<Void>.makeStream()
            defer { release.continuation.finish() }
            controller.searchExecutor = { query, entries, options in
                enteredContinueScan = true
                for await _ in release.stream { break }
                return ChatTranscriptSearcher.search(query: query, in: entries, options: options)
            }

            XCTAssertTrue(timeline.apply(delta(2, at: 0, removing: 0, items: [
                item("u1", .user, [.text(text: "Older turn alpha")])
            ])))
            controller.scheduleSearch(
                in: timeline.entries,
                debounceNanoseconds: 0,
                preserveSelection: true,
                mode: .passive,
                timelineChange: timeline.changeSince(intent.baseVersion)
            ) { navigated.append($0) }
            try await waitUntil { enteredContinueScan }

            // User steps manually while the continue scan is already in flight.
            controller.step(forward: true) { navigated.append($0) }
            XCTAssertEqual(controller.currentMatch?.entryID, .message("u2"))
            XCTAssertFalse(controller.pendingLoadOlderSearch)
            let navigatedAfterStep = navigated
            XCTAssertEqual(navigatedAfterStep, [.message("u3"), .message("u2")])

            release.continuation.finish()
            try await waitUntil { !controller.isSearching && controller.matches.count == 3 }

            XCTAssertEqual(navigated, navigatedAfterStep, "Timing B must emit zero extra jumps when step races in-flight continue scan")
            XCTAssertEqual(controller.currentMatch?.entryID, .message("u2"))
            XCTAssertEqual(controller.matches.map(\.entryID), [.message("u3"), .message("u2"), .message("u1")])
            XCTAssertFalse(controller.pendingLoadOlderSearch)
        }

        // Turn-rail jump (`noteManualNavigation()`) supersedes both pending and in-flight continue-search jumps.
        for interruptWhileScanning in [false, true] {
            let controller = ChatFindController()
            var timeline = ChatTimeline()
            XCTAssertTrue(timeline.apply(delta(1, reset: true, items: [
                item("u2", .user, [.text(text: "Second turn alpha")]),
                item("u3", .user, [.text(text: "Third turn alpha")])
            ]), changingConversation: true))

            var navigated: [ChatEntry.ID] = []
            controller.open()
            controller.query = "alpha"
            controller.scheduleSearch(in: timeline.entries, debounceNanoseconds: 0) { navigated.append($0) }
            try await waitUntil { !controller.isSearching && controller.matches.count == 2 }
            navigated.removeAll()

            let intent = try XCTUnwrap(controller.beginLoadOlderAndContinue(context: "fixture", baseVersion: timeline.version))
            if !interruptWhileScanning {
                controller.noteManualNavigation()
                XCTAssertFalse(controller.pendingLoadOlderSearch)
            }

            var enteredScan = false
            let release = AsyncStream<Void>.makeStream()
            defer { release.continuation.finish() }
            controller.searchExecutor = { query, entries, options in
                enteredScan = true
                for await _ in release.stream { break }
                return ChatTranscriptSearcher.search(query: query, in: entries, options: options)
            }

            XCTAssertTrue(timeline.apply(delta(2, at: 0, removing: 0, items: [
                item("u1", .user, [.text(text: "Older turn alpha")])
            ])))
            controller.scheduleSearch(
                in: timeline.entries,
                debounceNanoseconds: 0,
                preserveSelection: true,
                mode: .passive,
                timelineChange: timeline.changeSince(intent.baseVersion)
            ) { navigated.append($0) }
            try await waitUntil { enteredScan }

            if interruptWhileScanning {
                controller.noteManualNavigation()
                XCTAssertFalse(controller.pendingLoadOlderSearch)
            }

            release.continuation.finish()
            try await waitUntil { !controller.isSearching && controller.matches.count == 3 }

            XCTAssertTrue(
                navigated.isEmpty,
                "Turn-rail manual navigation must suppress continue jump (interruptWhileScanning=\(interruptWhileScanning))"
            )
            XCTAssertEqual(controller.currentMatch?.entryID, .message("u3"))
            XCTAssertEqual(controller.matches.map(\.entryID), [.message("u3"), .message("u2"), .message("u1")])
            XCTAssertFalse(controller.pendingLoadOlderSearch)
        }
    }

    func testTurnIndexIncrementalTrailingUpdateMatchesFullBuild() {
        let baseEntries = ChatTimeline.project([
            item("u1", .user, [.text(text: "First question")]),
            item("a1", .assistant, [.text(text: "First final answer")]),
            item("u2", .user, [.text(text: "Second question")]),
            item("a2-mid", .assistant, [.text(text: "Checking logs...")], intermediate: true),
            item("a2-final", .assistant, [.text(text: "Partial stream")])
        ])
        let initialStops = ChatTurnIndex.build(from: baseEntries)

        let updatedEntries = ChatTimeline.project([
            item("u1", .user, [.text(text: "First question")]),
            item("a1", .assistant, [.text(text: "First final answer")]),
            item("u2", .user, [.text(text: "Second question")]),
            item("a2-mid", .assistant, [.text(text: "Checking logs...")], intermediate: true),
            item("a2-final", .assistant, [.text(text: "Completed final answer after streaming")])
        ])
        let incremental = ChatTurnIndex.updateTrailingTurn(initialStops, for: updatedEntries)
        let rebuilt = ChatTurnIndex.build(from: updatedEntries)
        XCTAssertEqual(incremental, rebuilt)
        XCTAssertEqual(incremental.last?.answerPreview, "Completed final answer after streaming")
    }

    func testT2TurnIndexCallerBranchesForNonTailResetMultiEditSkippedVersionAndTailOnly() {
        var timeline = ChatTimeline()
        XCTAssertTrue(timeline.apply(delta(1, reset: true, items: [
            item("u1", .user, [.text(text: "Q1")]),
            item("a1", .assistant, [.text(text: "A1")]),
            item("u2", .user, [.text(text: "Q2")]),
            item("a2", .assistant, [.text(text: "A2")])
        ]), changingConversation: true))

        var stops = ChatTurnIndex.build(from: timeline.entries)
        var indexedVersion: ChatTimelineVersion? = timeline.version

        func applyAndVerify(
            _ nextDelta: ConversationDeltaInfo,
            expectedFastPath: Bool,
            label: String
        ) {
            XCTAssertTrue(timeline.apply(nextDelta), "Delta failed: \(label)")
            let change = timeline.changeSince(indexedVersion)
            let result = ChatTurnIndex.applyUpdate(stops, from: indexedVersion, change: change, entries: timeline.entries)
            XCTAssertEqual(result.usedTrailingFastPath, expectedFastPath, "Fast-path decision mismatch for \(label)")
            XCTAssertEqual(result.stops, ChatTurnIndex.build(from: timeline.entries), "Turn stops mismatch for \(label)")
            stops = result.stops
            indexedVersion = timeline.version
        }

        // 1. Edit only `a1` (non-tail same ID) -> must rebuild.
        applyAndVerify(
            delta(2, at: 1, removing: 1, items: [item("a1", .assistant, [.text(text: "A1 edited")])]),
            expectedFastPath: false,
            label: "edit-a1"
        )
        XCTAssertEqual(stops[0].answerPreview, "A1 edited")

        // 2. Edit only `u2` (non-tail user prompt same ID) -> must rebuild.
        applyAndVerify(
            delta(3, at: 2, removing: 1, items: [item("u2", .user, [.text(text: "Q2 edited")])]),
            expectedFastPath: false,
            label: "edit-u2"
        )
        XCTAssertEqual(stops[1].questionPreview, "Q2 edited")

        // 3. Single batch editing both `a1` and `a2` -> must rebuild.
        applyAndVerify(
            ConversationDeltaInfo(
                context: "fixture",
                revision: 4,
                reset: false,
                edits: [
                    ConversationEditInfo(at: 1, remove: 1, items: [item("a1", .assistant, [.text(text: "A1 batch")])]),
                    ConversationEditInfo(at: 3, remove: 1, items: [item("a2", .assistant, [.text(text: "A2 batch")])])
                ]
            ),
            expectedFastPath: false,
            label: "batch-a1-and-a2"
        )
        XCTAssertEqual(stops[0].answerPreview, "A1 batch")
        XCTAssertEqual(stops[1].answerPreview, "A2 batch")

        // 4. Same-length reset (even at the same revision!) -> must rebuild.
        applyAndVerify(
            delta(4, reset: true, items: [
                item("u1", .user, [.text(text: "Q1 reset")]),
                item("a1", .assistant, [.text(text: "A1 reset")]),
                item("u2", .user, [.text(text: "Q2 reset")]),
                item("a2", .assistant, [.text(text: "A2 reset")])
            ]),
            expectedFastPath: false,
            label: "same-length-reset"
        )
        XCTAssertEqual(stops[0].questionPreview, "Q1 reset")
        XCTAssertEqual(stops[1].answerPreview, "A2 reset")

        // 5. Edit ONLY trailing assistant `a2` at contiguous version -> uses trailing fast path.
        applyAndVerify(
            delta(5, at: 3, removing: 1, items: [item("a2", .assistant, [.text(text: "A2 streamed")])]),
            expectedFastPath: true,
            label: "edit-only-a2"
        )
        XCTAssertEqual(stops[1].answerPreview, "A2 streamed")

        // 6. Simulated UI skipping an intermediate non-tail edit before a tail edit -> merged change rebuilds.
        let skippedBase = indexedVersion
        XCTAssertTrue(timeline.apply(delta(6, at: 1, removing: 1, items: [item("a1", .assistant, [.text(text: "A1 skipped")])])))
        XCTAssertTrue(timeline.apply(delta(7, at: 3, removing: 1, items: [item("a2", .assistant, [.text(text: "A2 after skip")])])))
        let mergedChange = timeline.changeSince(skippedBase)
        XCTAssertFalse(mergedChange.tailOnly)
        let skippedResult = ChatTurnIndex.applyUpdate(stops, from: skippedBase, change: mergedChange, entries: timeline.entries)
        XCTAssertFalse(skippedResult.usedTrailingFastPath)
        XCTAssertEqual(skippedResult.stops, ChatTurnIndex.build(from: timeline.entries))
        XCTAssertEqual(skippedResult.stops[0].answerPreview, "A1 skipped")
        XCTAssertEqual(skippedResult.stops[1].answerPreview, "A2 after skip")
    }

    // MARK: - Helpers

    private func item(
        _ id: String,
        _ role: ItemRole,
        _ blocks: [BlockInfo],
        intermediate: Bool = false
    ) -> ItemInfo {
        ItemInfo(id: id, role: role, blocks: blocks, intermediate: intermediate, origin: nil)
    }

    private func tool(
        kind: ActivityKind = .run,
        intent: String? = "Inspect fixtures",
        target: String? = nil,
        name: String = "command",
        arguments: String = "Fixture input",
        output: String = ""
    ) -> ToolInfo {
        ToolInfo(
            kind: kind,
            intent: intent,
            target: target,
            detail: nil,
            phase: output.isEmpty ? .running : .completed,
            waitsFor: nil,
            hidden: false,
            name: name,
            arguments: arguments,
            output: output,
            complete: !output.isEmpty,
            failed: false,
            computer: false
        )
    }

    private func call(_ id: String, output: String = "") -> ItemInfo {
        item(id, .tool, [.tool(tool: tool(output: output))])
    }

    private func attachment(_ name: String, _ mime: String) -> AttachmentInfo {
        AttachmentInfo(id: name, name: name, mime: mime, size: 60, generatedImage: false)
    }

    private func delta(
        _ revision: UInt64,
        reset: Bool = false,
        at: UInt64 = 0,
        removing: UInt64 = 0,
        items: [ItemInfo]
    ) -> ConversationDeltaInfo {
        ConversationDeltaInfo(
            context: "fixture",
            revision: revision,
            reset: reset,
            edits: [ConversationEditInfo(at: at, remove: removing, items: items)]
        )
    }

    @MainActor
    private func waitUntil(
        timeoutSeconds: Double = 2.0,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for async find condition")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
