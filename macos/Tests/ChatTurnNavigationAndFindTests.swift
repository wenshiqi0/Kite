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
        XCTAssertFalse(ChatTurnRail.shouldDisplay(stopCount: 5, viewportSize: CGSize(width: 360, height: 500)))
        XCTAssertFalse(ChatTurnRail.shouldDisplay(stopCount: 5, viewportSize: CGSize(width: 480, height: 150)))
        XCTAssertTrue(ChatTurnRail.shouldDisplay(stopCount: 3, viewportSize: CGSize(width: 444, height: 400)))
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
            label: "Command",
            summary: "Inspect build artifacts",
            name: "shell_exec",
            arguments: "cargo test --filter diagnostic_token",
            output: "DIAGNOSTIC_TOKEN passed"
        )
        let inlineTool = tool(
            label: "desktop_screenshot",
            summary: "Capture workspace",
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

        let keyA = ChatTurnBookmarkStore.conversationKey(host: "host-1", conversation: "conv-shared")
        let keyB = ChatTurnBookmarkStore.conversationKey(host: "host-2", conversation: "conv-shared")
        XCTAssertNotEqual(keyA, keyB)

        XCTAssertTrue(store.toggle(.message("u1"), in: keyA))
        XCTAssertTrue(store.toggle(.message("u2"), in: keyA))
        XCTAssertTrue(store.contains(.message("u1"), in: keyA))
        XCTAssertFalse(store.contains(.message("u1"), in: keyB))

        // Per-conversation bound evicts oldest bookmark ("u1") when adding a third ("u3").
        XCTAssertTrue(store.toggle(.message("u3"), in: keyA))
        XCTAssertEqual(store.bookmarks(for: keyA), [.message("u2"), .message("u3")])

        // Toggle off removes only the targeted bookmark.
        XCTAssertFalse(store.toggle(.message("u2"), in: keyA))
        XCTAssertEqual(store.bookmarks(for: keyA), [.message("u3")])

        // Separate conversation stays isolated and survives reload from UserDefaults.
        XCTAssertTrue(store.toggle(.message("b1"), in: keyB))
        let reloaded = ChatTurnBookmarkStore(
            defaults: defaults,
            storageKey: "test.bookmarks",
            maxConversations: 2,
            maxBookmarksPerConversation: 2
        )
        XCTAssertEqual(reloaded.bookmarks(for: keyA), [.message("u3")])
        XCTAssertEqual(reloaded.bookmarks(for: keyB), [.message("b1")])

        // Conversation capacity bound (2) evicts the oldest conversation (keyA) when adding keyC.
        let keyC = ChatTurnBookmarkStore.conversationKey(host: "host-3", conversation: "conv-c")
        XCTAssertTrue(reloaded.toggle(.message("c1"), in: keyC))
        XCTAssertEqual(reloaded.bookmarks(for: keyA), [])
        XCTAssertEqual(reloaded.bookmarks(for: keyB), [.message("b1")])
        XCTAssertEqual(reloaded.bookmarks(for: keyC), [.message("c1")])

        reloaded.clear(conversation: keyB)
        XCTAssertEqual(reloaded.bookmarks(for: keyB), [])
        XCTAssertEqual(reloaded.bookmarks(for: keyC), [.message("c1")])
    }

    // MARK: - ChatFindController Async Execution

    @MainActor
    func testFindControllerSearchesAsynchronouslyNavigatesAndContinuesAfterLoadingOlderHistory() async throws {
        let controller = ChatFindController()
        let initialEntries = ChatTimeline.project([
            item("u2", .user, [.text(text: "Second turn alpha")]),
            item("a2", .assistant, [.text(text: "Reply beta")]),
            item("u3", .user, [.text(text: "Third turn alpha")])
        ])

        var navigated: [ChatEntry.ID] = []
        controller.open()
        XCTAssertTrue(controller.isPresented)
        XCTAssertTrue(controller.requestsFocus)

        controller.query = "alpha"
        controller.scheduleSearch(in: initialEntries, debounceNanoseconds: 0) { id in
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
        controller.beginLoadOlderAndContinue(beforeFirstEntryID: initialEntries.first?.id)
        XCTAssertTrue(controller.pendingLoadOlderSearch)
        let expandedEntries = ChatTimeline.project([
            item("u1", .user, [.text(text: "Older turn alpha")]),
            item("u2", .user, [.text(text: "Second turn alpha")]),
            item("a2", .assistant, [.text(text: "Reply beta")]),
            item("u3", .user, [.text(text: "Third turn alpha")])
        ])
        controller.scheduleSearch(
            in: expandedEntries,
            debounceNanoseconds: 0,
            preserveSelection: true,
            mode: .passive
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
    func testLoadOlderContinueIgnoresStreamingTailMatchUntilOlderPagePrepends() async throws {
        let controller = ChatFindController()
        let baseEntries = ChatTimeline.project([
            item("u2", .user, [.text(text: "Second question")]),
            item("a2", .assistant, [.text(text: "Working on it...")])
        ])

        var navigated: [ChatEntry.ID] = []
        controller.open()
        controller.query = "target-token"
        controller.scheduleSearch(
            in: baseEntries,
            debounceNanoseconds: 0,
            preserveSelection: false,
            mode: .userInitiated
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching && controller.matches.isEmpty }

        // User explicitly clicks "Load older & continue".
        controller.beginLoadOlderAndContinue(beforeFirstEntryID: baseEntries.first?.id)
        XCTAssertTrue(controller.pendingLoadOlderSearch)

        // A streaming tail update arrives FIRST with a matching token before the older page lands.
        let afterTailDelta = ChatTimeline.project([
            item("u2", .user, [.text(text: "Second question")]),
            item("a2", .assistant, [.text(text: "Working on it... found target-token at tail")])
        ])
        controller.scheduleSearch(
            in: afterTailDelta,
            debounceNanoseconds: 0,
            preserveSelection: true,
            mode: .passive
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching && controller.matches.count == 1 }
        XCTAssertTrue(
            controller.pendingLoadOlderSearch,
            "Tail streaming delta must not prematurely consume pendingLoadOlderSearch"
        )
        XCTAssertTrue(
            navigated.isEmpty,
            "Tail streaming match must not steal navigation from pending load-older search"
        )

        // Now the actual older page prepends before `u2` with an older match.
        let afterOlderPrepend = ChatTimeline.project([
            item("u1", .user, [.text(text: "Earlier discussion of target-token")]),
            item("u2", .user, [.text(text: "Second question")]),
            item("a2", .assistant, [.text(text: "Working on it... found target-token at tail")])
        ])
        controller.scheduleSearch(
            in: afterOlderPrepend,
            debounceNanoseconds: 0,
            preserveSelection: true,
            mode: .passive
        ) { navigated.append($0) }
        try await waitUntil { !controller.isSearching && controller.matches.count == 2 }
        XCTAssertFalse(controller.pendingLoadOlderSearch)
        XCTAssertEqual(controller.currentMatch?.entryID, .message("u1"))
        XCTAssertEqual(navigated, [.message("u1")])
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
        label: String = "Command",
        summary: String = "Inspect fixtures",
        name: String = "command",
        arguments: String = "Fixture input",
        output: String = ""
    ) -> ToolInfo {
        ToolInfo(
            label: label,
            summary: summary,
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
