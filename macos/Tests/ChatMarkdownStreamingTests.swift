import Foundation
import SwiftUI
import XCTest
@testable import Kite

final class ChatMarkdownStreamingTests: XCTestCase {
    override func setUp() {
        super.setUp()
        ChatMarkdownDocument.setParseMetricsEnabled(true)
        ChatMarkdownDocument.resetCachesForTesting()
    }

    override func tearDown() {
        ChatMarkdownDocument.setParseMetricsEnabled(false)
        ChatMarkdownDocument.resetCachesForTesting()
        super.tearDown()
    }

    func testBlockSplitterHandlesSingleUnsealedBlockAndClosingBoundaries() {
        let empty = ChatMarkdownBlockSplitter.split("", streaming: true)
        XCTAssertTrue(empty.stableBlocks.isEmpty)
        XCTAssertTrue(empty.openTailBlocks.isEmpty)
        XCTAssertEqual(empty.stablePrefix, "")
        XCTAssertEqual(empty.openTail, "")
        XCTAssertFalse(empty.requiresFullDocumentParse)

        for singleOpen in [
            "Still typing first paragraph",
            "Still typing first paragraph\n",
            "# Heading without blank line",
            "# Heading with single newline\n",
            "---",
            "Setext Title\n---",
            "> Quoted line without blank"
        ] {
            let split = ChatMarkdownBlockSplitter.split(singleOpen, streaming: true)
            XCTAssertTrue(split.stableBlocks.isEmpty, "Single unsealed block should stay in openTail: \(singleOpen)")
            XCTAssertEqual(split.stablePrefix, "")
            XCTAssertEqual(split.openTail, singleOpen)
            XCTAssertEqual(split.stablePrefix + split.openTail, singleOpen)
        }

        let sealedHeading = ChatMarkdownBlockSplitter.split("# Heading\n\n", streaming: true)
        XCTAssertEqual(sealedHeading.stableBlocks.count, 1)
        XCTAssertEqual(sealedHeading.stableBlocks.first?.kind, .heading)
        XCTAssertTrue(sealedHeading.openTailBlocks.isEmpty)
        XCTAssertEqual(sealedHeading.stablePrefix + sealedHeading.openTail, "# Heading\n\n")

        let setextThenBody = ChatMarkdownBlockSplitter.split("Setext Title\n---\n\nBody", streaming: true)
        XCTAssertEqual(setextThenBody.stableBlocks.map(\.kind), [.heading])
        XCTAssertEqual(setextThenBody.openTailBlocks.map(\.kind), [.paragraph])
        XCTAssertEqual(setextThenBody.openTail, "Body")
        XCTAssertEqual(setextThenBody.stablePrefix + setextThenBody.openTail, "Setext Title\n---\n\nBody")

        // Adjacent incomplete thematic break after a list item could turn into `---foo` lazy continuation;
        // both must remain in openTail until a newline completes the opener.
        let adjacentIncomplete = "- item 1\n---"
        let adjacentSplit = ChatMarkdownBlockSplitter.split(adjacentIncomplete, streaming: true)
        XCTAssertTrue(adjacentSplit.stableBlocks.isEmpty)
        XCTAssertEqual(adjacentSplit.openTail, adjacentIncomplete)

        let adjacentComplete = "- item 1\n---\nNext"
        let adjacentCompleteSplit = ChatMarkdownBlockSplitter.split(adjacentComplete, streaming: true)
        XCTAssertEqual(adjacentCompleteSplit.stableBlocks.map(\.kind), [.list, .thematicBreak])
        XCTAssertEqual(adjacentCompleteSplit.openTail, "Next")
    }

    func testBlockSplitterKeepsUnclosedFencesTablesAndListsInOpenTail() {
        // Unclosed backtick fence with interior blank lines must never split into stablePrefix.
        let unclosedBacktick = """
        ## Intro

        ```swift
        let first = 1

        let second = 2
        """
        let backtickSplit = ChatMarkdownBlockSplitter.split(unclosedBacktick, streaming: true)
        XCTAssertEqual(backtickSplit.stableBlocks.map(\.kind), [.heading])
        XCTAssertEqual(backtickSplit.openTailBlocks.map(\.kind), [.fencedCodeBlock(closed: false)])
        XCTAssertTrue(backtickSplit.openTail.hasPrefix("```swift\n"))
        XCTAssertEqual(backtickSplit.stablePrefix + backtickSplit.openTail, unclosedBacktick)

        // 4-tilde fence must not close on a 3-tilde line; closing fence without newline stays open
        // while streaming so ordinary code like `~~~~x` never bursts, and newline seals the block.
        let unclosedTilde = "Para\n\n   ~~~~md\n~~~\nstill code\n~~~~"
        let tildeNoNewline = ChatMarkdownBlockSplitter.split(unclosedTilde, streaming: true)
        XCTAssertEqual(tildeNoNewline.stableBlocks.map(\.kind), [.paragraph])
        XCTAssertEqual(tildeNoNewline.openTailBlocks.map(\.kind), [.fencedCodeBlock(closed: false)])
        XCTAssertEqual(tildeNoNewline.stablePrefix + tildeNoNewline.openTail, unclosedTilde)

        // Finalized parse closes EOF fence without newline, while streaming keeps it open.
        let tildeStreamingDoc = ChatMarkdownDocument(source: unclosedTilde, streaming: true)
        let tildeFinalDoc = ChatMarkdownDocument(source: unclosedTilde, streaming: false)
        let tildeStreamingCode = tildeStreamingDoc.blocks.last.map { String($0.text.characters) } ?? ""
        let tildeFinalCode = tildeFinalDoc.blocks.last.map { String($0.text.characters) } ?? ""
        XCTAssertTrue(tildeStreamingCode.contains("~~~~"), "Streaming parse must keep unterminated ~~~~ open as code")
        XCTAssertFalse(tildeFinalCode.contains("~~~~"), "Finalized parse must close EOF ~~~~ fence cleanly")

        let tildeWithNewline = ChatMarkdownBlockSplitter.split(unclosedTilde + "\n", streaming: true)
        XCTAssertEqual(tildeWithNewline.stableBlocks.map(\.kind), [.paragraph, .fencedCodeBlock(closed: true)])
        XCTAssertTrue(tildeWithNewline.openTail.isEmpty)

        // Backtick info string containing backtick is inline code, not a fence.
        let inlineFenceLike = "```foo`bar\n\nNext"
        let inlineSplit = ChatMarkdownBlockSplitter.split(inlineFenceLike, streaming: true)
        XCTAssertEqual(inlineSplit.stableBlocks.map(\.kind), [.paragraph])
        XCTAssertEqual(inlineSplit.openTail, "Next")

        // Pipe table at EOF stays in openTail; blank line seals it.
        let openTable = "Intro\n\n| A | B |\n| :--- | ---: |\n| 1 | 2 |"
        let openTableSplit = ChatMarkdownBlockSplitter.split(openTable, streaming: true)
        XCTAssertEqual(openTableSplit.stableBlocks.map(\.kind), [.paragraph])
        XCTAssertEqual(openTableSplit.openTailBlocks.map(\.kind), [.table])
        XCTAssertTrue(openTableSplit.openTail.hasPrefix("| A | B |"))

        let closedTable = openTable + "\n\nSummary"
        let closedTableSplit = ChatMarkdownBlockSplitter.split(closedTable, streaming: true)
        XCTAssertEqual(closedTableSplit.stableBlocks.map(\.kind), [.paragraph, .table])
        XCTAssertEqual(closedTableSplit.openTail, "Summary")

        // Loose list with nested tasks and trailing blank line must remain in openTail until a non-list block starts.
        let openList = """
        Heading

        1. First step
           - [x] Subtask done
           - [ ] Subtask pending

           Continued paragraph inside item 1.

        2. Second step
        """ + "\n\n"
        let openListSplit = ChatMarkdownBlockSplitter.split(openList, streaming: true)
        XCTAssertEqual(openListSplit.stableBlocks.map(\.kind), [.paragraph])
        XCTAssertEqual(openListSplit.openTailBlocks.map(\.kind), [.list])
        XCTAssertEqual(openListSplit.stablePrefix + openListSplit.openTail, openList)

        let closedList = openList + "After the list"
        let closedListSplit = ChatMarkdownBlockSplitter.split(closedList, streaming: true)
        XCTAssertEqual(closedListSplit.stableBlocks.map(\.kind), [.paragraph, .list])
        XCTAssertEqual(closedListSplit.openTail, "After the list")

        // Blockquotes seal on blank line.
        let quoteSplit = ChatMarkdownBlockSplitter.split("> line 1\n> line 2\n\nAfter quote", streaming: true)
        XCTAssertEqual(quoteSplit.stableBlocks.map(\.kind), [.blockQuote])
        XCTAssertEqual(quoteSplit.openTail, "After quote")

        // Link reference definition triggers full-document fallback; inside fenced code it does not.
        let withRef = "See [docs][ref].\n\n[ref]: https://example.com"
        XCTAssertTrue(ChatMarkdownBlockSplitter.split(withRef, streaming: false).requiresFullDocumentParse)
        let refInCode = "```md\n[ref]: https://example.com\n```\n\nBody"
        XCTAssertFalse(ChatMarkdownBlockSplitter.split(refInCode, streaming: false).requiresFullDocumentParse)
    }

    func testIncrementalStreamingMatchesOneShotAndFullReferenceParse() throws {
        let source = """
        # 总结 **核心发现**

        附件见 [运行记录](kite-attachment:0)，更多说明看 [文档](https://example.com/guide)、[邮件](mailto:dev@example.com) 以及 [本地文件](file:///tmp/ignored)。

        **结论：**下一步先确认 `**已经完成。**Kite` 与 \\*\\*转义。\\*\\*Kite 保持原样，**已验证。**继续推进。

        ## 检查清单

        3. 主任务
           - [x] 完成块切分
           - [X] 校验任务复选框
           - [ ] 待补充压测
           - \\[x] 转义普通文本

           主任务的续行段落。

        4. 第二项

        > ### 引用小标题
        > 这里包含 *斜体* 和 `inline_code`。

        ```swift
        struct Sample {
            let value = 42

            func run() -> String { "**already done.**Kite" }
        }
        ```

        ~~~sh
        echo "tilde fence"
        ~~~

        | 指标 | 现状 | 目标 |
        | :--- | :---: | ---: |
        | 解析复杂度 | `O(N^2)` | **O(tail)** |
        | 稳定性 | 一般 | 优秀 |

        | C1 | C2 | C3 | C4 |
        | --- | --- | --- | --- |
        | a | b | c | d |

        ---

        收尾段落：**全部检查通过。**可以进入验收。
        """

        for allowsAttachments in [false, true] {
            ChatMarkdownDocument.resetCachesForTesting()

            var streamedDoc: ChatMarkdownDocument?
            var offset = source.startIndex
            while offset < source.endIndex {
                let next = source.index(offset, offsetBy: 19, limitedBy: source.endIndex) ?? source.endIndex
                let prefix = String(source[..<next])
                let raw = normalizeChatMarkdown(prefix)
                let effective = effectiveChatMarkdownSource(prefix, streaming: true, normalized: raw)
                streamedDoc = ChatMarkdownDocument.cached(
                    effectiveSource: effective,
                    rawDisplaySource: raw,
                    allowsAttachmentLinks: allowsAttachments,
                    streaming: true
                )
                offset = next
            }

            let finalRaw = normalizeChatMarkdown(source)
            let finalStreamed = ChatMarkdownDocument.cached(
                effectiveSource: finalRaw,
                rawDisplaySource: finalRaw,
                allowsAttachmentLinks: allowsAttachments,
                streaming: false
            )
            XCTAssertNotNil(streamedDoc)

            ChatMarkdownDocument.resetCachesForTesting()
            let oneShot = ChatMarkdownDocument(
                source: source,
                streaming: false,
                allowsAttachmentLinks: allowsAttachments
            )

            // Reference full-document parse bypassing block splitting completely.
            let referenceBlocks = ChatMarkdownDocument.parseSliceBlocks(
                effectiveSource: finalRaw,
                rawDisplaySource: finalRaw,
                allowsAttachmentLinks: allowsAttachments,
                baseTopIndex: 0
            )

            XCTAssertEqual(finalStreamed.blocks, oneShot.blocks)
            XCTAssertEqual(finalStreamed.blocks, referenceBlocks)
            XCTAssertEqual(finalStreamed.sections, oneShot.sections)
            XCTAssertEqual(finalStreamed.selectionText, oneShot.selectionText)

            // Verify specific semantic details: links, CJK bold spacing, task markers, and table metrics.
            let linkSchemes = finalStreamed.blocks.flatMap { block in
                block.text.runs.compactMap { $0.link?.scheme }
            }
            if allowsAttachments {
                XCTAssertEqual(linkSchemes, ["kite-attachment", "https", "mailto"])
            } else {
                XCTAssertEqual(linkSchemes, ["https", "mailto"])
            }

            XCTAssertTrue(finalStreamed.selectionText.contains("结论： 下一步"))
            XCTAssertTrue(finalStreamed.selectionText.contains("已验证。 继续推进"))
            XCTAssertTrue(finalStreamed.selectionText.contains("**已经完成。**Kite"))

            let listBlock = try XCTUnwrap(finalStreamed.blocks.first { $0.kind == .orderedList })
            let nestedList = try XCTUnwrap(listBlock.children.first?.children.first { $0.kind == .unorderedList })
            XCTAssertEqual(nestedList.children.map { $0.children.first?.taskChecked }, [true, true, false, nil])

            let tables = finalStreamed.blocks.filter {
                if case .table = $0.kind { return true }
                return false
            }
            XCTAssertEqual(tables.count, 2)
            XCTAssertFalse(tables[0].tableNeedsViewer)
            XCTAssertEqual(tables[0].tableColumnWidths.count, 3)
            XCTAssertTrue(tables[0].tableColumnWidths.allSatisfy { $0 >= 48 })
            XCTAssertTrue(tables[1].tableNeedsViewer)
            XCTAssertTrue(tables[1].tableColumnWidths.isEmpty)
        }
    }

    func testStreamingIntermediateFramesPreserveUnclosedConstructsWithoutCorruption() throws {
        // 1. Unclosed backtick fence containing a blank line and `**` must NOT close bold or split fence.
        let openFenceText = """
        前置段落

        ```swift
        let x = 1

        **not bold inside fence
        """
        XCTAssertEqual(
            effectiveChatMarkdownSource(openFenceText, streaming: true),
            normalizeChatMarkdown(openFenceText),
            "Unclosed ** inside an open fenced code block must not receive synthetic closing **"
        )
        let openFenceDoc = ChatMarkdownDocument(source: openFenceText, streaming: true)
        XCTAssertEqual(openFenceDoc.blocks.count, 2)
        XCTAssertEqual(openFenceDoc.blocks[1].kind, .codeBlock(languageHint: "swift"))
        XCTAssertTrue(String(openFenceDoc.blocks[1].text.characters).contains("**not bold inside fence"))
        assertAllBlockIDsUnique(in: openFenceDoc)

        // 2. Unclosed tilde fence.
        let openTildeText = "前置段落\n\n~~~python\ndef foo():\n\n    return 1"
        let openTildeDoc = ChatMarkdownDocument(source: openTildeText, streaming: true)
        XCTAssertEqual(openTildeDoc.blocks.count, 2)
        XCTAssertEqual(openTildeDoc.blocks[1].kind, .codeBlock(languageHint: "python"))
        assertAllBlockIDsUnique(in: openTildeDoc)

        // 3. Pipe table growing row-by-row.
        //    B-1: An unterminated delimiter row (`| --- | --- |` without `\n`) stays literal while
        //    actively streaming so `| --- | --- |x` never bursts; once confirmed by `\n` (frame 3+)
        //    or finalized (`streaming: false`), it parses as a real `.table` block.
        let tableFrames = [
            "结果如下\n\n| Name | Score |",
            "结果如下\n\n| Name | Score |\n| --- |",
            "结果如下\n\n| Name | Score |\n| --- | --- |",
            "结果如下\n\n| Name | Score |\n| --- | --- |\n",
            "结果如下\n\n| Name | Score |\n| --- | --- |\n| Alpha | 10 |",
            "结果如下\n\n| Name | Score |\n| --- | --- |\n| Alpha | 10 |\n| Beta | 20 |",
            "结果如下\n\n| Name | Score |\n| --- | --- |\n| Alpha | 10 |\n| Beta | 20 |\n\n收尾"
        ]
        for (idx, frame) in tableFrames.enumerated() {
            let doc = ChatMarkdownDocument(source: frame, streaming: true)
            assertAllBlockIDsUnique(in: doc)
            if idx == 2 {
                // Unterminated delimiter row deferred during active streaming, real table when finalized.
                XCTAssertEqual(doc.blocks.dropFirst().first?.kind, .paragraph)
                let finalizedTable = ChatMarkdownDocument(source: frame, streaming: false)
                if case .table(let columns) = finalizedTable.blocks.dropFirst().first?.kind {
                    XCTAssertEqual(columns.count, 2)
                } else {
                    XCTFail("Expected finalized table block at frame 2")
                }
            } else if idx >= 3 {
                let tableBlock = try XCTUnwrap(doc.blocks.dropFirst().first)
                if case .table(let columns) = tableBlock.kind {
                    XCTAssertEqual(columns.count, 2)
                    let expectedRows = idx == 3 ? 1 : (idx == 4 ? 2 : 3)
                    XCTAssertEqual(tableBlock.children.count, expectedRows)
                } else {
                    XCTFail("Expected table block at frame \(idx)")
                }
            }
        }

        // 4. Nested list growing across blank lines.
        let listFrames = [
            "步骤：\n\n1. 第一步",
            "步骤：\n\n1. 第一步\n   - [x] 子步骤 A",
            "步骤：\n\n1. 第一步\n   - [x] 子步骤 A\n\n",
            "步骤：\n\n1. 第一步\n   - [x] 子步骤 A\n\n2. 第二步\n   - [ ] 子步骤 B"
        ]
        for frame in listFrames {
            let doc = ChatMarkdownDocument(source: frame, streaming: true)
            assertAllBlockIDsUnique(in: doc)
            XCTAssertEqual(doc.blocks.count, 2)
            XCTAssertEqual(doc.blocks[1].kind, .orderedList)
        }

        // 5. Blockquote growing line-by-line.
        let quoteFrames = [
            "前言\n\n> 第一行",
            "前言\n\n> 第一行\n> 第二行",
            "前言\n\n> 第一行\n> 第二行\n\n正文"
        ]
        for (idx, frame) in quoteFrames.enumerated() {
            let doc = ChatMarkdownDocument(source: frame, streaming: true)
            assertAllBlockIDsUnique(in: doc)
            XCTAssertEqual(doc.blocks[1].kind, .blockQuote)
            if idx == 2 { XCTAssertEqual(doc.blocks.count, 3) }
        }

        // 6. Confirmable unclosed trailing `**` after a long frozen prefix stabilizes bold without touching prefix.
        let longPrefix = (1...12).map { "第 \($0) 段已完成内容。" }.joined(separator: "\n\n")
        let streamingBold = longPrefix + "\n\n**正在输出加粗"
        let authoritativeBold = streamingBold + "**\n"
        XCTAssertEqual(
            effectiveChatMarkdownSource(streamingBold, streaming: true, authoritativeSource: authoritativeBold),
            streamingBold + "**"
        )
        let boldDoc = ChatMarkdownDocument(source: streamingBold, streaming: true, authoritativeSource: authoritativeBold)
        let lastText = try XCTUnwrap(boldDoc.blocks.last?.text)
        XCTAssertEqual(String(lastText.characters), "正在输出加粗")
        XCTAssertEqual(lastText.runs.first?.inlinePresentationIntent?.contains(.stronglyEmphasized), true)
    }

    func testFrozenPrefixBlockAndSectionIDsRemainStableAcross25StreamingDeltas() {
        let frozenPrefix = """
        概览说明段落，含 [附件](kite-attachment:0)。

        ## 第一部分

        - [x] 任务一
        - [ ] 任务二

        > 引用摘要行一
        > 引用摘要行二

        ```swift
        let fixed = 123
        ```

        | 列一 | 列二 |
        | --- | --- |
        | A | B |

        ## 第二部分
        """ + "\n\n"

        let initialSource = frozenPrefix + "开始输出尾部"
        let baseline = ChatMarkdownDocument(
            source: initialSource,
            streaming: true,
            allowsAttachmentLinks: true
        )
        // Frozen prefix contains 7 blocks before the active tail paragraph:
        // [0] para, [1] h2, [2] list, [3] quote, [4] code, [5] table, [6] h2
        let frozenCount = 7
        XCTAssertGreaterThan(baseline.blocks.count, frozenCount)
        let baselinePrefixTreeIDs = baseline.blocks.prefix(frozenCount).map { collectSubtreeIDs($0) }
        let baselineSectionIDs = baseline.sections.map(\.id)
        XCTAssertEqual(baselineSectionIDs.count, 3)

        let deltas = [
            "内容一，",
            "内容二。",
            "\n\n**正在流式加粗",
            "的句子",
            "** 收尾。",
            "\n\n### 子标题 A\n\n",
            "第一段说明",
            "继续补充细节。",
            "\n\n- 列表项 1",
            "\n- 列表项 2",
            "\n  - 嵌套子项",
            "\n\n```sh\n",
            "echo step 1\n",
            "echo step 2\n",
            "```\n\n",
            "| K | V |\n",
            "| - | - |\n",
            "| x | 1 |\n",
            "| y | 2 |\n\n",
            "> 新引用第一行\n",
            "> 新引用第二行\n\n",
            "### 子标题 B\n\n",
            "最后一段前半部分，",
            "中间部分，",
            "全部完成。"
        ]
        XCTAssertEqual(deltas.count, 25)

        var current = initialSource
        for (step, delta) in deltas.enumerated() {
            current += delta
            let raw = normalizeChatMarkdown(current)
            let effective = effectiveChatMarkdownSource(current, streaming: true, normalized: raw)
            let doc = ChatMarkdownDocument.cached(
                effectiveSource: effective,
                rawDisplaySource: raw,
                allowsAttachmentLinks: true,
                streaming: true
            )
            assertAllBlockIDsUnique(in: doc)
            XCTAssertGreaterThanOrEqual(doc.blocks.count, frozenCount, "Step \(step) lost prefix blocks")
            XCTAssertEqual(
                doc.blocks.prefix(frozenCount).map { collectSubtreeIDs($0) },
                baselinePrefixTreeIDs,
                "Frozen prefix block/descendant IDs drifted at delta \(step)"
            )
            XCTAssertEqual(
                Array(doc.sections.prefix(baselineSectionIDs.count).map(\.id)),
                baselineSectionIDs,
                "Frozen prefix section IDs drifted at delta \(step)"
            )
        }

        // Phase flip streaming: true -> false must keep every frozen ID identical as well.
        let finalized = ChatMarkdownDocument(
            source: current,
            streaming: false,
            allowsAttachmentLinks: true
        )
        assertAllBlockIDsUnique(in: finalized)
        XCTAssertEqual(
            finalized.blocks.prefix(frozenCount).map { collectSubtreeIDs($0) },
            baselinePrefixTreeIDs
        )
        XCTAssertEqual(
            Array(finalized.sections.prefix(baselineSectionIDs.count).map(\.id)),
            baselineSectionIDs
        )
    }

    func testLongStreamingReplyReusesFrozenBlocksAndAvoidsQuadraticReparse() {
        let fullReply = buildLongMultiSectionReply()
        XCTAssertGreaterThanOrEqual(fullReply.count, 6_000, "Fixture should exceed 6,000 characters")

        ChatMarkdownDocument.resetCachesForTesting()

        // Simulate 400 chars/sec streaming in ~30-char chunks (~200+ deltas).
        let chunkSize = 30
        var offset = fullReply.startIndex
        var deltaCount = 0
        var naiveQuadraticChars = 0

        while offset < fullReply.endIndex {
            let next = fullReply.index(offset, offsetBy: chunkSize, limitedBy: fullReply.endIndex) ?? fullReply.endIndex
            let prefix = String(fullReply[..<next])
            let raw = normalizeChatMarkdown(prefix)
            let effective = effectiveChatMarkdownSource(prefix, streaming: true, normalized: raw)
            _ = ChatMarkdownDocument.cached(
                effectiveSource: effective,
                rawDisplaySource: raw,
                allowsAttachmentLinks: true,
                streaming: true
            )
            naiveQuadraticChars += prefix.count
            deltaCount += 1
            offset = next
        }

        let finalRaw = normalizeChatMarkdown(fullReply)
        let streamedFinal = ChatMarkdownDocument.cached(
            effectiveSource: finalRaw,
            rawDisplaySource: finalRaw,
            allowsAttachmentLinks: true,
            streaming: false
        )

        let metrics = ChatMarkdownDocument.parseMetrics
        XCTAssertGreaterThan(deltaCount, 180)
        XCTAssertEqual(metrics.fullDocumentParses, 0)
        XCTAssertGreaterThan(metrics.blockCacheHits, 1_000)

        let totalBlockLookups = metrics.blockCacheHits + metrics.blocksParsed
        let hitRate = Double(metrics.blockCacheHits) / Double(max(1, totalBlockLookups))
        XCTAssertGreaterThan(hitRate, 0.85, "Expected high frozen-block hit rate, got \(hitRate)")
        XCTAssertGreaterThan(
            metrics.reusedCharacterCount,
            metrics.parsedCharacterCount * 3,
            "Reused characters (\(metrics.reusedCharacterCount)) should greatly exceed parsed (\(metrics.parsedCharacterCount))"
        )
        XCTAssertLessThan(
            metrics.parsedCharacterCount,
            naiveQuadraticChars / 4,
            "Incremental parsed chars (\(metrics.parsedCharacterCount)) should be far below naive O(N^2) (\(naiveQuadraticChars))"
        )

        // Verify final document matches a clean one-shot parse.
        ChatMarkdownDocument.resetCachesForTesting()
        let oneShot = ChatMarkdownDocument(source: fullReply, streaming: false, allowsAttachmentLinks: true)
        XCTAssertEqual(streamedFinal.blocks, oneShot.blocks)
        XCTAssertEqual(streamedFinal.sections, oneShot.sections)
        XCTAssertEqual(streamedFinal.selectionText, oneShot.selectionText)
    }

    func testLinkReferenceDefinitionsFallbackMatchesFullDocumentParse() {
        let source = """
        请查看 [完整规范][spec-link] 与 [变更记录][notes]。

        ## 说明

        正文引用不会丢失链接目标。

        [spec-link]: https://example.com/spec
        [notes]: https://example.com/notes
        """
        let split = ChatMarkdownBlockSplitter.split(source, streaming: false)
        XCTAssertTrue(split.requiresFullDocumentParse)

        let doc = ChatMarkdownDocument(source: source, streaming: false)
        let links = doc.blocks.first?.text.runs.compactMap { $0.link?.absoluteString } ?? []
        XCTAssertEqual(links, ["https://example.com/spec", "https://example.com/notes"])
    }

    func testConcurrentPrewarmIsThreadSafeAndPopulatesCaches() async {
        let messages: [(source: String, allowsAttachmentLinks: Bool)] = (0..<24).map { idx in
            let markdown = """
            ## 消息 #\(idx)

            **结论：**第 \(idx) 条回复包含 [附件](kite-attachment:\(idx)) 和 [外部链接](https://example.com/\(idx))。

            - [x] 已验证核心指标 \(idx)
            - [ ] 待观察长对话滚动

            | 项 | 数值 | 状态 |
            | :--- | :---: | ---: |
            | 批次 \(idx) | `\(idx * 17)` | **正常** |
            | 延迟 | \(12 + idx)ms | 通过 |

            ```swift
            let messageIndex = \(idx)
            ```
            """
            return (markdown, idx % 2 == 0)
        }

        ChatMarkdownDocument.resetCachesForTesting()

        // Exercise concurrent GCD prewarming across multiple background threads simultaneously.
        runConcurrentGCDPrewarm(messages)

        // Also exercise Swift concurrency TaskGroup batch prewarming.
        await withTaskGroup(of: Void.self) { group in
            for chunkStart in stride(from: 0, to: messages.count, by: 6) {
                let slice = Array(messages[chunkStart..<min(chunkStart + 6, messages.count)])
                group.addTask {
                    ChatMarkdownDocument.prewarm(sources: slice)
                }
            }
        }

        // Every prewarmed message must now hit documentCache with zero additional parsing.
        ChatMarkdownDocument.resetParseMetrics()
        for item in messages {
            let raw = normalizeChatMarkdown(item.source)
            let doc = ChatMarkdownDocument.cached(
                effectiveSource: raw,
                rawDisplaySource: raw,
                allowsAttachmentLinks: item.allowsAttachmentLinks,
                streaming: false
            )
            XCTAssertFalse(doc.blocks.isEmpty)
            let table = doc.blocks.first {
                if case .table = $0.kind { return true }
                return false
            }
            XCTAssertNotNil(table)
            XCTAssertEqual(table?.tableColumnWidths.count, 3)
            XCTAssertTrue(table?.tableColumnWidths.allSatisfy { $0 >= 48 } == true)
        }

        let metrics = ChatMarkdownDocument.parseMetrics
        XCTAssertEqual(metrics.documentCacheHits, messages.count)
        XCTAssertEqual(metrics.blocksParsed, 0)
        XCTAssertEqual(metrics.fullDocumentParses, 0)
    }

    func testStreamingDocumentCacheDoesNotEvictHistoricalCompletedDocuments() {
        ChatMarkdownDocument.resetCachesForTesting()

        let historical = (0..<20).map { idx in
            "## 历史消息 \(idx)\n\n这是已经完成缓存的对话内容第 \(idx) 条。"
        }
        ChatMarkdownDocument.prewarm(sources: historical)

        // Stream 40 rapid intermediate frames for a new assistant response.
        var active = "## 正在输出\n\n第一段已完成。\n\n"
        for step in 0..<40 {
            active += "增量片段\(step)。"
            let raw = normalizeChatMarkdown(active)
            let effective = effectiveChatMarkdownSource(active, streaming: true, normalized: raw)
            _ = ChatMarkdownDocument.cached(
                effectiveSource: effective,
                rawDisplaySource: raw,
                allowsAttachmentLinks: false,
                streaming: true
            )
        }

        // All 20 historical completed messages should still reside in documentCache.
        ChatMarkdownDocument.resetParseMetrics()
        for source in historical {
            let raw = normalizeChatMarkdown(source)
            _ = ChatMarkdownDocument.cached(
                effectiveSource: raw,
                rawDisplaySource: raw,
                allowsAttachmentLinks: false,
                streaming: false
            )
        }
        let metrics = ChatMarkdownDocument.parseMetrics
        XCTAssertEqual(metrics.documentCacheHits, historical.count)
        XCTAssertEqual(metrics.blocksParsed, 0)
    }

    func testLinkReferenceDefinitionsInsideBlockquoteListAndMultilineLabelsMatchFullParse() {
        let cases: [(name: String, markdown: String)] = [
            (
                "blockquote",
                "[指南][ref]\n\n> [ref]: https://example.com/guide"
            ),
            (
                "list",
                "[文档][list-ref]\n\n- [list-ref]: https://example.com/list"
            ),
            (
                "multiline",
                "[规范][multi\nline]\n\n[multi\nline]: https://example.com/multi"
            )
        ]

        for testCase in cases {
            ChatMarkdownDocument.resetCachesForTesting()
            let split = ChatMarkdownBlockSplitter.split(testCase.markdown, streaming: true)
            XCTAssertTrue(
                split.requiresFullDocumentParse,
                "Expected requiresFullDocumentParse for \(testCase.name) link reference definition"
            )

            // Confirmed (`\n`-terminated) definition resolves identically during active streaming,
            // and even without trailing `\n` resolves cleanly on finalization (`streaming: false`).
            let confirmedStreamed = ChatMarkdownDocument(source: testCase.markdown + "\n", streaming: true)
            let direct = ChatMarkdownDocument(source: testCase.markdown, streaming: false)
            XCTAssertEqual(confirmedStreamed.blocks, direct.blocks, "Mismatch for \(testCase.name)")
            XCTAssertEqual(confirmedStreamed.selectionText, direct.selectionText, "Selection mismatch for \(testCase.name)")

            let links = confirmedStreamed.blocks.flatMap { block -> [URL] in
                block.text.runs.compactMap(\.link)
            }
            XCTAssertFalse(links.isEmpty, "Expected resolved link URL in first paragraph for \(testCase.name)")
        }
    }

    @MainActor
    func testM1FinalizedPromotionOutsideEquatableShortCircuitAndOptInMetrics() throws {
        // 1. Parse metrics remain disabled (zero increments) unless explicitly enabled.
        ChatMarkdownDocument.setParseMetricsEnabled(false)
        ChatMarkdownDocument.resetCachesForTesting()
        let disabledSample = "## 指标默认关闭\n\n确认未启用测试统计时不会递增解析计数。"
        _ = ChatMarkdownDocument.cached(
            effectiveSource: disabledSample,
            rawDisplaySource: disabledSample,
            allowsAttachmentLinks: false,
            streaming: false
        )
        XCTAssertEqual(ChatMarkdownDocument.parseMetrics, ChatMarkdownParseMetrics())

        // 2. Enable metrics and verify streaming -> finalized promotion survives clearing streamingDocumentCache.
        ChatMarkdownDocument.setParseMetricsEnabled(true)
        ChatMarkdownDocument.resetCachesForTesting()

        let completedSource = "## 阶段晋升验证\n\n已完成**定稿晋升。**流式缓存清空后仍应命中定稿缓存。"
        let hosting = NSHostingView(
            rootView: ChatMarkdown(source: completedSource, streaming: true)
                .frame(width: 480, alignment: .topLeading)
        )
        hosting.layoutSubtreeIfNeeded()
        _ = hosting.fittingSize

        // Flip ONLY `streaming: true -> false`: EquatableView short-circuits drawing, yet promotion must still run.
        ChatMarkdownDocument.resetParseMetrics()
        hosting.rootView = ChatMarkdown(source: completedSource, streaming: false)
            .frame(width: 480, alignment: .topLeading)
        hosting.layoutSubtreeIfNeeded()
        _ = hosting.fittingSize

        // Clear the streaming cache completely; subsequent finalized read must hit documentCache with 0 reparses.
        ChatMarkdownDocument.clearStreamingCacheForTesting()
        let rawDisplay = normalizeChatMarkdown(completedSource)
        let finalized = ChatMarkdownDocument.cached(
            effectiveSource: rawDisplay,
            rawDisplaySource: rawDisplay,
            allowsAttachmentLinks: false,
            streaming: false
        )
        XCTAssertFalse(finalized.blocks.isEmpty)
        let metricsAfterPromotion = ChatMarkdownDocument.parseMetrics
        XCTAssertEqual(metricsAfterPromotion.blocksParsed, 0)
        XCTAssertEqual(metricsAfterPromotion.fullDocumentParses, 0)
        XCTAssertGreaterThanOrEqual(metricsAfterPromotion.documentCacheHits, 1)

        // 3. Also verify promotion when SwiftUI short-circuits through ChatMarkdown.== directly.
        ChatMarkdownDocument.resetCachesForTesting()
        let eqSource = "## 等价短路晋升\n\n直接通过相等性比较切到定稿阶段。"
        let eqRaw = normalizeChatMarkdown(eqSource)
        _ = ChatMarkdownDocument.cached(
            effectiveSource: eqRaw,
            rawDisplaySource: eqRaw,
            allowsAttachmentLinks: false,
            streaming: true
        )
        ChatMarkdownDocument.resetParseMetrics()
        XCTAssertEqual(
            ChatMarkdown(source: eqSource, streaming: true),
            ChatMarkdown(source: eqSource, streaming: false)
        )
        ChatMarkdownDocument.clearStreamingCacheForTesting()
        _ = ChatMarkdownDocument.cached(
            effectiveSource: eqRaw,
            rawDisplaySource: eqRaw,
            allowsAttachmentLinks: false,
            streaming: false
        )
        let eqMetrics = ChatMarkdownDocument.parseMetrics
        XCTAssertEqual(eqMetrics.blocksParsed, 0)
        XCTAssertEqual(eqMetrics.fullDocumentParses, 0)
        XCTAssertEqual(eqMetrics.documentCacheHits, 1)

        // 4. Confirmable synthetic `**` must NOT be promoted when finalized without a real closing `**`.
        let unclosed = "**正在输出"
        let streamingDoc = ChatMarkdownDocument(source: unclosed, streaming: true, authoritativeSource: "**正在输出**\n")
        let finalizedUnclosed = ChatMarkdownDocument(source: unclosed, streaming: false)
        XCTAssertEqual(String(try XCTUnwrap(streamingDoc.blocks.first?.text.characters)), "正在输出")
        XCTAssertEqual(String(try XCTUnwrap(finalizedUnclosed.blocks.first?.text.characters)), "**正在输出")
        XCTAssertNotEqual(
            finalizedUnclosed.blocks.first?.text.runs.first?.inlinePresentationIntent?.contains(.stronglyEmphasized),
            true
        )
    }

    func testM2ContainerFencesAndLinkReferenceDefinitionsWithResolvedURLs() throws {
        // M2 minimal counterexample 1: pseudo-definition + CJK bold inside list/blockquote fenced code.
        let falseCases: [(name: String, markdown: String)] = [
            (
                "list-tilde-fence",
                """
                - ~~~md
                  [fake]: /code
                  **完成。**Kite
                  ~~~
                """
            ),
            (
                "list-backtick-fence",
                """
                - ```md
                  [fake]: /code
                  **完成。**Kite
                  ```
                """
            ),
            (
                "quote-list-tilde-fence",
                """
                > - ~~~md
                >   [fake]: /code
                >   **完成。**Kite
                >   ~~~
                """
            ),
            (
                "quote-list-backtick-fence",
                """
                > - ```md
                >   [fake]: /code
                >   **完成。**Kite
                >   ```
                """
            )
        ]

        for testCase in falseCases {
            for streaming in [true, false] {
                let split = ChatMarkdownBlockSplitter.split(testCase.markdown, streaming: streaming)
                XCTAssertFalse(
                    split.requiresFullDocumentParse,
                    "Pseudo-definition inside container fence must not trigger full parse (\(testCase.name), streaming=\(streaming))"
                )
            }
            // M3: CJK normalization must NOT rewrite `**完成。**Kite` inside a list/blockquote code fence.
            XCTAssertEqual(
                normalizeChatMarkdown(testCase.markdown),
                testCase.markdown,
                "CJK normalization must leave fenced code inside containers untouched (\(testCase.name))"
            )
            let doc = ChatMarkdownDocument(source: testCase.markdown, streaming: false)
            let reference = ChatMarkdownDocument.parseSliceBlocks(
                effectiveSource: testCase.markdown,
                rawDisplaySource: testCase.markdown,
                allowsAttachmentLinks: false,
                baseTopIndex: 0
            )
            XCTAssertEqual(doc.blocks, reference, "Blocks mismatch for \(testCase.name)")
        }

        // M2 minimal counterexample 2: real definition after closing fence or exiting list without closing fence.
        let trueRelativeCases: [(name: String, markdown: String)] = [
            (
                "list-tilde-closed",
                """
                [看][r]

                - ~~~
                  code
                  ~~~

                [r]: /real
                """
            ),
            (
                "list-backtick-closed",
                """
                [看][r]

                - ```
                  code
                  ```

                [r]: /real
                """
            ),
            (
                "quote-list-tilde-closed",
                """
                [看][r]

                > - ~~~
                >   code
                >   ~~~

                [r]: /real
                """
            ),
            (
                "quote-list-backtick-closed",
                """
                [看][r]

                > - ```
                >   code
                >   ```

                [r]: /real
                """
            ),
            (
                "list-tilde-unclosed-exit",
                """
                [看][r]

                - ~~~
                  code

                [r]: /real
                """
            ),
            (
                "list-backtick-unclosed-exit",
                """
                [看][r]

                - ```
                  code

                [r]: /real
                """
            ),
            (
                "quote-list-tilde-unclosed-exit",
                """
                [看][r]

                > - ~~~
                >   code

                [r]: /real
                """
            ),
            (
                "quote-list-backtick-unclosed-exit",
                """
                [看][r]

                > - ```
                >   code

                [r]: /real
                """
            ),
            (
                "quote-list-definition",
                "[看][r]\n\n> - [r]: /real"
            ),
            (
                "footnote-definition",
                "正文引用[^n]\n\n[^n]: note"
            ),
            (
                "long-ordered-list-multiline-label",
                "[看][multi\nline]\n\n100. [multi\n     line]: /real"
            )
        ]

        let expectedURL = try XCTUnwrap(URL(string: "https://example.com/real"))
        for testCase in trueRelativeCases {
            // Check exact relative `/real` form from specification.
            for streaming in [true, false] {
                let split = ChatMarkdownBlockSplitter.split(testCase.markdown, streaming: streaming)
                XCTAssertTrue(
                    split.requiresFullDocumentParse,
                    "Expected requiresFullDocumentParse=true for \(testCase.name) (streaming=\(streaming))"
                )
            }

            // Check resolved external URL in the first paragraph for streaming, finalized, and rewrite flows.
            guard testCase.markdown.contains("/real") else { continue }
            let externalMarkdown = testCase.markdown.replacingOccurrences(of: "/real", with: expectedURL.absoluteString)
            ChatMarkdownDocument.resetCachesForTesting()

            // First freeze the first paragraph before the definition arrives, then append the definition.
            let initialPrefix = String(externalMarkdown.prefix(while: { $0 != "\n" })) + "\n\n"
            _ = ChatMarkdownDocument.cached(
                effectiveSource: initialPrefix,
                rawDisplaySource: initialPrefix,
                allowsAttachmentLinks: false,
                streaming: true
            )

            // Confirmed (`\n`-terminated) definition resolves identically during active streaming;
            // unterminated EOF definition resolves identically when finalized (`streaming: false`).
            let streamed = ChatMarkdownDocument(source: externalMarkdown + "\n", streaming: true)
            let finalized = ChatMarkdownDocument(source: externalMarkdown, streaming: false)
            let reference = ChatMarkdownDocument.parseSliceBlocks(
                effectiveSource: normalizeChatMarkdown(externalMarkdown),
                rawDisplaySource: normalizeChatMarkdown(externalMarkdown),
                allowsAttachmentLinks: false,
                baseTopIndex: 0
            )
            XCTAssertEqual(streamed.blocks, reference, "Streamed parse mismatch for \(testCase.name)")
            XCTAssertEqual(finalized.blocks, reference, "Finalized parse mismatch for \(testCase.name)")

            let firstParagraphLinks = try XCTUnwrap(streamed.blocks.first).text.runs.compactMap(\.link)
            XCTAssertEqual(
                firstParagraphLinks,
                [expectedURL],
                "First paragraph link target URL must resolve to \(expectedURL) for \(testCase.name)"
            )
            let finalizedLinks = try XCTUnwrap(finalized.blocks.first).text.runs.compactMap(\.link)
            XCTAssertEqual(
                finalizedLinks,
                [expectedURL],
                "Finalized first paragraph link target URL must resolve to \(expectedURL) for \(testCase.name)"
            )

            // Verify in-place rewrite removing the definition still matches full parse.
            let rewritten = externalMarkdown.replacingOccurrences(of: expectedURL.absoluteString, with: "https://example.com/updated")
            let rewrittenDoc = ChatMarkdownDocument(source: rewritten, streaming: false)
            let rewrittenLinks = try XCTUnwrap(rewrittenDoc.blocks.first).text.runs.compactMap(\.link)
            XCTAssertEqual(rewrittenLinks.map(\.absoluteString), ["https://example.com/updated"])
        }
    }

    func testM3TrailingStrongStabilizationRestrictsToActiveOpenParagraph() throws {
        // Active open paragraph with confirmably closed `**` (`authoritativeSource` closes in same paragraph
        // with a confirming safe trailing char) stabilizes to strong emphasis; unconfirmed `**` stays literal!
        let authClosed = "**正在输出**\n"
        XCTAssertEqual(effectiveChatMarkdownSource("**正在输出", streaming: true, authoritativeSource: authClosed), "**正在输出**")
        XCTAssertEqual(effectiveChatMarkdownSource("**正在输出", streaming: false, authoritativeSource: authClosed), "**正在输出")
        XCTAssertEqual(effectiveChatMarkdownSource("**正在输出", streaming: true), "**正在输出")
        XCTAssertEqual(
            ChatMarkdown(source: "**正在输出", streaming: true, authoritativeCopySource: authClosed),
            ChatMarkdown(source: "**正在输出**", streaming: false, authoritativeCopySource: authClosed),
            "Closing a stabilized strong span with real ** must preserve view equality"
        )

        // Confirmed same-paragraph bold stays stabilized across ALL intermediate trailing characters
        // (` `, `\n`, `\n `, `\`, `*`, `` ` ``, `_`, `~`) with ZERO withdrawal!
        XCTAssertEqual(effectiveChatMarkdownSource("**正在输出 ", streaming: true, authoritativeSource: "**正在输出 下一步**\n"), "**正在输出** ")
        XCTAssertEqual(effectiveChatMarkdownSource("**正在输出\n", streaming: true, authoritativeSource: "**正在输出\n下一步**\n"), "**正在输出**\n")
        XCTAssertEqual(effectiveChatMarkdownSource("**正在输出\n ", streaming: true, authoritativeSource: "**正在输出\n 下一步**\n"), "**正在输出**\n ")
        XCTAssertEqual(effectiveChatMarkdownSource("**正在输出\n   ", streaming: true, authoritativeSource: "**正在输出\n   下一步**\n"), "**正在输出**\n   ")
        XCTAssertEqual(effectiveChatMarkdownSource("> **正在输出\n> ", streaming: true, authoritativeSource: "> **正在输出\n> 下一步**\n"), "> **正在输出**\n> ")
        XCTAssertEqual(effectiveChatMarkdownSource("**正在输出\\", streaming: true, authoritativeSource: "**正在输出\\x**\n"), "**正在输出\\\\**")
        XCTAssertEqual(effectiveChatMarkdownSource("**正在输出*", streaming: true, authoritativeSource: "**正在输出*x**\n"), "**正在输出\\***")
        XCTAssertEqual(effectiveChatMarkdownSource("**正在输出 `code", streaming: true, authoritativeSource: "**正在输出 `code`**\n"), "**正在输出 `code**")
        XCTAssertEqual(effectiveChatMarkdownSource("**bold_", streaming: true, authoritativeSource: "**bold_x**\n"), "**bold_**")
        XCTAssertEqual(effectiveChatMarkdownSource("**bold~", streaming: true, authoritativeSource: "**bold~x**\n"), "**bold~**")
        XCTAssertEqual(effectiveChatMarkdownSource("**bold`", streaming: true, authoritativeSource: "**bold`x**\n"), "**bold`**")

        // Unconfirmed strong (closed ONLY after a blank line, broken right-flanking like `**bold!**xyz`,
        // Rule-9 broken `**bold****xyz`, or EOF-unterminated `**bold**` without next char) must stay literal!
        XCTAssertEqual(effectiveChatMarkdownSource("**bold", streaming: true, authoritativeSource: "**bold\n \nNext"), "**bold")
        XCTAssertEqual(effectiveChatMarkdownSource("**bold", streaming: true, authoritativeSource: "**bold\n \nOther**\n"), "**bold")
        XCTAssertEqual(effectiveChatMarkdownSource("**bold!", streaming: true, authoritativeSource: "**bold!**xyz"), "**bold!")
        XCTAssertEqual(effectiveChatMarkdownSource("**bold", streaming: true, authoritativeSource: "**bold****xyz"), "**bold")
        XCTAssertEqual(effectiveChatMarkdownSource("**bold", streaming: true, authoritativeSource: "**bold*xyz"), "**bold")
        XCTAssertEqual(effectiveChatMarkdownSource("**bold\n ", streaming: true, authoritativeSource: "**bold\n \nNext"), "**bold\n ")
        XCTAssertEqual(effectiveChatMarkdownSource("**bold\n \n", streaming: true, authoritativeSource: "**bold\n \nNext"), "**bold\n \n")

        // Escaped stars, closed code spans, blank-line-terminated paragraphs, indented/fenced code, and
        // unrelated paragraphs must NOT receive synthetic closing `**` even when authoritativeSource appends `**\n`.
        let unchangedCases: [String] = [
            "**正在输出\n\n",
            "\\*\\*正在输出",
            "`**正在输出`",
            "**前段\n# 标题\n尾段",
            "- ~~~md\n  **正在输出",
            "> - ```md\n>   **正在输出",
            "    **正在输出",
            "- item\n\n      **正在输出"
        ]
        for input in unchangedCases {
            let normalized = normalizeChatMarkdown(input)
            XCTAssertEqual(
                effectiveChatMarkdownSource(input, streaming: true, normalized: normalized, authoritativeSource: input + " end**\n"),
                normalized,
                "Unexpected synthetic ** appended to: \(input)"
            )
        }

        // Verify `ChatTimeline.streamingAssistantID` excludes finalized assistant replies once a new turn starts.
        var timeline = ChatTimeline()
        let prevAsk = ItemInfo(id: "u1", role: .user, blocks: [.text(text: "Turn 1")], intermediate: false, origin: nil)
        let prevReply = ItemInfo(id: "a1", role: .assistant, blocks: [.text(text: "**未闭合定稿")], intermediate: false, origin: nil)
        let nextAsk = ItemInfo(id: "u2", role: .user, blocks: [.text(text: "Turn 2")], intermediate: false, origin: nil)
        let nextReply = ItemInfo(id: "a2", role: .assistant, blocks: [.text(text: "**正在回复")], intermediate: false, origin: nil)

        XCTAssertTrue(timeline.apply(ConversationDeltaInfo(
            context: "h/s", revision: 1, reset: true,
            edits: [ConversationEditInfo(at: 0, remove: 0, items: [prevAsk, prevReply])]
        )))
        XCTAssertEqual(timeline.streamingAssistantID, "a1")

        XCTAssertTrue(timeline.apply(ConversationDeltaInfo(
            context: "h/s", revision: 2, reset: false,
            edits: [ConversationEditInfo(at: 2, remove: 0, items: [nextAsk])]
        )))
        XCTAssertEqual(timeline.lastAssistantID, "a1")
        XCTAssertNil(timeline.streamingAssistantID, "Previous turn's finalized reply must not be marked streaming once u2 arrives")

        XCTAssertTrue(timeline.apply(ConversationDeltaInfo(
            context: "h/s", revision: 3, reset: false,
            edits: [ConversationEditInfo(at: 3, remove: 0, items: [nextReply])]
        )))
        XCTAssertEqual(timeline.streamingAssistantID, "a2")
    }

    func testB1CJKNormalizationPreservesLinkDestinationsAndDefinitions() throws {
        let linkCases: [(name: String, markdown: String, expectedRawURL: String)] = [
            (
                "inline-nested-parens",
                "[x](https://a.test/(v)/**中文。**x)",
                "https://a.test/(v)/**中文。**x"
            ),
            (
                "inline-escaped-paren",
                "[x](https://a.test/a\\)/**中文。**x)",
                "https://a.test/a)/**中文。**x"
            ),
            (
                "inline-angle-bracket-nested-parens",
                "[x](<https://a.test/(v)/**中文。**x>)",
                "https://a.test/(v)/**中文。**x"
            ),
            (
                "inline-angle-bracket-unbalanced-paren",
                "[x](<https://a.test/(v/**中文。**x>)",
                "https://a.test/(v/**中文。**x"
            ),
            (
                "inline-nested-parens-with-title",
                "[x](https://a.test/(v)/**中文。**x \"title)end\")",
                "https://a.test/(v)/**中文。**x"
            ),
            (
                "autolink-angle-bracket",
                "<https://a.test/(v)/**中文。**x>",
                "https://a.test/(v)/**中文。**x"
            ),
            (
                "ref-def-bare",
                "[x][r]\n\n[r]: https://a.test/**中文。**x",
                "https://a.test/**中文。**x"
            ),
            (
                "ref-def-angle-bracket",
                "[x][r]\n\n[r]: <https://a.test/(v)/**中文。**x>",
                "https://a.test/(v)/**中文。**x"
            ),
            (
                "ref-def-inside-blockquote-and-list",
                "[x][r]\n\n> - [r]: https://a.test/**中文。**x",
                "https://a.test/**中文。**x"
            ),
            (
                "ref-def-multiline-label",
                "[x][multi\nline]\n\n[multi\nline]: https://a.test/**中文。**x",
                "https://a.test/**中文。**x"
            ),
            (
                "ref-def-ordered-list-multiline-label",
                "[x][multi\nline]\n\n100. [multi\n     line]: https://a.test/**中文。**x",
                "https://a.test/**中文。**x"
            ),
            (
                "ref-def-next-line-dest",
                "[x][r]\n\n[r]:\n  https://a.test/**中文。**x",
                "https://a.test/**中文。**x"
            )
        ]

        for testCase in linkCases {
            XCTAssertEqual(
                normalizeChatMarkdown(testCase.markdown),
                testCase.markdown,
                "CJK normalization must not alter link destination for \(testCase.name)"
            )
            let expectedURL = try XCTUnwrap(
                URL(string: testCase.expectedRawURL),
                "Expected valid URL for \(testCase.name)"
            )
            for streaming in [false, true] {
                ChatMarkdownDocument.resetCachesForTesting()
                let doc = ChatMarkdownDocument(source: testCase.markdown, streaming: streaming)
                let links = doc.blocks.flatMap { collectLinks(in: $0) }
                XCTAssertEqual(
                    links,
                    [expectedURL],
                    "Resolved link URL mismatch for \(testCase.name) (streaming=\(streaming))"
                )
                let resolved = try XCTUnwrap(
                    links.first,
                    "Expected resolved link for \(testCase.name) (streaming=\(streaming))"
                )
                XCTAssertEqual(
                    resolved.absoluteString,
                    expectedURL.absoluteString,
                    "Resolved link absoluteString mismatch for \(testCase.name) (streaming=\(streaming))"
                )
                XCTAssertEqual(
                    resolved.absoluteString.removingPercentEncoding,
                    testCase.expectedRawURL,
                    "Resolved link must preserve exact unspaced destination for \(testCase.name)"
                )
                XCTAssertFalse(
                    resolved.absoluteString.contains("%20") || resolved.absoluteString.contains(" "),
                    "Resolved link must not contain injected space for \(testCase.name): \(resolved.absoluteString)"
                )
            }
        }

        // Image destinations with nested parentheses must also stay intact.
        let imageMarkdown = "![图](https://a.test/(v)/**中文。**x)"
        XCTAssertEqual(normalizeChatMarkdown(imageMarkdown), imageMarkdown)
        let imageAttributed = try AttributedString(
            markdown: normalizeChatMarkdown(imageMarkdown),
            options: .init(interpretedSyntax: .full)
        )
        let imageURLs = imageAttributed.runs.compactMap(\.imageURL)
        let expectedImageURL = try XCTUnwrap(URL(string: "https://a.test/(v)/**中文。**x"))
        XCTAssertEqual(imageURLs, [expectedImageURL])

        // B-1 R2: Reference link and image keys containing CJK strong punctuation must stay intact
        // across full, collapsed, shortcut, fallback-invalid-inline, heading, and table forms.
        let refDefSuffix = "\n\n[**中文。**x]: https://a.test"
        let expectedRefURL = try XCTUnwrap(URL(string: "https://a.test"))
        let expectedAltURL = try XCTUnwrap(URL(string: "https://b.test"))
        let refLinkForms: [(name: String, markdown: String, expectedLinkURLs: [URL], expectedImageURLs: [URL])] = [
            ("full-link", "[x][**中文。**x]\(refDefSuffix)", [expectedRefURL], []),
            ("full-link-same-label", "[**中文。**x][**中文。**x]\(refDefSuffix)", [expectedRefURL], []),
            ("collapsed-link", "[**中文。**x][]\(refDefSuffix)", [expectedRefURL], []),
            ("shortcut-link", "[**中文。**x]\(refDefSuffix)", [expectedRefURL], []),
            ("shortcut-link-fallback-bad-url", "[**中文。**x](bad url)\(refDefSuffix)", [expectedRefURL], []),
            ("shortcut-link-fallback-open-paren", "[**中文。**x](\(refDefSuffix)", [expectedRefURL], []),
            ("shortcut-link-fallback-unclosed-bracket", "[**中文。**x][unclosed\(refDefSuffix)", [expectedRefURL], []),
            ("shortcut-link-case-folded", "[**中文。**X]\(refDefSuffix)", [expectedRefURL], []),
            ("full-image", "![x][**中文。**x]\(refDefSuffix)", [], [expectedRefURL]),
            ("full-image-same-label", "![**中文。**x][**中文。**x]\(refDefSuffix)", [], [expectedRefURL]),
            ("collapsed-image", "![**中文。**x][]\(refDefSuffix)", [], [expectedRefURL]),
            ("shortcut-image", "![**中文。**x]\(refDefSuffix)", [], [expectedRefURL]),
            ("shortcut-image-fallback-bad-url", "![**中文。**x](bad url)\(refDefSuffix)", [], [expectedRefURL]),
            ("shortcut-image-fallback-open-paren", "![**中文。**x](\(refDefSuffix)", [], [expectedRefURL]),
            ("undefined-full-ref", "[**中文。**x][missing]\(refDefSuffix)", [], []),
            ("heading-ref-link", "## [x][**中文。**x]\(refDefSuffix)", [expectedRefURL], []),
            ("table-ref-link", "| Col |\n| --- |\n| [x][**中文。**x] |\(refDefSuffix)", [expectedRefURL], []),
            ("backward-def", "[**中文。**x]: https://a.test\n\n[x][**中文。**x]", [expectedRefURL], []),
            // B-1 R3: Definition matching only the space-inserted label must NOT turn unspaced text into links/images.
            ("spaced-def-shortcut-link", "[**中文。**x]\n\n[**中文。** x]: https://a.test", [], []),
            ("spaced-def-collapsed-link", "[**中文。**x][]\n\n[**中文。** x]: https://a.test", [], []),
            ("spaced-def-full-link", "[a][**中文。**x]\n\n[**中文。** x]: https://a.test", [], []),
            ("spaced-def-fallback-bad-url", "[**中文。**x](bad url)\n\n[**中文。** x]: https://a.test", [], []),
            ("spaced-def-fallback-open-paren", "[**中文。**x](\n\n[**中文。** x]: https://a.test", [], []),
            ("spaced-def-shortcut-image", "![**中文。**x]\n\n[**中文。** x]: https://a.test", [], []),
            ("spaced-def-collapsed-image", "![**中文。**x][]\n\n[**中文。** x]: https://a.test", [], []),
            ("spaced-def-full-image", "![a][**中文。**x]\n\n[**中文。** x]: https://a.test", [], []),
            ("spaced-def-outer-opener", "**前缀[中文。**x]\n\n[中文。** x]: https://a.test", [], []),
            ("spaced-def-multi-strong", "[**甲。**a **乙。**b]\n\n[**甲。** a **乙。**b]: https://a.test", [], []),
            ("spaced-def-nested-inline-link", "[foo [**中文。**x]](https://b.test)\n\n[**中文。** x]: https://a.test", [expectedAltURL], []),
            ("spaced-def-valid-inline-control", "[**中文。**x](https://b.test)\n\n[**中文。** x]: https://a.test", [expectedAltURL], [])
        ]

        func collapseAdjacent(_ urls: [URL]) -> [URL] {
            var out: [URL] = []
            for url in urls where out.last != url {
                out.append(url)
            }
            return out
        }

        for refCase in refLinkForms {
            let normalized = normalizeChatMarkdown(refCase.markdown)
            let originalAttr = try AttributedString(
                markdown: refCase.markdown,
                options: .init(interpretedSyntax: .full)
            )
            let normalizedAttr = try AttributedString(
                markdown: normalized,
                options: .init(interpretedSyntax: .full)
            )
            let originalLinks = collapseAdjacent(originalAttr.runs.compactMap(\.link))
            let normalizedLinks = collapseAdjacent(normalizedAttr.runs.compactMap(\.link))
            let originalImages = collapseAdjacent(originalAttr.runs.compactMap(\.imageURL))
            let normalizedImages = collapseAdjacent(normalizedAttr.runs.compactMap(\.imageURL))
            XCTAssertEqual(
                normalizedLinks,
                originalLinks,
                "Normalized link targets diverged from original for \(refCase.name): \(normalized)"
            )
            XCTAssertEqual(
                normalizedLinks,
                refCase.expectedLinkURLs,
                "Expected link URLs for \(refCase.name): \(normalized)"
            )
            XCTAssertEqual(
                normalizedImages,
                originalImages,
                "Normalized image targets diverged from original for \(refCase.name): \(normalized)"
            )
            XCTAssertEqual(
                normalizedImages,
                refCase.expectedImageURLs,
                "Expected image URLs for \(refCase.name): \(normalized)"
            )
            if !refCase.expectedLinkURLs.isEmpty {
                ChatMarkdownDocument.resetCachesForTesting()
                let doc = ChatMarkdownDocument(source: refCase.markdown, streaming: false)
                XCTAssertEqual(
                    collapseAdjacent(doc.blocks.flatMap { collectLinks(in: $0) }),
                    refCase.expectedLinkURLs,
                    "ChatMarkdownDocument link mismatch for \(refCase.name)"
                )
            }
        }

        // Prose surrounding links, link labels, prose after reference definitions, code spans with trailing `\`,
        // and bare `<` comparisons must still normalize CJK strong punctuation properly.
        let linkLabelAndDest = "[**结论。**继续](https://a.test/(v)/**中文。**x)**后续。**补充"
        XCTAssertEqual(
            normalizeChatMarkdown(linkLabelAndDest),
            "[**结论。** 继续](https://a.test/(v)/**中文。**x)**后续。** 补充"
        )
        let linkLabelDoc = ChatMarkdownDocument(source: linkLabelAndDest, streaming: false)
        let labelDocLinks = linkLabelDoc.blocks.flatMap { collectLinks(in: $0) }
        XCTAssertEqual(labelDocLinks, [expectedImageURL])
        XCTAssertTrue(linkLabelDoc.selectionText.contains("结论。 继续"))
        XCTAssertTrue(linkLabelDoc.selectionText.contains("后续。 补充"))

        let refThenProse = "[x][r]\n\n[r]: https://a.test/**中文。**x\n**结论。**继续"
        XCTAssertEqual(
            normalizeChatMarkdown(refThenProse),
            "[x][r]\n\n[r]: https://a.test/**中文。**x\n**结论。** 继续"
        )
        let refThenProseDoc = ChatMarkdownDocument(source: refThenProse, streaming: false)
        let refThenProseLinks = refThenProseDoc.blocks.flatMap { collectLinks(in: $0) }
        XCTAssertEqual(refThenProseLinks, [try XCTUnwrap(URL(string: "https://a.test/**中文。**x"))])
        XCTAssertTrue(refThenProseDoc.selectionText.contains("结论。 继续"))

        XCTAssertEqual(
            normalizeChatMarkdown("`foo\\` **结论。**继续"),
            "`foo\\` **结论。** 继续"
        )
        XCTAssertEqual(
            normalizeChatMarkdown("a < b **结论。**继续 > c"),
            "a < b **结论。** 继续 > c"
        )
    }

    @MainActor
    func testStreamingPartialClosingCodeFenceDoesNotFlashPhantomLineOrCollapseHeight() {
        let body = "Intro\n\n```swift\nfunc measure() -> CGFloat {\n    return 42\n}\n"

        // Partial closing fence lookahead holds back unterminated provisional ` / `` / ``` / ~ / ~~ / ~~~
        // until `\n` confirms `.fenceCloser` (so ```x never prematurely closes & bursts 4 chars, and real ```\n
        // closes cleanly with 0pt spike/collapse!).
        let bodyCount = ChatGraphemeBuffer(body).totalGraphemes
        XCTAssertEqual(ChatGraphemeBuffer(body + "`").safeRevealableCount(streaming: true), bodyCount)
        XCTAssertEqual(ChatGraphemeBuffer(body + "``").safeRevealableCount(streaming: true), bodyCount)
        XCTAssertEqual(ChatGraphemeBuffer(body + "   ``").safeRevealableCount(streaming: true), bodyCount)
        XCTAssertEqual(ChatGraphemeBuffer(body + "```").safeRevealableCount(streaming: true), bodyCount)
        XCTAssertEqual(ChatGraphemeBuffer(body + "```\n").safeRevealableCount(streaming: true), bodyCount + 4)

        // Tilde, 4-backtick, and blockquoted fences follow the exact same lookahead rule.
        let tildeBody = "Intro\n\n~~~sh\necho ok\n"
        let tildeCount = ChatGraphemeBuffer(tildeBody).totalGraphemes
        XCTAssertEqual(ChatGraphemeBuffer(tildeBody + "~").safeRevealableCount(streaming: true), tildeCount)
        XCTAssertEqual(ChatGraphemeBuffer(tildeBody + "~~").safeRevealableCount(streaming: true), tildeCount)
        XCTAssertEqual(ChatGraphemeBuffer(tildeBody + "~~~").safeRevealableCount(streaming: true), tildeCount)
        XCTAssertEqual(ChatGraphemeBuffer(tildeBody + "~~~\n").safeRevealableCount(streaming: true), tildeCount + 4)

        let quadBody = "````md\n```\ncode\n"
        let quadCount = ChatGraphemeBuffer(quadBody).totalGraphemes
        XCTAssertEqual(ChatGraphemeBuffer(quadBody + "```").safeRevealableCount(streaming: true), quadCount)
        XCTAssertEqual(ChatGraphemeBuffer(quadBody + "````").safeRevealableCount(streaming: true), quadCount)
        XCTAssertEqual(ChatGraphemeBuffer(quadBody + "````\n").safeRevealableCount(streaming: true), quadCount + 5)

        let quotedBody = "> ```swift\n> let x = 1\n"
        let quotedCount = ChatGraphemeBuffer(quotedBody).totalGraphemes
        XCTAssertEqual(ChatGraphemeBuffer(quotedBody + "> ``").safeRevealableCount(streaming: true), quotedCount)
        XCTAssertEqual(ChatGraphemeBuffer(quotedBody + "> ```\n").safeRevealableCount(streaming: true), quotedCount + 6)

        // Non-streaming (finalized) rendering is 100% lossless and untouched.
        XCTAssertEqual(effectiveChatMarkdownSource(body + "``", streaming: false), body + "``")
        XCTAssertEqual(effectiveChatMarkdownSource(tildeBody + "~~", streaming: false), tildeBody + "~~")

        // Verify live rendered height through ChatStreamingRevealController stays monotonic across a real closing fence
        // (zero phantom line spike and zero collapse!).
        let controller = ChatStreamingRevealController()
        let scope = ChatTranscriptScope(host: "h1", conversation: "fence-height")
        let initialItem = ItemInfo(id: "f1", role: .assistant, blocks: [.text(text: body)], intermediate: false, origin: nil)
        controller.ingest(scope: scope, entries: [.message(initialItem)], streamingMessageID: "f1", reducedMotion: false)

        let closingSequence = [body, body + "`", body + "``", body + "```", body + "```\n"]
        let heights: [CGFloat] = closingSequence.map { text in
            let item = ItemInfo(id: "f1", role: .assistant, blocks: [.text(text: text)], intermediate: false, origin: nil)
            controller.ingest(scope: scope, entries: [.message(item)], streamingMessageID: "f1", reducedMotion: false)
            let displayed = controller.displayedMessage(for: item, streaming: true).chatText
            let host = NSHostingView(
                rootView: ChatMarkdown(source: displayed, streaming: true)
                    .frame(width: 380, alignment: .leading)
            )
            host.frame = NSRect(x: 0, y: 0, width: 380, height: 400)
            host.layoutSubtreeIfNeeded()
            return ceil(host.fittingSize.height)
        }
        for i in 1..<heights.count {
            XCTAssertEqual(
                heights[i], heights[0], accuracy: 0.5,
                "Partial closing fence step \(i) must not spike or collapse code block height: \(heights)"
            )
        }

        // Verify ordinary code starting with 2 or 3 backticks (``x or ```x) NEVER bursts multiple
        // RENDERED code characters together in ChatMarkdownDocument (not just raw source!):
        // once `x` confirms ordinary code, each committed draw advances the actual rendered code-block
        // literal strictly 1 character (` -> `` -> ``` -> ```x -> ```x ), including under the ref-def
        // full-document fallback path and blockquote-nested fences!
        func renderedCodeLiteral(from document: ChatMarkdownDocument) -> String {
            func findCode(in blocks: [ChatMarkdownDocument.Block]) -> String? {
                for block in blocks {
                    if case .codeBlock = block.kind {
                        let raw = String(block.text.characters)
                        return raw.last?.isNewline == true ? String(raw.dropLast()) : raw
                    }
                    if let nested = findCode(in: block.children) { return nested }
                }
                return nil
            }
            return findCode(in: document.blocks) ?? ""
        }

        let cases: [(name: String, baseBody: String, linePrefix: String)] = [
            ("top-level", body, ""),
            ("ref-def-fallback", "[ref]: https://example.com\n\n" + body, ""),
            ("blockquote-nested", "> ```swift\n> let value = 1\n", "> ")
        ]
        for testCase in cases {
            let codeCtrl = ChatStreamingRevealController()
            let codeScope = ChatTranscriptScope(host: "h1", conversation: "fence-code-\(testCase.name)")
            let startItem = ItemInfo(id: "f2", role: .assistant, blocks: [.text(text: testCase.baseBody)], intermediate: false, origin: nil)
            codeCtrl.ingest(scope: codeScope, entries: [.message(startItem)], streamingMessageID: "f2", reducedMotion: false)

            let partial3 = ItemInfo(id: "f2", role: .assistant, blocks: [.text(text: testCase.baseBody + testCase.linePrefix + "```")], intermediate: false, origin: nil)
            codeCtrl.ingest(scope: codeScope, entries: [.message(partial3)], streamingMessageID: "f2", reducedMotion: false)
            XCTAssertEqual(codeCtrl.displayedMessage(for: partial3, streaming: true).chatText, testCase.baseBody)

            let ordinary = ItemInfo(id: "f2", role: .assistant, blocks: [.text(text: testCase.baseBody + testCase.linePrefix + "```x \n")], intermediate: false, origin: nil)
            codeCtrl.ingest(scope: codeScope, entries: [.message(ordinary)], streamingMessageID: "f2", reducedMotion: false)

            let baseRendered = renderedCodeLiteral(from: ChatMarkdownDocument(source: testCase.baseBody, streaming: true))
            let baseLinePrefix = baseRendered + "\n"
            var prevVisibleLine = ""
            var drawIdx: UInt64 = 1
            var renderedSteps: [String] = []
            for _ in 0..<32 {
                _ = codeCtrl.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67, drawFrame: drawIdx)
                drawIdx += 1
                let displayed = codeCtrl.displayedMessage(for: ordinary, streaming: true).chatText
                let doc = ChatMarkdownDocument(source: displayed, streaming: true)
                let renderedCode = renderedCodeLiteral(from: doc)
                let currentLine: String
                if renderedCode == baseRendered {
                    currentLine = ""
                } else {
                    XCTAssertTrue(
                        renderedCode.hasPrefix(baseLinePrefix),
                        "Rendered code prefix must stay intact (\(testCase.name)): '\(renderedCode)'"
                    )
                    currentLine = String(renderedCode.dropFirst(baseLinePrefix.count))
                }
                let growth = currentLine.count - prevVisibleLine.count
                XCTAssertGreaterThanOrEqual(
                    growth, 0,
                    "Rendered code text must never shrink on intermediate ``` (\(testCase.name)): '\(prevVisibleLine)' -> '\(currentLine)'"
                )
                XCTAssertLessThanOrEqual(
                    growth, 1,
                    "Ordinary code ```x must NEVER burst >1 RENDERED code char per frame (\(testCase.name)): '\(prevVisibleLine)' -> '\(currentLine)'"
                )
                if growth == 1 {
                    renderedSteps.append(currentLine)
                }
                prevVisibleLine = currentLine
                if currentLine == "```x " { break }
            }
            XCTAssertEqual(
                renderedSteps, ["`", "``", "```", "```x", "```x "],
                "Expected strict 1-by-1 rendered code progression for \(testCase.name)"
            )
        }

        // Verify caching isolation: a streaming open-fence parse for EOF ` ``` ` must NOT poison finalized `streaming: false`.
        ChatMarkdownDocument.resetCachesForTesting()
        let eofFence = "```swift\nlet a = 1\n```"
        let streamCached = ChatMarkdownDocument.cached(effectiveSource: eofFence, rawDisplaySource: eofFence, allowsAttachmentLinks: false, streaming: true)
        let finalCached = ChatMarkdownDocument.cached(effectiveSource: eofFence, rawDisplaySource: eofFence, allowsAttachmentLinks: false, streaming: false)
        XCTAssertTrue(renderedCodeLiteral(from: streamCached).hasSuffix("```"))
        XCTAssertEqual(renderedCodeLiteral(from: finalCached), "let a = 1")
        XCTAssertNotEqual(ChatMarkdown(source: eofFence, streaming: true), ChatMarkdown(source: eofFence, streaming: false))
    }

    @MainActor
    func testStreamingOpenLineSyntaxNeverReParsesWithMultiCharJump() {
        // B-1: Verify that under active streaming (`streaming: true`), unterminated open-line Markdown
        // syntax — thematic breaks (`------xyz`, `***xyz`, `___xyz`, `- - -x`, `* * *x`),
        // Setext underlines (`Title\n---x`, `Title\n===x`), empty ATX headings (`###x`) AND
        // trailing closing ATX hashes (`# Title ###xy`, `# #xy`), empty list markers (`-x`, `1.x`),
        // unconfirmed opening code fences (` ```foo`bar `), unconfirmed GFM table delimiters
        // (`| a | b |\n| --- | ---x`, paragraph-interrupting `Hello\n| a | b |\n| --- | ---x`),
        // and unconfirmed CommonMark §4.7 link reference definitions (`[id]: https://example.org xy`,
        // angle `<...>`, titles, 2-line dest/title, multi-line label, chained, ref-link + def) —
        // NEVER temporarily hide characters or burst >1 rendered character in a single frame!
        func renderedVisibleText(_ doc: ChatMarkdownDocument) -> String {
            func collect(_ blocks: [ChatMarkdownDocument.Block]) -> String {
                blocks.map { block in
                    let own = String(block.text.characters)
                    let kids = collect(block.children)
                    return own + kids
                }.joined(separator: "\n")
            }
            return collect(doc.blocks)
        }

        let plainLineCases: [(name: String, seed: String, append: String, expectedFinalSuffix: String)] = [
            ("thematic-dash", "", "------xyz\n", "------xyz"),
            ("thematic-star", "", "***xyz\n", "***xyz"),
            ("thematic-under", "", "___xyz\n", "___xyz"),
            ("thematic-spaced-dash", "", "- - -x\n", "-x"),
            ("thematic-spaced-star", "", "* * *x\n", "*x"),
            ("setext-dash", "", "Title\n---x\n", "---x"),
            ("setext-equals", "", "Title\n===x\n", "===x"),
            ("atx-no-space", "", "###x\n", "###x"),
            ("atx-closing-hashes", "", "# Title ###xy", "Title ###xy"),
            ("atx-closing-hashes-nl", "", "# Title ###xy\n", "Title ###xy"),
            ("atx-closing-hashes-trailing-ws", "", "# Title #   xy", "Title #   xy"),
            ("atx-empty-closing-single", "", "# #xy", "#xy"),
            ("atx-empty-closing-triple", "", "### ###xy", "###xy"),
            ("atx-closing-in-quote", "", "> # Title ###xy", "Title ###xy"),
            ("atx-closing-in-list", "", "- # Title ###xy", "Title ###xy"),
            ("ordered-no-space", "", "1.x\n", "1.x"),
            ("unordered-no-space", "", "-x\n", "-x"),
            ("invalid-backtick-fence", "", "```foo`bar\n", "```foo`bar"),
            ("blockquote-thematic", "", "> ------xyz\n", "------xyz"),
            ("ref-def-thematic", "[ref]: https://example.com\n\n", "------xyz\n", "------xyz"),
            ("ref-def-single-line", "", "[id]: https://example.org xy", "[id]: https://example.org xy"),
            ("ref-def-single-line-nl", "", "[id]: https://example.org xy\n", "[id]: https://example.org xy"),
            ("ref-def-angle-dest", "", "[id]: <https://example.org> xy", "[id]: https://example.org xy"),
            ("ref-def-angle-nonurl", "", "[id]: <foo> xy", "[id]: <foo> xy"),
            ("ref-def-empty-angle-dest", "", "[id]: <> xy", "[id]: <> xy"),
            ("ref-def-with-title", "", "[id]: https://example.org \"t\" xy", "[id]: https://example.org \"t\" xy"),
            ("ref-def-two-line-dest", "", "[id]:\nhttps://example.org xy", "https://example.org xy"),
            ("ref-def-two-line-title-dquote", "[id]: https://example.org\n", "\"title\" xy", "\"title\" xy"),
            ("ref-def-two-line-title-squote", "[id]: https://example.org\n", "'title' xy", "'title' xy"),
            ("ref-def-two-line-title-paren", "[id]: https://example.org\n", "(title) xy", "(title) xy"),
            ("ref-def-multiline-label", "", "[a\nb]: https://example.org xy", "b]: https://example.org xy"),
            ("ref-def-chained", "[a]: https://a.co\n", "[b]: https://b.co xy", "[b]: https://b.co xy"),
            ("ref-def-in-quote", "", "> [id]: https://example.org xy", "[id]: https://example.org xy"),
            ("ref-def-in-list", "", "- [id]: https://example.org xy", "[id]: https://example.org xy"),
            ("ref-link-plus-invalid-def", "[read][id]\n\n", "[id]: https://example.org xy", "[id]: https://example.org xy"),
            ("ref-link-plus-non-http-def", "[read][id]\n\n", "[id]: reads!", "[id]: reads!"),
            ("gfm-table-delim", "| a | b |\n", "| --- | ---x", "| --- | ---x"),
            ("gfm-table-colon-delim", "| a | b |\n", "| :- | -:x", "| :- | -:x"),
            ("gfm-table-no-outer-pipes", "a | b\n", "--- | ---x", "--- | ---x"),
            ("gfm-table-after-para", "Hello\n| a | b |\n", "| --- | ---x", "| --- | ---x"),
            ("gfm-table-in-quote", "> | a | b |\n", "> | --- | ---x", "| --- | ---x"),
            // B-1 inline closing delimiters at EOF (backticks of all lengths, tildes, underscores, intraword Rule-9 `*`).
            ("inline-backtick-1-to-2", "", "`abc``x", "`abc``x"),
            ("inline-backtick-1-to-3", "", "`abc```x", "`abc```x"),
            ("inline-backtick-2-to-3", "", "``abc```x", "``abc```x"),
            ("inline-backtick-3-to-4", "", "```abc````x", "```abc````x"),
            ("inline-backtick-spaces", "", "` a ``x", "` a ``x"),
            ("inline-backtick-multi-span", "`a` ", "`b``x", "a `b``x"),
            ("inline-backtick-nested-unmatched", "", "`a ``b```x", "`a ``b```x"),
            ("inline-backtick-multiline", "", "`abc\ndef``x", "def``x"),
            ("inline-backtick-in-heading", "", "# `abc``x", "`abc``x"),
            ("inline-backtick-in-quote", "", "> `abc``x", "`abc``x"),
            ("inline-backtick-in-list", "", "- `abc``x", "`abc``x"),
            ("inline-backtick-in-table", "| a | b |\n| - | - |\n", "| 1 | `abc``x", "`abc``x"),
            ("inline-backtick-inside-unclosed-strong", "", "**`abc``x", "`abc``x"),
            ("inline-tilde-1-to-2", "", "~abc~~x", "~abc~~x"),
            ("inline-tilde-2-to-3", "", "~~abc~~~x", "~~abc~~~x"),
            ("inline-tilde-intraword", "", "foo~bar~~x", "foo~bar~~x"),
            ("inline-under-intraword-1", "", "_abc_xy", "_abc_xy"),
            ("inline-under-intraword-2", "", "__abc__xy", "__abc__xy"),
            ("inline-under-extend-3", "", "_abc___xy", "_abc___xy"),
            ("inline-star-intraword-rule9", "", "foo*bar**x", "foo*bar**x"),
            ("inline-star-after-closed-italic", "*first* ", "foo*bar**x", "first foo*bar**x"),
            ("inline-star-after-closed-strong", "**first** ", "foo*bar**x", "first foo*bar**x"),
            ("inline-star-after-closed-triple-double", "***first*** ", "foo**baz***x", "first foobaz*x"),
            ("inline-star-intraword-2-to-5", "", "foo**baz*****x", "foobaz***x"),
            ("inline-star-intraword-1-to-5", "", "foo*baz*****x", "foo*baz*****x"),
            ("inline-star-intraword-3-to-5", "", "foo***baz*****x", "foobaz**x"),
            ("inline-star-intraword-4-to-5", "", "foo****baz*****x", "foo****baz*****x"),
            ("inline-star-after-closed-heading", "# *first* ", "foo**baz***x", "first foobaz*x"),
            ("inline-star-after-closed-table", "| a |\n| - |\n| ***first*** ", "foo**baz***x", "first foobaz*x"),
            // B-1 synthetic strong (`**bold`) consistency across EVERY trailing character + blank-line closure!
            ("strong-unconfirmed-blank-line", "", "**bold\n \nNext", "Next"),
            ("strong-unconfirmed-double-nl", "", "**bold\n\nNext", "Next"),
            ("strong-confirmed-under", "", "**bold_xy**\n", "bold_xy"),
            ("strong-confirmed-tilde", "", "**bold~xy**\n", "bold~xy"),
            ("strong-confirmed-backtick", "", "**bold`xy**\n", "bold`xy"),
            ("strong-confirmed-space", "", "**bold xy**\n", "bold xy"),
            ("strong-confirmed-newline", "", "**bold\nxy**\n", "bold xy"),
            ("strong-confirmed-newline-indent", "", "**bold\n  ab**\n", "bold ab"),
            ("strong-confirmed-quote-newline-space", "", "> **bold\n> ab**\n", "bold ab"),
            ("strong-confirmed-star-literal", "", "**bold*xy**\n", "bold*xy"),
            ("strong-confirmed-space-star", "", "**bold *xy**\n", "*bold xy"),
            ("strong-confirmed-space-double-star", "", "**bold **xy**\n", "**bold xy"),
            ("strong-confirmed-backslash", "", "**bold\\xy**\n", "bold\\xy"),
            ("strong-confirmed-unclosed-link", "", "**bold [a](https://a.co**\n", "bold [a](https://a.co"),
            ("strong-confirmed-unclosed-autolink", "", "**bold <https://a.co**\n", "bold <https://a.co"),
            ("strong-confirmed-setext-dash", "", "**bold\n---xy**\n", "bold ---xy"),
            ("strong-inner-under-intraword", "", "**_abc_xy**\n", "_abc_xy"),
            ("strong-inner-tilde-extend", "", "**~abc~~xy**\n", "~abc~~xy"),
            ("strong-inner-backtick-extend", "", "**`abc``x**\n", "`abc``x")
        ]

        for testCase in plainLineCases {
            let ctrl = ChatStreamingRevealController()
            let scope = ChatTranscriptScope(host: "h1", conversation: "b1-\(testCase.name)")
            if testCase.seed.isEmpty {
                let u0 = ChatEntry.message(ItemInfo(id: "u0", role: .user, blocks: [.text(text: "Go")], intermediate: false, origin: nil))
                ctrl.ingest(scope: scope, entries: [u0], streamingMessageID: nil, reducedMotion: false)
            } else {
                let seedItem = ItemInfo(id: "a1", role: .assistant, blocks: [.text(text: testCase.seed)], intermediate: false, origin: nil)
                ctrl.ingest(scope: scope, entries: [.message(seedItem)], streamingMessageID: "a1", reducedMotion: false)
            }

            let full = testCase.seed + testCase.append
            let item = ItemInfo(id: "a1", role: .assistant, blocks: [.text(text: full)], intermediate: false, origin: nil)
            ctrl.ingest(scope: scope, entries: [.message(item)], streamingMessageID: "a1", reducedMotion: false)

            var prevRendered = renderedVisibleText(ChatMarkdownDocument(source: testCase.seed, streaming: true, authoritativeSource: full))
            var drawFrame: UInt64 = 1
            for _ in 0..<(full.count * 2 + 12) {
                _ = ctrl.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67, drawFrame: drawFrame)
                drawFrame += 1
                let displayed = ctrl.displayedMessage(for: item, streaming: true).chatText
                let doc = ChatMarkdownDocument(source: displayed, streaming: true, authoritativeSource: full)
                let rendered = renderedVisibleText(doc)
                // Ignore synthetic block-join newlines and soft-break spaces when counting rendered chars.
                let prevNoWs = prevRendered.filter { !$0.isWhitespace }
                let curNoWs = rendered.filter { !$0.isWhitespace }
                let growth = curNoWs.count - prevNoWs.count
                // Closing an autolink `<https://...>` strips `<` and `>` (-1), activating/closing real
                // inline syntax (`**` / `*` / `` ` ``) may shrink visible delimiters; ALL cases strictly enforce `growth <= 1`!
                let allowsSyntaxShrink = testCase.name == "ref-def-angle-dest"
                    || testCase.name.hasPrefix("strong-")
                    || testCase.name == "inline-backtick-inside-unclosed-strong"
                    || testCase.name.hasPrefix("inline-star-")
                let minGrowth = allowsSyntaxShrink ? -6 : 0
                XCTAssertGreaterThanOrEqual(
                    growth, minGrowth,
                    "Rendered text must never shrink/disappear mid-line (\(testCase.name)): '\(prevRendered)' -> '\(rendered)' (src='\(displayed.debugDescription)')"
                )
                XCTAssertLessThanOrEqual(
                    growth, 1,
                    "Open-line re-parse must NEVER burst >1 visible char (\(testCase.name)): '\(prevRendered)' -> '\(rendered)' (src='\(displayed.debugDescription)')"
                )
                prevRendered = rendered
                if !ctrl.hasPendingReveal { break }
            }
            // Active streaming holds 1 trailing extensible lookahead cluster when `full` does not end in `\n`.
            let expectedSuffix = full.hasSuffix("\n")
                ? testCase.expectedFinalSuffix
                : String(testCase.expectedFinalSuffix.dropLast())
            XCTAssertTrue(
                prevRendered.hasSuffix(expectedSuffix),
                "Expected final rendered text to end with '\(expectedSuffix)' for \(testCase.name), got '\(prevRendered)'"
            )
            // Verify finalized (`streaming: false`) behavior for each case as well.
            let finalizedRendered = renderedVisibleText(ChatMarkdownDocument(source: full, streaming: false))
            if testCase.name == "ref-link-plus-non-http-def" {
                XCTAssertEqual(finalizedRendered, "read")
            } else {
                XCTAssertTrue(
                    finalizedRendered.hasSuffix(testCase.expectedFinalSuffix),
                    "Expected finalized text to end with '\(testCase.expectedFinalSuffix)' for \(testCase.name), got '\(finalizedRendered)'"
                )
            }
        }

        // Verify step-by-step parsed text for `**bold` + EVERY trailing char (`_`, `~`, `` ` ``, space, `\n`, `*`, `\`, `a`, `**`)
        // keeps bold active and NEVER withdraws the opening `**` back into literal text (+2/+3 jump)!
        // Verify step-by-step parsed text for UNCONFIRMED `**bold` across blank-line closure (`authoritativeSource == nil`
        // AND unclosed `authoritativeSource`): NEVER speculatively hides `**`, so `\n \n` and `\n \nNext` have delta <= 1!
        let unconfirmedBlankSequence = ["**bold", "**bold\n", "**bold\n ", "**bold\n \n", "**bold\n \nN", "**bold\n \nNe", "**bold\n \nNex", "**bold\n \nNext"]
        var prevUnconfirmed = ""
        for step in unconfirmedBlankSequence {
            let doc = ChatMarkdownDocument(source: step, streaming: true)
            let txt = renderedVisibleText(doc).filter { !$0.isWhitespace }
            if !prevUnconfirmed.isEmpty {
                XCTAssertLessThanOrEqual(txt.count - prevUnconfirmed.count, 1, "Blank-line closure must NEVER jump >1 on '\(step.debugDescription)'")
            }
            prevUnconfirmed = txt
        }

        // Verify step-by-step parsed text for CONFIRMED `**bold` (closed in same paragraph of `authoritativeSource`
        // with a confirming safe char after `**`) across EVERY trailing char: bold stays active with 0 withdrawal!
        let strongTransitions: [(input: String, auth: String, expectedText: String)] = [
            ("**bold", "**bold**\n", "bold"),
            ("**bold_", "**bold_x**\n", "bold_"),
            ("**bold~", "**bold~x**\n", "bold~"),
            ("**bold`", "**bold`x**\n", "bold`"),
            ("**bold ", "**bold x**\n", "bold"),
            ("**bold\n", "**bold\nx**\n", "bold"),
            ("**bold\n ", "**bold\n x**\n", "bold"),
            ("**bold\n  ", "**bold\n  x**\n", "bold"),
            ("**bold\n\t", "**bold\n\tx**\n", "bold"),
            ("**bold\n a", "**bold\n a**\n", "bold a"),
            ("> **bold\n> ", "> **bold\n> a**\n", "bold"),
            ("**bold*", "**bold*x**\n", "bold*"),
            ("**bold\\", "**bold\\x**\n", "bold\\"),
            ("**bolda", "**bolda**\n", "bolda"),
            ("**bold**", "**bold**\n", "bold"),
            ("**bold!**", "**bold!** next", "bold!")
        ]
        for entry in strongTransitions {
            let doc = ChatMarkdownDocument(source: entry.input, streaming: true, authoritativeSource: entry.auth)
            XCTAssertEqual(
                renderedVisibleText(doc),
                entry.expectedText,
                "Confirmed synthetic strong must never withdraw `**` on '\(entry.input.debugDescription)'"
            )
            XCTAssertTrue(
                doc.blocks.first?.text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true } == true
                    || doc.blocks.first?.children.first?.text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true } == true,
                "Expected strong emphasis to remain active on '\(entry.input.debugDescription)'"
            )
        }

        // Mandatory Round 7 exhaustive matrix (plus 5-star, 6-star, and `\n` suffix extensions):
        // ALL 504 combinations (superset of all 288 Round 7 combinations) of
        // `(opener in ["*", "**", "***"] × body in ["bold", "bold!", "foo*bar", "foo**bar"] × closer in ["*", "**", "***", "****", "*****", "******"] × suffix in ["", "x", "xyz", " x", "!x", "_x", "\n"])`
        // tested BOTH with `authoritativeSource: full` AND `authoritativeSource: nil` (1,008 full prefix-by-prefix runs),
        // asserting EVERY single adjacent prefix `n -> n + 1` (including the first non-`*` character after `*`!)
        // has rendered visible non-whitespace text `delta <= 1`!
        let matrixOpeners = ["*", "**", "***"]
        let matrixBodies = ["bold", "bold!", "foo*bar", "foo**bar"]
        let matrixClosers = ["*", "**", "***", "****", "*****", "******"]
        let matrixSuffixes = ["", "x", "xyz", " x", "!x", "_x", "\n"]
        for opener in matrixOpeners {
            for body in matrixBodies {
                for closer in matrixClosers {
                    for suffix in matrixSuffixes {
                        let full = "\(opener)\(body)\(closer)\(suffix)"
                        for useAuth in [false, true] {
                            let auth: String? = useAuth ? full : nil
                            var prevCount = 0
                            var prefix = ""
                            for ch in full {
                                prefix.append(ch)
                                let doc = ChatMarkdownDocument(source: prefix, streaming: true, authoritativeSource: auth)
                                let curCount = renderedVisibleText(doc).filter { !$0.isWhitespace }.count
                                XCTAssertLessThanOrEqual(
                                    curCount - prevCount, 1,
                                    "Star flanking/Rule-9 jump (auth=\(useAuth)) on full='\(full)' at prefix='\(prefix)': \(prevCount) -> \(curCount)"
                                )
                                prevCount = curCount
                            }
                        }
                    }
                }
            }
        }

        // Round 8 Spot A (shared closing-run oracle across intermediate invalid `*` runs + later real closer)
        // and Spot B (GFM extended autolinks `https://`, `http://`, `ftp://`, `www.` never swallow `\` escapes):
        // assert BOTH `delta <= 1` AND ZERO spurious visible `\` at every prefix across paragraphs, headings, and tables!
        let round8Cases = [
            "**bold*xyz",
            "*bold**xyz",
            "**bold!**xyz",
            "**bold****x** xx",
            "**foo!**x**** x",
            "**foo*bar**** x** xx",
            "**bold!**x**y** xx",
            "**bold****x*** xx",
            "**https://a.co*xyz",
            "**https://a.co**xyz",
            "**https://a.co** ",
            "**https://a.co*** ",
            "**http://a.co*xyz",
            "**ftp://a.co*xyz",
            "**www.example.com*xyz",
            "**www.example.com**xyz",
            "**www.example.com** ",
            "**https://www.example.com*xyz",
            "**<https://a.co>*xyz",
            "~https://a.co~x",
            "_https://a.co_x",
            "**bold [a](https://a.co*x**\n",
            "**bold <https://a.co*x**\n",
            // Round 9 Spot 1: literal punctuation & unmatched backticks inside bare GFM autolinks!
            "**https://a.co/a*b*c*xyz",
            "**https://a.co/a~b~c*xyz",
            "**https://a.co/a*b*c** xyz",
            "**https://a.co/a`b*xyz",
            "**https://a.co/a`b`c*xyz",
            "**https://a.co/a_b_c*xyz",
            "**https://a.co/a[b](c)*xyz",
            "**https://a.co/?a=1&b=2*xyz",
            "**https://a.co/a<b>c*d**xyz",
            "**www.example.com/a*b*c*xyz",
            "**www.example.com/a~b~c*xyz",
            "**www.example.com/a`b*xyz",
            "**www.example.com/a*b*c** xyz",
            "**bold [a](https://a.co/a*b*c*x**\n",
            "**bold <https://a.co/a*b*c*x**\n",
            "**foo ~x** xyz",
            "**foo ~~x** xyz",
            "**foo ~~~x** xyz",
            "**foo\n~x** xyz",
            // Round 10 reproducers: actual Foundation `.link` bounds + GFM §6.9 trailing `;` entity stripping!
            "**https://a.co**** xyz",
            "**www.a.co**** xyz",
            "**https://a.co***** xyz",
            "**www.a.co***** xyz",
            "**见www.a.co/a*b*c** xyz",
            "**[https://a.co/a~b~c*xyz](url)** xyz",
            "**https://a.co/?x=1&amp;y=2** xyz",
            "**https://a.co/?x=1&amp;** xyz",
            "**https://a.co/?x=1&amp;*xyz",
            "**https://a.co/?x=1&amp;**xyz",
            "**https://a.co/?x=1&#38;y=2** xyz",
            "https://a.co/?x=1&amp;y=2",
            "https://a.co/?x=1&amp;*xyz",
            "https://a.co/?x=1&amp;.y",
            "www.a.co/?x=1&amp;y=2",
            "**www.a.co/?x=1&amp;y=2** xyz",
            "https://a.co/?x=1&copy;y=2",
            "https://a.co/?x=1&amp;;y=2",
            // Round 11 exhaustive GFM §6.9 stripped-tail matrix: multi-entity, interleaved punctuation,
            // and stripped-tail emphasis/strikethrough (`*.*`, `~.~`, `_._`, `.**!**`, `&amp;*.*`)!
            "https://a.co/?x=1&amp;&amp;y",
            "https://a.co/?x=1&amp;.;y",
            "https://a.co/?x=1.&amp;y",
            "https://a.co/?x=1&amp;&copy;y",
            "https://a.co/?x=1&amp;&#38;&copy;y",
            "https://a.co/?x=1.*.*y",
            "https://a.co/?x=1.~.~y",
            "https://a.co/?x=1._._y",
            "https://a.co/?x=1.**!**y",
            "https://a.co/?x=1.***!***y",
            "https://a.co/?x=1.~~!~~y",
            "https://a.co/?x=1&amp;*.*y",
            "https://a.co/?x=1.&amp;*.*y",
            "https://a.co/?x=1.&amp;.&copy;.*.*y",
            "https://a.co/?x=1..&amp;..*.*~.~_._y",
            "https://a.co/?x=1)&amp;)y",
            "https://a.co/?x=1)*.*)y",
            "https://a.co/?x=1\"*.*\"y",
            "**https://a.co/?x=1.**!**y** xyz",
            "**https://a.co/?x=1.&amp;*** xyz",
            "**https://a.co/?x=1.&amp;**** xyz",
            "**https://a.co/?x=1.*.*y** xyz"
        ]
        // Exhaustive Round 11 + Round 12 bare-URL prefix × dense stripped-tail matrix across ALL 4 bold prefixes,
        // ALL 7 wrappers, star-before-entity, entity-before-star, and interleaved constructs!
        let r11Prefixes = [
            "https://a.co/?x=1",
            "http://a.co/?x=1",
            "ftp://a.co/?x=1",
            "www.a.co/?x=1",
            "**https://a.co/?x=1",
            "**http://a.co/?x=1",
            "**ftp://a.co/?x=1",
            "**www.a.co/?x=1",
            "*https://a.co/?x=1",
            "_https://a.co/?x=1",
            "~~https://a.co/?x=1",
            "# **https://a.co/?x=1",
            "| a |\n| - |\n| **https://a.co/?x=1"
        ]
        let r11Tails = [
            "&amp;&amp;y",
            "&amp;.;y",
            ".&amp;y",
            "&amp;&copy;y",
            "(&amp;)y",
            ".*.*y",
            ".~.~y",
            "._._y",
            ".**!**y",
            "&amp;*.*y",
            ".&amp;.&copy;.*.*y",
            "&amp;&amp;** xyz",
            ".&amp;** xyz",
            ".*.*y** xyz",
            // Round 12 star-before-entity & interleaved stripped-tail cases:
            "*&amp;y=2** xyz",
            "**&amp;y=2** xyz",
            "***&amp;y=2** xyz",
            "*&amp;&copy;y=2** xyz",
            "&amp;*y=2** xyz",
            "&amp;**y=2** xyz",
            "&amp;***y=2** xyz",
            "*.*&amp;y=2** xyz",
            "&amp;*.*y=2** xyz",
            "*.~.~&amp;y=2** xyz",
            "*.*&amp;&copy;y=2** xyz",
            "(&amp;)*y=2** xyz",
            "*(&amp;)y=2** xyz",
            "*y=2** xyz",
            "**y=2** xyz",
            "***y=2** xyz",
            "*xy=2** xyz",
            "**xy=2** xyz"
        ]
        for urlPrefix in r11Prefixes {
            let isBold = urlPrefix.hasPrefix("**") || urlPrefix.hasPrefix("# **") || urlPrefix.contains("| **")
            for tail in r11Tails {
                if tail.hasSuffix("** xyz") && !isBold { continue }
                let full = urlPrefix + tail
                for useAuth in [false, true] {
                    let auth: String? = useAuth ? full : nil
                    var prevCount = 0
                    var prefix = ""
                    for ch in full {
                        prefix.append(ch)
                        let doc = ChatMarkdownDocument(source: prefix, streaming: true, authoritativeSource: auth)
                        let rendered = renderedVisibleText(doc)
                        let curCount = rendered.filter { !$0.isWhitespace }.count
                        XCTAssertLessThanOrEqual(
                            curCount - prevCount, 1,
                            "Round 11/12 stripped-tail jump (auth=\(useAuth)) on full='\(full)' at prefix='\(prefix)': \(prevCount) -> \(curCount) ('\(rendered)')"
                        )
                        XCTAssertFalse(
                            rendered.contains("\\"),
                            "Round 11/12 spurious backslash leaked (auth=\(useAuth)) on full='\(full)' at prefix='\(prefix)': '\(rendered)'"
                        )
                        prevCount = curCount
                    }
                    // Final completed render (streaming: false) must match exact finalized Markdown!
                    let finalStreaming = ChatMarkdownDocument(source: full, streaming: false)
                    let finalExpected = try? AttributedString(
                        markdown: full,
                        options: .init(interpretedSyntax: .full)
                    )
                    if let expectedStr = finalExpected.map({ String($0.characters) }) {
                        XCTAssertEqual(
                            renderedVisibleText(finalStreaming).filter { !$0.isWhitespace },
                            expectedStr.filter { !$0.isWhitespace },
                            "Finalized render mismatch for '\(full)'"
                        )
                    }
                }
            }
        }

        // Round 13 regression matrix: interior `*x*` / `**x**` / `***x***` / `*x*y*` / `**x*` / `*x**`
        // inside bare GFM URLs (all 4 prefixes) + stripped tails (`&amp;`, `&copy;`, `&gt;`, `&lt;`,
        // `&quot;`, `~`, `_`), plus intermediate-prefix URL re-absorption cases (`**.&amp;**`,
        // `**&amp;&amp;**`, `**~**`, `***x***~y=2`, backtick+entity) across paragraphs, headings, and tables!
        let r13URLPrefixes = ["https://", "http://", "ftp://", "www."]
        let r13Interiors = ["*x*", "**x**", "***x***", "*x*y*", "**x*", "*x**"]
        let r13Tails = ["&amp;", "&copy;", "&gt;", "&lt;", "&quot;", "~", "_"]
        var r13Cases: [String] = []
        for pre in r13URLPrefixes {
            for interior in r13Interiors {
                for tail in r13Tails {
                    r13Cases.append("**\(pre)a.co/?x=1\(interior)\(tail)y=2** xyz")
                }
            }
        }
        r13Cases.append(contentsOf: [
            "# **https://a.co/?x=1*x*&amp;y=2** xyz",
            "| a |\n| - |\n| **https://a.co/?x=1*x*&amp;y=2** xyz",
            "# **www.a.co/?x=1**x**~y=2** xyz",
            "| a |\n| - |\n| **ftp://a.co/?x=1***x***_y=2** xyz",
            "**https://a.co/?x=1**x**.&amp;** xyz",
            "**https://a.co/?x=1**x**&amp;&amp;** xyz",
            "# **https://a.co/?x=1**x**&amp;&amp;** xyz",
            "| a |\n| - |\n| **https://a.co/?x=1**x**.&amp;** xyz",
            "**https://a.co/?x=1**x**~** xyz",
            "**https://a.co/?x=1***x***~y=2 xyz",
            "*http://a.co/?x=1`&gt;** xyz",
            "**https://a.co/?x=1*&amp;** xyz",
            "**www.a.co/?x=1**x**.&amp;** xyz",
            "**ftp://a.co/?x=1***x***&amp;** xyz",
            "**https://a.co/?x=1**x**&amp;*** xyz",
            "**https://a.co/?x=1***x***&amp;*** xyz",
            "**https://a.co/?x=1*x**&amp;*** xyz",
            "**www.a.co/?x=1**x**&amp;*** xyz",
            "**www.a.co/?x=1***x***&amp;*** xyz",
            "**www.a.co/?x=1*x**&amp;*** xyz",
            "# **https://a.co/?x=1_x_***&amp;** xyz",
            "# **https://a.co/?x=1~x~***&amp;** xyz",
            "# **https://a.co/?x=1a(b)***&amp;** xyz",
            "# **www.a.co/?x=1_x_***&amp;** xyz",
            "| a |\n| - |\n| **https://a.co/?x=1_x_***&amp;** xyz",
            "| a |\n| - |\n| **www.a.co/?x=1~x~***&amp;** xyz",
            "**see https://a.co/?x=1*x*&amp;y=2** xyz",
            "**see https://a.co/?x=1**x**~** xyz",
            "**see https://a.co/?x=1**x**_** xyz",
            "**see www.a.co/?x=1***x***~** xyz",
            "**a** **see https://a.co/?x=1**x**~** xyz",
            "**a** **https://a.co/?x=1*&amp;** xyz",
            "> **see https://a.co/?x=1**x**~** xyz",
            "- **see https://a.co/?x=1**x**_** xyz"
        ])
        // Round 14 paren-balance bare-URL oracle matrix: paired `(x**`, nested `((a**`, already-matched
        // `(x)**`, excess `**))`, and `<` stop `(x**<)` across all 4 URL prefixes, all 6 contexts, and
        // punctuation + entity tails (`auth=false & true`, `delta <= 1`, 0 spurious `\`, exact final render)!
        let r14Contexts = ["**", "**see ", "# **", "> **", "- **", "| a |\n| - |\n| **"]
        let r14Tails = [".", "!", "~", "_", ",", ":", ";", "?", "'", "\"", "&amp;", "&copy;"]
        for pre in r13URLPrefixes {
            for tail in r14Tails {
                // Paired `(` + `)` across all 4 prefixes × 12 tails
                r13Cases.append("**\(pre)a.co/(x**\(tail)) xyz")
                r13Cases.append("**\(pre)a.co/(x**\(tail))** xyz")
                // Nested `((` + `)` / `))`
                r13Cases.append("**\(pre)a.co/((a**\(tail)) xyz")
                r13Cases.append("**\(pre)a.co/((a**\(tail))) xyz")
                // Already-matched `(x)` + excess `)` / `))`
                r13Cases.append("**\(pre)a.co/(x)**\(tail)) xyz")
                r13Cases.append("**\(pre)a.co/(x)**\(tail))) xyz")
                // Hard `<` stop before `)` and EOF-unterminated tokens
                r13Cases.append("**\(pre)a.co/(x**<\(tail)) xyz")
                r13Cases.append("**\(pre)a.co/(x**\(tail)<) xyz")
                r13Cases.append("**\(pre)a.co/(x)**\(tail))")
                r13Cases.append("**\(pre)a.co/(x**<\(tail))")
            }
            for ctx in r14Contexts {
                for tail in [".", "&amp;", "&copy;", "~", "_"] {
                    r13Cases.append("\(ctx)\(pre)a.co/(x**\(tail)) xyz")
                    r13Cases.append("\(ctx)\(pre)a.co/((a**\(tail))) xyz")
                    r13Cases.append("\(ctx)\(pre)a.co/(x)**\(tail)) xyz")
                }
            }
        }
        r13Cases.append(contentsOf: [
            "**a** **http://a.co/<&amp;** xyz",
            "**a** **http://a.co/&quot;<`y=2** xyz",
            "**see https://a.co/&amp;<&copy;** xyz",
            "**https://a.co/*<&amp;** xyz"
        ])
        // Round 15 `<url**&entity;>` CommonMark angle-bracket autolink closure matrix (decoded HTML
        // entities + multi-byte UTF-8 + closing `**` after `>` + invalid `**x` after `>`) across all
        // 4 URL prefixes and all 6 contexts (`auth=false & true`, `delta <= 1`, 0 spurious `\`, exact final)!
        let r15Entities = ["&amp;", "&copy;", "&quot;", "&lt;", "&gt;", "&nbsp;", "&hellip;", "&#38;", "&#xA9;", ""]
        for pre in r13URLPrefixes {
            for ent in r15Entities {
                r13Cases.append("**<\(pre)a.co/x**\(ent)> xyz")
                r13Cases.append("**<\(pre)a.co/x**\(ent)>** xyz")
                r13Cases.append("**<\(pre)a.co/x**\(ent)>**x")
            }
            for ctx in r14Contexts {
                for ent in ["&copy;", "&quot;", "&lt;", "&gt;", "&nbsp;", "&hellip;", "&amp;", ""] {
                    r13Cases.append("\(ctx)<\(pre)a.co/x**\(ent)> xyz")
                }
            }
        }
        r13Cases.append(contentsOf: [
            "**见<https://a.co/见**&copy;> xyz",
            "**见<https://a.co/见**&copy;>** xyz",
            "**<https://a.co/x*a*>**x",
            "**<https://a.co/x~a~>** xyz",
            "**<https://a.co/x_a_>** xyz",
            "**<https://a.co/x`a>** xyz",
            "**a!*~!",
            "**a!*~~!",
            "**<http://a.co/x>*~!",
            "| a |\n| - |\n| **<http://a.co/x&#38;1))(x>*~!"
        ])
        // Round 16 transparent-tilde-run (`*+` / `_+` + `~{1...5}` + successor) regression matrix:
        // Group 1 (`*<https://a.co/<tok>>**` + `~{1...5}` + `*`/`a`/`xyz`) AND
        // Group 2 (`**a!*`, `**a!**`, `*a!*`, `*a!**`, `***a!***`, `_a_`, `__a__`, `_a!_`, `__a!__`
        // + `~{1...5}` + `a`/`*`/`!`/` `), step-by-step across `auth=false & true`!
        for tok in ["x*", "x**", "x**&copy;", "a*b", "x"] {
            for len in 1...5 {
                let tildes = String(repeating: "~", count: len)
                for succ in ["*", "a", "xyz", "!"] {
                    r13Cases.append("*<https://a.co/\(tok)>**\(tildes)\(succ)")
                }
            }
        }
        for base in ["**a!*", "**a!**", "*a!*", "*a!**", "***a!***", "_a_", "__a__", "_a!_", "__a!__"] {
            for len in 1...5 {
                let tildes = String(repeating: "~", count: len)
                for succ in ["a", "*", "!", " "] {
                    r13Cases.append("\(base)\(tildes)\(succ)")
                }
            }
        }
        r13Cases.append(contentsOf: [
            "~pre **a!*~*",
            "~pre **a!**~~*",
            "~pre **a!**~~~a",
            "~~pre _a_~~~*",
            "~pre **ftp://a.co/x<~~~~**> xyz",
            "~pre *<https://a.co/x**&copy;>**~*",
            "~~pre **a!*~~*",
            "~pre **https://a.co/x~~~><)**) xyz"
        ])
        // Round 17 backslash-escaped-first-delimiter regression matrix:
        // `\` escapes ONLY the single immediately-following delimiter; remaining characters in the run
        // are live delimiters (`*a\**`, `**a\***`, `_a\__`, `~a\~~`, `*a\***~a`, `_a\___~a`, etc.)!
        for d in ["*", "_"] {
            for m in 1...3 {
                let opener = String(repeating: d, count: m)
                for k in 1...3 {
                    let closer = String(repeating: d, count: k + 1)
                    for len in 0...4 {
                        let tildes = String(repeating: "~", count: len)
                        for succ in ["a", "*", "!", " "] {
                            r13Cases.append("\(opener)a\\\(closer)\(tildes)\(succ)")
                        }
                    }
                }
            }
        }
        r13Cases.append(contentsOf: [
            "~a\\~~a",
            "~a\\~~~a",
            "~~a\\~~~a",
            "~pre **foo\\~~a** xyz",
            "**a\\*** xyz",
            "*a\\***\\~~a",
            "**ftp://a.co/x\\** xyz",
            "**see https://a.co/x\\*_\\~** xyz",
            "\\**ftp://a.co/xa**__\\***~a",
            // Round 18: Frame N vs actual Frame N+1 pipeline parity (URL `*`->`~`, mixed `a _b` `*`->`_`)
            // + composed line-head unclosed fence (`~~~`, `~~~~`, ```` ``` ````) & link-ref-def escapes!
            "*a _b\\***_",
            "**a _b\\**_",
            "*https://a.co/x*~ ",
            "*https://a.co/x\\**~ ",
            "*http://a.co/x**~ ",
            "*ftp://a.co/x*\\**~ ",
            "*www.a.co/x**~ ",
            "~~~a ~b~",
            "~~~a ~b~~",
            "~~~a ~b\\~~a",
            "~~~a ~b\\~~~",
            "~~~~a ~b~",
            "~~~~a ~b~~",
            "~~~~a ~b\\~~a",
            "~~~~a ~b\\~~~",
            "~~~https://a.co/x*x*&amp;y",
            "```a `bc``x",
            "```a ~b\\~~a",
            "[id]: https://a.co/?x=1*x*&amp;y",
            "[id]: a( _b\\__a",
            "[id]: ftp://a.co/x(&copy; _x",
            "```ftp://a.co/x``~**!&amp;~~~a> xyz",
            "- **a`&amp;` ~b_ ",
            "# **a ~b`` _b&quot;.``> xyz",
            "**ftp://a.co/x~&quot;~~~~~ *b *b~~~~\\***_",
            "```https://a.co/x`_",
            "```ftp://a.co/x____`&amp;\\\\*!",
            "```ftp://a.co/x *b\\`_______*``*",
            "**a`b*c` d**",
            "**a`b\\` d**",
            "**a`&amp; `b**",
            "*a\n***x",
            "_a\n___x",
            "# a `b&amp; ###x",
            "a `b&amp;\n---x",
            "a `b&amp;\n***x",
            "| `a&amp; | b |\n| --- | ---x"
        ])
        // Round 19: Links, images, and angle-bracket autolinks inside temporarily-open inline
        // backtick code spans across all line-head contexts (`""`, `> `, `- `, `# `, `~~~`, `[id]: `).
        for prefix in ["", "> ", "- ", "# ", "~~~", "[id]: "] {
            for body in [
                "`[x](url)`a",
                "`![x](url)`a",
                "`[x](url \"title\")`a",
                "`[x](url)&amp;`a",
                "`<https://a.co/x>`a",
                "`[x](https://a.co/x)`a"
            ] {
                r13Cases.append(prefix + body)
            }
        }
        for full in r13Cases {
            for useAuth in [false, true] {
                let auth: String? = useAuth ? full : nil
                var prevCount = 0
                var prefix = ""
                for ch in full {
                    prefix.append(ch)
                    let doc = ChatMarkdownDocument(source: prefix, streaming: true, authoritativeSource: auth)
                    let rendered = renderedVisibleText(doc)
                    let curCount = rendered.filter { !$0.isWhitespace }.count
                    XCTAssertLessThanOrEqual(
                        curCount - prevCount, 1,
                        "Round 13 bare-link mask jump (auth=\(useAuth)) on full='\(full)' at prefix='\(prefix)': \(prevCount) -> \(curCount) ('\(rendered)')"
                    )
                    if !prefix.contains("\\") {
                        XCTAssertFalse(
                            rendered.contains("\\"),
                            "Round 13 spurious backslash leaked (auth=\(useAuth)) on full='\(full)' at prefix='\(prefix)': '\(rendered)'"
                        )
                    }
                    prevCount = curCount
                }
                let finalStreaming = ChatMarkdownDocument(source: full, streaming: false)
                let finalExpected = try? AttributedString(
                    markdown: full,
                    options: .init(interpretedSyntax: .full)
                )
                if let expectedStr = finalExpected.map({ String($0.characters) }) {
                    XCTAssertEqual(
                        renderedVisibleText(finalStreaming).filter { !$0.isWhitespace },
                        expectedStr.filter { !$0.isWhitespace },
                        "Round 13 finalized render mismatch for '\(full)'"
                    )
                }
            }
        }
        for contextPrefix in ["", "# ", "| a |\n| - |\n| "] {
            for bodyCase in round8Cases {
                if !contextPrefix.isEmpty && bodyCase.contains("\n") { continue }
                let full = contextPrefix + bodyCase
                for useAuth in [false, true] {
                    let auth: String? = useAuth ? full : nil
                    var prevCount = contextPrefix.isEmpty
                        ? 0
                        : renderedVisibleText(
                            ChatMarkdownDocument(source: contextPrefix, streaming: true, authoritativeSource: auth)
                        ).filter { !$0.isWhitespace }.count
                    var prefix = contextPrefix
                    for ch in bodyCase {
                        prefix.append(ch)
                        let doc = ChatMarkdownDocument(source: prefix, streaming: true, authoritativeSource: auth)
                        let rendered = renderedVisibleText(doc)
                        let curCount = rendered.filter { !$0.isWhitespace }.count
                        XCTAssertLessThanOrEqual(
                            curCount - prevCount, 1,
                            "Round 8/9 star/autolink jump (auth=\(useAuth)) on full='\(full)' at prefix='\(prefix)': \(prevCount) -> \(curCount) ('\(rendered)')"
                        )
                        XCTAssertFalse(
                            rendered.contains("\\"),
                            "Round 8/9 spurious backslash leaked (auth=\(useAuth)) on full='\(full)' at prefix='\(prefix)': '\(rendered)'"
                        )
                        prevCount = curCount
                    }
                }
            }
        }

        // Round 9 Spot 2 exhaustive ASCII punctuation sweep: EVERY ASCII punctuation char `<c>` in BOTH
        // `**foo <c>x** xyz` AND `**foo<c>x** xyz` (plus `**foo ~x** xyz` exact bold preservation) must
        // preserve bold on every interior prefix and keep `delta <= 1` at every single step!
        let allASCIIPuncts = Array("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")
        for space in [" ", ""] {
            for punct in allASCIIPuncts {
                let full = "**foo\(space)\(punct)x** xyz"
                let fullHasStrong = ChatMarkdownDocument(source: full, streaming: false).blocks.first?.text.runs.contains {
                    $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
                } == true
                for useAuth in [false, true] {
                    let auth: String? = useAuth ? full : nil
                    var prevCount = 0
                    var prefix = ""
                    for (idx, ch) in full.enumerated() {
                        prefix.append(ch)
                        let doc = ChatMarkdownDocument(source: prefix, streaming: true, authoritativeSource: auth)
                        let rendered = renderedVisibleText(doc)
                        let curCount = rendered.filter { !$0.isWhitespace }.count
                        XCTAssertLessThanOrEqual(
                            curCount - prevCount, 1,
                            "Punct sweep jump (auth=\(useAuth)) on full='\(full)' at prefix='\(prefix)': \(prevCount) -> \(curCount) ('\(rendered)')"
                        )
                        // With authoritativeSource, once inside `**foo...` up to the closing `**`, strong emphasis must stay active
                        // whenever the finalized document itself parses `**...**` as strong emphasis!
                        if useAuth, fullHasStrong, idx >= 2, idx < full.count - 5 {
                            let hasStrong = doc.blocks.first?.text.runs.contains {
                                $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
                            } == true
                            XCTAssertTrue(
                                hasStrong,
                                "Expected strong emphasis to stay active on full='\(full)' at prefix='\(prefix)', got '\(rendered)'"
                            )
                        }
                        prevCount = curCount
                    }
                }
            }
        }

        // Verify exact preservation of `*` inside bare autolink on Round 9 reproducer `("**https://a.co/a*b*c** xyz", 21)`.
        let r9UrlFull = "**https://a.co/a*b*c** xyz"
        let r9UrlPrefix21 = String(r9UrlFull.prefix(21))
        let r9UrlDoc = ChatMarkdownDocument(source: r9UrlPrefix21, streaming: true, authoritativeSource: r9UrlFull)
        XCTAssertEqual(renderedVisibleText(r9UrlDoc), "https://a.co/a*b*c*")
        XCTAssertEqual(
            r9UrlDoc.blocks.first?.text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true },
            true
        )

        // Also verify heading & table-cell call sites of `trailingInlineDelimiterTransform` across Round 7 star edge cases.
        for contextPrefix in ["# ", "| a |\n| - |\n| "] {
            for bodyCase in ["**bold*xyz", "*bold**xyz", "**bold!**xyz", "**bold****xyz", "**foo*bar**** x", "**foo*bar***** x"] {
                let full = contextPrefix + bodyCase
                for useAuth in [false, true] {
                    let auth: String? = useAuth ? full : nil
                    var prevCount = renderedVisibleText(
                        ChatMarkdownDocument(source: contextPrefix, streaming: true, authoritativeSource: auth)
                    ).filter { !$0.isWhitespace }.count
                    var prefix = contextPrefix
                    for ch in bodyCase {
                        prefix.append(ch)
                        let doc = ChatMarkdownDocument(source: prefix, streaming: true, authoritativeSource: auth)
                        let curCount = renderedVisibleText(doc).filter { !$0.isWhitespace }.count
                        XCTAssertLessThanOrEqual(
                            curCount - prevCount, 1,
                            "Heading/table star flanking/Rule-9 jump (auth=\(useAuth)) on full='\(full)' at prefix='\(prefix)': \(prevCount) -> \(curCount)"
                        )
                        prevCount = curCount
                    }
                }
            }
        }

        // Also verify ALL `(prefix × openerLen 1..4 × closerLen 0..5)` intraword `*` progressions across paragraphs, headings, and tables!
        for prefix in ["", "*first* ", "**first** ", "***first*** ", "# ", "| a |\n| - |\n| "] {
            for openerLen in 1...4 {
                let opener = String(repeating: "*", count: openerLen)
                var prevLen = -1
                for closerLen in 0...5 {
                    let closer = String(repeating: "*", count: closerLen)
                    let src = "\(prefix)foo\(opener)baz\(closer)"
                    let doc = ChatMarkdownDocument(source: src, streaming: true)
                    let txt = renderedVisibleText(doc)
                    if prevLen >= 0 {
                        XCTAssertLessThanOrEqual(
                            txt.count - prevLen, 1,
                            "Intraword `*` oscillation jump on '\(src)' (prevLen=\(prevLen), cur='\(txt)')"
                        )
                    }
                    prevLen = txt.count
                }
            }
        }

        // Also verify confirmed real Markdown syntax still parses as proper blocks (and finalized EOF closes!).
        let confirmedHR = ChatMarkdownDocument(source: "------\n", streaming: true)
        XCTAssertEqual(confirmedHR.blocks.first?.kind, .thematicBreak)
        let finalizedHR = ChatMarkdownDocument(source: "------", streaming: false)
        XCTAssertEqual(finalizedHR.blocks.first?.kind, .thematicBreak)
        XCTAssertNotEqual(ChatMarkdown(source: "------", streaming: true), ChatMarkdown(source: "------", streaming: false))

        let confirmedSetext = ChatMarkdownDocument(source: "Title\n---\n", streaming: true)
        XCTAssertEqual(confirmedSetext.blocks.first?.kind, .header(level: 2))

        // Closing ATX hashes: literal while open during streaming, stripped on newline or finalization.
        let streamingATXClose = ChatMarkdownDocument(source: "# Title ###", streaming: true)
        XCTAssertEqual(streamingATXClose.blocks.first.map { String($0.text.characters) }, "Title ###")
        let finalizedATXClose = ChatMarkdownDocument(source: "# Title ###", streaming: false)
        XCTAssertEqual(finalizedATXClose.blocks.first?.kind, .header(level: 1))
        XCTAssertEqual(finalizedATXClose.blocks.first.map { String($0.text.characters) }, "Title")
        XCTAssertNotEqual(ChatMarkdown(source: "# Title ###", streaming: true), ChatMarkdown(source: "# Title ###", streaming: false))

        // Link reference definition: literal while open during streaming, resolves link on newline or finalization,
        // and preserves following body lines without blank line (`[id]: https://example.org\n这行必须保留`).
        let openRefDefSrc = "[read][id]\n\n[id]: https://example.org"
        let streamingRefDef = ChatMarkdownDocument(source: openRefDefSrc, streaming: true)
        XCTAssertTrue(renderedVisibleText(streamingRefDef).contains("[id]: https://example.org"))
        let finalizedRefDef = ChatMarkdownDocument(source: openRefDefSrc, streaming: false)
        XCTAssertEqual(renderedVisibleText(finalizedRefDef), "read")
        XCTAssertEqual(finalizedRefDef.blocks.flatMap(collectLinks), [URL(string: "https://example.org")!])
        XCTAssertNotEqual(ChatMarkdown(source: openRefDefSrc, streaming: true), ChatMarkdown(source: openRefDefSrc, streaming: false))

        let refDefBody = ChatMarkdownDocument(source: "[id]: https://example.org\n这行必须保留", streaming: false)
        XCTAssertEqual(renderedVisibleText(refDefBody), "这行必须保留")

        // GFM table delimiter: literal while open during streaming, real `.table` on newline or finalization.
        let openTableSrc = "| a | b |\n| --- | ---"
        let streamingTable = ChatMarkdownDocument(source: openTableSrc, streaming: true)
        XCTAssertEqual(streamingTable.blocks.first?.kind, .paragraph)
        let finalizedTable = ChatMarkdownDocument(source: openTableSrc, streaming: false)
        if case .table = finalizedTable.blocks.first?.kind {
            // Expected GFM table on finalization.
        } else {
            XCTFail("Expected finalized GFM table, got \(String(describing: finalizedTable.blocks.first?.kind))")
        }
        XCTAssertNotEqual(ChatMarkdown(source: openTableSrc, streaming: true), ChatMarkdown(source: openTableSrc, streaming: false))

        // Inline backtick code spans, strikethrough, and underscore emphasis:
        // stabilized while unconfirmed at EOF during streaming, real inline syntax once followed by
        // a non-delimiter/newline OR when finalized (`streaming: false`).
        let openCodeSpan = "`abc`"
        let streamingCodeSpan = ChatMarkdownDocument(source: openCodeSpan, streaming: true)
        XCTAssertEqual(renderedVisibleText(streamingCodeSpan), "`abc`")
        let finalizedCodeSpan = ChatMarkdownDocument(source: openCodeSpan, streaming: false)
        XCTAssertEqual(renderedVisibleText(finalizedCodeSpan), "abc")
        XCTAssertNotEqual(ChatMarkdown(source: openCodeSpan, streaming: true), ChatMarkdown(source: openCodeSpan, streaming: false))
        let confirmedCodeSpan = ChatMarkdownDocument(source: "`abc` ok", streaming: true)
        XCTAssertEqual(renderedVisibleText(confirmedCodeSpan), "abc ok")

        let finalizedDoubleCode = ChatMarkdownDocument(source: "``abc``", streaming: false)
        XCTAssertEqual(renderedVisibleText(finalizedDoubleCode), "abc")
        let streamingDoubleCode = ChatMarkdownDocument(source: "``abc``", streaming: true)
        XCTAssertEqual(renderedVisibleText(streamingDoubleCode), "``abc``")

        let finalizedStrike = ChatMarkdownDocument(source: "~~abc~~", streaming: false)
        XCTAssertEqual(renderedVisibleText(finalizedStrike), "abc")
        let streamingStrike = ChatMarkdownDocument(source: "~~abc~~", streaming: true)
        XCTAssertEqual(renderedVisibleText(streamingStrike), "~~abc~~")
        XCTAssertNotEqual(ChatMarkdown(source: "~~abc~~", streaming: true), ChatMarkdown(source: "~~abc~~", streaming: false))

        let finalizedUnder = ChatMarkdownDocument(source: "_abc_", streaming: false)
        XCTAssertEqual(renderedVisibleText(finalizedUnder), "abc")
        let streamingUnder = ChatMarkdownDocument(source: "_abc_", streaming: true)
        XCTAssertEqual(renderedVisibleText(streamingUnder), "_abc_")
        XCTAssertNotEqual(ChatMarkdown(source: "_abc_", streaming: true), ChatMarkdown(source: "_abc_", streaming: false))

        // Ordinary strong emphasis `**bold**` confirmed by trailing space/newline stays equal across streaming -> finalized!
        XCTAssertEqual(ChatMarkdown(source: "**bold** ", streaming: true), ChatMarkdown(source: "**bold** ", streaming: false))
        XCTAssertEqual(ChatMarkdown(source: "**bold**\n", streaming: true), ChatMarkdown(source: "**bold**\n", streaming: false))
        XCTAssertNotEqual(ChatMarkdown(source: "**bold**", streaming: true), ChatMarkdown(source: "**bold**", streaming: false))

        // Confirmed ATX heading (`### Title\n`) skips `### ` atomically with `T` so `#` never flashes!
        let headingCtrl = ChatStreamingRevealController()
        let headingScope = ChatTranscriptScope(host: "h1", conversation: "b1-atx-real")
        let u0 = ChatEntry.message(ItemInfo(id: "u0", role: .user, blocks: [.text(text: "Go")], intermediate: false, origin: nil))
        headingCtrl.ingest(scope: headingScope, entries: [u0], streamingMessageID: nil, reducedMotion: false)
        let hItem = ItemInfo(id: "h1", role: .assistant, blocks: [.text(text: "### Title\n")], intermediate: false, origin: nil)
        headingCtrl.ingest(scope: headingScope, entries: [u0, .message(hItem)], streamingMessageID: "h1", reducedMotion: false)
        // Frame 1 from idle initializes dt = framePeriodMs (16.67ms); frame 2 reveals `### T` atomically as Heading H3 "T"!
        XCTAssertEqual(headingCtrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 1), 0)
        XCTAssertEqual(headingCtrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 2), 1)
        let firstHeadingFrame = headingCtrl.displayedMessage(for: hItem, streaming: true).chatText
        let firstHeadingDoc = ChatMarkdownDocument(source: firstHeadingFrame, streaming: true)
        XCTAssertEqual(firstHeadingDoc.blocks.first?.kind, .header(level: 3))
        XCTAssertEqual(firstHeadingDoc.blocks.first.map { String($0.text.characters) }, "T")
    }

    // MARK: - Helpers

    private func collectLinks(in block: ChatMarkdownDocument.Block) -> [URL] {
        block.text.runs.compactMap(\.link) + block.children.flatMap { collectLinks(in: $0) }
    }

    private func runConcurrentGCDPrewarm(_ messages: [(source: String, allowsAttachmentLinks: Bool)]) {
        DispatchQueue.concurrentPerform(iterations: messages.count * 2) { iteration in
            let item = messages[iteration % messages.count]
            ChatMarkdownDocument.prewarm(
                source: item.source,
                allowsAttachmentLinks: item.allowsAttachmentLinks
            )
        }
    }

    private func collectSubtreeIDs(_ block: ChatMarkdownDocument.Block) -> [Int] {
        [block.id] + block.children.flatMap { collectSubtreeIDs($0) }
    }

    private func assertAllBlockIDsUnique(
        in document: ChatMarkdownDocument,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let allIDs = document.blocks.flatMap { collectSubtreeIDs($0) }
        XCTAssertEqual(
            Set(allIDs).count,
            allIDs.count,
            "Duplicate Block.id detected in document",
            file: file,
            line: line
        )
        let sectionIDs = document.sections.map(\.id)
        XCTAssertEqual(
            Set(sectionIDs).count,
            sectionIDs.count,
            "Duplicate Section.id detected in document",
            file: file,
            line: line
        )
    }

    private func buildLongMultiSectionReply() -> String {
        var sections: [String] = []
        for idx in 1...10 {
            let section = """
            ## 第 \(idx) 节：流式增量解析与缓存设计

            **结论：**第 \(idx) 节总结了长对话场景下 Markdown 增量解析的边界条件、缓存命中策略与视图复用机制。在持续流式输出时，已封口的顶层块不应再次调用全文解析，而应直接复用冻结块及其预计算列宽，参见 [日志 \(idx)](kite-attachment:\(idx))。

            - [x] 已完成第 \(idx) 节块边界线性扫描校验
            - [ ] 待在长会话基准中复核第 \(idx) 节吞吐表现
            - 保持稳定 `Block.id` 与 `Section.id` 以避免 SwiftUI 重建已冻结子树

            > 第 \(idx) 节补充说明：当尾部存在未闭合的代码围栏、表格或加粗标记时，仅在 `openTail` 范围内执行解析。

            ```swift
            func handleStreamingDelta\(idx)(prefixCount: Int, tailLength: Int) -> Int {
                // Keep frozen prefix cached and only reparse the active tail slice.
                return prefixCount + tailLength
            }
            ```

            | 阶段 | 处理范围 | 复杂度 |
            | :--- | :---: | ---: |
            | 块切分 \(idx) | 顶层边界 | `O(N)` |
            | 尾部重解析 | 活跃尾部 | `O(tail)` |
            """
            sections.append(section)
        }
        return sections.joined(separator: "\n\n")
    }
}
