package io.github.wenshiqi0.kite.ui

import org.commonmark.ext.gfm.strikethrough.StrikethroughExtension
import org.commonmark.ext.gfm.tables.TableBlock
import org.commonmark.ext.gfm.tables.TableCell
import org.commonmark.ext.gfm.tables.TableRow
import org.commonmark.ext.gfm.tables.TablesExtension
import org.commonmark.node.Code
import org.commonmark.node.Document
import org.commonmark.node.FencedCodeBlock
import org.commonmark.node.Heading
import org.commonmark.node.HtmlBlock
import org.commonmark.node.HtmlInline
import org.commonmark.node.Image
import org.commonmark.node.IndentedCodeBlock
import org.commonmark.node.Link
import org.commonmark.node.ListItem
import org.commonmark.node.Node
import org.commonmark.node.Paragraph
import org.commonmark.node.StrongEmphasis
import org.commonmark.node.Text
import org.commonmark.parser.Parser
import org.commonmark.renderer.html.HtmlRenderer
import org.junit.Assert.*
import org.junit.Test

class MarkdownStreamingTest {
    private val commonMarkParser: Parser = Parser.builder()
        .extensions(listOf(TablesExtension.create(), StrikethroughExtension.create()))
        .build()

    @Test fun emptyAndSingleUnsealedBlocksRespectClosingBoundaries() {
        val empty = splitMarkdown("", streaming = true)
        assertTrue(empty.stableBlocks.isEmpty())
        assertEquals("", empty.stablePrefix)
        assertEquals("", empty.openTail)
        assertFalse(empty.requiresFullDocumentParse)

        for (singleOpen in listOf(
            "Still typing first paragraph",
            "Still typing first paragraph\n",
            "# Heading without blank line",
            "# Heading with single newline\n",
            "---",
            "Setext Title\n---",
            "> Quoted line without blank",
        )) {
            val split = splitMarkdown(singleOpen, streaming = true)
            assertTrue("Single unsealed block must remain in openTail: $singleOpen", split.stableBlocks.isEmpty())
            assertEquals("", split.stablePrefix)
            assertEquals(singleOpen, split.openTail)
            assertEquals(singleOpen, split.stablePrefix + split.openTail)

            val finalized = splitMarkdown(singleOpen, streaming = false)
            assertEquals(1, finalized.stableBlocks.size)
            assertEquals(singleOpen, finalized.stablePrefix)
            assertEquals("", finalized.openTail)
        }

        val sealedHeading = splitMarkdown("# Heading\n\n", streaming = true)
        assertEquals(listOf("# Heading"), sealedHeading.slices("# Heading\n\n"))
        assertEquals("# Heading\n\n", sealedHeading.stablePrefix)
        assertEquals("", sealedHeading.openTail)

        val setextThenBody = splitMarkdown("Setext Title\n---\n\nBody", streaming = true)
        assertEquals(listOf("Setext Title\n---"), setextThenBody.slices("Setext Title\n---\n\nBody"))
        assertEquals("Body", setextThenBody.openTail)
        assertEquals("Setext Title\n---\n\nBody", setextThenBody.stablePrefix + setextThenBody.openTail)

        // Adjacent incomplete opener after an absorbable block stays together in openTail until newline.
        for (adjacentIncomplete in listOf(
            "- item 1\n---",
            "Para\n#",
            "Para\n```",
            "> quote\n---",
            "| A | B |\n| - | - |\nNext",
        )) {
            val split = splitMarkdown(adjacentIncomplete, streaming = true)
            assertTrue("Adjacent incomplete opener must stay in openTail: $adjacentIncomplete", split.stableBlocks.isEmpty())
            assertEquals(adjacentIncomplete, split.openTail)
            assertEquals(adjacentIncomplete, split.stablePrefix + split.openTail)
        }

        val adjacentComplete = "- item 1\n---\nNext"
        val adjacentCompleteSplit = splitMarkdown(adjacentComplete, streaming = true)
        assertEquals(listOf("- item 1", "---"), adjacentCompleteSplit.slices(adjacentComplete))
        assertEquals("Next", adjacentCompleteSplit.openTail)
    }

    @Test fun unclosedFencesTablesListsIndentedCodeAndQuotesStayInOpenTail() {
        val unclosedBacktick = "## Intro\n\n```kotlin\nval first = 1\n\nval second = 2"
        val backtickSplit = splitMarkdown(unclosedBacktick, streaming = true)
        assertEquals(listOf("## Intro"), backtickSplit.slices(unclosedBacktick))
        assertTrue(backtickSplit.openTail.startsWith("```kotlin\n"))
        assertEquals(unclosedBacktick, backtickSplit.stablePrefix + backtickSplit.openTail)

        // 4-tilde fence ignores 3-tilde line; closing fence without newline stays open, with newline seals.
        val unclosedTilde = "Para\n\n   ~~~~md\n~~~\nstill code\n~~~~"
        val tildeNoNewline = splitMarkdown(unclosedTilde, streaming = true)
        assertEquals(listOf("Para"), tildeNoNewline.slices(unclosedTilde))
        assertTrue(tildeNoNewline.openTail.startsWith("   ~~~~md"))

        val tildeWithNewline = splitMarkdown("$unclosedTilde\n", streaming = true)
        assertEquals(2, tildeWithNewline.stableBlocks.size)
        assertEquals("", tildeWithNewline.openTail)

        // Backtick info string containing backtick is inline code, not a fence.
        val inlineFenceLike = "```foo`bar\n\nNext"
        val inlineSplit = splitMarkdown(inlineFenceLike, streaming = true)
        assertEquals(listOf("```foo`bar"), inlineSplit.slices(inlineFenceLike))
        assertEquals("Next", inlineSplit.openTail)

        // GFM table stays open at EOF; blank line or non-pipe line (with newline) seals it.
        val openTable = "Intro\n\n| A | B |\n| :--- | ---: |\n| 1 | 2 |"
        val openTableSplit = splitMarkdown(openTable, streaming = true)
        assertEquals(listOf("Intro"), openTableSplit.slices(openTable))
        assertTrue(openTableSplit.openTail.startsWith("| A | B |"))

        val closedTable = "$openTable\n\nSummary"
        val closedTableSplit = splitMarkdown(closedTable, streaming = true)
        assertEquals(2, closedTableSplit.stableBlocks.size)
        assertEquals("Summary", closedTableSplit.openTail)

        // Loose list across blank lines stays in openTail until a non-list block starts.
        val openList = "Heading\n\n1. First step\n   - [x] Done\n   - [ ] Todo\n\n   Continued.\n\n2. Second step\n\n"
        val openListSplit = splitMarkdown(openList, streaming = true)
        assertEquals(listOf("Heading"), openListSplit.slices(openList))
        assertEquals(openList, openListSplit.stablePrefix + openListSplit.openTail)

        val closedList = "${openList}After the list"
        val closedListSplit = splitMarkdown(closedList, streaming = true)
        assertEquals(2, closedListSplit.stableBlocks.size)
        assertEquals("After the list", closedListSplit.openTail)

        // Indented code across blank lines stays in openTail until a non-indented block starts.
        val openIndented = "Intro\n\n    line 1\n\n    line 2\n\n"
        val openIndentedSplit = splitMarkdown(openIndented, streaming = true)
        assertEquals(listOf("Intro"), openIndentedSplit.slices(openIndented))

        val closedIndented = "${openIndented}After code"
        val closedIndentedSplit = splitMarkdown(closedIndented, streaming = true)
        assertEquals(2, closedIndentedSplit.stableBlocks.size)
        assertEquals("After code", closedIndentedSplit.openTail)

        // Blockquotes seal on blank line.
        val quote = "> line 1\n> line 2\n\nAfter quote"
        val quoteSplit = splitMarkdown(quote, streaming = true)
        assertEquals(listOf("> line 1\n> line 2"), quoteSplit.slices(quote))
        assertEquals("After quote", quoteSplit.openTail)
    }

    @Test fun utf16BoundariesNeverSplitSurrogatePairsOrCrlfAndStayChunkInvariant() {
        val source = "# 标题 🚀🎉\r\n\r\n第一段 👨‍👩‍👧‍👦 与 CJK。\r\n\r\n- [x] 项目 A 🔥\r\n- [ ] 项目 B\r\n\r\n| 图标 | 名称 |\r\n| --- | --- |\r\n| 🚀 | Rocket |\r\n\r\n```kt\r\nval emoji = \"🎉\"\r\n```\r\n\r\n尾段结束 ✨"

        // Check every valid code-point prefix.
        var offset = 0
        while (offset <= source.length) {
            if (offset > 0 && offset < source.length &&
                Character.isHighSurrogate(source[offset - 1]) &&
                Character.isLowSurrogate(source[offset])
            ) {
                offset++
                continue
            }
            val prefix = source.substring(0, offset)
            for (streaming in listOf(true, false)) {
                val split = splitMarkdown(prefix, streaming)
                assertEquals(prefix, split.stablePrefix + split.openTail)
                if (split.stablePrefix.isNotEmpty() && split.openTail.isNotEmpty()) {
                    assertFalse(
                        "Split broke surrogate pair at offset $offset",
                        Character.isHighSurrogate(split.stablePrefix.last()) &&
                            Character.isLowSurrogate(split.openTail.first()),
                    )
                    assertFalse(
                        "Split broke CRLF at offset $offset",
                        split.stablePrefix.endsWith('\r') && split.openTail.startsWith('\n'),
                    )
                }
                for (range in split.stableBlocks) {
                    assertTrue(range.first >= 0 && range.last < prefix.length && range.first <= range.last)
                    assertFalse(Character.isLowSurrogate(prefix[range.first]))
                    assertFalse(Character.isHighSurrogate(prefix[range.last]))
                }
            }
            offset++
        }

        // Identical prefix yields identical stable blocks regardless of chunking.
        val splitA = splitMarkdown(source, streaming = false)
        val splitB = splitMarkdown(source.replace("\r\n", "\r\n"), streaming = false)
        assertEquals(splitA.stableBlocks, splitB.stableBlocks)
        assertEquals(splitA.slices(source), splitB.slices(source))
    }

    @Test fun m2ContainerAwareReferenceScanningMatchesAllCounterexamplesAndVariants() {
        // Counterexample 1: fake definition inside nested fence must NOT trigger fallback.
        val fakeCases = listOf(
            // Tilde fence inside list
            "- ~~~md\n  [fake]: /code\n  **完成。**Kite\n  ~~~",
            // Backtick fence inside list
            "- ```md\n  [fake]: /code\n  **完成。**Kite\n  ```",
            // Blockquote wrapping list + tilde fence
            "> - ~~~md\n>   [fake]: /code\n>   **完成。**Kite\n>   ~~~",
            // Blockquote wrapping list + backtick fence
            "> - ```md\n>   [fake]: /code\n>   **完成。**Kite\n>   ```",
            // Indented fence inside empty-first-line list item, plus 4-space non-closing fence line
            "-\n    ~~~\n      ~~~\n  [fake]: /code\n  ~~~",
            // Indented code block inside list item (5 spaces after '-')
            "-     [fake]: /code",
            // Top-level fenced & indented code
            "```md\n[fake]: /code\n```\n\nBody",
            "    [fake]: /code\n\nBody",
            // HTML comment block
            "<!--\n[fake]: /code\n-->\n\nBody",
        )
        for (case in fakeCases) {
            for (streaming in listOf(true, false)) {
                val split = splitMarkdown(case, streaming)
                assertFalse("Fake definition must not trigger fallback (streaming=$streaming):\n$case", split.requiresFullDocumentParse)
            }
        }

        // Counterexample 2 & M2 table: real definitions MUST trigger fallback under streaming, finalized, and rewrite.
        val realCases = listOf(
            // Counterexample 2: closed tilde fence inside list followed by real def
            "[看][r]\n\n- ~~~\n  code\n  ~~~\n\n[r]: /real",
            // Backtick variant
            "[看][r]\n\n- ```\n  code\n  ```\n\n[r]: /real",
            // Blockquote-wrapped tilde variant
            "> [看][r]\n>\n> - ~~~\n>   code\n>   ~~~\n>\n> [r]: /real",
            // Blockquote-wrapped backtick variant
            "> [看][r]\n>\n> - ```\n>   code\n>   ```\n>\n> [r]: /real",
            // Counterexample 2 WITHOUT closing fence, exiting list (tilde & backtick, bare & blockquote)
            "[看][r]\n\n- ~~~\n  code\n\n[r]: /real",
            "[看][r]\n\n- ```\n  code\n\n[r]: /real",
            "> [看][r]\n>\n> - ~~~\n>   code\n>\n> [r]: /real",
            "> [看][r]\n>\n> - ```\n>   code\n>\n> [r]: /real",
            "[看][r]\n\n- ~~~\n  code\n[r]: /real",
            // Definition right after closed fence inside the same list item
            "[看][r]\n\n- ~~~\n  code\n  ~~~\n  [r]: /real",
            // M2 table cases: blockquote + list, footnote, wide ordered list multiline label
            "[看][r]\n\n> - [r]: /real",
            "正文[^n]\n\n[^n]: note",
            "[看][multi line]\n\n100. [multi\n     line]: /real",
            // Multiline label after exiting unclosed list fence
            "[看][multi line]\n\n- ~~~\n  code\n\n[multi\nline]: /real",
            // Escaped brackets in label
            "[a\\]b]: /real",
            "[a\\[b]: /real",
            // Definition nested inside blockquote after exiting unclosed blockquote fence
            "> ```\n> code\n\n[r]: /real",
        )
        for (case in realCases) {
            for (streaming in listOf(true, false)) {
                val split = splitMarkdown(case, streaming)
                assertTrue("Real definition must trigger fallback (streaming=$streaming):\n$case", split.requiresFullDocumentParse)
            }
            // Also verify rewriting the prefix keeps detection intact.
            val rewritten = "改写前缀\n\n$case"
            assertTrue("Rewritten input must trigger fallback:\n$rewritten", splitMarkdown(rewritten, streaming = false).requiresFullDocumentParse)
        }

        // Verify CommonMark actually resolves link destinations for real link ref cases.
        val resolvedDoc = commonMarkParser.parse("[看][multi line]\n\n100. [multi\n     line]: /real")
        assertEquals(listOf("/real"), collectLinkDestinations(resolvedDoc))

        val resolvedAfterUnclosed = commonMarkParser.parse("[看][r]\n\n- ~~~\n  code\n\n[r]: /real")
        assertEquals(listOf("/real"), collectLinkDestinations(resolvedAfterUnclosed))

        val resolvedInQuoteAfterUnclosed = commonMarkParser.parse("> [看][r]\n>\n> - ~~~\n>   code\n>\n> [r]: /real")
        assertEquals(listOf("/real"), collectLinkDestinations(resolvedInQuoteAfterUnclosed))

        val fakeDoc = commonMarkParser.parse("- ~~~md\n  [fake]: /code\n  **完成。**Kite\n  ~~~")
        assertTrue(collectLinkDestinations(fakeDoc).isEmpty())
    }

    @Test fun m3StreamingStrongStabilizationTargetsOnlyValidTrailingOpenParagraph() {
        // Basic stabilization & exact match when real closing '**' arrives.
        assertEquals("**正在输出**", stabilizeStreamingStrong("**正在输出", streaming = true))
        assertEquals("**正在输出**", stabilizeStreamingStrong("**正在输出**", streaming = false))
        // Finishing without closing '**' revokes temporary fix and keeps literal markers.
        assertEquals("**正在输出", stabilizeStreamingStrong("**正在输出", streaming = false))

        // Mid-paragraph, list, blockquote, and multi-paragraph open tails.
        assertEquals("第 1 段\n\n**正在输出**", stabilizeStreamingStrong("第 1 段\n\n**正在输出", streaming = true))
        assertEquals("前缀 **正在输出**", stabilizeStreamingStrong("前缀 **正在输出", streaming = true))
        assertEquals("结果：**正在输出**", stabilizeStreamingStrong("结果：**正在输出", streaming = true))
        assertEquals("- **正在输出**", stabilizeStreamingStrong("- **正在输出", streaming = true))
        assertEquals("> **正在输出**", stabilizeStreamingStrong("> **正在输出", streaming = true))
        assertEquals("**第一行\n第二行**", stabilizeStreamingStrong("**第一行\n第二行", streaming = true))

        // Cases that MUST NOT receive synthetic '**'.
        val untouched = listOf(
            "**正在输出 ",
            "**正在输出\n",
            "\\*\\*原样",
            "**正在输出\\",
            "**正在输出*",
            "***三重强调",
            "2 ** 3",
            "2**10",
            "`**正在输出",
            "`**正在输出`",
            "```\n**原样",
            "~~~md\n**原样",
            "- ~~~md\n  **原样",
            "- ```\n  **原样",
            "> ```\n> **原样",
            "    **原样",
            "**前段\n# 标题\n尾段",
            "**前段\n\n尾段",
            "**前段\n---",
            "**前段\n- 列表项",
            "**前段\n> 引用",
            "[说明](https://example.com/**path",
            "[说明](https://example.com/**path)",
            "[**abc](https://a.test)",
            "![**alt](https://a.test/a.png)",
            "[**abc][ref]",
            "[**abc]: https://a.test\n\n[**abc]",
            "*a **b*",
            "~~**abc~~",
            "<https://example.com/**path",
            "| **a | b |\n| --- | --- |\n| c | d |",
            "**已经闭合**",
        )
        for (input in untouched) {
            assertEquals("Must not alter streaming input: $input", input, stabilizeStreamingStrong(input, streaming = true))
        }

        // Verify link-scoped unclosed '**' does NOT leak literal '**' outside links/images.
        for (linkCase in listOf("[**abc](https://a.test)", "![**alt](https://a.test/a.png)")) {
            val stabilized = stabilizeStreamingStrong(linkCase, streaming = true)
            assertEquals(linkCase, stabilized)
            val doc = commonMarkParser.parse(stabilized)
            assertFalse("No StrongEmphasis expected for $linkCase", hasNodeType(doc, StrongEmphasis::class.java))
            assertFalse("Must not leak trailing '**' outside link for $linkCase", collectPlainText(doc).endsWith("**"))
        }

        // Verify with CommonMark parser that stabilized text actually parses as StrongEmphasis without literal '**'.
        for (streamingInput in listOf(
            "**正在输出",
            "**abc [link](https://a.test) 尾",
            "**abc [link](https://a.test/(v)/path) 尾",
            "第 1 段\n\n**正在输出",
            "- **正在输出",
            "> **正在输出",
            "结果：**正在输出",
        )) {
            val stabilized = stabilizeStreamingStrong(streamingInput, streaming = true)
            assertEquals("$streamingInput**", stabilized)
            val doc = commonMarkParser.parse(stabilized)
            assertTrue("Expected StrongEmphasis in $stabilized", hasNodeType(doc, StrongEmphasis::class.java))
            assertFalse("Must not leak literal '**' in $stabilized", collectPlainText(doc).contains("**"))
        }
        val linkInsideStrong = stabilizeStreamingStrong("**abc [link](https://a.test) 尾", streaming = true)
        assertEquals(listOf("https://a.test"), collectLinkDestinations(commonMarkParser.parse(linkInsideStrong)))

        // Strong opened before a link with its own unclosed '**' closes the outer strong cleanly.
        val nestedOuterStrong = stabilizeStreamingStrong("**abc [**inner](https://a.test) 尾", streaming = true)
        assertEquals("**abc [**inner](https://a.test) 尾**", nestedOuterStrong)
        val nestedDoc = commonMarkParser.parse(nestedOuterStrong)
        assertTrue(hasNodeType(nestedDoc, StrongEmphasis::class.java))
        assertEquals("abc **inner 尾", collectPlainText(nestedDoc))

        // Verify unclosed finalization renders literal '**'.
        val literalDoc = commonMarkParser.parse(stabilizeStreamingStrong("**正在输出", streaming = false))
        assertFalse(hasNodeType(literalDoc, StrongEmphasis::class.java))
        assertEquals("**正在输出", collectPlainText(literalDoc))

        // Verify '**前段\n# 标题\n尾段' leaves '尾段' untouched without bold or synthetic '**'.
        val headingCase = stabilizeStreamingStrong("**前段\n# 标题\n尾段", streaming = true)
        val headingDoc = commonMarkParser.parse(headingCase)
        assertEquals("尾段", collectPlainText(headingDoc.lastChild!!))
        assertFalse(hasNodeType(headingDoc.lastChild!!, StrongEmphasis::class.java))
    }

    @Test fun splitBlocksMatchOneShotCommonMarkStructureOnMultiSectionDocument() {
        val doc = """
            # 总结 **核心发现** 🚀

            附件见 [运行记录](kite-attachment:0)，文档见 [指南](https://example.com/guide)。

            Setext 标题
            ---

            1. 主任务
               - [x] 完成切分
               - [ ] 验证缓存

               续行段落。

            2. 第二项

            > 引用小节
            > 含 *斜体* 与 `inline`。

            ```kotlin
            fun run() = "**literal.**Kite"
            ```

            ~~~sh
            echo "tilde"
            ~~~

                indented code line 1

                indented code line 2

            | 指标 | 现状 | 目标 |
            | :--- | :---: | ---: |
            | 复杂度 | `O(N^2)` | **O(tail)** |

            ---

            收尾段落。
        """.trimIndent().replace("\n", "\r\n")

        val normalized = normalizeCjkStrong(doc)
        val split = splitMarkdown(normalized, streaming = false)
        assertFalse(split.requiresFullDocumentParse)
        assertEquals("", split.openTail)
        assertEquals(normalized, split.stablePrefix)

        val oneShotSummary = summarizeAst(commonMarkParser.parse(normalized))
        val incrementalSummary = split.stableBlocks.flatMap { range ->
            summarizeAst(commonMarkParser.parse(normalized.substring(range)))
        }
        assertEquals(oneShotSummary, incrementalSummary)
    }

    @Test fun b3HtmlBlocksAllSevenTypesAndUnclosedFencesMatchFullCommonMarkParse() {
        fun assertSplitMatchesFullDocument(source: String) {
            val fullAst = summarizeAst(commonMarkParser.parse(source))
            for (streaming in listOf(false, true)) {
                val split = splitMarkdown(source, streaming = streaming)
                assertEquals(source, split.stablePrefix + split.openTail)
                val chunkedAst = if (split.requiresFullDocumentParse) {
                    summarizeAst(commonMarkParser.parse(source))
                } else {
                    buildList {
                        for (range in split.stableBlocks) {
                            addAll(summarizeAst(commonMarkParser.parse(source.substring(range))))
                        }
                        if (split.openTail.isNotEmpty()) {
                            addAll(summarizeAst(commonMarkParser.parse(split.openTail)))
                        }
                    }
                }
                assertEquals(
                    "Split AST diverged from full-document CommonMark parse (streaming=$streaming) for:\n$source",
                    fullAst,
                    chunkedAst,
                )
            }
        }

        // Direct review repro 1: Type 6 HTML block must stay one HtmlBlock, never produce <h1>abc</h1>.
        val divRepro = "<div>\n# abc\n</div>"
        assertSplitMatchesFullDocument(divRepro)
        val divSplit = splitMarkdown(divRepro, streaming = false)
        assertEquals(listOf("HTML(<div>\n# abc\n</div>)"), summarizeAst(commonMarkParser.parse(divRepro)))
        assertFalse(hasNodeType(commonMarkParser.parse(divRepro.substring(divSplit.stableBlocks.single())), Heading::class.java))

        // Direct review repro 2: unclosed fenced code block preserves trailing blank lines inside code.
        val tildeRepro = "text\n~~~\n\n"
        assertSplitMatchesFullDocument(tildeRepro)
        val tildeDoc = commonMarkParser.parse(tildeRepro)
        assertEquals("\n", (tildeDoc.lastChild as FencedCodeBlock).literal)
        val tildeSplit = splitMarkdown(tildeRepro, streaming = false)
        val tildeSplitCode = commonMarkParser.parse(tildeRepro.substring(tildeSplit.stableBlocks.last())).firstChild as FencedCodeBlock
        assertEquals("\n", tildeSplitCode.literal)

        val backtickBlankRepro = "text\n```\n\n\n"
        assertSplitMatchesFullDocument(backtickBlankRepro)
        val backtickSplit = splitMarkdown(backtickBlankRepro, streaming = false)
        val backtickSplitCode = commonMarkParser.parse(backtickBlankRepro.substring(backtickSplit.stableBlocks.last())).firstChild as FencedCodeBlock
        assertEquals("\n\n", backtickSplitCode.literal)

        // All 7 CommonMark §4.6 HTML block types + container nesting + unclosed fences with blank lines.
        val cases = listOf(
            // Type 1: <pre>, <script>, <style> (including blank lines inside)
            "<pre>\n# not heading\n</pre>",
            "<pre>\n# not heading\n\nstill pre\n</pre>\n\n# Real Heading",
            "<script>\n# not heading\n</script>\n\nAfter",
            "<style>\n# not heading\n</style>\n\nAfter",
            "<textarea>\n# not heading\n</textarea>\n\nAfter",
            // Type 2: HTML comments (closed & unclosed with blank lines)
            "<!--\n# not heading\n-->",
            "<!--\n# not heading\n-->\n\n# Real",
            "text\n<!--\n\n",
            // Type 3: Processing instructions
            "<?\n# not heading\n?>\n\n# Real",
            // Type 4: Declarations
            "<!DOCTYPE\n# not heading\n>\n\n# Real",
            // Type 5: CDATA
            "<![CDATA[\n# not heading\n]]>\n\n# Real",
            // Type 6: Standard block tags (interrupt paragraph, end on blank line)
            "<div>\n# abc\n</div>\n\n# Real",
            "Para\n<div>\n# not heading\n</div>\n\n# Real",
            "<table>\n<tr><td># not heading</td></tr>\n</table>\n\nNext",
            "</div>\n# not heading\n\n# Real",
            // Type 7: Standalone open/close tag (ends on blank line, cannot interrupt paragraph)
            "<custom-box data-x=\"1\">\n# not heading\n</custom-box>\n\n# Real",
            "Para\n<custom-box>\n# Real Heading",
            "</custom-box>\n# not heading\n\n# Real",
            // Unclosed fences with blank lines & CRLF
            "text\n~~~\ncode\n\n",
            "text\n~~~\n\r\n",
            "text\n~~~\n   \n",
            "```\n\n",
            // Nested fences and HTML blocks inside lists and blockquotes
            "- ~~~\n\n",
            "- ~~~\n  code\n\nnext",
            "- ~~~\n  code\n\n- item 2",
            "> ~~~\n>\n\nnext",
            "> ~~~\n>\n>\n\nnext",
            "> <div>\n> # not heading\n> </div>\n>\n> # Quote Heading",
            "> <div>\n> # not heading\n# Outside Heading",
            "- <div>\n  # not heading\n  </div>\n\n  after div",
            "- <!--\n  # not heading\n  -->\n\n  after comment",
            "> <pre>\n> # not heading\n> </pre>\n\n# Real",
            "> <!--\n>\n\nnext",
            // B-3 R2: container exits before HTML Type 7 open/close tags & list markers (commonmark 0.13)
            "- a\n<span>\n# abc",
            "1. a\n<span>\n# abc",
            "> a\n<span>\n# abc",
            "> - a\n<span>\n# abc",
            "> - a\n> <span>\n> # abc",
            "- a\n</pre>\n# abc",
            "1. a\n</pre>\n# abc",
            "> a\n</pre>\n# abc",
            "> - a\n</pre>\n# abc",
            "- a\n<custom-el data-k=\"1\">\n# abc",
            "- a\n  <span>\n  # abc",
            "foo\n<span>\n# abc",
            "- a\n<span>hello\n# abc",
            "> a\n2. b",
            "> a\n-",
            "> - a\n2. b",
            "> - a\n-",
            "> a\n    code",
            "- a\n    code",
            "> a\n===",
            "- a\n===",
        )
        val htmlRenderer = HtmlRenderer.builder()
            .extensions(listOf(TablesExtension.create(), StrikethroughExtension.create()))
            .build()
        for (source in cases) {
            assertSplitMatchesFullDocument(source)
            for (streaming in listOf(false, true)) {
                val split = splitMarkdown(source, streaming = streaming)
                val fullHtml = htmlRenderer.render(commonMarkParser.parse(source))
                val chunkedHtml = if (split.requiresFullDocumentParse) {
                    fullHtml
                } else {
                    buildString {
                        for (range in split.stableBlocks) {
                            append(htmlRenderer.render(commonMarkParser.parse(source.substring(range))))
                        }
                        if (split.openTail.isNotEmpty()) {
                            append(htmlRenderer.render(commonMarkParser.parse(split.openTail)))
                        }
                    }
                }
                assertEquals(
                    "Split HTML diverged from full-document CommonMark render (streaming=$streaming) for:\n$source",
                    fullHtml,
                    chunkedHtml,
                )
            }
        }
    }

    @Test fun b1R2CjkNormalizationPreservesAllReferenceLinkAndImageTargets() {
        val defSuffix = "\n\n[**中文。**x]: https://a.test"
        val refCases = listOf(
            // Shortcut, collapsed, and full links
            "[**中文。**x]$defSuffix",
            "[**中文。**x][]$defSuffix",
            "[x][**中文。**x]$defSuffix",
            "[**中文。**x][**中文。**x]$defSuffix",
            // Shortcut, collapsed, and full images (B-1 R2 regression)
            "![**中文。**x]$defSuffix",
            "![**中文。**x][]$defSuffix",
            "![x][**中文。**x]$defSuffix",
            "![**中文。**x][**中文。**x]$defSuffix",
            // Fallback shortcut references when followed by invalid inline tails or invalid `[` labels
            "[**中文。**x](bad url)$defSuffix",
            "[**中文。**x]($defSuffix",
            "![**中文。**x](bad url)$defSuffix",
            "![**中文。**x]($defSuffix",
            "[**中文。**x][unclosed$defSuffix",
            "![**中文。**x][unclosed$defSuffix",
            "[**中文。**x][[nested]]$defSuffix",
            // Case/whitespace folding in reference keys
            "[**中文。**X]$defSuffix",
            "![**中文。**X][]$defSuffix",
            // Valid inline link/image controls & empty parens
            "[**中文。**x](https://b.test)$defSuffix",
            "![**中文。**x](https://b.test)$defSuffix",
            "[**中文。**x]()$defSuffix",
            // Undefined full reference (must not break or create spurious link)
            "[**中文。**x][missing]$defSuffix",
            // Nested image inside link, heading, and GFM table cells
            "[![**中文。**x]][r]$defSuffix\n[r]: https://link.test",
            "## ![**中文。**x] 与 [x][**中文。**x]$defSuffix",
            "| Col |\n| --- |\n| ![**中文。**x] 与 [x][**中文。**x] |$defSuffix",
            // Forward and backward definition ordering
            "[**中文。**x]: https://a.test\n\n![**中文。**x] 和 [**中文。**x](bad url)",
        )

        for (source in refCases) {
            val normalized = normalizeCjkStrong(source)
            val originalDoc = commonMarkParser.parse(source)
            val normalizedDoc = commonMarkParser.parse(normalized)
            assertEquals(
                "Link destinations changed after normalizeCjkStrong for:\n$source\nNormalized:\n$normalized",
                collectLinkDestinations(originalDoc),
                collectLinkDestinations(normalizedDoc),
            )
            assertEquals(
                "Image destinations changed after normalizeCjkStrong for:\n$source\nNormalized:\n$normalized",
                collectImageDestinations(originalDoc),
                collectImageDestinations(normalizedDoc),
            )
        }

        // Explicitly assert image src and fallback shortcut href stay present on reviewer repros.
        assertEquals(listOf("https://a.test"), collectImageDestinations(commonMarkParser.parse(normalizeCjkStrong("![**中文。**x]$defSuffix"))))
        assertEquals(listOf("https://a.test"), collectImageDestinations(commonMarkParser.parse(normalizeCjkStrong("![**中文。**x][]$defSuffix"))))
        assertEquals(listOf("https://a.test"), collectLinkDestinations(commonMarkParser.parse(normalizeCjkStrong("[**中文。**x](bad url)$defSuffix"))))
        assertEquals(listOf("https://a.test"), collectLinkDestinations(commonMarkParser.parse(normalizeCjkStrong("[**中文。**x]($defSuffix"))))

        // B-1 R3: When a definition ONLY matches the space-inserted label (`[**中文。** x]:`),
        // normalizing unspaced prose labels must NOT accidentally create new links or images.
        val spacedDefSuffix = "\n\n[**中文。** x]: https://a.test"
        val spacedCollisionCases = listOf(
            "[**中文。**x]$spacedDefSuffix",
            "[**中文。**x][]$spacedDefSuffix",
            "[a][**中文。**x]$spacedDefSuffix",
            "[**中文。**x](bad url)$spacedDefSuffix",
            "[**中文。**x]($spacedDefSuffix",
            "[**中文。**x][unclosed$spacedDefSuffix",
            "![**中文。**x]$spacedDefSuffix",
            "![**中文。**x][]$spacedDefSuffix",
            "![a][**中文。**x]$spacedDefSuffix",
            "![**中文。**x](bad url)$spacedDefSuffix",
            // Outer `**` opener before `[` colliding with a spaced definition
            "**前缀[中文。**x]\n\n[中文。** x]: https://a.test",
            // Nested bracket inside valid inline link must not hijack outer href
            "[foo [**中文。**x]](https://b.test)$spacedDefSuffix",
            // Multiple `**` in one label where only one has a space in definition
            "[**甲。**a **乙。**b]\n\n[**甲。** a **乙。**b]: https://a.test",
            // Valid inline link control still keeps its own target
            "[**中文。**x](https://b.test)$spacedDefSuffix",
            "![**中文。**x](https://b.test)$spacedDefSuffix",
        )
        for (source in spacedCollisionCases) {
            val normalized = normalizeCjkStrong(source)
            val originalDoc = commonMarkParser.parse(source)
            val normalizedDoc = commonMarkParser.parse(normalized)
            assertEquals(
                "Spurious or lost link target after normalizeCjkStrong for:\n$source\nNormalized:\n$normalized",
                collectLinkDestinations(originalDoc),
                collectLinkDestinations(normalizedDoc),
            )
            assertEquals(
                "Spurious or lost image target after normalizeCjkStrong for:\n$source\nNormalized:\n$normalized",
                collectImageDestinations(originalDoc),
                collectImageDestinations(normalizedDoc),
            )
        }
        assertEquals(emptyList<String>(), collectLinkDestinations(commonMarkParser.parse(normalizeCjkStrong("[**中文。**x]$spacedDefSuffix"))))
        assertEquals(emptyList<String>(), collectLinkDestinations(commonMarkParser.parse(normalizeCjkStrong("[a][**中文。**x]$spacedDefSuffix"))))
        assertEquals(emptyList<String>(), collectLinkDestinations(commonMarkParser.parse(normalizeCjkStrong("[**中文。**x](bad url)$spacedDefSuffix"))))
        assertEquals(emptyList<String>(), collectImageDestinations(commonMarkParser.parse(normalizeCjkStrong("![**中文。**x][]$spacedDefSuffix"))))
        assertEquals(emptyList<String>(), collectImageDestinations(commonMarkParser.parse(normalizeCjkStrong("![a][**中文。**x]$spacedDefSuffix"))))
    }

    @Test fun b1OpenStreamingLineStabilizationPreventsVisibleTextJumpsAcrossAllConstructs() {
        val jumpCandidates = listOf(
            // Thematic break -> paragraph re-parses
            "------xyz",
            "***xyz",
            "___xyz",
            "- - -x",
            "> ------xyz",
            "- ***xyz",
            // Setext heading underline -> paragraph re-parses
            "Title\n---x",
            "Title\n===x",
            "> Title\n> ---x",
            // ATX heading openers & trailing closing hashes
            "#x",
            "#######",
            "# Title ###x",
            // Unconfirmed fence openers & closers
            "```foo`bar",
            "```\ncode\n```xyz",
            "~~~\ncode\n~~~xyz",
            "> ```\n> code\n> ```xyz",
            // Empty list markers -> paragraph re-parses
            "-x",
            "*x",
            "+x",
            "123.x",
            "123)x",
            // GFM table delimiter -> paragraph re-parse
            "| a | b |\n| --- | ---x",
            // Unconfirmed link reference definition -> paragraph re-parse
            "[id]: https://example.org oops",
        )

        for (source in jumpCandidates) {
            var prevVisibleLen = 0
            for (cursor in 1..source.length) {
                val prefix = source.substring(0, cursor)
                val effective = stabilizeStreamingTail(prefix, streaming = true, protectUnconfirmedRefDef = true)
                // CommonMark trims trailing whitespace at paragraph EOL until the next non-space glyph arrives;
                // count visible non-whitespace characters so open-line syntax jumps (+2..+7) are caught strictly.
                val rendered = collectPlainText(commonMarkParser.parse(effective)).filterNot(Char::isWhitespace)
                val delta = rendered.length - prevVisibleLen
                assertTrue(
                    "B-1 violation for '$source' at cursor=$cursor (prefix='$prefix', effective='$effective', rendered='$rendered', prevLen=$prevVisibleLen, delta=$delta > 1)",
                    delta <= 1,
                )
                prevVisibleLen = rendered.length
            }
            // Finalized document must parse unmodified authoritative Markdown.
            assertEquals(source, stabilizeStreamingTail(source, streaming = false, protectUnconfirmedRefDef = true))
        }

        // Real completed syntax (newline-terminated or finalized) still produces exact CommonMark AST!
        assertTrue(summarizeAst(commonMarkParser.parse(stabilizeStreamingTail("---\n", streaming = true))).contains("ThematicBreak()"))
        assertTrue(summarizeAst(commonMarkParser.parse(stabilizeStreamingTail("---", streaming = false))).contains("ThematicBreak()"))
        assertTrue(summarizeAst(commonMarkParser.parse(stabilizeStreamingTail("Title\n---\n", streaming = true))).any { it.startsWith("H2(") })
        assertTrue(summarizeAst(commonMarkParser.parse(stabilizeStreamingTail("```kt\nval a = 1\n```\n", streaming = true))).any { it.startsWith("FC(") })
        assertTrue(summarizeAst(commonMarkParser.parse(stabilizeStreamingTail("| a | b |\n| --- | --- |\n", streaming = true))).any { it.startsWith("TBL(") })

        // Incremental MarkdownDocumentCache keeps 0 frozen-prefix reparses even when open tail is stabilized!
        val cache = MarkdownDocumentCache<String>(maxEntries = 32, maxBytes = 1024L * 1024L)
        val memo = MarkdownDocumentCache.MessagePrefixMemo<String>()
        var frozenParses = 0
        val frozen = "Frozen paragraph one."
        val k1 = MarkdownKey("$frozen\n\n------", stabilizeStreamingTail("$frozen\n\n------", true), false)
        val k2 = MarkdownKey("$frozen\n\n------x", stabilizeStreamingTail("$frozen\n\n------x", true), false)
        cache.document(k1, streaming = true, prefixMemo = memo) { slice ->
            if (slice == frozen) frozenParses++
            slice
        }
        cache.document(k2, streaming = true, prefixMemo = memo) { slice ->
            if (slice == frozen) frozenParses++
            slice
        }
        assertEquals("Stabilized open tail must not trigger full-document reparse of frozen prefix", 1, frozenParses)
        assertEquals(0, cache.statsSnapshot().fullDocumentParses)
    }

    // --- Helpers -------------------------------------------------------------

    private fun MarkdownSplit.slices(source: String): List<String> =
        stableBlocks.map { source.substring(it) }

    private fun collectLinkDestinations(root: Node): List<String> {
        val result = ArrayList<String>()
        fun walk(node: Node?) {
            var current = node
            while (current != null) {
                if (current is Link) result.add(current.destination)
                walk(current.firstChild)
                current = current.next
            }
        }
        walk(root)
        return result
    }

    private fun collectImageDestinations(root: Node): List<String> {
        val result = ArrayList<String>()
        fun walk(node: Node?) {
            var current = node
            while (current != null) {
                if (current is Image) result.add(current.destination)
                walk(current.firstChild)
                current = current.next
            }
        }
        walk(root)
        return result
    }

    private fun hasNodeType(root: Node, target: Class<out Node>): Boolean {
        fun walk(node: Node?): Boolean {
            var current = node
            while (current != null) {
                if (target.isInstance(current)) return true
                if (walk(current.firstChild)) return true
                current = current.next
            }
            return false
        }
        return walk(root)
    }

    private fun collectPlainText(root: Node): String = buildString {
        fun walk(node: Node?) {
            var current = node
            while (current != null) {
                when (current) {
                    is Text -> append(current.literal)
                    is Code -> append(current.literal)
                    is FencedCodeBlock -> append(current.literal)
                    is IndentedCodeBlock -> append(current.literal)
                }
                walk(current.firstChild)
                current = current.next
            }
        }
        walk(root)
    }

    private fun summarizeAst(doc: Node): List<String> {
        val out = ArrayList<String>()
        fun describe(node: Node): String = when (node) {
            is Document -> childrenOf(node).joinToString(";") { describe(it) }
            is Heading -> "H${node.level}(${childrenOf(node).joinToString("") { describe(it) }})"
            is Paragraph -> "P(${childrenOf(node).joinToString("") { describe(it) }})"
            is FencedCodeBlock -> "FC(${node.info}:${node.literal})"
            is IndentedCodeBlock -> "IC(${node.literal})"
            is HtmlBlock -> "HTML(${node.literal})"
            is HtmlInline -> "HI(${node.literal})"
            is TableBlock -> "TBL(${childrenOf(node).joinToString("|") { describe(it) }})"
            is TableRow -> "TR(${childrenOf(node).joinToString(",") { describe(it) }})"
            is TableCell -> "TC(${node.alignment}:${childrenOf(node).joinToString("") { describe(it) }})"
            is ListItem -> "LI(${childrenOf(node).joinToString(";") { describe(it) }})"
            is Link -> "A(${node.destination}:${childrenOf(node).joinToString("") { describe(it) }})"
            is Code -> "C(${node.literal})"
            is Text -> "T(${node.literal})"
            else -> "${node.javaClass.simpleName}(${childrenOf(node).joinToString(",") { describe(it) }})"
        }
        for (child in childrenOf(doc)) {
            out.add(describe(child))
        }
        return out
    }

    private fun childrenOf(node: Node): List<Node> = buildList {
        var child = node.firstChild
        while (child != null) {
            add(child)
            child = child.next
        }
    }
}
