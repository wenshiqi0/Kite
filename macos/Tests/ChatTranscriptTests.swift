import SwiftUI
import XCTest
@testable import Kite

final class ChatTranscriptTests: XCTestCase {
    func testOnlyPureConsecutiveToolsShareAStableGroup() throws {
        let commentary = item("commentary", .assistant, [.text(text: "Check the working directory.")])
        let mixed = item("mixed", .tool, [.tool(tool: tool()), .attachment(file: attachment("notes.md", "text/markdown"))])
        var timeline = ChatTimeline()

        XCTAssertTrue(timeline.apply(delta(1, reset: true, items: [commentary, call("run-b"), mixed])))
        XCTAssertEqual(timeline.entries.map(\.id), [.message("commentary"), .work("run-b"), .message("mixed")])
        XCTAssertEqual(timeline.lastAssistantID, commentary.id)

        XCTAssertTrue(timeline.apply(delta(2, at: 1, items: [call("run-a")])))
        XCTAssertEqual(timeline.entries.map(\.id), [.message("commentary"), .work("run-b"), .message("mixed")])
        XCTAssertTrue(timeline.apply(delta(3, at: 2, removing: 1, items: [call("run-b", output: "done")])))
        guard case .work(let group) = timeline.entries[1] else { return XCTFail("Expected the original tool group") }
        XCTAssertEqual(group.calls.map(\.id), ["run-a", "run-b"])
        XCTAssertEqual(group.calls.last?.tool.output, "done")

        XCTAssertTrue(timeline.apply(delta(4, at: 4, items: [call("run-c"), call("run-d")])))
        XCTAssertTrue(timeline.apply(delta(5, at: 6, items: [call("run-e")])))
        XCTAssertEqual(timeline.entries.map(\.id), [.message("commentary"), .work("run-b"), .message("mixed"), .work("run-c")])
        XCTAssertTrue(timeline.apply(delta(6, reset: true, items: [
            commentary, call("run-z"), call("run-a"), call("run-b", output: "done"), mixed,
            call("run-c"), call("run-d"), call("run-e")
        ])))
        XCTAssertEqual(timeline.entries.map(\.id), [.message("commentary"), .work("run-b"), .message("mixed"), .work("run-c")])
    }

    func testInvalidDeltaDoesNotPartiallyApplyAndNewConversationStartsFresh() {
        var timeline = ChatTimeline()
        XCTAssertTrue(timeline.apply(delta(1, reset: true, items: [call("run-b")])))
        let edits = [
            ConversationEditInfo(at: 1, remove: 0, items: [call("run-c")]),
            ConversationEditInfo(at: 20, remove: 1, items: [])
        ]
        XCTAssertFalse(timeline.apply(ConversationDeltaInfo(context: "fixture", revision: 2, reset: false, edits: edits)))
        XCTAssertEqual(timeline.entries, ChatTimeline.project([call("run-b")]))

        XCTAssertTrue(timeline.apply(delta(1, reset: true, items: [call("run-a"), call("run-b")]), changingConversation: true))
        XCTAssertEqual(timeline.entries.map(\.id), [.work("run-a")])
    }

    func testOnlyTheCompleteGlobalEnvelopeBecomesANotice() {
        let envelope = "# AGENTS.md instructions\n\n<INSTRUCTIONS>\n工作说明\n</INSTRUCTIONS>"
        let environment = "\n<environment_context>\n  <cwd>/tmp/kite</cwd>\n</environment_context>"
        for source in [envelope, envelope + environment, envelope.replacingOccurrences(of: "\n", with: "\r\n")] {
            XCTAssertTrue(item("user", .user, [.text(text: source)]).isGlobalChatInstructions)
        }
        for source in [
            envelope + "\n继续执行",
            envelope + environment + "\n继续执行",
            envelope.replacingOccurrences(of: "# AGENTS.md instructions", with: "# AGENTS.md instructions for /tmp/kite"),
            "# AGENTS.md instructions\n\n<INSTRUCTIONS>\n工作说明"
        ] {
            XCTAssertFalse(item("user", .user, [.text(text: source)]).isGlobalChatInstructions)
        }
        XCTAssertFalse(item("assistant", .assistant, [.text(text: envelope)]).isGlobalChatInstructions)
        XCTAssertFalse(item("mixed", .user, [.text(text: envelope), .skillSelection(names: ["review"])]).isGlobalChatInstructions)
    }

    func testMixedRunsKeepProseLinksMediaAndTypedBlocksInOrder() {
        let first = attachment("run [notes].md", "text/markdown")
        let second = attachment("log & output.txt", "text/plain")
        let image = attachment("image.png", "image/png")
        let movie = attachment("clip.mp4", "video/mp4")
        let third = attachment("readme.md", "text/markdown")
        let reply = BlockInfo.questionReply(reply: QuestionReplyInfo(id: "selection", question: "Choose one", answer: "A"))
        let runs = chatItemRuns([
            .text(text: "See "), .attachment(file: first), .attachment(file: second), .text(text: " for context."),
            .text(text: "Another paragraph."),
            .attachment(file: image), .text(text: "\n "), .attachment(file: movie),
            reply, .attachment(file: third)
        ])
        XCTAssertEqual(runs.map(\.id), [0, 4, 5, 8, 9])
        XCTAssertEqual(runs.first?.content, .prose(
            "See [run \\[notes\\]\\.md](kite-attachment:0) [log \\& output\\.txt](kite-attachment:1) for context.",
            files: [first, second]
        ))
        XCTAssertEqual(runs[1].content, .prose("Another paragraph.", files: []))
        XCTAssertEqual(runs[2].content, .media([image, movie]))
        XCTAssertEqual(runs[3].content, .block(reply))
        XCTAssertEqual(runs[4].content, .prose("[readme\\.md](kite-attachment:0)", files: [third]))
    }

    func testMarkdownCreatesRealBlocksAndRetainsInlineStyles() throws {
        let source = """
        # Title **bold**

        3. First
           - [x] done
           - \\[x] ordinary

        > A *quote*

        ```swift
        let sample = 1
          indented
        ```

        | Left | Right |
        | :--- | ----: |
        |      | `code` |

        ---
        """
        let blocks = ChatMarkdownDocument(source: source).blocks
        XCTAssertEqual(blocks.count, 6)
        XCTAssertEqual(blocks[0].kind, .header(level: 1))
        XCTAssertTrue(blocks[0].text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertEqual(blocks[1].kind, .orderedList)
        let firstItem = try XCTUnwrap(blocks[1].children.first)
        XCTAssertEqual(firstItem.kind, .listItem(ordinal: 3))
        let nested = try XCTUnwrap(firstItem.children.last)
        XCTAssertEqual(nested.kind, .unorderedList)
        XCTAssertEqual(nested.children.first?.children.first?.taskChecked, true)
        XCTAssertNil(nested.children.last?.children.first?.taskChecked)
        XCTAssertEqual(blocks[2].kind, .blockQuote)
        XCTAssertEqual(blocks[3].kind, .codeBlock(languageHint: "swift"))
        XCTAssertEqual(String(blocks[3].text.characters), "let sample = 1\n  indented\n")
        guard case .table(let columns) = blocks[4].kind else { return XCTFail("Expected a table") }
        XCTAssertEqual(columns.map(\.alignment), [.left, .right])
        let code = try XCTUnwrap(blocks[4].children.last?.children.last)
        XCTAssertEqual(code.kind, .tableCell(columnIndex: 1))
        XCTAssertTrue(code.text.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
        XCTAssertEqual(blocks[5].kind, .thematicBreak)
    }

    func testMarkdownOnlyActivatesAllowedLinksAndStabilizesStreamingStrong() throws {
        let source = "[help](https://example.com) [mail](mailto:test@example.com) [discard](file:///tmp/a) [attachment](kite-attachment:2)"
        let ordinary = try XCTUnwrap(ChatMarkdownDocument(source: source).blocks.first?.text)
        XCTAssertEqual(ordinary.runs.compactMap { $0.link?.scheme }, ["https", "mailto"])
        let withAttachment = try XCTUnwrap(ChatMarkdownDocument(source: source, allowsAttachmentLinks: true).blocks.first?.text)
        XCTAssertEqual(withAttachment.runs.compactMap { $0.link?.scheme }, ["https", "mailto", "kite-attachment"])
        XCTAssertTrue(ChatMarkdownDocument.label(source).runs.allSatisfy { $0.link == nil })

        let live = try XCTUnwrap(ChatMarkdownDocument(source: "**准备好", streaming: true).blocks.first?.text)
        XCTAssertEqual(String(live.characters), "准备好")
        XCTAssertEqual(live.runs.first?.inlinePresentationIntent?.contains(.stronglyEmphasized), true)
        let finished = try XCTUnwrap(ChatMarkdownDocument(source: "**结论：**下一步").blocks.first?.text)
        XCTAssertEqual(String(finished.characters), "结论： 下一步")
        XCTAssertEqual(finished.runs.first?.inlinePresentationIntent?.contains(.stronglyEmphasized), true)

        for literal in [
            "`**已经完成。**Kite`",
            "```md\n**已经完成。**Kite\n```",
            "~~~\n**已经完成。**Kite\n~~~",
            "    **已经完成。**Kite",
            "\\*\\*已经完成。\\*\\*Kite",
            "[文件](https://example.com/**完成。**Kite)"
        ] {
            XCTAssertEqual(normalizeChatMarkdown(literal), literal)
        }
    }

    @MainActor
    func testMarkdownSelectTextUsesOnlyOneReadOnlyNativeEditor() async throws {
        let code = "  let first = \"👩🏻‍💻\"\n" + String(repeating: "x", count: 6_000) + "\n  // end"
        let source = """
        # **Result** [notes.md](kite-attachment:0)

        - [x] checked
        - item

        ```swift
        \(code)
        ```

        | One | Two |
        | --- | --- |
        |     | last |
        """
        let text = ChatMarkdownDocument(source: source, allowsAttachmentLinks: true).selectionText
        XCTAssertEqual(text, "Result notes.md\n\n[x] checked\n• item\n\n\(code)\n\nOne\tTwo\n\tlast")

        let hosting = NSHostingView(rootView: ChatTextSelectionSheet(text: text))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 396, height: 340),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }

        try await waitForLayout(hosting) { nativeView(NSTextView.self, in: hosting)?.string == text }
        let scroll = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let editor = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertFalse(editor.isEditable)
        XCTAssertTrue(editor.isSelectable)
        XCTAssertTrue(window.makeFirstResponder(editor))
        let selection = (editor.string as NSString).range(of: "👩🏻‍💻")
        editor.setSelectedRange(selection)
        XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertFalse(editor.writablePasteboardTypes.isEmpty)
    }

    func testScrollingAwayStopsFollowAndJumpRestoresIt() {
        let scope = ChatTranscriptScope(host: "fixture", conversation: "chat-1")
        func measurement(_ revision: UInt64, height: CGFloat, y: CGFloat, scope override: ChatTranscriptScope? = nil) -> ChatTailMeasurement {
            ChatTailMeasurement(scope: override ?? scope, revision: revision,
                                content: CGRect(x: 0, y: y, width: 420, height: height), viewportHeight: 400)
        }

        let tracker = ChatTailTracker()
        XCTAssertTrue(tracker.record(measurement(1, height: 3_200, y: 0)))
        XCTAssertFalse(tracker.record(measurement(1, height: 3_200, y: -2_800)))
        XCTAssertTrue(tracker.following)
        XCTAssertFalse(tracker.offersJump)

        XCTAssertFalse(tracker.record(measurement(2, height: 3_220, y: -2_600)))
        XCTAssertFalse(tracker.following)
        XCTAssertTrue(tracker.offersJump)
        XCTAssertFalse(tracker.record(measurement(3, height: 3_300, y: -2_600)))
        XCTAssertTrue(tracker.offersJump)

        tracker.jump()
        XCTAssertFalse(tracker.record(measurement(3, height: 3_300, y: -2_900)))
        XCTAssertFalse(tracker.offersJump)
        XCTAssertTrue(tracker.record(measurement(4, height: 3_440, y: -2_900)))
        XCTAssertFalse(tracker.record(measurement(4, height: 3_440, y: -3_040)))

        tracker.hold()
        XCTAssertFalse(tracker.record(measurement(5, height: 3_500, y: -3_040)))
        XCTAssertTrue(tracker.offersJump)
        let next = ChatTranscriptScope(host: "fixture", conversation: "chat-2")
        XCTAssertTrue(tracker.record(measurement(5, height: 4_500, y: 0, scope: next)))
        XCTAssertTrue(tracker.following)
    }

    @MainActor
    func testViewportTracksTheNativeClipViewDuringRevisions() async throws {
        let fixture = TranscriptRowsFixture()
        let hosting = NSHostingView(rootView: TranscriptFixtureView(fixture: fixture))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 340),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }

        try await waitForLayout(hosting) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting), let document = scroll.documentView else { return false }
            return document.bounds.height >= 4_000 && document.bounds.maxY - scroll.documentVisibleRect.maxY <= 2
        }
        let scroll = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertTrue(document.isFlipped)
        let initialHeight = document.bounds.height
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 220))
        scroll.reflectScrolledClipView(scroll.contentView)
        // Let any deferred viewport work settle before delivery of a revision.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(scroll.documentVisibleRect.minY, 220, accuracy: 2)

        fixture.count += 6
        try await waitForLayout(hosting) { document.bounds.height >= initialHeight + 200 }
        XCTAssertEqual(scroll.documentVisibleRect.minY, 220, accuracy: 2)

        let priorHeight = document.bounds.height
        scroll.contentView.scroll(to: NSPoint(x: 0, y: priorHeight - scroll.contentView.bounds.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(100))

        fixture.count += 8
        try await waitForLayout(hosting) {
            document.bounds.height >= priorHeight + 280 && document.bounds.maxY - scroll.documentVisibleRect.maxY <= 2
        }

        fixture.request = TranscriptRowsFixture.question
        try await waitForLayout(hosting) {
            fixture.revealed == TranscriptRowsFixture.question && (300...1_000).contains(scroll.documentVisibleRect.minY)
        }
        let requestOffset = scroll.documentVisibleRect.minY
        fixture.count += 4
        try await waitForLayout(hosting) { document.bounds.height >= priorHeight + 440 }
        XCTAssertEqual(scroll.documentVisibleRect.minY, requestOffset, accuracy: 2)
    }

    @MainActor
    func testLongMixedTranscriptKeepsOffscreenMessagesLazy() async throws {
        let items = (0..<180).flatMap { turn -> [ItemInfo] in
            let findings = """
                ### Findings for turn \(turn)

                \(String(repeating: "The **layout** result includes prose and an [example](https://example.com). ", count: (turn % 7) + 2))

                - [x] Build the app
                - [ ] Run the fixture

                ```swift
                \(String(repeating: "let measurements = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]\n", count: (turn % 5) + 1))```

                | Item | Status |
                | --- | --- |
                | Desktop | Ready |
                | Tests | Pending |
                """
            return [
                item("ask-\(turn)", .user, [.text(text: "Check transcript turn \(turn).")]),
                call("tool-a-\(turn)", output: "Build complete"),
                call("tool-b-\(turn)", output: "Fixture complete"),
                item("reply-\(turn)", .assistant, [.text(text: findings)])
            ]
        }
        let fixture = MixedTranscriptFixture(entries: ChatTimeline.project(items + [
            item("latest", .assistant, [.text(text: "Latest response")])
        ]))
        let hosting = NSHostingView(rootView: MixedTranscriptFixtureView(fixture: fixture))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 340),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }

        try await waitForLayout(hosting) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting), let document = scroll.documentView else { return false }
            return document.bounds.maxY - scroll.documentVisibleRect.maxY <= 2 &&
                fixture.appeared.contains(.message("latest"))
        }
        XCTAssertNil(nativeView(NSTextField.self, in: hosting) { $0.isSelectable })
        XCTAssertNil(nativeView(NSTextView.self, in: hosting))
        XCTAssertLessThan(fixture.appeared.count, fixture.entries.count / 4)
        XCTAssertFalse(fixture.appeared.contains(.message("reply-90")))

        let scroll = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        for _ in 0..<2 {
            let offset = scroll.documentVisibleRect.minY
            scroll.contentView.scroll(to: NSPoint(x: 0, y: offset - 320))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await waitForLayout(hosting) { scroll.documentVisibleRect.minY <= offset - 100 }
        }
        let readingOffset = scroll.documentVisibleRect.minY
        fixture.entries.append(.message(item("new", .assistant, [.text(text: "New response")])))
        try await Task.sleep(for: .milliseconds(100))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.documentVisibleRect.minY, readingOffset, accuracy: 2)
    }

    func testToolDetailsKeepExactUnicodeWhenChunked() {
        let source = "first\r\n" + String(repeating: "👨‍💻", count: 1_701) + "\nlast\n"
        let chunks = chatToolLiteralChunks(source)
        XCTAssertEqual(chunks.joined(), source)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 1_024 })
        XCTAssertEqual(chunks.first, "first\r\n")
    }

    @MainActor
    func testToolDetailsShowsLongOutputFirstAndKeepsTheInputSelectionDuringUpdates() async throws {
        let inputStart = "INPUT [literal] **text** 🧪"
        let outputStart = "OUTPUT [literal] **result** 👩🏻‍💻"
        let arguments = inputStart + "\r\n" + String(repeating: "argument line\r\n", count: 360)
        let longLine = String(repeating: "x", count: 2 * 1_024 * 1_024)
        let inspection = ChatToolInspection(ChatToolCall(id: "fixture", tool: ToolInfo(
            label: "Command", summary: "Inspect fixtures", name: "command", arguments: arguments,
            output: outputStart + "\r\n" + longLine, complete: true, failed: false, computer: false
        )))
        let hosting = NSHostingView(rootView: ChatToolDetails(inspection: inspection))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 390),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }

        func showsLiteral(_ prefix: String) -> Bool {
            nativeView(NSTextField.self, in: hosting) { $0.isSelectable && $0.stringValue.hasPrefix(prefix) } != nil
        }

        try await waitForLayout(hosting) { showsLiteral(outputStart) }
        XCTAssertFalse(showsLiteral(inputStart))
        let picker = try XCTUnwrap(nativeView(NSSegmentedControl.self, in: hosting))
        XCTAssertEqual(picker.selectedSegment, 1)
        XCTAssertEqual(picker.label(forSegment: 1), tr("tool_output"))

        picker.selectedSegment = 0
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        try await waitForLayout(hosting) { showsLiteral(inputStart) }
        XCTAssertFalse(showsLiteral(outputStart))
        let inputScroll = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        inputScroll.contentView.scroll(to: NSPoint(x: 0, y: 120))
        inputScroll.reflectScrolledClipView(inputScroll.contentView)

        let updatedOutput = "UPDATED [literal] **result** 👩🏻‍💻"
        inspection.tool.output = updatedOutput + "\r\n" + longLine + "\nlast"
        try await Task.sleep(for: .milliseconds(100))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(picker.selectedSegment, 0)
        XCTAssertTrue(nativeView(NSScrollView.self, in: hosting) === inputScroll)
        XCTAssertEqual(inputScroll.documentVisibleRect.minY, 120, accuracy: 2)

        picker.selectedSegment = 1
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        try await waitForLayout(hosting) { showsLiteral(updatedOutput) }
        XCTAssertFalse(showsLiteral(inputStart))
    }

    private func item(_ id: String, _ role: ItemRole, _ blocks: [BlockInfo]) -> ItemInfo {
        ItemInfo(id: id, role: role, blocks: blocks, intermediate: false, origin: nil)
    }

    private func tool(_ output: String = "") -> ToolInfo {
        ToolInfo(label: "Command", summary: "Inspect fixtures", name: "command", arguments: "Fixture input",
                 output: output, complete: !output.isEmpty, failed: false, computer: false)
    }

    private func call(_ id: String, output: String = "") -> ItemInfo {
        item(id, .tool, [.tool(tool: tool(output))])
    }

    private func attachment(_ name: String, _ mime: String) -> AttachmentInfo {
        AttachmentInfo(id: name, name: name, mime: mime, size: 60, generatedImage: false)
    }

    private func delta(
        _ revision: UInt64, reset: Bool = false, at: UInt64 = 0, removing: UInt64 = 0, items: [ItemInfo]
    ) -> ConversationDeltaInfo {
        ConversationDeltaInfo(context: "fixture", revision: revision, reset: reset,
                              edits: [ConversationEditInfo(at: at, remove: removing, items: items)])
    }

    @MainActor
    private func nativeView<Native: NSView>(
        _ type: Native.Type, in view: NSView, matching: @escaping (Native) -> Bool = { _ in true }
    ) -> Native? {
        if let view = view as? Native, matching(view) { return view }
        return view.subviews.lazy.compactMap { self.nativeView(type, in: $0, matching: matching) }.first
    }

    @MainActor
    private func waitForLayout(
        _ view: NSView, file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool
    ) async throws {
        for _ in 0..<100 {
            view.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("The hosted view did not reach the expected layout", file: file, line: line)
    }
}

private final class TranscriptRowsFixture: ObservableObject {
    static let question = ChatRequestTarget(destination: Destination(host: "fixture", agent: "agent", conversation: "scroll"),
                                            request: "question")
    @Published var count = 100
    @Published var request: ChatRequestTarget?
    var revealed: ChatRequestTarget?
}

private struct TranscriptFixtureView: View {
    @ObservedObject var fixture: TranscriptRowsFixture

    var body: some View {
        ChatTranscriptViewport(scope: ChatTranscriptScope(host: "fixture", conversation: "scroll"),
                               revision: UInt64(fixture.count), request: fixture.request,
                               didScrollToRequest: { fixture.revealed = $0 }) { _ in
            ForEach(0..<fixture.count, id: \.self) { index in
                Text("Message \(index)")
                    .frame(maxWidth: .infinity, alignment: .leading).frame(height: 28)
                    .id(index == 24 ? AnyHashable(TranscriptRowsFixture.question) : AnyHashable(index))
            }
        }
    }
}

@MainActor
private final class MixedTranscriptFixture: ObservableObject {
    @Published var entries: [ChatEntry] { didSet { revision &+= 1 } }
    private(set) var revision: UInt64 = 0
    var appeared: Set<ChatEntry.ID> = []

    init(entries: [ChatEntry]) { self.entries = entries }
}

private struct MixedTranscriptFixtureView: View {
    @ObservedObject var fixture: MixedTranscriptFixture
    @State private var model = ClientModel()

    var body: some View {
        ChatTranscriptViewport(scope: ChatTranscriptScope(host: "fixture", conversation: "mixed"),
                               revision: fixture.revision) { hold in
            ForEach(fixture.entries) { entry in
                ChatEntryRow(model: model, entry: entry, inspect: hold)
                    .onAppear { fixture.appeared.insert(entry.id) }
            }
        }
    }
}
