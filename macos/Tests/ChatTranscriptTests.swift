import SwiftUI
import XCTest
@testable import Kite

final class ChatTranscriptTests: XCTestCase {
    func testRepeatedDeltaAndLateAnswerEchoKeepOneAnswerBeforeProgress() {
        let reply = BlockInfo.questionReply(reply: QuestionReplyInfo(id: "budget", question: "Budget?", answer: "USD 1"))
        let progress = item("progress", .assistant, [.text(text: "Checking")])
        let followUp = item("next", .user, [.text(text: "Check other models")])
        var timeline = ChatTimeline()
        XCTAssertTrue(timeline.apply(delta(1, reset: true, items: [call("ask")])))
        let append = delta(2, at: 1, items: [item("local-answer", .user, [reply]), progress])
        XCTAssertTrue(timeline.apply(append))
        let version = timeline.version
        XCTAssertTrue(timeline.apply(append))
        XCTAssertEqual(timeline.version, version)
        let echo = item("echo", .user, [reply])
        let update = ConversationDeltaInfo(context: "fixture", revision: 4, reset: false, edits: [
            ConversationEditInfo(at: 3, remove: 0, items: [followUp]),
            ConversationEditInfo(at: 1, remove: 1, items: [echo])
        ])
        XCTAssertTrue(timeline.apply(update))
        XCTAssertEqual(timeline.entries, ChatTimeline.project([call("ask"), echo, progress, followUp]))
    }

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

        let live = try XCTUnwrap(ChatMarkdownDocument(
            source: "**准备好",
            streaming: true,
            authoritativeSource: "**准备好** 下一步"
        ).blocks.first?.text)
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

    func testReplySectionsKeepLeadingBlocksAndTheirMarkdownDuringStreaming() throws {
        let prefix = """
        附件是 [现场记录](kite-attachment:0)。

        ## 检查结果

        - 已完成构建
        - 已查看 [日志](https://example.com)

        > ### 引用的小标题
        > 这条说明仍在引用里。

        ```sh
        # Keep this code line with the rest of the fence.
        echo ready
        ```

        | 场景 | 结果 |
        | --- | --- |
        | 界面 | 通过 |
        """
        let partial = ChatMarkdownDocument(source: prefix + "\n\n## 下一步\n\n**正在", streaming: true,
                                           allowsAttachmentLinks: true)
        let complete = ChatMarkdownDocument(source: prefix + "\n\n## 下一步\n\n**正在检查**首屏显示。\n\n### 复查",
                                            allowsAttachmentLinks: true)

        let completedSections = complete.sections
        XCTAssertEqual(completedSections.count, 4)
        XCTAssertEqual(partial.sections.map(\.id), Array(completedSections.prefix(3).map(\.id)))
        XCTAssertEqual(completedSections.flatMap(\.blocks).map(\.id), complete.blocks.map(\.id))

        let first = try XCTUnwrap(completedSections.first?.blocks.first)
        XCTAssertEqual(first.text.runs.compactMap(\.link).first?.absoluteString, "kite-attachment:0")
        let results = try XCTUnwrap(completedSections.dropFirst().first?.blocks)
        XCTAssertEqual(results.map(\.kind), [
            .header(level: 2), .unorderedList, .blockQuote, .codeBlock(languageHint: "sh"),
            .table(columns: [.init(alignment: .left), .init(alignment: .left)])
        ])
        XCTAssertEqual(partial.sections.dropFirst().first?.blocks.map(\.id), results.map(\.id))
        XCTAssertTrue(complete.selectionText.contains("# Keep this code line with the rest of the fence.\necho ready"))
        XCTAssertTrue(complete.selectionText.contains("场景\t结果\n界面\t通过"))
    }

    @MainActor
    func testLongHeadinglessReplyKeepsWholeParagraphsAndGainsReadingRoom() throws {
        let paragraphs = (1...6).map { index in
            "第\(index)段。" + String(repeating: "这是一段需要连续阅读的说明，应该在可用的宽度内换行。", count: 3)
        }
        let source = paragraphs.joined(separator: "\n\n")
        let document = ChatMarkdownDocument(source: source)
        XCTAssertEqual(document.sections.count, 1)
        let blocks = try XCTUnwrap(document.sections.first?.blocks)
        XCTAssertEqual(blocks.map { String($0.text.characters) }, paragraphs)
        XCTAssertEqual(document.selectionText, source)

        func proseHeight(expandedSpacing: Bool) -> CGFloat {
            NSHostingView(rootView: ChatMarkdown(source: source, expandedSpacing: expandedSpacing)
                .frame(width: 358)).fittingSize.height
        }
        XCTAssertGreaterThan(proseHeight(expandedSpacing: true), proseHeight(expandedSpacing: false))

        let model = ClientModel()
        let longParagraph = paragraphs.joined()
        func rowHeight(role: ItemRole) -> CGFloat {
            let reply = item("width-fixture", role, [.text(text: longParagraph)])
            return NSHostingView(rootView: MessageRow(model: model, message: reply)
                .frame(width: 388)).fittingSize.height
        }
        XCTAssertLessThan(rowHeight(role: .assistant), rowHeight(role: .user))
    }

    @MainActor
    func testStreamingPhaseFlipsKeepMarkdownEqualAndAssistantWidthMonotonic() {
        let completed = "## 诊断结论\n\n已经定位到 **滚动校准** 与状态轮询导致的布局抖动。"
        XCTAssertEqual(
            ChatMarkdown(source: completed, streaming: true),
            ChatMarkdown(source: completed, streaming: false),
            "Completed Markdown must remain equal when responsePhase leaves .responding"
        )
        XCTAssertNotEqual(
            ChatMarkdown(source: "**正在输出未闭合加粗", streaming: true, authoritativeCopySource: "**正在输出未闭合加粗**\n"),
            ChatMarkdown(source: "**正在输出未闭合加粗", streaming: false, authoritativeCopySource: "**正在输出未闭合加粗**\n")
        )

        let model = ClientModel()
        let shortText = String(repeating: "短句测试内容。", count: 8)
        let longText = String(repeating: "短句测试内容。", count: 60)
        let shortHeight = NSHostingView(rootView: MessageRow(
            model: model,
            message: item("short", .assistant, [.text(text: shortText)]),
            streaming: true
        ).frame(width: 480)).fittingSize.height
        let longHeight = NSHostingView(rootView: MessageRow(
            model: model,
            message: item("long", .assistant, [.text(text: longText)]),
            streaming: true
        ).frame(width: 480)).fittingSize.height
        XCTAssertGreaterThan(longHeight, shortHeight)
    }

    @MainActor
    func testMarkdownDocumentCacheReusesParsedBlocksAndTableColumnWidths() throws {
        let source = """
        ## Table Check

        [Attachment](kite-attachment://sample-1)

        | Column A | Column B |
        | :--- | ---: |
        | Alpha | Beta value |
        """
        let first = ChatMarkdownDocument.cached(effectiveSource: source, rawDisplaySource: source, allowsAttachmentLinks: false)
        let second = ChatMarkdownDocument.cached(effectiveSource: source, rawDisplaySource: source, allowsAttachmentLinks: false)
        XCTAssertEqual(first.blocks.count, second.blocks.count)
        XCTAssertEqual(first.sections.count, second.sections.count)
        let tableBlock = try XCTUnwrap(first.blocks.first {
            if case .table = $0.kind { return true }
            return false
        })
        XCTAssertEqual(tableBlock.tableColumnWidths.count, 2)
        XCTAssertTrue(tableBlock.tableColumnWidths.allSatisfy { $0 >= 48 })

        let withAttachments = ChatMarkdownDocument.cached(effectiveSource: source, rawDisplaySource: source, allowsAttachmentLinks: true)
        let noAttachmentLinks = first.blocks.flatMap { block in block.text.runs.compactMap(\.link) }
        let attachmentLinks = withAttachments.blocks.flatMap { block in block.text.runs.compactMap(\.link) }
        XCTAssertTrue(noAttachmentLinks.isEmpty)
        XCTAssertEqual(attachmentLinks.map(\.scheme), ["kite-attachment"])
    }

    @MainActor
    func testLongChineseReplyAtChatWindowWidth() async throws {
        let reply = """
        可以把长回复按内容组织。先把判断放在开头，读者再按标题找依据和后续动作。

        ## 展示调整

        长回复会使用侧栏里更多的可用宽度，正文在可用空间内自然换行。

        - 标题前留出更清楚的间距，回看历史时容易找到对应的小节。
        - 代码、表格和列表保持完整，正文可以一次复制。

        ## 验收结果

        | 场景 | 实际表现 |
        | --- | --- |
        | 长回复 | 标题和段落便于扫读 |
        | 流式补全 | 已输出的小节可以继续阅读 |
        | 查看附件 | 按对话中的顺序打开 |

        ## 下一步

        在窄窗口里再检查一遍链接和横向滚动的表格。
        """
        let fixture = MixedTranscriptFixture(entries: ChatTimeline.project([
            item("ask", .user, [.text(text: "聊天窗口里的长回复可以分段吗？")]),
            item("acknowledge", .assistant, [.text(text: "可以。我先看一下现在的布局。")]),
            item("reply", .assistant, [.text(text: reply)])
        ]))
        let hosting = NSHostingView(rootView: MixedTranscriptFixtureView(fixture: fixture)
            .background(Color(nsColor: .textBackgroundColor)).preferredColorScheme(.dark))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }

        try await waitForLayout(hosting) { fixture.appeared.contains(.message("reply")) }
        let scroll = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertEqual(hosting.bounds.width, 420, accuracy: 1)
        XCTAssertLessThanOrEqual(document.bounds.height, scroll.contentView.bounds.height + 2)

        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "long-chinese-reply-420pt"
        attachment.lifetime = .keepAlways
        add(attachment)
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

        let hosting = NSHostingView(rootView: ChatTextSelectionView(text: text))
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

    func testLiveScrollAndNonLiveScrollbarDragUpdateFollowState() {
        let scope = ChatTranscriptScope(host: "fixture", conversation: "chat-1")
        let tracker = ChatTailTracker()
        tracker.reset(scope: scope)
        tracker.syncGeometry(offset: 2_800, contentHeight: 3_200, viewportHeight: 400)
        XCTAssertTrue(tracker.following)
        XCTAssertFalse(tracker.offersJump)

        // Live scroll upward detaches immediately, even on a 1pt delta.
        tracker.beginLiveScroll(offset: 2_800, contentHeight: 3_200, viewportHeight: 400)
        tracker.didLiveScroll(offset: 2_799, contentHeight: 3_200, viewportHeight: 400)
        XCTAssertFalse(tracker.following)
        XCTAssertFalse(tracker.endLiveScroll(offset: 2_600, contentHeight: 3_200, viewportHeight: 400))
        XCTAssertTrue(tracker.offersJump)

        // Streaming growth while detached keeps following disabled.
        tracker.syncGeometry(offset: 2_600, contentHeight: 3_300, viewportHeight: 400)
        XCTAssertFalse(tracker.following)
        XCTAssertTrue(tracker.offersJump)

        // Jump restores follow.
        tracker.jump()
        tracker.syncGeometry(offset: 2_900, contentHeight: 3_300, viewportHeight: 400)
        XCTAssertTrue(tracker.following)
        XCTAssertFalse(tracker.offersJump)

        // Non-live scrollbar drag up detaches even when contentHeight grows at the same time.
        tracker.didNonLiveBoundsChange(offset: 2_200, contentHeight: 3_750, viewportHeight: 400)
        XCTAssertFalse(tracker.following)
        XCTAssertTrue(tracker.offersJump)

        // Dragging scrollbar back to the bottom resumes follow.
        tracker.didNonLiveBoundsChange(offset: 3_350, contentHeight: 3_750, viewportHeight: 400)
        XCTAssertTrue(tracker.following)
        XCTAssertFalse(tracker.offersJump)

        // Explicit hold detaches; switching scopes resets to following.
        tracker.hold()
        tracker.syncGeometry(offset: 3_200, contentHeight: 3_750, viewportHeight: 400)
        XCTAssertFalse(tracker.following)
        XCTAssertTrue(tracker.offersJump)
        tracker.reset(scope: ChatTranscriptScope(host: "fixture", conversation: "chat-2"))
        XCTAssertTrue(tracker.following)
    }

    func testRubberBandOverscrollAndLayoutClampingPreserveFollowIntent() {
        let tracker = ChatTailTracker()
        tracker.reset(scope: ChatTranscriptScope(host: "fixture", conversation: "rubber-band"))
        tracker.syncGeometry(offset: 2_800, contentHeight: 3_200, viewportHeight: 400)

        // Rubber-banding past the bottom and rebounding back to maxOffset must stay following.
        tracker.beginLiveScroll(offset: 2_800, contentHeight: 3_200, viewportHeight: 400)
        tracker.didLiveScroll(offset: 2_828, contentHeight: 3_200, viewportHeight: 400)
        tracker.didLiveScroll(offset: 2_808, contentHeight: 3_200, viewportHeight: 400)
        tracker.didLiveScroll(offset: 2_800, contentHeight: 3_200, viewportHeight: 400)
        XCTAssertTrue(tracker.following)
        XCTAssertTrue(tracker.endLiveScroll(offset: 2_800, contentHeight: 3_280, viewportHeight: 400))

        // Shrinking content clamping a detached viewport to the new bottom must not resume follow.
        tracker.hold()
        tracker.syncGeometry(offset: 2_760, contentHeight: 3_280, viewportHeight: 400)
        tracker.didNonLiveBoundsChange(offset: 2_630, contentHeight: 3_030, viewportHeight: 400)
        XCTAssertFalse(tracker.following)
    }

    @MainActor
    func testViewportTracksTheNativeClipViewDuringRevisions() async throws {
        let fixture = TranscriptRowsFixture()
        let hosting = NSHostingView(rootView: TranscriptFixtureView(fixture: fixture))
        hosting.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 340),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }

        func initialGeometry() -> String {
            nativeView(NSScrollView.self, in: hosting).map { transcriptGeometry(in: $0) } ?? "No scroll view in \(hosting.bounds)"
        }
        try await waitForLayout(hosting, describing: "Expected the initial transcript to show the latest rows. \(initialGeometry())") {
            guard let scroll = nativeView(NSScrollView.self, in: hosting), let document = scroll.documentView else { return false }
            return document.bounds.height >= 4_000 && transcriptAtLatest(scroll)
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
        let nearLatest = priorHeight - scroll.contentView.bounds.height - 24
        scroll.contentView.scroll(to: NSPoint(x: 0, y: nearLatest))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitForLayout(hosting, describing: "Expected to approach the footer before the wheel return. \(transcriptGeometry(in: scroll))") {
            guard let footer = transcriptFooterBottom(in: scroll) else { return false }
            return footer > scroll.documentVisibleRect.maxY + 2
        }
        let footer = try XCTUnwrap(transcriptFooterBottom(in: scroll))
        let distance = Int32((footer - scroll.documentVisibleRect.maxY).rounded())
        try scrollTranscript(scroll, .began)
        try scrollTranscript(scroll, .changed, vertical: -distance)
        try await waitForLayout(hosting, describing: "Expected the wheel to return to the footer. \(transcriptGeometry(in: scroll))") {
            transcriptAtLatest(scroll)
        }
        try scrollTranscript(scroll, .ended)

        fixture.count += 8
        try await waitForLayout(hosting) {
            document.bounds.height >= priorHeight + 280 && transcriptAtLatest(scroll)
        }

        func questionBottomInViewport() -> CGFloat? {
            let probe = nativeView(NSView.self, in: document) { $0.identifier == TranscriptRowsFixture.questionProbe }
            return probe.map { $0.convert($0.bounds, to: document).maxY - scroll.documentVisibleRect.minY }
        }

        fixture.request = TranscriptRowsFixture.question
        let questionLayout = "Expected the requested question to align with the bottom of the viewport"
        try await waitForLayout(hosting, describing: questionLayout) {
            guard fixture.revealed == TranscriptRowsFixture.question,
                  let questionBottom = questionBottomInViewport() else { return false }
            return abs(questionBottom - scroll.documentVisibleRect.height) <= 2
        }
        let questionBottom = try XCTUnwrap(questionBottomInViewport())
        fixture.count += 4
        try await waitForLayout(hosting) { document.bounds.height >= priorHeight + 440 }
        XCTAssertEqual(try XCTUnwrap(questionBottomInViewport()), questionBottom, accuracy: 2)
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
        let (hosting, window) = presentTranscriptFixture(MixedTranscriptFixtureView(fixture: fixture))
        defer { window.close() }

        func initialGeometry() -> String {
            let geometry = nativeView(NSScrollView.self, in: hosting).map { transcriptGeometry(in: $0) } ?? "No scroll view in \(hosting.bounds)"
            return "\(geometry), latest appeared \(fixture.appeared.contains(.message("latest"))), rows appeared \(fixture.appeared.count)"
        }
        let latestLayout = "Expected the latest mixed transcript row to be visible at the bottom"
        try await waitForLayout(hosting, describing: "\(latestLayout). \(initialGeometry())") {
            guard let scroll = nativeView(NSScrollView.self, in: hosting), let document = scroll.documentView else { return false }
            let latest = nativeView(NSView.self, in: document) { $0.identifier == MixedTranscriptFixture.latestProbe }
            guard let latest else { return false }
            let visible = scroll.documentVisibleRect
            return transcriptAtLatest(scroll) &&
                fixture.appeared.contains(.message("latest")) && visible.intersects(latest.convert(latest.bounds, to: document))
        }
        XCTAssertNil(nativeView(NSTextField.self, in: hosting) { $0.isSelectable })
        XCTAssertNil(nativeView(NSTextView.self, in: hosting))
        XCTAssertLessThan(fixture.appeared.count, fixture.entries.count / 4)
        XCTAssertFalse(fixture.appeared.contains(.message("reply-90")))

        let scroll = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let document = try XCTUnwrap(scroll.documentView)
        func latestRowInViewport() -> CGRect? {
            let probe = nativeView(NSView.self, in: document) { $0.identifier == MixedTranscriptFixture.latestProbe }
            let visible = scroll.documentVisibleRect
            return probe.map { $0.convert($0.bounds, to: document).offsetBy(dx: -visible.minX, dy: -visible.minY) }
        }
        let originalRow = try XCTUnwrap(latestRowInViewport())
        try scrollTranscript(scroll, .began)
        try scrollTranscript(scroll, .changed, vertical: 44)
        let readingLayout = "Expected the wheel to move the visible row down in the viewport"
        try await waitForLayout(hosting, describing: "\(readingLayout). Row \(String(describing: latestRowInViewport())). \(transcriptGeometry(in: scroll))") {
            guard let row = latestRowInViewport() else { return false }
            return row.minY > originalRow.minY + 2 && row.minY < scroll.documentVisibleRect.height && !transcriptAtLatest(scroll)
        }
        try scrollTranscript(scroll, .ended)
        let readingY = try XCTUnwrap(latestRowInViewport()).minY
        fixture.entries.append(.message(item("new", .assistant, [.text(text: "New response")])))
        try await waitForLayout(hosting, describing: "Expected the mixed transcript to receive the appended reply") {
            fixture.displayedRevision == fixture.revision
        }
        try await Task.sleep(for: .milliseconds(100))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(try XCTUnwrap(latestRowInViewport()).minY, readingY, accuracy: 2)
        XCTAssertFalse(transcriptAtLatest(scroll))
    }

    @MainActor
    func testMixedTranscriptRendersAnsweredQuestionsWithoutNativeSelectionOverlays() async throws {
        let firstAnswer = "Keep the 🧪 fixture open."
        let secondAnswer = "Use the existing setting.\nVerify it after the update."
        let failure = "The fixture could not complete the check."
        let fixture = MixedTranscriptFixture(entries: ChatTimeline.project([
            item("start", .user, [.text(text: "Check the current setup.")]),
            call("inspect", output: "Inspection complete"),
            item("first-answer", .user, [.questionReply(reply: QuestionReplyInfo(
                id: "first", question: "Can the fixture stay open?", answer: firstAnswer
            ))]),
            call("check", output: "Check complete"),
            item("second-answer", .user, [.questionReply(reply: QuestionReplyInfo(
                id: "second", question: "Which setting should I use?", answer: secondAnswer
            ))]),
            item("failure", .error, [.text(text: failure)]),
            item("latest", .assistant, [.text(text: "I can continue after the check.")])
        ]))
        let hosting = NSHostingView(rootView: MixedTranscriptFixtureView(fixture: fixture))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 650),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }

        try await waitForLayout(hosting) {
            fixture.appeared.isSuperset(of: [.message("first-answer"), .message("second-answer"),
                                            .message("failure"), .message("latest")])
        }
        let selectableText = [firstAnswer, secondAnswer, failure].filter { text in
            nativeView(NSTextField.self, in: hosting) { $0.isSelectable && $0.stringValue == text } != nil
        }
        XCTAssertEqual(selectableText, [])
        XCTAssertNil(nativeView(NSTextView.self, in: hosting))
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
        let inspection = ToolDetailFixture(tool: ToolInfo(
            kind: .run, intent: "Inspect fixtures", target: nil, detail: nil,
            phase: .completed, waitsFor: nil, hidden: false, name: "command", arguments: arguments,
            output: outputStart + "\r\n" + longLine, complete: true, failed: false, computer: false
        ))
        let hosting = NSHostingView(rootView: ChatToolDetails { inspection.tool })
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

    @MainActor
    func testToolDetailsLoadsOnlyActiveTabAndPreservesLoadedInputAcrossCompletion() async throws {
        let inputId = String(repeating: "1", count: 32)
        let outputId = String(repeating: "2", count: 32)
        var requests: [String] = []
        var failOutputOnce = true
        let inspection = ToolDetailFixture(tool: ToolInfo(
            kind: .run, intent: "Inspect fixtures", target: nil, detail: nil,
            phase: .running, waitsFor: nil, hidden: false, name: "command", arguments: "{\"cmd\":\"preview\"}",
            output: "", complete: false, failed: false, computer: false,
            argumentsFileId: inputId, outputFileId: nil
        ))
        let (hosting, window) = presentTranscriptFixture(ChatToolDetails(loadText: { id in
            requests.append(id)
            if id == outputId && failOutputOnce {
                failOutputOnce = false
                throw NSError(domain: "KiteTest", code: 1)
            }
            return id == inputId ? "FULL INPUT BODY" : "FULL OUTPUT BODY"
        }) { inspection.tool })
        defer { window.orderOut(nil); window.contentViewController = nil }

        func showsLiteral(_ text: String) -> Bool {
            nativeView(NSTextField.self, in: hosting) { $0.isSelectable && $0.stringValue.contains(text) } != nil
        }

        // Running tool starts on Output tab with no outputFileId yet: must not eagerly fetch argumentsFileId.
        try await Task.sleep(for: .milliseconds(80))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(requests, [])

        // Switching to Input fetches only argumentsFileId.
        let picker = try XCTUnwrap(nativeView(NSSegmentedControl.self, in: hosting))
        picker.selectedSegment = 0
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        try await waitForLayout(hosting) { showsLiteral("FULL INPUT BODY") }
        XCTAssertEqual(requests, [inputId])

        // Completing the tool adds outputFileId while user remains on Input: must NOT re-download argumentsFileId.
        inspection.tool.complete = true
        inspection.tool.phase = .completed
        inspection.tool.outputFileId = outputId
        try await Task.sleep(for: .milliseconds(80))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(requests, [inputId])
        XCTAssertTrue(showsLiteral("FULL INPUT BODY"))

        func retryButton() -> NSButton? {
            nativeView(NSButton.self, in: hosting) {
                $0.accessibilityIdentifier() == "tool-detail-retry" && $0.isEnabled
            }
        }

        // Switching to Output fetches outputFileId; first failure offers Retry without losing cached Input.
        picker.selectedSegment = 1
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        try await waitForLayout(hosting, describing: "output request (requests=\(requests))") {
            requests == [inputId, outputId]
        }
        try await waitForLayout(hosting, describing: "retry button (requests=\(requests))") {
            retryButton() != nil
        }

        // Clicking Retry fetches outputFileId again and displays the result; switching back to Input uses cached text.
        try XCTUnwrap(retryButton()).performClick(nil)
        try await waitForLayout(hosting) { showsLiteral("FULL OUTPUT BODY") }
        XCTAssertEqual(requests, [inputId, outputId, outputId])

        picker.selectedSegment = 0
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        try await waitForLayout(hosting) { showsLiteral("FULL INPUT BODY") }
        XCTAssertEqual(requests, [inputId, outputId, outputId])
    }

    private func item(_ id: String, _ role: ItemRole, _ blocks: [BlockInfo]) -> ItemInfo {
        ItemInfo(id: id, role: role, blocks: blocks, intermediate: false, origin: nil)
    }

    private func tool(_ output: String = "") -> ToolInfo {
        ToolInfo(kind: .run, intent: "Inspect fixtures", target: nil, detail: nil,
                 phase: output.isEmpty ? .running : .completed, waitsFor: nil, hidden: false,
                 name: "command", arguments: "Fixture input",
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
}

@Observable
private final class ToolDetailFixture {
    var tool: ToolInfo

    init(tool: ToolInfo) { self.tool = tool }
}

@MainActor
func nativeView<Native: NSView>(
    _ type: Native.Type, in view: NSView, matching: @escaping (Native) -> Bool = { _ in true }
) -> Native? {
    if let view = view as? Native, matching(view) { return view }
    return view.subviews.lazy.compactMap { nativeView(type, in: $0, matching: matching) }.first
}

@MainActor
func transcriptFooterBottom(in scroll: NSScrollView) -> CGFloat? {
    guard let document = scroll.documentView, let footer = nativeView(ChatTranscriptFooterView.self, in: document),
          !footer.bounds.isEmpty else { return nil }
    return footer.convert(footer.bounds, to: document).maxY
}

@MainActor
func transcriptAtLatest(_ scroll: NSScrollView) -> Bool {
    guard let footerBottom = transcriptFooterBottom(in: scroll) else { return false }
    return abs(footerBottom - scroll.documentVisibleRect.maxY) <= 2
}

@MainActor
func transcriptGeometry(in scroll: NSScrollView) -> String {
    let document = scroll.documentView?.bounds
    let footer = transcriptFooterBottom(in: scroll)
    let window = scroll.window
    return "Document \(String(describing: document)), visible rect \(scroll.documentVisibleRect), footer \(String(describing: footer)), window visible \(window?.isVisible == true), key \(window?.isKeyWindow == true), app active \(NSApp.isActive)"
}

@MainActor
func scrollTranscript(_ scroll: NSScrollView, _ phase: CGScrollPhase, vertical: Int32 = 0, horizontal: Int32 = 0) throws {
    let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                      wheel1: vertical, wheel2: horizontal, wheel3: 0))
    if let window = scroll.window, let primaryScreen = NSScreen.screens.first {
        let center = NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY)
        let location = window.convertPoint(toScreen: scroll.convert(center, to: nil))
        wheel.location = CGPoint(x: location.x, y: primaryScreen.frame.maxY - location.y)
    }
    wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
    scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
}

@MainActor
func waitForLayout(
    _ view: NSView, describing failure: @autoclosure () -> String = "The hosted view did not reach the expected layout",
    every interval: Duration = .milliseconds(20), file: StaticString = #filePath, line: UInt = #line,
    until condition: () -> Bool
) async throws {
    for _ in 0..<100 {
        view.layoutSubtreeIfNeeded()
        if condition() { return }
        try await Task.sleep(for: interval)
    }
    view.layoutSubtreeIfNeeded()
    _ = try XCTUnwrap(condition() ? () : nil, failure(), file: file, line: line)
}

@MainActor
func presentTranscriptFixture<Content: View>(_ content: Content) -> (NSView, NSWindow) {
    let app = NSApplication.shared
    let hosting = NSHostingController(rootView: content.preferredColorScheme(.dark))
    hosting.sizingOptions = []
    let size = NSSize(width: 420, height: 340)
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    window.tabbingMode = .disallowed
    window.collectionBehavior.insert(.moveToActiveSpace)
    window.contentViewController = hosting
    window.setContentSize(size)
    window.center()
    window.makeKeyAndOrderFront(nil)
    if !app.isActive { app.activate(ignoringOtherApps: true) }
    return (hosting.view, window)
}

struct TranscriptLayoutProbe: NSViewRepresentable {
    let identifier: NSUserInterfaceItemIdentifier

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.identifier = identifier
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

private final class TranscriptRowsFixture: ObservableObject {
    static let question = ChatRequestTarget(destination: Destination(host: "fixture", agent: "agent", conversation: "scroll"),
                                            request: "question")
    static let questionProbe = NSUserInterfaceItemIdentifier("transcript-question-fixture")
    @Published var count = 100
    @Published var request: ChatRequestTarget?
    var revealed: ChatRequestTarget?
}

private struct TranscriptFixtureView: View {
    @ObservedObject var fixture: TranscriptRowsFixture

    private struct Row: Identifiable, Equatable {
        enum ID: Hashable {
            case index(Int)
            case request(ChatRequestTarget)
        }

        let index: Int
        var id: ID { index == 24 ? .request(TranscriptRowsFixture.question) : .index(index) }
    }

    var body: some View {
        let rows = (0..<fixture.count).map(Row.init(index:))
        ChatTranscriptViewport(
            scope: ChatTranscriptScope(host: "fixture", conversation: "scroll"),
            rows: rows,
            scrollToID: fixture.request.map { .request($0) },
            didScrollToID: { id in
                if case .request(let request) = id { fixture.revealed = request }
            }
        ) { row, _ in
            Text("Message \(row.index)")
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 28)
                .background {
                    if row.index == 24 { TranscriptLayoutProbe(identifier: TranscriptRowsFixture.questionProbe) }
                }
        }
    }
}

@MainActor
private final class MixedTranscriptFixture: ObservableObject {
    static let latestProbe = NSUserInterfaceItemIdentifier("mixed-transcript-latest-fixture")
    @Published var entries: [ChatEntry] { didSet { revision &+= 1 } }
    private(set) var revision: UInt64 = 0
    var displayedRevision: UInt64 = 0
    var appeared: Set<ChatEntry.ID> = []

    init(entries: [ChatEntry]) { self.entries = entries }
}

private struct MixedTranscriptFixtureView: View {
    @ObservedObject var fixture: MixedTranscriptFixture
    @State private var model = ClientModel()

    var body: some View {
        ChatTranscriptViewport(
            scope: ChatTranscriptScope(host: "fixture", conversation: "mixed"),
            rows: fixture.entries
        ) { entry, hold in
            ChatEntryRow(model: model, entry: entry, inspect: hold)
                .background {
                    if entry.id == .message("latest") { TranscriptLayoutProbe(identifier: MixedTranscriptFixture.latestProbe) }
                }
                .onAppear { fixture.appeared.insert(entry.id) }
        }
        .onChange(of: fixture.revision) { _, revision in fixture.displayedRevision = revision }
    }
}
