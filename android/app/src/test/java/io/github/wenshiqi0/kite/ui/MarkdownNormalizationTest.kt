package io.github.wenshiqi0.kite.ui

import org.commonmark.ext.gfm.strikethrough.StrikethroughExtension
import org.commonmark.ext.gfm.tables.TablesExtension
import org.commonmark.node.Image
import org.commonmark.node.Link
import org.commonmark.node.Node
import org.commonmark.parser.Parser
import org.junit.Assert.*
import org.junit.Test

class MarkdownNormalizationTest {
    private val parser: Parser = Parser.builder()
        .extensions(listOf(TablesExtension.create(), StrikethroughExtension.create()))
        .build()

    private fun collectLinkDestinations(root: Node): List<String> {
        val result = ArrayList<String>()
        fun walk(node: Node?) {
            var current = node
            while (current != null) {
                when (current) {
                    is Link -> result.add(current.destination)
                    is Image -> result.add(current.destination)
                }
                walk(current.firstChild)
                current = current.next
            }
        }
        walk(root)
        return result
    }
    @Test fun cjkSentencePunctuationCanCloseStrongBeforeTheNextWord() {
        assertEquals("**已经完成。** Kite 接下来继续。", normalizeCjkStrong("**已经完成。**Kite 接下来继续。"))
        assertEquals("**结论：** 下一步", normalizeCjkStrong("**结论：**下一步"))
        assertEquals("此前。**重点**Kite", normalizeCjkStrong("此前。**重点**Kite"))
    }

    @Test fun codeAndEscapedLiteralAsterisksKeepTheirExactSource() {
        for (source in listOf(
            "`**已经完成。**Kite`",
            "```md\n**已经完成。**Kite\n```",
            "~~~\n**已经完成。**Kite\n~~~",
            "    **已经完成。**Kite",
            "\\*\\*已经完成。\\*\\*Kite",
            "[文件](https://example.com/**完成。**Kite)",
        )) {
            assertEquals(source, normalizeCjkStrong(source))
        }
    }

    @Test fun nestedContainerFencesAndIndentedCodeAreNeverRewritten() {
        val containerCodeCases = listOf(
            "- ~~~md\n  [fake]: /code\n  **完成。**Kite\n  ~~~",
            "- ```md\n  [fake]: /code\n  **完成。**Kite\n  ```",
            "> - ~~~md\n>   [fake]: /code\n>   **完成。**Kite\n>   ~~~",
            "> - ```md\n>   [fake]: /code\n>   **完成。**Kite\n>   ```",
            "> ```\n> **完成。**Kite\n> ```",
            "-     **已经完成。**Kite",
        )
        for (source in containerCodeCases) {
            assertEquals("Code inside nested container must remain verbatim:\n$source", source, normalizeCjkStrong(source))
        }
    }

    @Test fun proseInsideListsBlockquotesWideMarkersAndAfterClosedFencesStillNormalizes() {
        assertEquals("- **已经完成。** Kite", normalizeCjkStrong("- **已经完成。**Kite"))
        assertEquals("> **结论：** 下一步", normalizeCjkStrong("> **结论：**下一步"))
        assertEquals(
            "100. 第一行\n     **已经完成。** Kite",
            normalizeCjkStrong("100. 第一行\n     **已经完成。**Kite"),
        )
        assertEquals(
            "- ~~~md\n  **完成。**Kite\n  ~~~\n  **已经完成。** Kite",
            normalizeCjkStrong("- ~~~md\n  **完成。**Kite\n  ~~~\n  **已经完成。**Kite"),
        )
        assertEquals(
            "**已经完成。** Kite\r\n\r\n**结论：** 下一步",
            normalizeCjkStrong("**已经完成。**Kite\r\n\r\n**结论：**下一步"),
        )
        assertEquals(
            "| 列一 | 列二 |\n| --- | --- |\n| **未闭合 | **已经完成。** Kite |",
            normalizeCjkStrong("| 列一 | 列二 |\n| --- | --- |\n| **未闭合 | **已经完成。**Kite |"),
        )
    }

    @Test fun ordinaryStrongLinksAndUnfinishedStreamingTextArePreserved() {
        for (source in listOf(
            "**正常粗体**",
            "**等待回答**：发送提醒",
            "[说明](https://example.com)",
            "**尚未完成",
            "2 ** 3",
            "***三重强调***",
        )) {
            assertEquals(source, normalizeCjkStrong(source))
        }
    }

    @Test fun b1InlineAndReferenceLinkDestinationsAndAutolinksStayExactInCommonMark() {
        val exactDestCases = listOf(
            "[x](https://a.test/(v)/**中文。**x)" to listOf("https://a.test/(v)/**中文。**x"),
            "[x][r]\n\n[r]: https://a.test/**中文。**x" to listOf("https://a.test/**中文。**x"),
            "![图](https://a.test/(v)/**中文。**x)" to listOf("https://a.test/(v)/**中文。**x"),
            "[x](https://a.test/(a(b)c)/**中文。**x)" to listOf("https://a.test/(a(b)c)/**中文。**x"),
            "[x](https://a.test/\\)/a/**中文。**x)" to listOf("https://a.test/)/a/**中文。**x"),
            "[x](<https://a.test/)/**中文。**x>)" to listOf("https://a.test/)/**中文。**x"),
            "[x](https://a.test/(v)/**中文。**x \"**中文。**y\")" to listOf("https://a.test/(v)/**中文。**x"),
            "[x][r]\n\n> - [r]: https://a.test/**中文。**x" to listOf("https://a.test/**中文。**x"),
            "[x][multi line]\n\n[multi\nline]: https://a.test/**中文。**x" to listOf("https://a.test/**中文。**x"),
            "[x][multi line]\n\n100. [multi\n     line]: https://a.test/(v)/**中文。**x" to listOf("https://a.test/(v)/**中文。**x"),
            "[x][r]\n\n[r]:\n  https://a.test/**中文。**x" to listOf("https://a.test/**中文。**x"),
            "[x][r]\n\n[r]: <https://a.test/(v)/**中文。**x>" to listOf("https://a.test/(v)/**中文。**x"),
            "[x][**中文。**x]\n\n[**中文。**x]: https://a.test/**中文。**x" to listOf("https://a.test/**中文。**x"),
            "<https://a.test/**中文。**x>" to listOf("https://a.test/**中文。**x"),
        )

        for ((source, expectedDestinations) in exactDestCases) {
            val normalized = normalizeCjkStrong(source)
            assertEquals("Link source must remain verbatim:\n$source", source, normalized)
            val rawDestinations = collectLinkDestinations(parser.parse(source))
            val normalizedDestinations = collectLinkDestinations(parser.parse(normalized))
            assertEquals("CommonMark raw destination mismatch for:\n$source", expectedDestinations, rawDestinations)
            assertEquals("CommonMark normalized destination diverged for:\n$source", rawDestinations, normalizedDestinations)
        }

        // Link text still normalizes while nested-paren link destination remains verbatim.
        val mixedLink = "[**已经完成。**Kite](https://a.test/(v)/**中文。**x)"
        val mixedNormalized = normalizeCjkStrong(mixedLink)
        assertEquals("[**已经完成。** Kite](https://a.test/(v)/**中文。**x)", mixedNormalized)
        assertEquals(
            listOf("https://a.test/(v)/**中文。**x"),
            collectLinkDestinations(parser.parse(mixedNormalized)),
        )

        // Prose immediately following a link reference definition still normalizes, while the ref def stays verbatim.
        val refThenProse = "[r]: https://a.test/**中文。**x\n**已经完成。**Kite"
        assertEquals(
            "[r]: https://a.test/**中文。**x\n**已经完成。** Kite",
            normalizeCjkStrong(refThenProse),
        )
    }

    @Test fun b1AutolinksInlineCodeHtmlBlocksAndTableBoundariesDoNotLeakOrCorrupt() {
        // Plain '<' comparison is not an autolink and must not suppress CJK normalization.
        assertEquals("a < b **已经完成。** Kite > c", normalizeCjkStrong("a < b **已经完成。**Kite > c"))

        // Backslash inside inline code span is literal (not an escape), so subsequent code spans stay protected.
        assertEquals(
            "`a\\` text `**中文。**x` **已经完成。** Kite",
            normalizeCjkStrong("`a\\` text `**中文。**x` **已经完成。**Kite"),
        )

        // Unmatched backtick in prose is literal, not an open code span.
        assertEquals("foo ` **已经完成。** Kite", normalizeCjkStrong("foo ` **已经完成。**Kite"))

        // Type 6 HTML blocks and inline HTML tag attributes stay verbatim.
        val htmlBlock = "<div>\n**中文。**x\n</div>"
        assertEquals(htmlBlock, normalizeCjkStrong(htmlBlock))
        val inlineHtml = "<a href=\"https://a.test/**中文。**x\">**已经完成。**Kite</a>"
        assertEquals("<a href=\"https://a.test/**中文。**x\">**已经完成。** Kite</a>", normalizeCjkStrong(inlineHtml))

        // Table cells isolate links, unmatched backticks, and unclosed emphasis cleanly.
        val table = "| [x](https://a.test/(v)/**中文。**x) | `unclosed | **已经完成。**Kite |\n| --- | --- | --- |"
        val normalizedTable = normalizeCjkStrong(table)
        assertEquals(
            "| [x](https://a.test/(v)/**中文。**x) | `unclosed | **已经完成。** Kite |\n| --- | --- | --- |",
            normalizedTable,
        )
        assertEquals(
            listOf("https://a.test/(v)/**中文。**x"),
            collectLinkDestinations(parser.parse(normalizedTable)),
        )
    }
}
