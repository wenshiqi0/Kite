package io.github.wenshiqi0.kite.ui

import org.junit.Assert.*
import org.junit.Test

class MarkdownNormalizationTest {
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
}
