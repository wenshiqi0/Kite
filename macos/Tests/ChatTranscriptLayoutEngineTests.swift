import CoreGraphics
import XCTest
@testable import Kite

final class ChatTranscriptLayoutEngineTests: XCTestCase {
    // MARK: - ChatTimeline Incremental Head-Prepend Equivalence

    func testChatTimelineHeadPrependMatchesFullRebuildForMessagesAndToolBoundaryMerges() throws {
        // Case 1: Pure messages prepended before messages.
        try assertPrependEquivalence(
            initial: [
                item("m3", .user, [.text(text: "Question 3")]),
                item("m4", .assistant, [.text(text: "Answer 4")])
            ],
            prepends: [
                [
                    item("m1", .user, [.text(text: "Question 1")]),
                    item("m2", .assistant, [.text(text: "Answer 2")])
                ],
                [
                    item("m0", .user, [.text(text: "Question 0")])
                ]
            ]
        )

        // Case 2: Boundary tool-group merge preserves existing anchor identity across prepend.
        var timeline = ChatTimeline()
        var reference = ChatTimeline()
        let initial = [
            call("tool-c"),
            call("tool-d"),
            item("reply-1", .assistant, [.text(text: "After tools")])
        ]
        XCTAssertTrue(timeline.apply(delta(1, reset: true, items: initial)))
        XCTAssertTrue(reference.apply(delta(1, reset: true, items: initial)))

        let page1 = [
            item("ask-0", .user, [.text(text: "Earlier prompt")]),
            call("tool-a"),
            call("tool-b")
        ]
        XCTAssertTrue(timeline.apply(delta(2, at: 0, removing: 0, items: page1)))
        XCTAssertTrue(reference.apply(delta(2, reset: true, items: page1 + initial)))
        XCTAssertEqual(timeline.entries, reference.entries)
        XCTAssertEqual(timeline.entries.map(\.id), [.message("ask-0"), .work("tool-c"), .message("reply-1")])

        guard case .work(let merged) = timeline.entries[1] else {
            return XCTFail("Expected boundary tool runs to merge into a single ChatWorkGroup")
        }
        XCTAssertEqual(merged.anchor, "tool-c")
        XCTAssertEqual(merged.calls.map(\.id), ["tool-a", "tool-b", "tool-c", "tool-d"])

        // Verify rowByItem + rowIndexOffset allow in-place updates on both newly prepended and shifted items.
        XCTAssertTrue(timeline.apply(delta(3, at: 0, removing: 1, items: [
            item("ask-0", .user, [.text(text: "Updated earlier prompt")])
        ])))
        XCTAssertTrue(timeline.apply(delta(4, at: 1, removing: 1, items: [call("tool-a", output: "ok-a")])))
        XCTAssertTrue(timeline.apply(delta(5, at: 4, removing: 1, items: [call("tool-d", output: "ok-d")])))
        XCTAssertTrue(timeline.apply(delta(6, at: 5, removing: 1, items: [
            item("reply-1", .assistant, [.text(text: "Updated after tools")])
        ])))

        guard case .message(let updatedAsk) = timeline.entries[0],
              case .work(let updatedWork) = timeline.entries[1],
              case .message(let updatedReply) = timeline.entries[2] else {
            return XCTFail("Unexpected timeline structure after in-place replacements")
        }
        XCTAssertEqual(updatedAsk.chatText, "Updated earlier prompt")
        XCTAssertEqual(updatedWork.anchor, "tool-c")
        XCTAssertEqual(updatedWork.calls[0].tool.output, "ok-a")
        XCTAssertEqual(updatedWork.calls[3].tool.output, "ok-d")
        XCTAssertEqual(updatedReply.chatText, "Updated after tools")
    }

    func testChatTimelineConsecutivePrependsEmptyAndDuplicateFallbackMatchFullRebuild() throws {
        // Multi-page prepends with single-work-group initial state, empty splice, and tail append.
        var timeline = ChatTimeline()
        var reference = ChatTimeline()
        var allItems = [call("t-tail-1")]

        XCTAssertTrue(timeline.apply(delta(1, reset: true, items: allItems)))
        XCTAssertTrue(reference.apply(delta(1, reset: true, items: allItems)))

        // Empty prepend is a no-op.
        XCTAssertTrue(timeline.apply(delta(2, at: 0, removing: 0, items: [])))
        XCTAssertEqual(timeline.entries, reference.entries)

        let pages: [[ItemInfo]] = [
            [call("t-mid-1"), call("t-mid-2")],
            [item("u-2", .user, [.text(text: "Turn 2")]), call("t-mid-0")],
            [call("t-old-1"), item("a-1", .assistant, [.text(text: "Turn 1 reply")])],
            [item("u-0", .user, [.text(text: "Turn 0")]), call("t-old-0")]
        ]
        var rev: UInt64 = 3
        for page in pages {
            allItems = page + allItems
            XCTAssertTrue(timeline.apply(delta(rev, at: 0, removing: 0, items: page)))
            XCTAssertTrue(reference.apply(delta(rev, reset: true, items: allItems)))
            XCTAssertEqual(timeline.entries, reference.entries)
            XCTAssertEqual(timeline.entries.map(\.id), reference.entries.map(\.id))
            XCTAssertEqual(timeline.lastAssistantID, reference.lastAssistantID)
            rev += 1
        }

        // Tail append after multiple prepends still merges into tail work group and updates indices cleanly.
        let tailAddition = [call("t-tail-2"), item("a-final", .assistant, [.text(text: "Final")])]
        allItems.append(contentsOf: tailAddition)
        XCTAssertTrue(timeline.apply(delta(rev, at: UInt64(allItems.count - tailAddition.count), removing: 0, items: tailAddition)))
        XCTAssertTrue(reference.apply(delta(rev, reset: true, items: allItems)))
        XCTAssertEqual(timeline.entries, reference.entries)
        XCTAssertEqual(timeline.lastAssistantID, "a-final")
        rev += 1

        // Replace the newly appended tool and the very first prepended message.
        let firstIndex = 0
        let tailToolIndex = allItems.count - 2
        allItems[firstIndex] = item("u-0", .user, [.text(text: "Turn 0 edited")])
        allItems[tailToolIndex] = call("t-tail-2", output: "tail-done")
        XCTAssertTrue(timeline.apply(delta(rev, at: UInt64(firstIndex), removing: 1, items: [allItems[firstIndex]])))
        rev += 1
        XCTAssertTrue(timeline.apply(delta(rev, at: UInt64(tailToolIndex), removing: 1, items: [allItems[tailToolIndex]])))
        XCTAssertTrue(reference.apply(delta(rev, reset: true, items: allItems)))
        XCTAssertEqual(timeline.entries, reference.entries)
        rev += 1

        // Duplicate-ID boundary falls back cleanly to full rebuild and remains identical to reference.
        let duplicatePage = [call("t-tail-1", output: "dup"), item("dup-msg", .user, [.text(text: "Dup")])]
        allItems = duplicatePage + allItems
        XCTAssertTrue(timeline.apply(delta(rev, at: 0, removing: 0, items: duplicatePage)))
        XCTAssertFalse(timeline.lastApplyUsedPrependFastPath)
        XCTAssertTrue(timeline.lastChange.prepended.isEmpty)
        XCTAssertTrue(reference.apply(delta(rev, reset: true, items: allItems)))
        XCTAssertEqual(timeline.entries, reference.entries)
    }

    func testChatTimelineChangeSummaryVersionGenerationsWithinPageDuplicatesAndMerge() throws {
        var timeline = ChatTimeline()
        let initial = [
            call("c"),
            call("d"),
            item("a-tail", .assistant, [.text(text: "Initial")])
        ]
        XCTAssertTrue(timeline.apply(delta(1, reset: true, items: initial), changingConversation: true))
        let v1 = timeline.version
        XCTAssertTrue(timeline.lastChange.reset)
        XCTAssertFalse(timeline.lastChange.tailOnly)
        XCTAssertTrue(timeline.lastChange.prepended.isEmpty)

        // Empty edit is a no-op: version and unconsumed change stay intact.
        XCTAssertTrue(timeline.apply(delta(2, at: 0, removing: 0, items: [])))
        XCTAssertEqual(timeline.version, v1)

        // Prepend [a, b] merges into leading work:c with 0 net added rows and exact prepended item->entry mapping.
        let mergedPage = [call("a"), call("b")]
        XCTAssertTrue(timeline.apply(delta(2, at: 0, removing: 0, items: mergedPage)))
        let v2 = timeline.version
        XCTAssertNotEqual(v2, v1)
        XCTAssertTrue(timeline.lastApplyUsedPrependFastPath)
        XCTAssertFalse(timeline.lastChange.reset)
        XCTAssertFalse(timeline.lastChange.tailOnly)
        XCTAssertEqual(timeline.lastChange.from, v1)
        XCTAssertEqual(timeline.lastChange.to, v2)
        XCTAssertEqual(timeline.lastChange.prepended, ["a": .work("c"), "b": .work("c")])
        XCTAssertEqual(timeline.entries.map(\.id), [.work("c"), .message("a-tail")])

        // Streaming replacement of trailing assistant message sets tailOnly = true.
        XCTAssertTrue(timeline.apply(delta(3, at: 4, removing: 1, items: [
            item("a-tail", .assistant, [.text(text: "Updated tail")])
        ])))
        let v3 = timeline.version
        XCTAssertTrue(timeline.lastChange.tailOnly)
        XCTAssertEqual(timeline.lastChange.from, v2)

        // Merging v1 -> v3 combines prepend + tail edit: tailOnly becomes false, prepended map survives.
        let mergedSinceV1 = timeline.changeSince(v1)
        XCTAssertEqual(mergedSinceV1.from, v1)
        XCTAssertEqual(mergedSinceV1.to, v3)
        XCTAssertFalse(mergedSinceV1.reset)
        XCTAssertFalse(mergedSinceV1.tailOnly)
        XCTAssertEqual(mergedSinceV1.prepended, ["a": .work("c"), "b": .work("c")])

        // Same-revision reset increments generation so callers never confuse it with an unchanged version.
        XCTAssertTrue(timeline.apply(delta(3, reset: true, items: [
            call("a"), call("b"), call("c"), call("d"),
            item("a-tail", .assistant, [.text(text: "Reset same length")])
        ])))
        let v4 = timeline.version
        XCTAssertEqual(v4.revision, v3.revision)
        XCTAssertGreaterThan(v4.generation, v3.generation)
        XCTAssertTrue(timeline.lastChange.reset)
        XCTAssertFalse(timeline.lastChange.tailOnly)
        XCTAssertTrue(timeline.lastChange.prepended.isEmpty)
        XCTAssertTrue(timeline.changeSince(v1).reset)
        XCTAssertTrue(timeline.changeSince(v1).prepended.isEmpty)

        // Within-page duplicate IDs exit the prepend fast path and fall back cleanly to full rebuild.
        var dupTimeline = ChatTimeline()
        var dupReference = ChatTimeline()
        let baseItems = [item("base-1", .user, [.text(text: "Base")])]
        XCTAssertTrue(dupTimeline.apply(delta(1, reset: true, items: baseItems)))
        XCTAssertTrue(dupReference.apply(delta(1, reset: true, items: baseItems)))

        let intraPageDuplicate = [
            item("dup-x", .user, [.text(text: "First dup")]),
            item("dup-x", .assistant, [.text(text: "Second dup")])
        ]
        XCTAssertTrue(dupTimeline.apply(delta(2, at: 0, removing: 0, items: intraPageDuplicate)))
        XCTAssertFalse(dupTimeline.lastApplyUsedPrependFastPath)
        XCTAssertTrue(dupTimeline.lastChange.prepended.isEmpty)
        XCTAssertTrue(dupReference.apply(delta(2, reset: true, items: intraPageDuplicate + baseItems)))
        XCTAssertEqual(dupTimeline.entries, dupReference.entries)

        // Invalid out-of-bounds edit leaves version and entries completely untouched.
        let versionBeforeInvalid = dupTimeline.version
        let entriesBeforeInvalid = dupTimeline.entries
        XCTAssertFalse(dupTimeline.apply(ConversationDeltaInfo(
            context: "fixture",
            revision: 3,
            reset: false,
            edits: [
                ConversationEditInfo(at: 0, remove: 1, items: [item("ok", .user, [.text(text: "ok")])]),
                ConversationEditInfo(at: 99, remove: 1, items: [])
            ]
        )))
        XCTAssertEqual(dupTimeline.version, versionBeforeInvalid)
        XCTAssertEqual(dupTimeline.entries, entriesBeforeInvalid)
    }

    // MARK: - Content-Aware Row Height Estimator

    func testEstimatorHandlesShortMessagesLongCJKParagraphsAndBubbleWidthDifferences() {
        let shortUser = ChatEntry.message(item("u-short", .user, [.text(text: "你好")]))
        let shortAssistant = ChatEntry.message(item("a-short", .assistant, [.text(text: "好的，我马上处理。")]))

        let shortUserHeight = ChatRowHeightEstimator.estimateEntryHeight(shortUser, contentWidth: 420)
        let shortAssistantHeight = ChatRowHeightEstimator.estimateEntryHeight(shortAssistant, contentWidth: 420)
        XCTAssertGreaterThanOrEqual(shortUserHeight, 30)
        XCTAssertLessThanOrEqual(shortUserHeight, 60)
        XCTAssertGreaterThanOrEqual(shortAssistantHeight, 30)
        XCTAssertLessThanOrEqual(shortAssistantHeight, 60)

        // Same character count: CJK wide scalars wrap roughly twice as tall as ASCII letters.
        let asciiText = String(repeating: "a", count: 240)
        let cjkText = String(repeating: "汉", count: 240)
        let asciiHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("ascii", .assistant, [.text(text: asciiText)])),
            contentWidth: 480
        )
        let cjkHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("cjk", .assistant, [.text(text: cjkText)])),
            contentWidth: 480
        )
        XCTAssertGreaterThan(cjkHeight, asciiHeight * 1.4)
        XCTAssertGreaterThan(cjkHeight, shortAssistantHeight * 3)

        // User bubbles cap at 340pt while assistant bubbles expand up to 640pt,
        // so identical long text is taller as a user bubble at wide viewport widths.
        let longParagraph = String(repeating: "这是一段较长的中文对话消息，用于验证用户气泡与助手气泡在宽屏下的高度差异。", count: 10)
        let longUserHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("u-long", .user, [.text(text: longParagraph)])),
            contentWidth: 600
        )
        let longAssistantHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("a-long", .assistant, [.text(text: longParagraph)])),
            contentWidth: 600
        )
        XCTAssertGreaterThan(longUserHeight, longAssistantHeight)

        // Narrowing viewport width monotonically increases multi-line assistant bubble height.
        let wideHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("narrow-check", .assistant, [.text(text: longParagraph)])),
            contentWidth: 640
        )
        let narrowHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("narrow-check", .assistant, [.text(text: longParagraph)])),
            contentWidth: 320
        )
        XCTAssertGreaterThan(narrowHeight, wideHeight * 1.5)
    }

    func testEstimatorHandlesCodeBlocksTablesHeadingsToolGroupsAndSpecialRows() {
        let shortCode = "```swift\nlet a = 1\nlet b = 2\n```"
        let longCode = "```swift\n" + (0..<40).map { "let line\($0) = \($0) * 2" }.joined(separator: "\n") + "\n```"
        let tildeCode = "~~~\n" + (0..<20).map { "echo line \($0)" }.joined(separator: "\n") + "\n~~~"

        let shortCodeHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("c1", .assistant, [.text(text: shortCode)])),
            contentWidth: 500
        )
        let longCodeHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("c2", .assistant, [.text(text: longCode)])),
            contentWidth: 500
        )
        let tildeCodeHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("c3", .assistant, [.text(text: tildeCode)])),
            contentWidth: 500
        )
        XCTAssertGreaterThan(longCodeHeight, 700)
        XCTAssertGreaterThan(longCodeHeight, tildeCodeHeight)
        XCTAssertGreaterThan(tildeCodeHeight, shortCodeHeight)

        // Inline table grows with row count; wide 5-column table collapses to expandable viewer card.
        let smallTable = """
        | Key | Value |
        | --- | --- |
        | A | 1 |
        | B | 2 |
        """
        let mediumTable = """
        | Key | Value |
        | --- | --- |
        | A | 1 |
        | B | 2 |
        | C | 3 |
        | D | 4 |
        | E | 5 |
        | F | 6 |
        """
        let wideExpandableTable = """
        | C1 | C2 | C3 | C4 | C5 |
        | --- | --- | --- | --- | --- |
        """ + "\n" + (0..<25).map { "| r\($0) | a | b | c | d |" }.joined(separator: "\n")

        let smallTableHeight = ChatRowHeightEstimator.estimateMarkdownHeight(smallTable, width: 460, expandedSpacing: true)
        let mediumTableHeight = ChatRowHeightEstimator.estimateMarkdownHeight(mediumTable, width: 460, expandedSpacing: true)
        let wideTableHeight = ChatRowHeightEstimator.estimateMarkdownHeight(wideExpandableTable, width: 460, expandedSpacing: true)
        XCTAssertGreaterThan(mediumTableHeight, smallTableHeight + 80)
        XCTAssertGreaterThanOrEqual(wideTableHeight, 90)
        XCTAssertLessThanOrEqual(wideTableHeight, 140)

        // Expanded spacing (assistant) adds more vertical breathing room between headings and paragraphs.
        let structured = "概览段落。\n\n## 第一部分\n\n细节说明一。\n\n## 第二部分\n\n细节说明二。"
        let compactMarkdown = ChatRowHeightEstimator.estimateMarkdownHeight(structured, width: 400, expandedSpacing: false)
        let expandedMarkdown = ChatRowHeightEstimator.estimateMarkdownHeight(structured, width: 400, expandedSpacing: true)
        XCTAssertGreaterThan(expandedMarkdown, compactMarkdown)

        // Collapsed tool group card stays constant height regardless of call count.
        let oneTool = ChatEntry.work(ChatWorkGroup(anchor: "t1", calls: [ChatToolCall(id: "t1", tool: tool())]))
        let manyTools = ChatEntry.work(ChatWorkGroup(
            anchor: "t1",
            calls: (0..<12).map { ChatToolCall(id: "t\($0)", tool: tool("done")) }
        ))
        XCTAssertEqual(
            ChatRowHeightEstimator.estimateEntryHeight(oneTool, contentWidth: 500),
            ChatRowHeightEstimator.collapsedToolGroupHeight
        )
        XCTAssertEqual(
            ChatRowHeightEstimator.estimateEntryHeight(manyTools, contentWidth: 500),
            ChatRowHeightEstimator.collapsedToolGroupHeight
        )

        // Special message shapes: global instructions, errors, skill context, image attachment, question reply.
        let envelope = "# AGENTS.md instructions\n\n<INSTRUCTIONS>\n规则内容\n</INSTRUCTIONS>"
        let instructionsHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("inst", .user, [.text(text: envelope)])),
            contentWidth: 500
        )
        XCTAssertEqual(instructionsHeight, ChatRowHeightEstimator.globalInstructionsHeight)

        let shortErrorHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("err-1", .error, [.text(text: "Network timeout")])),
            contentWidth: 500
        )
        let capacityErrorHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("err-2", .error, [.text(text: "Selected model is at capacity\nRetry later")])),
            contentWidth: 500
        )
        XCTAssertGreaterThanOrEqual(shortErrorHeight, 48)
        XCTAssertGreaterThan(capacityErrorHeight, shortErrorHeight)

        let skillHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("skill", .user, [.skillContext(name: "swift-perf", path: "/skills/perf.md", content: "body")])),
            contentWidth: 500
        )
        XCTAssertGreaterThanOrEqual(skillHeight, ChatRowHeightEstimator.skillContextCardBaseHeight)

        let imageHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("img", .assistant, [.attachment(file: attachment("shot.png", "image/png"))])),
            contentWidth: 500
        )
        XCTAssertGreaterThanOrEqual(imageHeight, ChatRowHeightEstimator.singleImageAttachmentHeight)

        let replyHeight = ChatRowHeightEstimator.estimateEntryHeight(
            .message(item("qr", .user, [.questionReply(reply: QuestionReplyInfo(
                id: "q1",
                question: "Which architecture should we pick for the viewport cache?",
                answer: "Use content-aware estimation with bounded idle premeasurement."
            ))])),
            contentWidth: 500
        )
        XCTAssertGreaterThan(replyHeight, 100)
    }

    // MARK: - IdlePremeasurePlanner

    func testIdlePremeasurePlannerPrioritizesAboveThenBelowAndRespectsBounds() {
        // Prioritizes immediately above viewport (closest first), skipping cached rows.
        let cached: Set<Int> = [19, 17, 26]
        let pick1 = IdlePremeasurePlanner.selectRows(
            visibleRows: 20..<25,
            totalRows: 50,
            cachedRows: cached,
            budget: 5
        )
        XCTAssertEqual(pick1, [18, 16, 15, 14, 13])

        // When above viewport has fewer uncached rows than budget, spills over to below viewport.
        let pick2 = IdlePremeasurePlanner.selectRows(
            visibleRows: 2..<6,
            totalRows: 20,
            cachedRows: [1],
            budget: 4
        )
        XCTAssertEqual(pick2, [0, 6, 7, 8])

        // At the very top (lower == 0), scans strictly below viewport.
        let pickTop = IdlePremeasurePlanner.selectRows(
            visibleRows: 0..<5,
            totalRows: 10,
            cachedRows: [5, 7],
            budget: 3
        )
        XCTAssertEqual(pickTop, [6, 8, 9])

        // At the very bottom (upper == totalRows), scans strictly above viewport.
        let pickBottom = IdlePremeasurePlanner.selectRows(
            visibleRows: 95..<100,
            totalRows: 100,
            cachedRows: [],
            budget: 4
        )
        XCTAssertEqual(pickBottom, [94, 93, 92, 91])

        // Respects maxAboveDistance and maxBelowDistance caps.
        let pickBounded = IdlePremeasurePlanner.selectRows(
            visibleRows: 50..<55,
            totalRows: 100,
            cachedRows: Set([49, 48, 55]),
            budget: 6,
            maxAboveDistance: 3,
            maxBelowDistance: 3
        )
        XCTAssertEqual(pickBounded, [47, 56, 57])

        // Degenerate / empty inputs return empty array safely.
        XCTAssertEqual(IdlePremeasurePlanner.selectRows(visibleRows: 0..<0, totalRows: 0, cachedRows: [], budget: 4), [])
        XCTAssertEqual(IdlePremeasurePlanner.selectRows(visibleRows: 0..<5, totalRows: 10, cachedRows: [], budget: 0), [])
        XCTAssertEqual(
            IdlePremeasurePlanner.selectRows(visibleRows: 2..<5, totalRows: 8, cachedRows: Set(0..<8), budget: 4),
            []
        )
    }

    // MARK: - Head-Prepend Row Diff Detection

    func testHeadPrependDiffDetectsPureAndOlderButtonFormsAndRejectsOtherMutations() {
        struct StubRow: Identifiable, Equatable {
            let id: Int
        }
        func makeRows(_ ids: [Int]) -> [StubRow] { ids.map(StubRow.init(id:)) }

        // Form A: pure head prepend.
        XCTAssertEqual(
            ChatTranscriptRowDiff.detectHeadPrepend(
                oldRows: makeRows([10, 11, 12]),
                newRows: makeRows([7, 8, 9, 10, 11, 12])
            ),
            .pureHead(insertedCount: 3)
        )

        // Form B1: preserved leading row (e.g. .olderHistory) stays at index 0.
        XCTAssertEqual(
            ChatTranscriptRowDiff.detectHeadPrepend(
                oldRows: makeRows([-1, 10, 11, 12]),
                newRows: makeRows([-1, 5, 6, 10, 11, 12])
            ),
            .afterPreservedLeading(insertedCount: 2)
        )

        // Form B2: removed leading row replaced by prepended rows (multi-row and single-row).
        XCTAssertEqual(
            ChatTranscriptRowDiff.detectHeadPrepend(
                oldRows: makeRows([-1, 10, 11, 12]),
                newRows: makeRows([0, 1, 2, 10, 11, 12])
            ),
            .replacingRemovedLeading(insertedCount: 3)
        )
        XCTAssertEqual(
            ChatTranscriptRowDiff.detectHeadPrepend(
                oldRows: makeRows([-1, 10, 11]),
                newRows: makeRows([9, 10, 11])
            ),
            .replacingRemovedLeading(insertedCount: 1)
        )

        // Non-prepend structural changes return nil so general diff handles them.
        XCTAssertNil(ChatTranscriptRowDiff.detectHeadPrepend(oldRows: [], newRows: makeRows([1, 2])))
        XCTAssertNil(ChatTranscriptRowDiff.detectHeadPrepend(oldRows: makeRows([1, 2]), newRows: []))
        XCTAssertNil(ChatTranscriptRowDiff.detectHeadPrepend(oldRows: makeRows([10, 11]), newRows: makeRows([10, 11])))
        XCTAssertNil(ChatTranscriptRowDiff.detectHeadPrepend(oldRows: makeRows([10, 11]), newRows: makeRows([9, 10, 12])))
        XCTAssertNil(ChatTranscriptRowDiff.detectHeadPrepend(oldRows: makeRows([10, 11, 12]), newRows: makeRows([10, 99, 12])))
        // Leading row moved into the middle of the inserted prefix (not removed) must reject Form B2.
        XCTAssertNil(ChatTranscriptRowDiff.detectHeadPrepend(oldRows: makeRows([-1, 10, 11]), newRows: makeRows([0, -1, 1, 10, 11])))
    }

    // MARK: - Helpers

    private func assertPrependEquivalence(
        initial: [ItemInfo],
        prepends: [[ItemInfo]],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        var incremental = ChatTimeline()
        var reference = ChatTimeline()
        var allItems = initial

        XCTAssertTrue(incremental.apply(delta(1, reset: true, items: initial)), file: file, line: line)
        XCTAssertTrue(reference.apply(delta(1, reset: true, items: initial)), file: file, line: line)
        XCTAssertEqual(incremental.entries, reference.entries, file: file, line: line)

        var revision: UInt64 = 2
        for page in prepends {
            allItems = page + allItems
            XCTAssertTrue(incremental.apply(delta(revision, at: 0, removing: 0, items: page)), file: file, line: line)
            XCTAssertTrue(reference.apply(delta(revision, reset: true, items: allItems)), file: file, line: line)
            XCTAssertEqual(incremental.entries, reference.entries, file: file, line: line)
            XCTAssertEqual(incremental.entries.map(\.id), reference.entries.map(\.id), file: file, line: line)
            XCTAssertEqual(incremental.lastAssistantID, reference.lastAssistantID, file: file, line: line)
            revision += 1
        }
    }

    private func item(_ id: String, _ role: ItemRole, _ blocks: [BlockInfo]) -> ItemInfo {
        ItemInfo(id: id, role: role, blocks: blocks, intermediate: false, origin: nil)
    }

    private func tool(_ output: String = "") -> ToolInfo {
        ToolInfo(
            kind: .run,
            intent: "Inspect fixtures",
            target: "command",
            detail: nil,
            phase: output.isEmpty ? .running : .completed,
            waitsFor: nil,
            hidden: false,
            name: "command",
            arguments: "Fixture input",
            output: output,
            complete: !output.isEmpty,
            failed: false,
            computer: false
        )
    }

    private func call(_ id: String, output: String = "") -> ItemInfo {
        item(id, .tool, [.tool(tool: tool(output))])
    }

    private func attachment(_ name: String, _ mime: String) -> AttachmentInfo {
        AttachmentInfo(id: name, name: name, mime: mime, size: 120, generatedImage: false)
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
}
