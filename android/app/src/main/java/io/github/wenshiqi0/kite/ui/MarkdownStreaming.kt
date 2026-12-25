package io.github.wenshiqi0.kite.ui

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
        val endExclusive = lines[raw.endLineIndex].contentEnd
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
    return "$normalized**"
}

private fun hasStabilizableUnclosedStrong(paragraph: String): Boolean {
    if (paragraph.length < 3 || !paragraph.contains("**")) return false

    var i = 0
    val len = paragraph.length
    var hasOpenStrong = false
    var openerEnd = -1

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
            val closeStart = findMatchingBacktickRun(paragraph, end, ticks)
            if (closeStart < 0) {
                // Inside a potentially unclosed inline code span while streaming.
                return false
            }
            i = closeStart + ticks
            continue
        }
        if (c == ']' && i + 1 < len && paragraph[i + 1] == '(') {
            val closeParen = findLinkDestinationEnd(paragraph, i + 2)
            if (closeParen < 0) {
                // Inside an incomplete link destination while streaming.
                return false
            }
            i = closeParen + 1
            continue
        }
        if (c == '<' && i + 1 < len && paragraph[i + 1].isAsciiLetter()) {
            val closeAngle = findAutolinkOrTagEnd(paragraph, i + 1)
            if (closeAngle >= 0) {
                i = closeAngle + 1
                continue
            }
            // Incomplete autolink/URI at EOF without whitespace: do not rewrite.
            if (isUnbrokenAutolinkTail(paragraph, i + 1)) {
                return false
            }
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

                if (hasOpenStrong && rightFlanking && openerEnd < i) {
                    hasOpenStrong = false
                    openerEnd = -1
                } else if (!hasOpenStrong && leftFlanking && !rightFlanking) {
                    hasOpenStrong = true
                    openerEnd = end
                }
            }
            i = end
            continue
        }
        i++
    }

    return hasOpenStrong && openerEnd in 0 until len
}

private fun findMatchingBacktickRun(text: String, from: Int, ticks: Int): Int {
    var i = from
    val len = text.length
    while (i < len) {
        if (text[i] == '`') {
            var end = i
            while (end < len && text[end] == '`') end++
            if (end - i == ticks) return i
            i = end
        } else {
            i++
        }
    }
    return -1
}

private fun findLinkDestinationEnd(text: String, from: Int): Int {
    var i = from
    val len = text.length
    var parens = 0
    while (i < len) {
        val c = text[i]
        when {
            c == '\\' && i + 1 < len && text[i + 1].isAsciiPunctuation() -> i += 2
            c == '(' -> {
                parens++
                i++
            }
            c == ')' -> {
                if (parens == 0) return i
                parens--
                i++
            }
            else -> i++
        }
    }
    return -1
}

private fun findAutolinkOrTagEnd(text: String, from: Int): Int {
    var i = from
    val len = text.length
    while (i < len) {
        val c = text[i]
        if (c == '>') return i
        if (c == '<' || c == '\n' || c == '\r') return -1
        i++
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
}

private sealed class ActiveLeaf {
    data class FencedCode(val marker: Char, val length: Int) : ActiveLeaf()
    data class HtmlBlock(val closer: HtmlCloser) : ActiveLeaf()
    data object IndentedCode : ActiveLeaf()
    data object Table : ActiveLeaf()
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
                        lineInfos.add(MarkdownLineInfo(MarkdownLineKind.FENCED_CODE, remainingWs.contentIndex, true))
                        activeLeaf = null
                        topBlock?.lastContentLineIndex = lineIndex
                        if (containers.isEmpty()) {
                            flushTopBlock(explicitlyClosed = line.hasNewline, overrideEndLine = lineIndex)
                        }
                    } else {
                        lineInfos.add(MarkdownLineInfo(MarkdownLineKind.FENCED_CODE, cursor.index, true))
                        if (!remainingWs.isBlank) {
                            topBlock?.lastContentLineIndex = lineIndex
                        }
                    }
                    resetOpenLabel()
                    continue
                }
                is ActiveLeaf.HtmlBlock -> {
                    lineInfos.add(MarkdownLineInfo(MarkdownLineKind.HTML_BLOCK, cursor.index, true))
                    if (!remainingWs.isBlank) {
                        topBlock?.lastContentLineIndex = lineIndex
                    }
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
                ActiveLeaf.Table -> {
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
                        activeLeaf = ActiveLeaf.Table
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
                        leaf.lineCount += 1
                        topBlock?.lastContentLineIndex = lineIndex
                        lineInfos.add(MarkdownLineInfo(MarkdownLineKind.PARAGRAPH, remainingWs.contentIndex, false))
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
            // 2. Some containers did not match: check whether this line lazily continues an open paragraph.
            val unmatchedContainer = containers[matchedContainers]
            val startsSiblingListItem = unmatchedContainer is OpenContainer.ListItem &&
                !remainingWs.isBlank && remainingWs.columns <= 3 &&
                !isThematicBreak(source, remainingWs.contentIndex, line.contentEnd) &&
                parseListMarker(source, remainingWs, line.contentEnd) != null
            val canLazyContinue = activeLeaf is ActiveLeaf.Paragraph &&
                !remainingWs.isBlank &&
                !startsSiblingListItem &&
                !(remainingWs.columns <= 3 &&
                    startsBlockInterruptingParagraph(source, remainingWs, line.contentEnd))

            if (canLazyContinue) {
                activeLeaf.lineCount += 1
                topBlock?.lastContentLineIndex = lineIndex
                lineInfos.add(MarkdownLineInfo(MarkdownLineKind.PARAGRAPH, remainingWs.contentIndex, false))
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
                activeLeaf = ActiveLeaf.FencedCode(fence.marker, fence.length)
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

            val htmlCloser = parseHtmlBlockOpener(source, remainingWs.contentIndex, line.contentEnd)
            if (htmlCloser != null) {
                lineInfos.add(MarkdownLineInfo(MarkdownLineKind.HTML_BLOCK, remainingWs.contentIndex, true))
                if (matchesHtmlCloser(source, remainingWs.contentIndex, line.contentEnd, htmlCloser)) {
                    if (topBlock == null) {
                        rawBlocks.add(
                            RawTopBlock(
                                startLineIndex = lineIndex,
                                endLineIndex = lineIndex,
                                kind = TopBlockKind.HTML_BLOCK,
                                explicitlyClosed = false,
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
            lineInfos.add(MarkdownLineInfo(MarkdownLineKind.PARAGRAPH, remainingWs.contentIndex, true))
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
        val endLine = when (tb.kind) {
            TopBlockKind.FENCED_CODE, TopBlockKind.HTML_BLOCK -> lines.lastIndex
            else -> tb.lastContentLineIndex
        }
        flushTopBlock(explicitlyClosed = false, overrideEndLine = endLine)
    }

    val trailingOpenParagraphLines = (activeLeaf as? ActiveLeaf.Paragraph)?.let { para ->
        if (lines.isNotEmpty() && para.startLineIndex <= lines.lastIndex) {
            para.startLineIndex..lines.lastIndex
        } else {
            null
        }
    }

    return ScannedMarkdown(
        lines = lines,
        lineInfos = lineInfos,
        rawBlocks = rawBlocks,
        requiresFullDocumentParse = requiresFullDocumentParse,
        trailingOpenParagraphLines = trailingOpenParagraphLines,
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

    if (first == '-' || first == '*' || first == '+') {
        style = ListStyle.Unordered(first)
        startNumber = null
        afterMarker = ws.contentIndex + 1
        markerWidth = 1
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
        parseHtmlBlockOpener(source, start, contentEnd) != null
    ) {
        return true
    }
    val marker = parseListMarker(source, ws, contentEnd)
    return marker != null && marker.canInterruptParagraph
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

// --- HTML Blocks (CommonMark types 1–5) -------------------------------------

private val htmlRawTags = arrayOf("<pre", "<script", "<style", "<textarea")

private fun parseHtmlBlockOpener(source: String, contentStart: Int, contentEnd: Int): HtmlCloser? {
    if (contentStart >= contentEnd || source[contentStart] != '<') return null
    val len = contentEnd - contentStart
    if (startsWithLiteral(source, contentStart, contentEnd, "<!--")) return HtmlCloser.COMMENT
    if (startsWithLiteral(source, contentStart, contentEnd, "<?")) return HtmlCloser.PROCESSING
    if (startsWithLiteral(source, contentStart, contentEnd, "<![CDATA[")) return HtmlCloser.CDATA
    if (len >= 3 && source[contentStart + 1] == '!' && source[contentStart + 2] in 'A'..'Z') {
        return HtmlCloser.DECLARATION
    }
    for (tag in htmlRawTags) {
        if (startsWithTagIgnoreCase(source, contentStart, contentEnd, tag)) return HtmlCloser.RAW_TAG
    }
    return null
}

private fun matchesHtmlCloser(source: String, start: Int, end: Int, closer: HtmlCloser): Boolean = when (closer) {
    HtmlCloser.COMMENT -> containsLiteral(source, start, end, "-->")
    HtmlCloser.PROCESSING -> containsLiteral(source, start, end, "?>")
    HtmlCloser.DECLARATION -> containsChar(source, start, end, '>')
    HtmlCloser.CDATA -> containsLiteral(source, start, end, "]]>")
    HtmlCloser.RAW_TAG ->
        containsIgnoreCase(source, start, end, "</pre>") ||
            containsIgnoreCase(source, start, end, "</script>") ||
            containsIgnoreCase(source, start, end, "</style>") ||
            containsIgnoreCase(source, start, end, "</textarea>")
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
    return next == ' ' || next == '\t' || next == '>'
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
private fun Char.isAsciiLetter(): Boolean = this in 'a'..'z' || this in 'A'..'Z'
private fun Char.isAsciiPunctuation(): Boolean =
    this in '!'..'/' || this in ':'..'@' || this in '['..'`' || this in '{'..'~'

private fun Char.isCommonMarkWhitespace(): Boolean =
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
