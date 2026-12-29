package io.github.wenshiqi0.kite.ui

import org.commonmark.ext.gfm.strikethrough.StrikethroughExtension
import org.commonmark.ext.gfm.tables.TablesExtension
import org.commonmark.node.Code
import org.commonmark.node.FencedCodeBlock
import org.commonmark.node.HardLineBreak
import org.commonmark.node.HtmlInline
import org.commonmark.node.IndentedCodeBlock
import org.commonmark.node.Node
import org.commonmark.node.SoftLineBreak
import org.commonmark.node.StrongEmphasis
import org.commonmark.node.Text
import org.commonmark.parser.Parser

/** Result of deterministic top-level Markdown splitting for incremental parsing. */
data class MarkdownSplit(
    val stableBlocks: List<IntRange>,
    val stablePrefix: String,
    val openTail: String,
    val requiresFullDocumentParse: Boolean,
)

/**
 * Splits [source] into frozen top-level blocks (`stableBlocks`, covered by `stablePrefix`)
 * and a trailing mutable suffix (`openTail`).
 *
 * Invariants:
 * - Every range in [MarkdownSplit.stableBlocks] is a valid UTF-16 [IntRange] into [source]
 *   aligned to line boundaries (never splitting surrogate pairs or CRLF sequences).
 * - `stablePrefix + openTail == source`.
 */
fun splitMarkdown(source: String, streaming: Boolean): MarkdownSplit {
    if (source.isEmpty()) {
        return MarkdownSplit(
            stableBlocks = emptyList(),
            stablePrefix = "",
            openTail = "",
            requiresFullDocumentParse = false,
        )
    }

    val scanned = scanMarkdownStructure(source)
    val lines = scanned.lines
    val rawBlocks = scanned.rawBlocks

    if (rawBlocks.isEmpty()) {
        return MarkdownSplit(
            stableBlocks = emptyList(),
            stablePrefix = if (streaming) "" else source,
            openTail = if (streaming) source else "",
            requiresFullDocumentParse = scanned.requiresFullDocumentParse,
        )
    }

    val stableCount = if (!streaming) {
        rawBlocks.size
    } else {
        val last = rawBlocks.last()
        if (last.explicitlyClosed) {
            rawBlocks.size
        } else {
            var candidate = rawBlocks.size - 1
            if (candidate > 0) {
                val previous = rawBlocks[candidate - 1]
                val adjacentWithoutBlank = previous.endLineIndex + 1 == last.startLineIndex
                val lastOpenerIncomplete = !lines[last.startLineIndex].hasNewline
                if (adjacentWithoutBlank && lastOpenerIncomplete && previous.canAbsorbAdjacentLine) {
                    candidate -= 1
                }
            }
            candidate
        }
    }

    val stableBlocks = ArrayList<IntRange>(stableCount)
    for (i in 0 until stableCount) {
        val raw = rawBlocks[i]
        val start = lines[raw.startLineIndex].start
        val endLine = lines[raw.endLineIndex]
        // An empty trailing line inside an unclosed fenced code block or raw HTML block
        // contributes a semantic newline; slicing at contentEnd would silently drop it.
        val endExclusive = if (endLine.contentEnd == endLine.start && endLine.hasNewline) {
            endLine.end
        } else {
            endLine.contentEnd
        }
        if (endExclusive > start) {
            stableBlocks.add(start until endExclusive)
        }
    }

    val stablePrefix: String
    val openTail: String
    when (stableCount) {
        0 -> {
            stablePrefix = ""
            openTail = source
        }
        rawBlocks.size -> {
            stablePrefix = source
            openTail = ""
        }
        else -> {
            val splitIndex = lines[rawBlocks[stableCount].startLineIndex].start
            stablePrefix = source.substring(0, splitIndex)
            openTail = source.substring(splitIndex)
        }
    }

    return MarkdownSplit(
        stableBlocks = stableBlocks,
        stablePrefix = stablePrefix,
        openTail = openTail,
        requiresFullDocumentParse = scanned.requiresFullDocumentParse,
    )
}

/**
 * Stabilizes an open (non-newline-terminated) trailing streaming line so tentative Markdown
 * block syntax (`------`, `***`, `___`, setext `---`/`===`, unconfirmed `#`..`######` / trailing `###`,
 * empty list markers, unconfirmed fence openers/closers, unconfirmed GFM table delimiters, and
 * unconfirmed link reference definitions) renders as plain text until newline-terminated or
 * finalized — preventing sudden multi-character visible jumps when temporary syntax fails (§5.7 B-1).
 */
internal fun stabilizeStreamingOpenLine(
    source: String,
    protectUnconfirmedRefDef: Boolean = true,
): String {
    if (source.isEmpty()) return source
    val lastChar = source[source.length - 1]
    if (lastChar == '\n' || lastChar == '\r') return source

    val scanned = scanMarkdownStructure(source)
    if (scanned.lines.isEmpty()) return source
    val lastIdx = scanned.lines.lastIndex
    val lastLine = scanned.lines[lastIdx]
    val lastInfo = scanned.lineInfos[lastIdx]

    fun insertAt(index: Int, inserted: String): String = buildString(source.length + inserted.length) {
        append(source, 0, index)
        append(inserted)
        append(source, index, source.length)
    }

    // 1. Unconfirmed closing fence inside an open fenced code block (` ```\ncode\n``` ` -> ` ```\ncode\n```x `):
    //    temporarily widen the opening fence to `closingLen + 1` so CommonMark keeps the trailing line as code.
    if (scanned.trailingFenceClosedOnLastLine) {
        val openIdx = scanned.trailingFenceOpenerMarkerIndex
        val extra = scanned.trailingFenceClosingLength + 1 - scanned.trailingFenceOpenerLength
        if (openIdx >= 0 && extra > 0) {
            return insertAt(openIdx, scanned.trailingFenceMarker.toString().repeat(extra))
        }
    }

    return when (lastInfo.kind) {
        // 2 & 3. Thematic break (`---`, `***`, `___`, `- - -`) and Setext underline (`Title\n---`, `Title\n===`).
        MarkdownLineKind.THEMATIC_BREAK,
        MarkdownLineKind.SETEXT_HEADING,
        -> insertAt(lastInfo.contentStart, "\\")

        // 4. ATX heading: (a) hashes-only opener without content (`#`..`######` -> `#x`/`#######`),
        //    or (b) trailing closing `#` sequence (`# Title ###` -> `# Title ###x`).
        MarkdownLineKind.ATX_HEADING -> {
            val start = lastInfo.contentStart
            val end = lastLine.contentEnd
            var hashEnd = start
            while (hashEnd < end && source[hashEnd] == '#') hashEnd++
            var afterWs = hashEnd
            while (afterWs < end && (source[afterWs] == ' ' || source[afterWs] == '\t')) afterWs++
            if (afterWs == end) {
                insertAt(start, "\\")
            } else {
                var trimEnd = end
                while (trimEnd > hashEnd && (source[trimEnd - 1] == ' ' || source[trimEnd - 1] == '\t')) trimEnd--
                var closeHashStart = trimEnd
                while (closeHashStart > hashEnd && source[closeHashStart - 1] == '#') closeHashStart--
                if (closeHashStart < trimEnd &&
                    closeHashStart > hashEnd &&
                    (source[closeHashStart - 1] == ' ' || source[closeHashStart - 1] == '\t')
                ) {
                    insertAt(closeHashStart, "\\")
                } else {
                    source
                }
            }
        }

        // 5. Unconfirmed fence opener (` ``` `, `~~~`, ```` ```foo ```` before `\n`, which would jump on ```` ```foo` ````).
        MarkdownLineKind.FENCED_CODE -> {
            if (scanned.trailingFenceOpenerLineIndex == lastIdx) {
                insertAt(lastInfo.contentStart, "\\")
            } else {
                source
            }
        }

        // 6. Unconfirmed GFM table delimiter row (`| a | b |\n| --- | ---` before `\n` -> `| --- | ---x`).
        MarkdownLineKind.TABLE -> {
            if (scanned.trailingTableDelimiterLineIndex == lastIdx) {
                var dashPos = -1
                for (i in lastInfo.contentStart until lastLine.contentEnd) {
                    if (source[i] == '-') {
                        dashPos = i
                        break
                    }
                }
                if (dashPos >= 0) insertAt(dashPos, "\\") else source
            } else {
                source
            }
        }

        // 7. Empty list marker opened on the last line (`-`, `*`, `+`, `1.`, `123)`, `- - `).
        MarkdownLineKind.BLANK -> {
            val markerIdx = scanned.trailingEmptyListMarkerPunctIndex
            if (markerIdx >= 0) insertAt(markerIdx, "\\") else source
        }

        // 8. Unconfirmed link reference definition (`[id]: https://...` without `\n`) while actively streaming
        //    in MarkdownMessage (protects against subsequent `... oops` failing the ref def and jumping +N chars).
        MarkdownLineKind.PARAGRAPH -> {
            val openRange = scanned.trailingOpenParagraphLines
            if (protectUnconfirmedRefDef && openRange != null && openRange.last == lastIdx) {
                var cur = openRange.first
                var refDefStartLine = -1
                while (cur <= lastIdx) {
                    val defEnd = matchLinkReferenceDefinitionEndLine(
                        source = source,
                        lines = scanned.lines,
                        lineInfos = scanned.lineInfos,
                        startLineIdx = cur,
                        endLineIdx = lastIdx,
                    ) ?: break
                    if (defEnd == lastIdx) {
                        refDefStartLine = cur
                        break
                    }
                    cur = defEnd + 1
                }
                if (refDefStartLine >= 0) {
                    val bracketPos = scanned.lineInfos[refDefStartLine].contentStart
                    if (bracketPos in source.indices && source[bracketPos] == '[') {
                        return insertAt(bracketPos, "\\")
                    }
                }
            }
            source
        }

        else -> source
    }
}

/**
 * Combined active-streaming tail stabilizer (§5.7 B-1 + M3):
 * neutralizes unstable open-line block syntax first, then stabilizes unclosed inline `**` strong.
 */
internal fun stabilizeStreamingTail(
    normalized: String,
    streaming: Boolean,
    protectUnconfirmedRefDef: Boolean = false,
): String {
    if (!streaming || normalized.isEmpty()) return normalized
    val openLineSafe = stabilizeStreamingOpenLine(normalized, protectUnconfirmedRefDef)
    return stabilizeStreamingStrong(openLineSafe, streaming = true)
}

/**
 * Stabilizes an unclosed `**` strong emphasis opener strictly within the active last open
 * paragraph while streaming, without modifying code blocks, escapes, link targets, or
 * historical paragraphs.
 */
internal fun stabilizeStreamingStrong(normalized: String, streaming: Boolean): String {
    if (!streaming || normalized.length < 3 || !normalized.contains("**")) return normalized

    val lastChar = normalized[normalized.length - 1]
    if (lastChar.isCommonMarkWhitespace() || lastChar == '*') return normalized

    // Trailing odd number of backslashes would escape the first synthetic '*'.
    var trailingBackslashes = 0
    var backIdx = normalized.length - 1
    while (backIdx >= 0 && normalized[backIdx] == '\\') {
        trailingBackslashes++
        backIdx--
    }
    if ((trailingBackslashes and 1) == 1) return normalized

    val scanned = scanMarkdownStructure(normalized)
    val openParagraphRange = scanned.trailingOpenParagraphLines ?: return normalized
    val paragraphText = buildString {
        for (lineIdx in openParagraphRange) {
            if (isNotEmpty()) append('\n')
            val line = scanned.lines[lineIdx]
            val info = scanned.lineInfos[lineIdx]
            if (info.contentStart < line.contentEnd) {
                append(normalized, info.contentStart, line.contentEnd)
            }
        }
    }
    if (!hasStabilizableUnclosedStrong(paragraphText)) return normalized
    val verifyTarget = if (scanned.requiresFullDocumentParse && paragraphText.contains(']')) {
        if (normalized.length > MAX_FULL_DOC_STRONG_VERIFY_CHARS) return normalized
        normalized
    } else {
        paragraphText
    }
    if (!verifiesStrongStabilizationWithCommonMark(verifyTarget)) return normalized
    return "$normalized**"
}

private const val MAX_FULL_DOC_STRONG_VERIFY_CHARS = 32_768

private val streamingStrongVerifyParser: Parser = Parser.builder()
    .extensions(listOf(TablesExtension.create(), StrikethroughExtension.create()))
    .build()

private data class AstStrongMetrics(
    val strongCount: Int,
    val visibleChars: Int,
)

private fun verifiesStrongStabilizationWithCommonMark(candidate: String): Boolean {
    val before = measureStrongAndVisibleChars(streamingStrongVerifyParser.parse(candidate))
    val after = measureStrongAndVisibleChars(streamingStrongVerifyParser.parse("$candidate**"))
    return after.strongCount > before.strongCount && (before.visibleChars - after.visibleChars) == 2
}

private fun measureStrongAndVisibleChars(root: Node): AstStrongMetrics {
    var strongCount = 0
    var visibleChars = 0
    fun walk(node: Node?) {
        var current = node
        while (current != null) {
            when (current) {
                is StrongEmphasis -> strongCount++
                is Text -> visibleChars += current.literal.length
                is Code -> visibleChars += current.literal.length
                is HtmlInline -> visibleChars += current.literal.length
                is FencedCodeBlock -> visibleChars += current.literal.length
                is IndentedCodeBlock -> visibleChars += current.literal.length
                is SoftLineBreak, is HardLineBreak -> visibleChars += 1
            }
            walk(current.firstChild)
            current = current.next
        }
    }
    walk(root)
    return AstStrongMetrics(strongCount = strongCount, visibleChars = visibleChars)
}

private fun hasStabilizableUnclosedStrong(paragraph: String): Boolean {
    if (paragraph.length < 3 || !paragraph.contains("**")) return false

    var i = 0
    val len = paragraph.length
    val strongOpeners = ArrayList<Int>(4)
    val bracketStack = ArrayList<Int>(4)

    fun popBracketScope() {
        if (bracketStack.isNotEmpty()) {
            val savedDepth = bracketStack.removeAt(bracketStack.lastIndex)
            while (strongOpeners.size > savedDepth) {
                strongOpeners.removeAt(strongOpeners.lastIndex)
            }
        }
    }

    while (i < len) {
        val c = paragraph[i]
        if (c == '\\') {
            if (i + 1 < len && paragraph[i + 1].isAsciiPunctuation()) {
                i += 2
            } else {
                i += 1
            }
            continue
        }
        if (c == '`') {
            var end = i
            while (end < len && paragraph[end] == '`') end++
            val ticks = end - i
            val closeStart = findMatchingBacktickRun(paragraph, end, len, ticks)
            if (closeStart < 0) {
                // Inside a potentially unclosed inline code span while streaming.
                return false
            }
            i = closeStart + ticks
            continue
        }
        if (c == '!' && i + 1 < len && paragraph[i + 1] == '[') {
            bracketStack.add(strongOpeners.size)
            i += 2
            continue
        }
        if (c == '[') {
            bracketStack.add(strongOpeners.size)
            i++
            continue
        }
        if (c == ']') {
            if (i + 1 < len && paragraph[i + 1] == '(') {
                val closeParen = scanInlineLinkTail(paragraph, i + 1, len)
                if (closeParen < 0) {
                    // Inside an incomplete link destination while streaming.
                    return false
                }
                popBracketScope()
                i = closeParen + 1
                continue
            }
            if (i + 1 < len && paragraph[i + 1] == '[') {
                val closeBracket = scanReferenceLinkLabelEnd(paragraph, i + 1, len)
                if (closeBracket < 0) {
                    if (bracketStack.isNotEmpty()) return false
                    i++
                    continue
                }
                popBracketScope()
                i = closeBracket + 1
                continue
            }
            if (bracketStack.isNotEmpty()) {
                bracketStack.removeAt(bracketStack.lastIndex)
            }
            i++
            continue
        }
        if (c == '<') {
            val closeAngle = scanAutolinkOrRawHtmlEnd(paragraph, i, len)
            if (closeAngle >= 0) {
                i = closeAngle + 1
                continue
            }
            // Incomplete autolink/URI at EOF without whitespace: do not rewrite.
            if (i + 1 < len && paragraph[i + 1].isAsciiLetter() && isUnbrokenAutolinkTail(paragraph, i + 1)) {
                return false
            }
            i++
            continue
        }
        if (c == '*') {
            var end = i
            while (end < len && paragraph[end] == '*') end++
            val runLen = end - i
            if (runLen == 2) {
                val before = if (i > 0) paragraph[i - 1] else null
                val after = if (end < len) paragraph[end] else null
                val beforeWs = before == null || before.isCommonMarkWhitespace()
                val afterWs = after == null || after.isCommonMarkWhitespace()
                val beforePunct = before != null && before.isCommonMarkPunctuation()
                val afterPunct = after != null && after.isCommonMarkPunctuation()
                val leftFlanking = !afterWs && (!afterPunct || beforeWs || beforePunct)
                val rightFlanking = !beforeWs && (!beforePunct || afterWs || afterPunct)

                if (strongOpeners.isNotEmpty() && rightFlanking && strongOpeners.last() < i) {
                    strongOpeners.removeAt(strongOpeners.lastIndex)
                } else if (leftFlanking && !rightFlanking) {
                    strongOpeners.add(end)
                }
            }
            i = end
            continue
        }
        i++
    }

    return strongOpeners.isNotEmpty() && strongOpeners.last() in 0 until len
}

internal fun findMatchingBacktickRun(
    text: String,
    from: Int,
    limit: Int,
    ticks: Int,
    stopAtUnescapedPipe: Boolean = false,
): Int {
    var i = from
    while (i < limit) {
        val c = text[i]
        if (stopAtUnescapedPipe && c == '|') {
            // In GFM tables, cell splitting runs before inline parsing and honors `\|`.
            if (!isEscapedChar(text, i, from)) return -1
        }
        if (c == '`') {
            var end = i
            while (end < limit && text[end] == '`') end++
            if (end - i == ticks) return i
            i = end
        } else {
            i++
        }
    }
    return -1
}

/**
 * Scans a CommonMark inline link tail `(...)` starting at `text[openParenIndex] == '('`.
 * Supports angle-bracket destinations `<...>`, backslash-escaped punctuation `\)`, balanced
 * nested parentheses inside bare destinations, and optional quoted/parenthesized titles.
 * Returns the index of the closing `)` strictly before [limit], or `-1` if invalid/unclosed.
 */
internal fun scanInlineLinkTail(
    text: String,
    openParenIndex: Int,
    limit: Int,
    stopAtUnescapedPipe: Boolean = false,
): Int {
    if (openParenIndex >= limit || text[openParenIndex] != '(') return -1
    var i = skipOptionalLinkWhitespace(text, openParenIndex + 1, limit)
    if (i >= limit) return -1
    if (text[i] == ')') return i

    // Optional link destination
    if (text[i] == '<') {
        i++
        var closed = false
        while (i < limit) {
            val c = text[i]
            when {
                c == '>' -> {
                    i++
                    closed = true
                    break
                }
                c == '<' || c == '\n' || c == '\r' -> return -1
                stopAtUnescapedPipe && c == '|' -> return -1
                c == '\\' && i + 1 < limit && text[i + 1].isAsciiPunctuation() -> i += 2
                else -> i++
            }
        }
        if (!closed) return -1
    } else {
        val destStart = i
        var parens = 0
        while (i < limit) {
            val c = text[i]
            when {
                c <= ' ' || c == '\u007F' -> break
                stopAtUnescapedPipe && c == '|' -> return -1
                c == '\\' && i + 1 < limit && text[i + 1].isAsciiPunctuation() -> i += 2
                c == '(' -> {
                    parens++
                    if (parens > 32) return -1
                    i++
                }
                c == ')' -> {
                    if (parens == 0) break
                    parens--
                    i++
                }
                else -> i++
            }
        }
        if (parens != 0 || i == destStart) return -1
    }

    val wsStart = i
    i = skipOptionalLinkWhitespace(text, i, limit)
    if (i >= limit) return -1
    if (text[i] == ')') return i

    // Optional link title must be separated from the destination by whitespace.
    if (i == wsStart) return -1
    val openQuote = text[i]
    val closeQuote = when (openQuote) {
        '"' -> '"'
        '\'' -> '\''
        '(' -> ')'
        else -> return -1
    }
    i++
    var titleClosed = false
    while (i < limit) {
        val c = text[i]
        when {
            stopAtUnescapedPipe && c == '|' -> return -1
            c == '\\' && i + 1 < limit && text[i + 1].isAsciiPunctuation() -> i += 2
            c == closeQuote -> {
                i++
                titleClosed = true
                break
            }
            openQuote == '(' && c == '(' -> return -1
            else -> i++
        }
    }
    if (!titleClosed) return -1

    i = skipOptionalLinkWhitespace(text, i, limit)
    return if (i < limit && text[i] == ')') i else -1
}

private fun skipOptionalLinkWhitespace(text: String, from: Int, limit: Int): Int {
    var i = from
    var sawLineBreak = false
    while (i < limit) {
        when (text[i]) {
            ' ', '\t' -> i++
            '\n' -> {
                if (sawLineBreak) break
                sawLineBreak = true
                i++
            }
            '\r' -> {
                if (sawLineBreak) break
                sawLineBreak = true
                i++
                if (i < limit && text[i] == '\n') i++
            }
            else -> break
        }
    }
    return i
}

/**
 * Scans a reference link label `[...]` (including collapsed `[]`) starting at `text[openBracketIndex] == '['`.
 * Returns the index of the closing `]`, or `-1` if invalid/unclosed.
 */
internal fun scanReferenceLinkLabelEnd(
    text: String,
    openBracketIndex: Int,
    limit: Int,
    stopAtUnescapedPipe: Boolean = false,
): Int {
    if (openBracketIndex >= limit || text[openBracketIndex] != '[') return -1
    var i = openBracketIndex + 1
    if (i < limit && text[i] == ']') return i // collapsed reference `[]`
    var chars = 0
    var hasNonSpace = false
    while (i < limit && chars <= 999) {
        val c = text[i]
        when {
            stopAtUnescapedPipe && c == '|' -> return -1
            c == '\\' && i + 1 < limit && text[i + 1].isAsciiPunctuation() -> {
                hasNonSpace = true
                chars += 2
                i += 2
            }
            c == '[' -> return -1
            c == ']' -> return if (hasNonSpace) i else -1
            else -> {
                if (!c.isCommonMarkWhitespace()) hasNonSpace = true
                chars++
                i++
            }
        }
    }
    return -1
}

/**
 * Scans a CommonMark autolink (`<scheme:...>` / `<email@host>`) or inline raw HTML construct
 * (`<tag ...>`, `</tag>`, `<!--...-->`, `<?...?>`, `<!A...>`, `<![CDATA[...]]>`) starting at
 * `text[openAngleIndex] == '<'`. Returns the index of the closing `>`, or `-1` if neither.
 */
internal fun scanAutolinkOrRawHtmlEnd(
    text: String,
    openAngleIndex: Int,
    limit: Int,
    stopAtUnescapedPipe: Boolean = false,
): Int {
    if (openAngleIndex + 2 >= limit || text[openAngleIndex] != '<') return -1
    val next = text[openAngleIndex + 1]

    // HTML comment <!-- ... -->
    if (startsWithLiteral(text, openAngleIndex, limit, "<!--")) {
        var i = openAngleIndex + 4
        if (i < limit && (text[i] == '>' || (text[i] == '-' && i + 1 < limit && text[i + 1] == '>'))) {
            return -1
        }
        while (i + 2 < limit) {
            if (stopAtUnescapedPipe && text[i] == '|' && !isEscapedChar(text, i, openAngleIndex)) return -1
            if (text[i] == '-' && text[i + 1] == '-') {
                return if (text[i + 2] == '>') i + 2 else -1
            }
            i++
        }
        return -1
    }
    // Processing instruction <? ... ?>
    if (next == '?') {
        var i = openAngleIndex + 2
        while (i + 1 < limit) {
            if (stopAtUnescapedPipe && text[i] == '|' && !isEscapedChar(text, i, openAngleIndex)) return -1
            if (text[i] == '?' && text[i + 1] == '>') return i + 1
            i++
        }
        return -1
    }
    // CDATA <![CDATA[ ... ]]>
    if (startsWithLiteral(text, openAngleIndex, limit, "<![CDATA[")) {
        var i = openAngleIndex + 9
        while (i + 2 < limit) {
            if (stopAtUnescapedPipe && text[i] == '|' && !isEscapedChar(text, i, openAngleIndex)) return -1
            if (text[i] == ']' && text[i + 1] == ']' && text[i + 2] == '>') return i + 2
            i++
        }
        return -1
    }
    // Declaration <![A-Z]+ ws ... >
    if (next == '!' && openAngleIndex + 3 < limit && text[openAngleIndex + 2] in 'A'..'Z') {
        var i = openAngleIndex + 3
        while (i < limit && text[i] in 'A'..'Z') i++
        if (i < limit && text[i].isHtmlWhitespace()) {
            while (i < limit) {
                val c = text[i]
                if (stopAtUnescapedPipe && c == '|' && !isEscapedChar(text, i, openAngleIndex)) return -1
                if (c == '>') return i
                i++
            }
        }
        return -1
    }
    // Closing HTML tag </tag>
    if (next == '/') {
        return scanClosingHtmlTagEnd(text, openAngleIndex, limit, stopAtUnescapedPipe)
    }
    // URI autolink <scheme:...>
    scanUriAutolinkEnd(text, openAngleIndex, limit, stopAtUnescapedPipe)?.let { return it }
    // Email autolink <local@domain>
    scanEmailAutolinkEnd(text, openAngleIndex, limit, stopAtUnescapedPipe)?.let { return it }
    // Opening HTML tag <tag ...>
    return scanOpeningHtmlTagEnd(text, openAngleIndex, limit, stopAtUnescapedPipe)
}

private fun scanUriAutolinkEnd(
    text: String,
    openAngleIndex: Int,
    limit: Int,
    stopAtUnescapedPipe: Boolean,
): Int? {
    var i = openAngleIndex + 1
    if (i >= limit || !text[i].isAsciiLetter()) return null
    val schemeStart = i
    i++
    while (i < limit && i - schemeStart < 32) {
        val c = text[i]
        if (c.isAsciiLetter() || c in '0'..'9' || c == '+' || c == '.' || c == '-') {
            i++
        } else {
            break
        }
    }
    val schemeLen = i - schemeStart
    if (schemeLen !in 2..32 || i >= limit || text[i] != ':') return null
    i++ // consume ':'
    while (i < limit) {
        val c = text[i]
        when {
            c == '>' -> return i
            c <= ' ' || c == '\u007F' || c == '<' -> return null
            stopAtUnescapedPipe && c == '|' && !isEscapedChar(text, i, openAngleIndex) -> return null
            else -> i++
        }
    }
    return null
}

private fun scanEmailAutolinkEnd(
    text: String,
    openAngleIndex: Int,
    limit: Int,
    stopAtUnescapedPipe: Boolean,
): Int? {
    var i = openAngleIndex + 1
    val localStart = i
    while (i < limit) {
        val c = text[i]
        if (stopAtUnescapedPipe && c == '|' && !isEscapedChar(text, i, openAngleIndex)) return null
        if (c.isAsciiLetter() || c in '0'..'9' || c in ".!#$%&'*+/=?^_`{|}~-") {
            i++
        } else {
            break
        }
    }
    if (i == localStart || i >= limit || text[i] != '@') return null
    i++ // consume '@'
    var labelLen = 0
    var lastChar = '\u0000'
    while (i < limit) {
        val c = text[i]
        when {
            c == '>' -> return if (labelLen in 1..63 && lastChar != '-') i else null
            c == '.' -> {
                if (labelLen !in 1..63 || lastChar == '-') return null
                labelLen = 0
                lastChar = '.'
                i++
            }
            c.isAsciiLetter() || c in '0'..'9' -> {
                labelLen++
                if (labelLen > 63) return null
                lastChar = c
                i++
            }
            c == '-' -> {
                if (labelLen == 0) return null
                labelLen++
                if (labelLen > 63) return null
                lastChar = c
                i++
            }
            else -> return null
        }
    }
    return null
}

private fun scanClosingHtmlTagEnd(
    text: String,
    openAngleIndex: Int,
    limit: Int,
    stopAtUnescapedPipe: Boolean,
): Int {
    var i = openAngleIndex + 2
    if (i >= limit || !text[i].isAsciiLetter()) return -1
    i++
    while (i < limit && (text[i].isAsciiLetter() || text[i] in '0'..'9' || text[i] == '-')) i++
    while (i < limit && text[i].isHtmlWhitespace()) i++
    if (stopAtUnescapedPipe && i < limit && text[i] == '|') return -1
    return if (i < limit && text[i] == '>') i else -1
}

private fun scanOpeningHtmlTagEnd(
    text: String,
    openAngleIndex: Int,
    limit: Int,
    stopAtUnescapedPipe: Boolean,
): Int {
    var i = openAngleIndex + 1
    if (i >= limit || !text[i].isAsciiLetter()) return -1
    i++
    while (i < limit && (text[i].isAsciiLetter() || text[i] in '0'..'9' || text[i] == '-')) i++

    while (i < limit) {
        val wsStart = i
        while (i < limit && text[i].isHtmlWhitespace()) i++
        if (i >= limit) return -1
        if (text[i] == '>') return i
        if (text[i] == '/' && i + 1 < limit && text[i + 1] == '>') return i + 1
        if (i == wsStart) return -1

        // Attribute name: [A-Za-z_:][A-Za-z0-9:._-]*
        val nameFirst = text[i]
        if (!nameFirst.isAsciiLetter() && nameFirst != '_' && nameFirst != ':') return -1
        i++
        while (i < limit) {
            val c = text[i]
            if (c.isAsciiLetter() || c in '0'..'9' || c == '_' || c == '.' || c == ':' || c == '-') {
                i++
            } else {
                break
            }
        }
        val afterName = i
        while (i < limit && text[i].isHtmlWhitespace()) i++
        if (i < limit && text[i] == '=') {
            i++
            while (i < limit && text[i].isHtmlWhitespace()) i++
            if (i >= limit) return -1
            when (val q = text[i]) {
                '\'', '"' -> {
                    i++
                    var closed = false
                    while (i < limit) {
                        val c = text[i]
                        if (stopAtUnescapedPipe && c == '|' && !isEscapedChar(text, i, openAngleIndex)) return -1
                        if (c == q) {
                            i++
                            closed = true
                            break
                        }
                        i++
                    }
                    if (!closed) return -1
                }
                else -> {
                    val valStart = i
                    while (i < limit) {
                        val c = text[i]
                        if (stopAtUnescapedPipe && c == '|' && !isEscapedChar(text, i, openAngleIndex)) return -1
                        if (c <= ' ' || c == '\u007F' || c == '"' || c == '\'' || c == '=' || c == '<' || c == '>' || c == '`') {
                            break
                        }
                        i++
                    }
                    if (i == valStart) return -1
                }
            }
        } else {
            i = afterName
        }
    }
    return -1
}

private fun isUnbrokenAutolinkTail(text: String, from: Int): Boolean {
    var i = from
    val len = text.length
    while (i < len) {
        val c = text[i]
        if (c.isCommonMarkWhitespace() || c == '<' || c == '>') return false
        i++
    }
    return true
}

// --- Shared CommonMark Container / Fence / Leaf Line Scanner ----------------

internal enum class MarkdownLineKind {
    BLANK,
    FENCED_CODE,
    INDENTED_CODE,
    HTML_BLOCK,
    ATX_HEADING,
    SETEXT_HEADING,
    THEMATIC_BREAK,
    TABLE,
    PARAGRAPH,
}

internal data class MarkdownLineRecord(
    val start: Int,
    val contentEnd: Int,
    val end: Int,
    val hasNewline: Boolean,
)

internal data class MarkdownLineInfo(
    val kind: MarkdownLineKind,
    val contentStart: Int,
    val resetsInlineState: Boolean,
    val relativeIndent: Int = 0,
)

internal enum class TopBlockKind {
    HEADING,
    FENCED_CODE,
    INDENTED_CODE,
    HTML_BLOCK,
    TABLE,
    LIST,
    BLOCK_QUOTE,
    THEMATIC_BREAK,
    PARAGRAPH,
}

internal data class RawTopBlock(
    val startLineIndex: Int,
    val endLineIndex: Int,
    val kind: TopBlockKind,
    var explicitlyClosed: Boolean,
    val canContinueAcrossBlankLine: Boolean,
) {
    val canAbsorbAdjacentLine: Boolean
        get() = when (kind) {
            TopBlockKind.PARAGRAPH,
            TopBlockKind.LIST,
            TopBlockKind.BLOCK_QUOTE,
            TopBlockKind.TABLE,
            TopBlockKind.INDENTED_CODE,
            -> true
            TopBlockKind.HEADING,
            TopBlockKind.THEMATIC_BREAK,
            TopBlockKind.FENCED_CODE,
            TopBlockKind.HTML_BLOCK,
            -> false
        }
}

internal data class ScannedMarkdown(
    val lines: List<MarkdownLineRecord>,
    val lineInfos: List<MarkdownLineInfo>,
    val rawBlocks: List<RawTopBlock>,
    val requiresFullDocumentParse: Boolean,
    val trailingOpenParagraphLines: IntRange?,
    val trailingFenceOpenerLineIndex: Int = -1,
    val trailingFenceOpenerMarkerIndex: Int = -1,
    val trailingFenceMarker: Char = '`',
    val trailingFenceOpenerLength: Int = 0,
    val trailingFenceClosedOnLastLine: Boolean = false,
    val trailingFenceClosingLength: Int = 0,
    val trailingTableDelimiterLineIndex: Int = -1,
    val trailingEmptyListMarkerPunctIndex: Int = -1,
)

private sealed class ListStyle {
    data class Unordered(val marker: Char) : ListStyle()
    data class Ordered(val delimiter: Char) : ListStyle()
}

private sealed class OpenContainer {
    data object BlockQuote : OpenContainer()
    data class ListItem(
        val contentIndent: Int,
        val style: ListStyle,
        var emptyFirstLine: Boolean,
        var sawBlank: Boolean = false,
    ) : OpenContainer()
}

private enum class HtmlCloser {
    COMMENT,
    PROCESSING,
    DECLARATION,
    CDATA,
    RAW_TAG,
    BLANK_LINE_T6,
    BLANK_LINE_T7,
}

private sealed class ActiveLeaf {
    data class FencedCode(
        val marker: Char,
        val length: Int,
        val openLineIndex: Int,
        val openMarkerIndex: Int,
    ) : ActiveLeaf()
    data class HtmlBlock(val closer: HtmlCloser) : ActiveLeaf()
    data object IndentedCode : ActiveLeaf()
    data class Table(val delimiterLineIndex: Int) : ActiveLeaf()
    data class Paragraph(
        val startLineIndex: Int,
        val firstLineContentStart: Int,
        val firstLineContentEnd: Int,
        var lineCount: Int,
    ) : ActiveLeaf()
}

private data class ActiveTopBlock(
    val startLineIndex: Int,
    var lastContentLineIndex: Int,
    var kind: TopBlockKind,
    val listStyle: ListStyle?,
    val canContinueAcrossBlankLine: Boolean,
)

private data class LineCursor(
    val index: Int,
    val column: Int,
    val partialTabSpaces: Int,
)

private data class IndentPeek(
    val columns: Int,
    val contentIndex: Int,
    val contentColumn: Int,
    val isBlank: Boolean,
)

private data class ListMarkerMatch(
    val style: ListStyle,
    val startNumber: Int?,
    val contentIndent: Int,
    val contentCursor: LineCursor,
    val hasContent: Boolean,
    val markerPunctIndex: Int,
) {
    val canInterruptParagraph: Boolean
        get() = hasContent && (startNumber == null || startNumber == 1)
}

private data class FenceMatch(
    val marker: Char,
    val length: Int,
)

internal fun scanMarkdownStructure(source: String): ScannedMarkdown {
    val lines = scanLines(source)
    val lineInfos = ArrayList<MarkdownLineInfo>(lines.size)
    val rawBlocks = ArrayList<RawTopBlock>()
    val containers = ArrayList<OpenContainer>()
    var activeLeaf: ActiveLeaf? = null
    var topBlock: ActiveTopBlock? = null
    var requiresFullDocumentParse = false
    var openLabelDepth = -1
    var openLabelHasNonSpace = false
    var lastClosedFence: ActiveLeaf.FencedCode? = null
    var lastClosedFenceLineIndex = -1
    var lastClosedFenceLength = 0
    var lastLineFirstListMarkerPunctIndex = -1

    fun flushTopBlock(explicitlyClosed: Boolean, overrideEndLine: Int? = null) {
        val current = topBlock ?: return
        rawBlocks.add(
            RawTopBlock(
                startLineIndex = current.startLineIndex,
                endLineIndex = overrideEndLine ?: current.lastContentLineIndex,
                kind = current.kind,
                explicitlyClosed = explicitlyClosed,
                canContinueAcrossBlankLine = current.canContinueAcrossBlankLine,
            ),
        )
        topBlock = null
    }

    fun resetOpenLabel() {
        openLabelDepth = -1
        openLabelHasNonSpace = false
    }

    fun scanParagraphLineForReferenceDef(
        contentStart: Int,
        contentEnd: Int,
        relativeIndent: Int,
        containerDepth: Int,
        continuedSameParagraph: Boolean,
    ) {
        if (requiresFullDocumentParse) return

        if (continuedSameParagraph && openLabelDepth >= 0) {
            var i = contentStart
            var escaped = false
            var closed = false
            while (i < contentEnd) {
                val c = source[i]
                if (escaped) {
                    escaped = false
                    openLabelHasNonSpace = true
                } else if (c == '\\') {
                    escaped = true
                } else if (c == '[') {
                    closed = true
                    break
                } else if (c == ']') {
                    if (openLabelHasNonSpace && i + 1 < contentEnd && source[i + 1] == ':') {
                        requiresFullDocumentParse = true
                    }
                    closed = true
                    break
                } else if (!c.isCommonMarkWhitespace()) {
                    openLabelHasNonSpace = true
                }
                i++
            }
            if (escaped) openLabelHasNonSpace = true
            if (closed) resetOpenLabel()
            if (requiresFullDocumentParse) return
            if (openLabelDepth >= 0) return
        } else if (!continuedSameParagraph) {
            resetOpenLabel()
        }

        if (relativeIndent <= 3 && contentStart < contentEnd && source[contentStart] == '[') {
            var i = contentStart + 1
            var escaped = false
            var hasNonSpace = false
            while (i < contentEnd) {
                val c = source[i]
                if (escaped) {
                    escaped = false
                    hasNonSpace = true
                } else if (c == '\\') {
                    escaped = true
                } else if (c == '[') {
                    return
                } else if (c == ']') {
                    if (hasNonSpace && i + 1 < contentEnd && source[i + 1] == ':') {
                        requiresFullDocumentParse = true
                    }
                    return
                } else if (!c.isCommonMarkWhitespace()) {
                    hasNonSpace = true
                }
                i++
            }
            if (escaped) hasNonSpace = true
            openLabelDepth = containerDepth
            openLabelHasNonSpace = hasNonSpace
        }
    }

    for (lineIndex in lines.indices) {
        val line = lines[lineIndex]
        lastLineFirstListMarkerPunctIndex = -1
        var cursor = LineCursor(index = line.start, column = 0, partialTabSpaces = 0)
        var matchedContainers = 0

        for (cIdx in containers.indices) {
            val ws = peekIndent(source, cursor, line.contentEnd)
            when (val container = containers[cIdx]) {
                OpenContainer.BlockQuote -> {
                    if (!ws.isBlank && ws.columns <= 3 && source[ws.contentIndex] == '>') {
                        cursor = consumeBlockQuoteMarker(source, ws, line.contentEnd)
                        matchedContainers = cIdx + 1
                    } else {
                        break
                    }
                }
                is OpenContainer.ListItem -> {
                    if (ws.isBlank) {
                        if (container.emptyFirstLine) break
                        cursor = LineCursor(line.contentEnd, ws.contentColumn, 0)
                        container.sawBlank = true
                        matchedContainers = cIdx + 1
                    } else if (ws.columns >= container.contentIndent) {
                        cursor = advanceColumns(source, cursor, container.contentIndent, line.contentEnd)
                        container.emptyFirstLine = false
                        matchedContainers = cIdx + 1
                    } else {
                        break
                    }
                }
            }
        }

        var remainingWs = peekIndent(source, cursor, line.contentEnd)
        val allMatched = matchedContainers == containers.size

        // 1. Continue an active leaf when all enclosing containers matched.
        if (allMatched && activeLeaf != null) {
            when (val leaf = activeLeaf) {
                is ActiveLeaf.FencedCode -> {
                    if (!remainingWs.isBlank && remainingWs.columns <= 3 &&
                        isClosingFence(source, remainingWs.contentIndex, line.contentEnd, leaf.marker, leaf.length)
                    ) {
                        var closeEnd = remainingWs.contentIndex
                        while (closeEnd < line.contentEnd && source[closeEnd] == leaf.marker) closeEnd++
                        lastClosedFence = leaf
                        lastClosedFenceLineIndex = lineIndex
                        lastClosedFenceLength = closeEnd - remainingWs.contentIndex
                        lineInfos.add(MarkdownLineInfo(MarkdownLineKind.FENCED_CODE, remainingWs.contentIndex, true))
                        activeLeaf = null
                        topBlock?.lastContentLineIndex = lineIndex
                        if (containers.isEmpty()) {
                            flushTopBlock(explicitlyClosed = line.hasNewline, overrideEndLine = lineIndex)
                        }
                    } else {
                        lineInfos.add(MarkdownLineInfo(MarkdownLineKind.FENCED_CODE, cursor.index, true))
                        // Every line inside a fenced code block (including empty lines) is code content.
                        topBlock?.lastContentLineIndex = lineIndex
                    }
                    resetOpenLabel()
                    continue
                }
                is ActiveLeaf.HtmlBlock -> {
                    if (leaf.closer == HtmlCloser.BLANK_LINE_T6 || leaf.closer == HtmlCloser.BLANK_LINE_T7) {
                        if (remainingWs.isBlank) {
                            activeLeaf = null
                            if (containers.isEmpty()) {
                                flushTopBlock(explicitlyClosed = true)
                            }
                            lineInfos.add(MarkdownLineInfo(MarkdownLineKind.BLANK, line.contentEnd, true))
                            resetOpenLabel()
                            continue
                        }
                        lineInfos.add(MarkdownLineInfo(MarkdownLineKind.HTML_BLOCK, cursor.index, true))
                        topBlock?.lastContentLineIndex = lineIndex
                        resetOpenLabel()
                        continue
                    }
                    lineInfos.add(MarkdownLineInfo(MarkdownLineKind.HTML_BLOCK, cursor.index, true))
                    // Types 1-5 HTML blocks retain blank lines until their explicit closing marker or EOF.
                    topBlock?.lastContentLineIndex = lineIndex
                    if (matchesHtmlCloser(source, cursor.index, line.contentEnd, leaf.closer)) {
                        activeLeaf = null
                        if (containers.isEmpty()) {
                            flushTopBlock(explicitlyClosed = line.hasNewline, overrideEndLine = lineIndex)
                        }
                    }
                    resetOpenLabel()
                    continue
                }
                ActiveLeaf.IndentedCode -> {
                    if (remainingWs.isBlank) {
                        lineInfos.add(MarkdownLineInfo(MarkdownLineKind.INDENTED_CODE, line.contentEnd, true))
                        resetOpenLabel()
                        continue
                    } else if (remainingWs.columns >= 4) {
                        val codeCursor = advanceColumns(source, cursor, 4, line.contentEnd)
                        lineInfos.add(MarkdownLineInfo(MarkdownLineKind.INDENTED_CODE, codeCursor.index, true))
                        topBlock?.lastContentLineIndex = lineIndex
                        resetOpenLabel()
                        continue
                    } else {
                        activeLeaf = null
                        if (containers.isEmpty()) {
                            flushTopBlock(explicitlyClosed = true)
                        }
                    }
                }
                is ActiveLeaf.Table -> {
                    if (!remainingWs.isBlank && lineContainsPipe(source, cursor.index, line.contentEnd)) {
                        lineInfos.add(MarkdownLineInfo(MarkdownLineKind.TABLE, remainingWs.contentIndex, true))
                        topBlock?.lastContentLineIndex = lineIndex
                        resetOpenLabel()
                        continue
                    } else {
                        activeLeaf = null
                        if (containers.isEmpty()) {
                            flushTopBlock(explicitlyClosed = true)
                        }
                        if (remainingWs.isBlank) {
                            lineInfos.add(MarkdownLineInfo(MarkdownLineKind.BLANK, line.contentEnd, true))
                            resetOpenLabel()
                            continue
                        }
                    }
                }
                is ActiveLeaf.Paragraph -> {
                    if (remainingWs.isBlank) {
                        activeLeaf = null
                        if (containers.isEmpty()) {
                            flushTopBlock(explicitlyClosed = true)
                        }
                        lineInfos.add(MarkdownLineInfo(MarkdownLineKind.BLANK, line.contentEnd, true))
                        resetOpenLabel()
                        continue
                    } else if (remainingWs.columns <= 3 &&
                        isSetextUnderline(source, remainingWs.contentIndex, line.contentEnd)
                    ) {
                        activeLeaf = null
                        lineInfos.add(MarkdownLineInfo(MarkdownLineKind.SETEXT_HEADING, remainingWs.contentIndex, true))
                        topBlock?.let { tb ->
                            tb.lastContentLineIndex = lineIndex
                            if (containers.isEmpty()) {
                                tb.kind = TopBlockKind.HEADING
                                flushTopBlock(explicitlyClosed = false, overrideEndLine = lineIndex)
                            }
                        }
                        resetOpenLabel()
                        continue
                    } else if (leaf.lineCount == 1 && remainingWs.columns <= 3 &&
                        isTableUpgrade(source, leaf, remainingWs.contentIndex, line.contentEnd)
                    ) {
                        activeLeaf = ActiveLeaf.Table(delimiterLineIndex = lineIndex)
                        lineInfos.add(MarkdownLineInfo(MarkdownLineKind.TABLE, remainingWs.contentIndex, true))
                        topBlock?.let { tb ->
                            tb.lastContentLineIndex = lineIndex
                            if (containers.isEmpty()) {
                                tb.kind = TopBlockKind.TABLE
                            }
                        }
                        resetOpenLabel()
                        continue
                    } else if (remainingWs.columns <= 3 &&
                        startsBlockInterruptingParagraph(source, remainingWs, line.contentEnd)
                    ) {
                        activeLeaf = null
                        if (containers.isEmpty()) {
                            flushTopBlock(explicitlyClosed = true)
                        }
                    } else {
                        if (remainingWs.columns <= 3 &&
                            isAmbiguousHtmlVersionTag(source, remainingWs.contentIndex, line.contentEnd)
                        ) {
                            requiresFullDocumentParse = true
                        }
                        leaf.lineCount += 1
                        topBlock?.lastContentLineIndex = lineIndex
                        lineInfos.add(
                            MarkdownLineInfo(
                                kind = MarkdownLineKind.PARAGRAPH,
                                contentStart = remainingWs.contentIndex,
                                resetsInlineState = false,
                                relativeIndent = remainingWs.columns,
                            ),
                        )
                        scanParagraphLineForReferenceDef(
                            contentStart = remainingWs.contentIndex,
                            contentEnd = line.contentEnd,
                            relativeIndent = remainingWs.columns,
                            containerDepth = containers.size,
                            continuedSameParagraph = true,
                        )
                        continue
                    }
                }
            }
        } else if (!allMatched) {
            // 2. Some containers did not match: in commonmark-java 0.13, `matchedBlockParser`
            // is an outer container (never the inner ParagraphParser), so HTML Type 7 blocks
            // (open/close tags such as `<span>` or `</pre>`) and any list marker exit the
            // unmatched container instead of lazily continuing the inner paragraph.
            val canLazyContinue = activeLeaf is ActiveLeaf.Paragraph &&
                !remainingWs.isBlank &&
                !(remainingWs.columns <= 3 &&
                    startsBlockOnContainerExit(source, remainingWs, line.contentEnd))

            if (canLazyContinue) {
                if (remainingWs.columns <= 3 &&
                    isAmbiguousHtmlVersionTag(source, remainingWs.contentIndex, line.contentEnd)
                ) {
                    requiresFullDocumentParse = true
                }
                activeLeaf.lineCount += 1
                topBlock?.lastContentLineIndex = lineIndex
                lineInfos.add(
                    MarkdownLineInfo(
                        kind = MarkdownLineKind.PARAGRAPH,
                        contentStart = remainingWs.contentIndex,
                        resetsInlineState = false,
                        relativeIndent = remainingWs.columns,
                    ),
                )
                scanParagraphLineForReferenceDef(
                    contentStart = remainingWs.contentIndex,
                    contentEnd = line.contentEnd,
                    relativeIndent = remainingWs.columns,
                    containerDepth = containers.size,
                    continuedSameParagraph = true,
                )
                continue
            }

            // Close unmatched containers and active leaf.
            while (containers.size > matchedContainers) {
                containers.removeAt(containers.lastIndex)
            }
            activeLeaf = null
            resetOpenLabel()

            if (matchedContainers == 0 && topBlock != null) {
                val tb = topBlock!!
                val continuesSameTopList = tb.kind == TopBlockKind.LIST &&
                    !remainingWs.isBlank && remainingWs.columns <= 3 &&
                    !isThematicBreak(source, remainingWs.contentIndex, line.contentEnd) &&
                    parseListMarker(source, remainingWs, line.contentEnd)?.style == tb.listStyle
                if (!continuesSameTopList && !(tb.kind == TopBlockKind.LIST && remainingWs.isBlank)) {
                    flushTopBlock(explicitlyClosed = true)
                }
            }
        }

        // 3. Handle blank lines when no leaf absorbed them.
        if (remainingWs.isBlank) {
            if (containers.isEmpty() && topBlock == null && rawBlocks.isNotEmpty() &&
                !rawBlocks.last().canContinueAcrossBlankLine
            ) {
                rawBlocks.last().explicitlyClosed = true
            }
            lineInfos.add(MarkdownLineInfo(MarkdownLineKind.BLANK, line.contentEnd, true))
            resetOpenLabel()
            continue
        }

        // 4. Open new containers and/or leaf block on this line.
        if (containers.isEmpty()) {
            val tb = topBlock
            if (tb != null) {
                val continuesSameTopList = tb.kind == TopBlockKind.LIST &&
                    remainingWs.columns <= 3 &&
                    !isThematicBreak(source, remainingWs.contentIndex, line.contentEnd) &&
                    parseListMarker(source, remainingWs, line.contentEnd)?.style == tb.listStyle
                if (!continuesSameTopList) {
                    flushTopBlock(explicitlyClosed = true)
                }
            }
            if (topBlock == null && rawBlocks.isNotEmpty()) {
                rawBlocks.last().explicitlyClosed = true
            }
        }

        var recordedLine = false
        while (true) {
            remainingWs = peekIndent(source, cursor, line.contentEnd)
            if (remainingWs.isBlank) {
                lineInfos.add(MarkdownLineInfo(MarkdownLineKind.BLANK, line.contentEnd, true))
                resetOpenLabel()
                recordedLine = true
                break
            }

            if (remainingWs.columns >= 4) {
                val codeCursor = advanceColumns(source, cursor, 4, line.contentEnd)
                activeLeaf = ActiveLeaf.IndentedCode
                if (topBlock == null) {
                    topBlock = ActiveTopBlock(
                        startLineIndex = lineIndex,
                        lastContentLineIndex = lineIndex,
                        kind = TopBlockKind.INDENTED_CODE,
                        listStyle = null,
                        canContinueAcrossBlankLine = true,
                    )
                } else {
                    topBlock!!.lastContentLineIndex = lineIndex
                }
                lineInfos.add(MarkdownLineInfo(MarkdownLineKind.INDENTED_CODE, codeCursor.index, true))
                resetOpenLabel()
                recordedLine = true
                break
            }

            val firstChar = source[remainingWs.contentIndex]
            if (firstChar == '>') {
                cursor = consumeBlockQuoteMarker(source, remainingWs, line.contentEnd)
                containers.add(OpenContainer.BlockQuote)
                if (topBlock == null) {
                    topBlock = ActiveTopBlock(
                        startLineIndex = lineIndex,
                        lastContentLineIndex = lineIndex,
                        kind = TopBlockKind.BLOCK_QUOTE,
                        listStyle = null,
                        canContinueAcrossBlankLine = false,
                    )
                } else {
                    topBlock!!.lastContentLineIndex = lineIndex
                }
                continue
            }

            if (isThematicBreak(source, remainingWs.contentIndex, line.contentEnd)) {
                if (topBlock == null) {
                    rawBlocks.add(
                        RawTopBlock(
                            startLineIndex = lineIndex,
                            endLineIndex = lineIndex,
                            kind = TopBlockKind.THEMATIC_BREAK,
                            explicitlyClosed = false,
                            canContinueAcrossBlankLine = false,
                        ),
                    )
                } else {
                    topBlock!!.lastContentLineIndex = lineIndex
                }
                activeLeaf = null
                lineInfos.add(MarkdownLineInfo(MarkdownLineKind.THEMATIC_BREAK, remainingWs.contentIndex, true))
                resetOpenLabel()
                recordedLine = true
                break
            }

            val listMarker = parseListMarker(source, remainingWs, line.contentEnd)
            if (listMarker != null) {
                if (lastLineFirstListMarkerPunctIndex < 0) {
                    lastLineFirstListMarkerPunctIndex = listMarker.markerPunctIndex
                }
                containers.add(
                    OpenContainer.ListItem(
                        contentIndent = listMarker.contentIndent,
                        style = listMarker.style,
                        emptyFirstLine = !listMarker.hasContent,
                    ),
                )
                cursor = listMarker.contentCursor
                if (topBlock == null) {
                    topBlock = ActiveTopBlock(
                        startLineIndex = lineIndex,
                        lastContentLineIndex = lineIndex,
                        kind = TopBlockKind.LIST,
                        listStyle = listMarker.style,
                        canContinueAcrossBlankLine = true,
                    )
                } else {
                    topBlock!!.lastContentLineIndex = lineIndex
                }
                continue
            }

            val fence = parseOpeningFence(source, remainingWs.contentIndex, line.contentEnd)
            if (fence != null) {
                activeLeaf = ActiveLeaf.FencedCode(
                    marker = fence.marker,
                    length = fence.length,
                    openLineIndex = lineIndex,
                    openMarkerIndex = remainingWs.contentIndex,
                )
                if (topBlock == null) {
                    topBlock = ActiveTopBlock(
                        startLineIndex = lineIndex,
                        lastContentLineIndex = lineIndex,
                        kind = TopBlockKind.FENCED_CODE,
                        listStyle = null,
                        canContinueAcrossBlankLine = false,
                    )
                } else {
                    topBlock!!.lastContentLineIndex = lineIndex
                }
                lineInfos.add(MarkdownLineInfo(MarkdownLineKind.FENCED_CODE, remainingWs.contentIndex, true))
                resetOpenLabel()
                recordedLine = true
                break
            }

            if (isAtxHeading(source, remainingWs.contentIndex, line.contentEnd)) {
                if (topBlock == null) {
                    rawBlocks.add(
                        RawTopBlock(
                            startLineIndex = lineIndex,
                            endLineIndex = lineIndex,
                            kind = TopBlockKind.HEADING,
                            explicitlyClosed = false,
                            canContinueAcrossBlankLine = false,
                        ),
                    )
                } else {
                    topBlock!!.lastContentLineIndex = lineIndex
                }
                activeLeaf = null
                lineInfos.add(MarkdownLineInfo(MarkdownLineKind.ATX_HEADING, remainingWs.contentIndex, true))
                resetOpenLabel()
                recordedLine = true
                break
            }

            val htmlCloser = parseHtmlBlockOpener(
                source = source,
                contentStart = remainingWs.contentIndex,
                contentEnd = line.contentEnd,
                allowType7 = true,
            )
            if (htmlCloser != null) {
                if (isAmbiguousHtmlVersionTag(source, remainingWs.contentIndex, line.contentEnd)) {
                    requiresFullDocumentParse = true
                }
                lineInfos.add(MarkdownLineInfo(MarkdownLineKind.HTML_BLOCK, remainingWs.contentIndex, true))
                val closesOnSameLine = htmlCloser != HtmlCloser.BLANK_LINE_T6 &&
                    htmlCloser != HtmlCloser.BLANK_LINE_T7 &&
                    matchesHtmlCloser(source, remainingWs.contentIndex, line.contentEnd, htmlCloser)
                if (closesOnSameLine) {
                    if (topBlock == null) {
                        rawBlocks.add(
                            RawTopBlock(
                                startLineIndex = lineIndex,
                                endLineIndex = lineIndex,
                                kind = TopBlockKind.HTML_BLOCK,
                                explicitlyClosed = line.hasNewline,
                                canContinueAcrossBlankLine = false,
                            ),
                        )
                    } else {
                        topBlock!!.lastContentLineIndex = lineIndex
                    }
                    activeLeaf = null
                } else {
                    activeLeaf = ActiveLeaf.HtmlBlock(htmlCloser)
                    if (topBlock == null) {
                        topBlock = ActiveTopBlock(
                            startLineIndex = lineIndex,
                            lastContentLineIndex = lineIndex,
                            kind = TopBlockKind.HTML_BLOCK,
                            listStyle = null,
                            canContinueAcrossBlankLine = false,
                        )
                    } else {
                        topBlock!!.lastContentLineIndex = lineIndex
                    }
                }
                resetOpenLabel()
                recordedLine = true
                break
            }

            // Default: start a new paragraph.
            if (isAmbiguousHtmlVersionTag(source, remainingWs.contentIndex, line.contentEnd)) {
                requiresFullDocumentParse = true
            }
            activeLeaf = ActiveLeaf.Paragraph(
                startLineIndex = lineIndex,
                firstLineContentStart = remainingWs.contentIndex,
                firstLineContentEnd = line.contentEnd,
                lineCount = 1,
            )
            if (topBlock == null) {
                topBlock = ActiveTopBlock(
                    startLineIndex = lineIndex,
                    lastContentLineIndex = lineIndex,
                    kind = TopBlockKind.PARAGRAPH,
                    listStyle = null,
                    canContinueAcrossBlankLine = false,
                )
            } else {
                topBlock!!.lastContentLineIndex = lineIndex
            }
            lineInfos.add(
                MarkdownLineInfo(
                    kind = MarkdownLineKind.PARAGRAPH,
                    contentStart = remainingWs.contentIndex,
                    resetsInlineState = true,
                    relativeIndent = remainingWs.columns,
                ),
            )
            scanParagraphLineForReferenceDef(
                contentStart = remainingWs.contentIndex,
                contentEnd = line.contentEnd,
                relativeIndent = remainingWs.columns,
                containerDepth = containers.size,
                continuedSameParagraph = false,
            )
            recordedLine = true
            break
        }

        if (!recordedLine) {
            lineInfos.add(MarkdownLineInfo(MarkdownLineKind.BLANK, line.contentEnd, true))
        }
    }

    // Flush any top-level block still open at EOF.
    topBlock?.let { tb ->
        flushTopBlock(explicitlyClosed = false, overrideEndLine = tb.lastContentLineIndex)
    }

    val trailingOpenParagraphLines = (activeLeaf as? ActiveLeaf.Paragraph)?.let { para ->
        if (lines.isNotEmpty() && para.startLineIndex <= lines.lastIndex) {
            para.startLineIndex..lines.lastIndex
        } else {
            null
        }
    }

    val activeFence = activeLeaf as? ActiveLeaf.FencedCode
    val closedOnLastLine = lines.isNotEmpty() && lastClosedFenceLineIndex == lines.lastIndex && lastClosedFence != null
    val reportFence = if (closedOnLastLine) lastClosedFence else activeFence
    val activeTable = activeLeaf as? ActiveLeaf.Table
    val emptyListMarkerIdx = if (lines.isNotEmpty() && lineInfos.lastOrNull()?.kind == MarkdownLineKind.BLANK) {
        lastLineFirstListMarkerPunctIndex
    } else {
        -1
    }

    return ScannedMarkdown(
        lines = lines,
        lineInfos = lineInfos,
        rawBlocks = rawBlocks,
        requiresFullDocumentParse = requiresFullDocumentParse,
        trailingOpenParagraphLines = trailingOpenParagraphLines,
        trailingFenceOpenerLineIndex = reportFence?.openLineIndex ?: -1,
        trailingFenceOpenerMarkerIndex = reportFence?.openMarkerIndex ?: -1,
        trailingFenceMarker = reportFence?.marker ?: '`',
        trailingFenceOpenerLength = reportFence?.length ?: 0,
        trailingFenceClosedOnLastLine = closedOnLastLine,
        trailingFenceClosingLength = if (closedOnLastLine) lastClosedFenceLength else 0,
        trailingTableDelimiterLineIndex = activeTable?.delimiterLineIndex ?: -1,
        trailingEmptyListMarkerPunctIndex = emptyListMarkerIdx,
    )
}

// --- Low-Level Line & Syntax Primitives -------------------------------------

private fun scanLines(source: String): List<MarkdownLineRecord> {
    val result = ArrayList<MarkdownLineRecord>()
    var i = 0
    val len = source.length
    while (i < len) {
        val start = i
        while (i < len) {
            val c = source[i]
            if (c == '\n' || c == '\r') break
            i++
        }
        val contentEnd = i
        var hasNewline = false
        if (i < len) {
            hasNewline = true
            val c = source[i++]
            if (c == '\r' && i < len && source[i] == '\n') i++
        }
        result.add(MarkdownLineRecord(start = start, contentEnd = contentEnd, end = i, hasNewline = hasNewline))
    }
    return result
}

private fun peekIndent(source: String, cursor: LineCursor, contentEnd: Int): IndentPeek {
    var col = cursor.column + cursor.partialTabSpaces
    var i = cursor.index
    while (i < contentEnd) {
        when (source[i]) {
            ' ' -> {
                col++
                i++
            }
            '\t' -> {
                col += 4 - (col % 4)
                i++
            }
            else -> return IndentPeek(
                columns = col - cursor.column,
                contentIndex = i,
                contentColumn = col,
                isBlank = false,
            )
        }
    }
    return IndentPeek(
        columns = col - cursor.column,
        contentIndex = contentEnd,
        contentColumn = col,
        isBlank = true,
    )
}

private fun advanceColumns(source: String, cursor: LineCursor, count: Int, contentEnd: Int): LineCursor {
    var remaining = count
    var index = cursor.index
    var column = cursor.column
    var partial = cursor.partialTabSpaces

    if (partial > 0) {
        val take = minOf(remaining, partial)
        partial -= take
        column += take
        remaining -= take
    }

    while (remaining > 0 && index < contentEnd) {
        when (source[index]) {
            ' ' -> {
                index++
                column++
                remaining--
            }
            '\t' -> {
                val tabWidth = 4 - (column % 4)
                index++
                if (tabWidth <= remaining) {
                    column += tabWidth
                    remaining -= tabWidth
                } else {
                    column += remaining
                    partial = tabWidth - remaining
                    remaining = 0
                }
            }
            else -> break
        }
    }
    return LineCursor(index = index, column = column, partialTabSpaces = partial)
}

private fun consumeBlockQuoteMarker(source: String, ws: IndentPeek, contentEnd: Int): LineCursor {
    var index = ws.contentIndex + 1 // consume '>'
    var column = ws.contentColumn + 1
    var partial = 0
    if (index < contentEnd) {
        when (source[index]) {
            ' ' -> {
                index++
                column++
            }
            '\t' -> {
                val tabWidth = 4 - (column % 4)
                index++
                column++
                partial = tabWidth - 1
            }
        }
    }
    return LineCursor(index = index, column = column, partialTabSpaces = partial)
}

private fun parseOpeningFence(source: String, contentStart: Int, contentEnd: Int): FenceMatch? {
    if (contentStart >= contentEnd) return null
    val marker = source[contentStart]
    if (marker != '`' && marker != '~') return null
    var i = contentStart
    while (i < contentEnd && source[i] == marker) i++
    val length = i - contentStart
    if (length < 3) return null
    if (marker == '`') {
        var scan = i
        while (scan < contentEnd) {
            if (source[scan] == '`') return null
            scan++
        }
    }
    return FenceMatch(marker = marker, length = length)
}

private fun isClosingFence(source: String, contentStart: Int, contentEnd: Int, marker: Char, minLength: Int): Boolean {
    if (contentStart >= contentEnd || source[contentStart] != marker) return false
    var i = contentStart
    while (i < contentEnd && source[i] == marker) i++
    if (i - contentStart < minLength) return false
    while (i < contentEnd) {
        val c = source[i]
        if (c != ' ' && c != '\t') return false
        i++
    }
    return true
}

private fun isAtxHeading(source: String, contentStart: Int, contentEnd: Int): Boolean {
    if (contentStart >= contentEnd || source[contentStart] != '#') return false
    var i = contentStart
    while (i < contentEnd && source[i] == '#') {
        i++
        if (i - contentStart > 6) return false
    }
    return i == contentEnd || source[i] == ' ' || source[i] == '\t'
}

private fun isThematicBreak(source: String, contentStart: Int, contentEnd: Int): Boolean {
    if (contentStart >= contentEnd) return false
    val marker = source[contentStart]
    if (marker != '-' && marker != '*' && marker != '_') return false
    var i = contentStart
    var count = 0
    while (i < contentEnd) {
        val c = source[i]
        when {
            c == marker -> count++
            c != ' ' && c != '\t' -> return false
        }
        i++
    }
    return count >= 3
}

private fun isSetextUnderline(source: String, contentStart: Int, contentEnd: Int): Boolean {
    if (contentStart >= contentEnd) return false
    val marker = source[contentStart]
    if (marker != '=' && marker != '-') return false
    var i = contentStart
    while (i < contentEnd && source[i] == marker) i++
    while (i < contentEnd) {
        val c = source[i]
        if (c != ' ' && c != '\t') return false
        i++
    }
    return true
}

private fun parseListMarker(
    source: String,
    ws: IndentPeek,
    contentEnd: Int,
): ListMarkerMatch? {
    if (ws.isBlank || ws.columns > 3) return null
    val first = source[ws.contentIndex]
    val style: ListStyle
    val startNumber: Int?
    val afterMarker: Int
    val markerWidth: Int
    val markerPunctIndex: Int

    if (first == '-' || first == '*' || first == '+') {
        style = ListStyle.Unordered(first)
        startNumber = null
        afterMarker = ws.contentIndex + 1
        markerWidth = 1
        markerPunctIndex = ws.contentIndex
    } else if (first in '0'..'9') {
        var i = ws.contentIndex
        var digits = 0
        var number = 0
        while (i < contentEnd && source[i] in '0'..'9') {
            digits++
            if (digits > 9) return null
            number = number * 10 + (source[i] - '0')
            i++
        }
        if (digits == 0 || i >= contentEnd) return null
        val delim = source[i]
        if (delim != '.' && delim != ')') return null
        style = ListStyle.Ordered(delim)
        startNumber = number
        afterMarker = i + 1
        markerWidth = digits + 1
        markerPunctIndex = i
    } else {
        return null
    }

    if (afterMarker < contentEnd) {
        val next = source[afterMarker]
        if (next != ' ' && next != '\t') return null
    }

    val markerEndColumn = ws.contentColumn + markerWidth
    val afterMarkerCursor = LineCursor(index = afterMarker, column = markerEndColumn, partialTabSpaces = 0)
    val postWs = peekIndent(source, afterMarkerCursor, contentEnd)
    val hasContent = !postWs.isBlank
    val spacesAfter = postWs.columns
    val relativeMarkerEnd = ws.columns + markerWidth

    val padding = if (!hasContent || spacesAfter >= 5) 1 else maxOf(1, spacesAfter)
    val contentIndent = relativeMarkerEnd + padding
    val contentCursor = if (hasContent) {
        advanceColumns(source, afterMarkerCursor, padding, contentEnd)
    } else {
        LineCursor(index = contentEnd, column = markerEndColumn + 1, partialTabSpaces = 0)
    }

    return ListMarkerMatch(
        style = style,
        startNumber = startNumber,
        contentIndent = contentIndent,
        contentCursor = contentCursor,
        hasContent = hasContent,
        markerPunctIndex = markerPunctIndex,
    )
}

private fun startsBlockInterruptingParagraph(
    source: String,
    ws: IndentPeek,
    contentEnd: Int,
): Boolean {
    if (ws.isBlank || ws.columns > 3) return false
    val start = ws.contentIndex
    if (source[start] == '>' ||
        isAtxHeading(source, start, contentEnd) ||
        parseOpeningFence(source, start, contentEnd) != null ||
        isThematicBreak(source, start, contentEnd) ||
        parseHtmlBlockOpener(source, start, contentEnd, allowType7 = false) != null
    ) {
        return true
    }
    val marker = parseListMarker(source, ws, contentEnd)
    return marker != null && marker.canInterruptParagraph
}

/**
 * Matches CommonMark / commonmark-java 0.13 block starters evaluated when one or more open
 * containers failed to match on this line (`matchedBlockParser` is an outer container, not
 * `ParagraphParser`), so HTML Type 7 tags and any list marker exit the unmatched container.
 */
private fun startsBlockOnContainerExit(
    source: String,
    ws: IndentPeek,
    contentEnd: Int,
): Boolean {
    if (ws.isBlank || ws.columns > 3) return false
    val start = ws.contentIndex
    return source[start] == '>' ||
        isAtxHeading(source, start, contentEnd) ||
        parseOpeningFence(source, start, contentEnd) != null ||
        isThematicBreak(source, start, contentEnd) ||
        parseHtmlBlockOpener(source, start, contentEnd, allowType7 = true) != null ||
        parseListMarker(source, ws, contentEnd) != null
}

// --- GFM Table Detection (aligned with commonmark-ext-gfm-tables 0.13) ------

private fun isTableUpgrade(
    source: String,
    paragraph: ActiveLeaf.Paragraph,
    delimStart: Int,
    delimEnd: Int,
): Boolean {
    val headerStart = paragraph.firstLineContentStart
    val headerEnd = paragraph.firstLineContentEnd
    if (!lineContainsPipe(source, headerStart, headerEnd)) return false
    val delimCols = tableDelimiterCellCount(source, delimStart, delimEnd) ?: return false
    val headerCols = tableHeaderCellCount(source, headerStart, headerEnd) ?: return false
    return delimCols >= headerCols
}

private fun lineContainsPipe(source: String, start: Int, end: Int): Boolean {
    for (i in start until end) {
        if (source[i] == '|') return true
    }
    return false
}

private fun tableDelimiterCellCount(source: String, start: Int, end: Int): Int? {
    var columns = 0
    var pipes = 0
    var valid = false
    var i = start
    while (i < end) {
        when (source[i]) {
            '|' -> {
                i++
                pipes++
                if (pipes > 1) return null
                valid = true
            }
            '-', ':' -> {
                if (pipes == 0 && columns > 0) return null
                if (source[i] == ':') i++
                var dashes = 0
                while (i < end && source[i] == '-') {
                    dashes++
                    i++
                }
                if (dashes == 0) return null
                if (i < end && source[i] == ':') i++
                columns++
                pipes = 0
            }
            ' ', '\t' -> i++
            else -> return null
        }
    }
    if (!valid || columns == 0) return null
    return columns
}

private fun tableHeaderCellCount(source: String, start: Int, end: Int): Int? {
    var left = start
    var right = end
    while (left < right && (source[left] == ' ' || source[left] == '\t')) left++
    while (right > left && (source[right - 1] == ' ' || source[right - 1] == '\t')) right--
    if (left >= right) return null
    if (source[left] == '|') left++
    if (left < right && source[right - 1] == '|' && !isEscapedChar(source, right - 1, left)) {
        right--
    }
    if (left >= right) return null
    var cells = 1
    var escaped = false
    for (i in left until right) {
        val c = source[i]
        if (escaped) {
            escaped = false
        } else if (c == '\\') {
            escaped = true
        } else if (c == '|') {
            cells++
        }
    }
    return cells
}

private fun isEscapedChar(source: String, target: Int, lowerBound: Int): Boolean {
    var backslashes = 0
    var i = target - 1
    while (i >= lowerBound && source[i] == '\\') {
        backslashes++
        i--
    }
    return (backslashes and 1) == 1
}

// --- HTML Blocks (CommonMark §4.6 types 1–7, aligned with commonmark 0.13) --

private val htmlType1Tags = arrayOf("<script", "<pre", "<style")

private val htmlType6Tags: Set<String> = hashSetOf(
    "address", "article", "aside", "base", "basefont", "blockquote", "body",
    "caption", "center", "col", "colgroup", "dd", "details", "dialog", "dir",
    "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form",
    "frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header",
    "hr", "html", "iframe", "legend", "li", "link", "main", "menu", "menuitem",
    "nav", "noframes", "ol", "optgroup", "option", "p", "param", "section",
    "source", "summary", "table", "tbody", "td", "tfoot", "th", "thead",
    "title", "tr", "track", "ul",
)

private fun parseHtmlBlockOpener(
    source: String,
    contentStart: Int,
    contentEnd: Int,
    allowType7: Boolean,
): HtmlCloser? {
    if (contentStart >= contentEnd || source[contentStart] != '<') return null
    val len = contentEnd - contentStart
    // Type 1: <script>, <pre>, <style>
    for (tag in htmlType1Tags) {
        if (startsWithTagIgnoreCase(source, contentStart, contentEnd, tag)) return HtmlCloser.RAW_TAG
    }
    // Type 2: <!--
    if (startsWithLiteral(source, contentStart, contentEnd, "<!--")) return HtmlCloser.COMMENT
    // Type 3: <?
    if (startsWithLiteral(source, contentStart, contentEnd, "<?")) return HtmlCloser.PROCESSING
    // Type 4: <![A-Z]
    if (len >= 3 && source[contentStart + 1] == '!' && source[contentStart + 2] in 'A'..'Z') {
        return HtmlCloser.DECLARATION
    }
    // Type 5: <![CDATA[
    if (startsWithLiteral(source, contentStart, contentEnd, "<![CDATA[")) return HtmlCloser.CDATA
    // Type 6: standard block-level HTML tags (open or close), ends on blank line, can interrupt paragraph
    if (matchesHtmlType6Opener(source, contentStart, contentEnd)) return HtmlCloser.BLANK_LINE_T6
    // Type 7: complete standalone open or close tag on a single line, ends on blank line, cannot interrupt paragraph
    if (allowType7 && matchesHtmlType7Opener(source, contentStart, contentEnd)) return HtmlCloser.BLANK_LINE_T7
    return null
}

/**
 * Flags HTML tags whose block-type classification differs between CommonMark 0.29 (commonmark-java 0.13)
 * and CommonMark 0.30/0.31 (`<textarea>`, `<search>`) so splitting safely falls back to full-document parse.
 */
private fun isAmbiguousHtmlVersionTag(source: String, contentStart: Int, contentEnd: Int): Boolean {
    if (contentStart >= contentEnd || source[contentStart] != '<') return false
    var i = contentStart + 1
    if (i < contentEnd && source[i] == '/') i++
    val nameStart = i
    while (i < contentEnd && (source[i].isAsciiLetter() || source[i] in '0'..'9' || source[i] == '-')) i++
    val nameLen = i - nameStart
    if (nameLen != 8 && nameLen != 6) return false
    val name = buildString(nameLen) {
        for (idx in nameStart until i) append(source[idx].asciiLower())
    }
    if (name != "textarea" && name != "search") return false
    if (i == contentEnd) return true
    val next = source[i]
    return next.isHtmlWhitespace() || next == '>' || (next == '/' && i + 1 < contentEnd && source[i + 1] == '>')
}

private fun matchesHtmlType6Opener(source: String, contentStart: Int, contentEnd: Int): Boolean {
    var i = contentStart + 1
    if (i < contentEnd && source[i] == '/') i++
    val nameStart = i
    while (i < contentEnd && (source[i].isAsciiLetter() || source[i] in '0'..'9')) i++
    val nameLen = i - nameStart
    if (nameLen == 0 || nameLen > 10) return false
    val name = buildString(nameLen) {
        for (idx in nameStart until i) append(source[idx].asciiLower())
    }
    if (name !in htmlType6Tags) return false
    if (i == contentEnd) return true
    val next = source[i]
    return next.isHtmlWhitespace() || next == '>' || (next == '/' && i + 1 < contentEnd && source[i + 1] == '>')
}

private fun matchesHtmlType7Opener(source: String, contentStart: Int, contentEnd: Int): Boolean {
    val closeEnd = if (contentStart + 1 < contentEnd && source[contentStart + 1] == '/') {
        scanClosingHtmlTagEnd(source, contentStart, contentEnd, stopAtUnescapedPipe = false)
    } else {
        scanOpeningHtmlTagEnd(source, contentStart, contentEnd, stopAtUnescapedPipe = false)
    }
    if (closeEnd < 0) return false
    var i = closeEnd + 1
    while (i < contentEnd) {
        if (!source[i].isHtmlWhitespace()) return false
        i++
    }
    return true
}

private fun matchesHtmlCloser(source: String, start: Int, end: Int, closer: HtmlCloser): Boolean = when (closer) {
    HtmlCloser.COMMENT -> containsLiteral(source, start, end, "-->")
    HtmlCloser.PROCESSING -> containsLiteral(source, start, end, "?>")
    HtmlCloser.DECLARATION -> containsChar(source, start, end, '>')
    HtmlCloser.CDATA -> containsLiteral(source, start, end, "]]>")
    HtmlCloser.RAW_TAG ->
        containsIgnoreCase(source, start, end, "</pre>") ||
            containsIgnoreCase(source, start, end, "</script>") ||
            containsIgnoreCase(source, start, end, "</style>")
    HtmlCloser.BLANK_LINE_T6,
    HtmlCloser.BLANK_LINE_T7,
    -> false
}

private fun startsWithLiteral(source: String, start: Int, end: Int, needle: String): Boolean {
    if (end - start < needle.length) return false
    for (i in needle.indices) {
        if (source[start + i] != needle[i]) return false
    }
    return true
}

private fun startsWithTagIgnoreCase(source: String, start: Int, end: Int, tag: String): Boolean {
    if (end - start < tag.length) return false
    for (i in tag.indices) {
        if (source[start + i].asciiLower() != tag[i]) return false
    }
    val boundary = start + tag.length
    if (boundary == end) return true
    val next = source[boundary]
    return next.isHtmlWhitespace() || next == '>'
}

private fun containsChar(source: String, start: Int, end: Int, target: Char): Boolean {
    for (i in start until end) if (source[i] == target) return true
    return false
}

private fun containsLiteral(source: String, start: Int, end: Int, needle: String): Boolean {
    val limit = end - needle.length
    if (limit < start) return false
    for (i in start..limit) {
        var matched = true
        for (j in needle.indices) {
            if (source[i + j] != needle[j]) {
                matched = false
                break
            }
        }
        if (matched) return true
    }
    return false
}

private fun containsIgnoreCase(source: String, start: Int, end: Int, needle: String): Boolean {
    val limit = end - needle.length
    if (limit < start) return false
    for (i in start..limit) {
        var matched = true
        for (j in needle.indices) {
            if (source[i + j].asciiLower() != needle[j]) {
                matched = false
                break
            }
        }
        if (matched) return true
    }
    return false
}

private fun Char.asciiLower(): Char = if (this in 'A'..'Z') (this.code + 32).toChar() else this
internal fun Char.isAsciiLetter(): Boolean = this in 'a'..'z' || this in 'A'..'Z'
internal fun Char.isAsciiPunctuation(): Boolean =
    this in '!'..'/' || this in ':'..'@' || this in '['..'`' || this in '{'..'~'
private fun Char.isHtmlWhitespace(): Boolean =
    this == ' ' || this == '\t' || this == '\u000B' || this == '\u000C' || this == '\n' || this == '\r'

internal fun Char.isCommonMarkWhitespace(): Boolean =
    this == ' ' || this == '\t' || this == '\n' || this == '\r' || this == '\u000C' ||
        Character.getType(this) == Character.SPACE_SEPARATOR.toInt()

private fun Char.isCommonMarkPunctuation(): Boolean {
    if (isAsciiPunctuation()) return true
    return when (Character.getType(this).toByte()) {
        Character.CONNECTOR_PUNCTUATION,
        Character.DASH_PUNCTUATION,
        Character.START_PUNCTUATION,
        Character.END_PUNCTUATION,
        Character.INITIAL_QUOTE_PUNCTUATION,
        Character.FINAL_QUOTE_PUNCTUATION,
        Character.OTHER_PUNCTUATION,
        -> true
        else -> false
    }
}
