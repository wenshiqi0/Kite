package io.github.wenshiqi0.kite.ui

import java.util.Locale

/**
 * Repair CJK strong-closing boundaries for display, leaving stored/copy-source text intact.
 *
 * Uses the shared CommonMark container/fence/HTML scanner so fenced code blocks, indented code
 * blocks, HTML blocks, link destinations, link reference definitions, autolinks, inline code
 * spans, and escapes are never rewritten, while normal continuation lines after wide list
 * markers (e.g. `100. `) are still normalized.
 */
internal fun normalizeCjkStrong(source: String): String {
    if (source.length < 4 || !source.contains("**") || !source.any(Char::isCjkPunctuation)) {
        return source
    }

    val scanned = scanMarkdownStructure(source)
    val protectedRefCollisionKeys = if (source.contains("]:")) {
        collectDefinedLinkReferenceLabels(source, scanned)
            .mapTo(HashSet()) { stripSpacesAfterDoubleStar(it) }
    } else {
        emptySet()
    }

    val out = StringBuilder(source.length + 8)
    var lineIdx = 0
    val lineCount = scanned.lines.size

    while (lineIdx < lineCount) {
        val line = scanned.lines[lineIdx]
        val info = scanned.lineInfos[lineIdx]

        when (info.kind) {
            MarkdownLineKind.BLANK,
            MarkdownLineKind.FENCED_CODE,
            MarkdownLineKind.INDENTED_CODE,
            MarkdownLineKind.HTML_BLOCK,
            MarkdownLineKind.THEMATIC_BREAK,
            MarkdownLineKind.SETEXT_HEADING,
            -> {
                out.append(source, line.start, line.end)
                lineIdx++
            }
            MarkdownLineKind.ATX_HEADING,
            MarkdownLineKind.TABLE,
            -> {
                val contentStart = info.contentStart.coerceIn(line.start, line.contentEnd)
                out.append(source, line.start, contentStart)
                appendNormalizedSegment(
                    source = source,
                    start = contentStart,
                    end = line.contentEnd,
                    stopAtUnescapedPipe = info.kind == MarkdownLineKind.TABLE,
                    definedRefLabels = protectedRefCollisionKeys,
                    out = out,
                )
                out.append(source, line.contentEnd, line.end)
                lineIdx++
            }
            MarkdownLineKind.PARAGRAPH -> {
                var pEnd = lineIdx
                while (pEnd + 1 < lineCount &&
                    scanned.lineInfos[pEnd + 1].kind == MarkdownLineKind.PARAGRAPH &&
                    !scanned.lineInfos[pEnd + 1].resetsInlineState
                ) {
                    pEnd++
                }
                normalizeParagraphBlock(
                    source = source,
                    lines = scanned.lines,
                    lineInfos = scanned.lineInfos,
                    pStart = lineIdx,
                    pEnd = pEnd,
                    definedRefLabels = protectedRefCollisionKeys,
                    out = out,
                )
                lineIdx = pEnd + 1
            }
        }
    }
    return out.toString()
}

private fun normalizeParagraphBlock(
    source: String,
    lines: List<MarkdownLineRecord>,
    lineInfos: List<MarkdownLineInfo>,
    pStart: Int,
    pEnd: Int,
    definedRefLabels: Set<String>,
    out: StringBuilder,
) {
    var cur = pStart
    var consumedRefDef = false
    while (cur <= pEnd) {
        val defEnd = matchLinkReferenceDefinitionEndLine(source, lines, lineInfos, cur, pEnd) ?: break
        out.append(source, lines[cur].start, lines[defEnd].end)
        cur = defEnd + 1
        consumedRefDef = true
    }

    // After a leading link reference definition is stripped, a line indented >= 4 columns
    // starts an indented code block rather than a paragraph.
    while (consumedRefDef && cur <= pEnd && lineInfos[cur].relativeIndent >= 4) {
        out.append(source, lines[cur].start, lines[cur].end)
        cur++
    }

    if (cur > pEnd) return

    if (cur == pEnd) {
        val line = lines[cur]
        val contentStart = lineInfos[cur].contentStart.coerceIn(line.start, line.contentEnd)
        out.append(source, line.start, contentStart)
        appendNormalizedSegment(
            source = source,
            start = contentStart,
            end = line.contentEnd,
            stopAtUnescapedPipe = false,
            definedRefLabels = definedRefLabels,
            out = out,
        )
        out.append(source, line.contentEnd, line.end)
        return
    }

    val count = pEnd - cur + 1
    val flatStarts = IntArray(count)
    val contentStarts = IntArray(count)
    val contentEnds = IntArray(count)
    val flat = StringBuilder()
    for (idx in 0 until count) {
        val line = lines[cur + idx]
        val contentStart = lineInfos[cur + idx].contentStart.coerceIn(line.start, line.contentEnd)
        if (idx > 0) flat.append('\n')
        flatStarts[idx] = flat.length
        contentStarts[idx] = contentStart
        contentEnds[idx] = line.contentEnd
        flat.append(source, contentStart, line.contentEnd)
    }

    val flatStr = flat.toString()
    val flatInsertions = collectCjkSpaceInsertions(
        text = flatStr,
        start = 0,
        end = flatStr.length,
        stopAtUnescapedPipe = false,
        definedRefLabels = definedRefLabels,
    )
    if (flatInsertions.isEmpty()) {
        out.append(source, lines[cur].start, lines[pEnd].end)
        return
    }

    var sourceCursor = lines[cur].start
    var segIdx = 0
    for (flatPos in flatInsertions) {
        while (segIdx + 1 < count && flatPos >= flatStarts[segIdx + 1]) {
            segIdx++
        }
        val lineLen = contentEnds[segIdx] - contentStarts[segIdx]
        val offsetInLine = (flatPos - flatStarts[segIdx]).coerceIn(0, lineLen)
        val sourcePos = contentStarts[segIdx] + offsetInLine
        if (sourcePos > sourceCursor) {
            out.append(source, sourceCursor, sourcePos)
            sourceCursor = sourcePos
        }
        out.append(' ')
    }
    val blockEnd = lines[pEnd].end
    if (sourceCursor < blockEnd) {
        out.append(source, sourceCursor, blockEnd)
    }
}

private fun appendNormalizedSegment(
    source: String,
    start: Int,
    end: Int,
    stopAtUnescapedPipe: Boolean,
    definedRefLabels: Set<String>,
    out: StringBuilder,
) {
    if (start >= end) return
    val insertions = collectCjkSpaceInsertions(source, start, end, stopAtUnescapedPipe, definedRefLabels)
    if (insertions.isEmpty()) {
        out.append(source, start, end)
        return
    }
    var cursor = start
    for (pos in insertions) {
        if (pos > cursor) {
            out.append(source, cursor, pos)
            cursor = pos
        }
        out.append(' ')
    }
    if (cursor < end) {
        out.append(source, cursor, end)
    }
}

private val EMPTY_INT_ARRAY = IntArray(0)

private fun collectCjkSpaceInsertions(
    text: String,
    start: Int,
    end: Int,
    stopAtUnescapedPipe: Boolean,
    definedRefLabels: Set<String>,
): IntArray {
    var insertions: MutableList<Int>? = null
    var opener = -1
    val bracketStack = ArrayList<Int>(4)
    var i = start

    while (i < end) {
        val c = text[i]
        if (c == '\\') {
            i = if (i + 1 < end && text[i + 1].isAsciiPunctuation()) i + 2 else i + 1
            continue
        }
        if (c == '`') {
            var runEnd = i
            while (runEnd < end && text[runEnd] == '`') runEnd++
            val ticks = runEnd - i
            val closeStart = findMatchingBacktickRun(text, runEnd, end, ticks, stopAtUnescapedPipe)
            i = if (closeStart >= 0) closeStart + ticks else runEnd
            continue
        }
        if (stopAtUnescapedPipe && c == '|') {
            opener = -1
            bracketStack.clear()
            i++
            continue
        }
        if ((c == '!' && i + 1 < end && text[i + 1] == '[') || c == '[') {
            val bracketIndex = if (c == '!') i + 1 else i
            if (definedRefLabels.isNotEmpty()) {
                val closeBracket = scanReferenceLinkLabelEnd(text, bracketIndex, end, stopAtUnescapedPipe)
                if (closeBracket > bracketIndex + 1) {
                    val collisionKey = stripSpacesAfterDoubleStar(
                        normalizeLinkLabel(text, bracketIndex + 1, closeBracket),
                    )
                    if (collisionKey in definedRefLabels) {
                        val afterClose = closeBracket + 1
                        val hasValidInlineTail = afterClose < end &&
                            text[afterClose] == '(' &&
                            scanInlineLinkTail(text, afterClose, end, stopAtUnescapedPipe) >= 0
                        val secondBracketClose = if (afterClose < end && text[afterClose] == '[') {
                            scanReferenceLinkLabelEnd(text, afterClose, end, stopAtUnescapedPipe)
                        } else {
                            -1
                        }
                        val isCollapsed = secondBracketClose == afterClose + 1
                        val hasValidFullRefLabel = secondBracketClose > afterClose + 1
                        if (isCollapsed) {
                            // Preserve collapsed `[label][]` / `![label][]` reference key verbatim
                            // (prevents both losing an existing key and accidentally matching a spaced key).
                            i = secondBracketClose + 1
                            continue
                        }
                        if (!hasValidInlineTail && !hasValidFullRefLabel) {
                            // Preserve shortcut `[label]` / `![label]` reference key verbatim
                            // (including fallback when followed by invalid `(...)` or unclosed `[`).
                            i = afterClose
                            continue
                        }
                    }
                }
            }
            bracketStack.add(i)
            i = bracketIndex + 1
            continue
        }
        if (c == ']') {
            if (i + 1 < end && text[i + 1] == '(') {
                val closeParen = scanInlineLinkTail(text, i + 1, end, stopAtUnescapedPipe)
                if (closeParen >= 0) {
                    if (bracketStack.isNotEmpty()) {
                        val bracketPos = bracketStack.removeAt(bracketStack.lastIndex)
                        if (opener > bracketPos) opener = -1
                    }
                    i = closeParen + 1
                    continue
                }
            }
            if (definedRefLabels.isNotEmpty() && i + 1 < end && text[i + 1] == '[') {
                val closeBracket = scanReferenceLinkLabelEnd(text, i + 1, end, stopAtUnescapedPipe)
                if (closeBracket >= 0) {
                    val isCollapsed = closeBracket == i + 2
                    val matchesDef = isCollapsed ||
                        stripSpacesAfterDoubleStar(normalizeLinkLabel(text, i + 2, closeBracket)) in definedRefLabels
                    if (matchesDef) {
                        if (bracketStack.isNotEmpty()) {
                            val bracketPos = bracketStack.removeAt(bracketStack.lastIndex)
                            if (opener > bracketPos) opener = -1
                        }
                        i = closeBracket + 1
                        continue
                    }
                }
            }
            if (bracketStack.isNotEmpty()) {
                bracketStack.removeAt(bracketStack.lastIndex)
            }
            i++
            continue
        }
        if (c == '<') {
            val closeAngle = scanAutolinkOrRawHtmlEnd(text, i, end, stopAtUnescapedPipe)
            if (closeAngle >= 0) {
                i = closeAngle + 1
                continue
            }
            i++
            continue
        }
        if (c == '*') {
            var runEnd = i
            while (runEnd < end && text[runEnd] == '*') runEnd++
            if (runEnd - i == 2) {
                val before = if (i > start) text[i - 1] else null
                val after = if (runEnd < end) text[runEnd] else null
                val hasCjkBody = opener >= 0 && containsCjkIdeograph(text, opener + 2, i)
                val cjkClose = opener >= 0 &&
                    before != null &&
                    before.isCjkPunctuation() &&
                    after?.isLetterOrDigit() == true &&
                    hasCjkBody
                val closes = opener >= 0 &&
                    before != null &&
                    !before.isWhitespace() &&
                    (after == null || after.isWhitespace() || !before.isCjkPunctuation() || after.isCjkPunctuation())
                if (cjkClose) {
                    if (insertions == null) insertions = ArrayList(4)
                    insertions.add(runEnd)
                    opener = -1
                } else if (closes) {
                    opener = -1
                } else if (after != null && !after.isWhitespace()) {
                    opener = i
                }
            }
            i = runEnd
            continue
        }
        i++
    }
    return insertions?.toIntArray() ?: EMPTY_INT_ARRAY
}

private fun collectDefinedLinkReferenceLabels(source: String, scanned: ScannedMarkdown): Set<String> {
    val labels = HashSet<String>()
    val lineCount = scanned.lines.size
    var lineIdx = 0
    while (lineIdx < lineCount) {
        if (scanned.lineInfos[lineIdx].kind != MarkdownLineKind.PARAGRAPH) {
            lineIdx++
            continue
        }
        var pEnd = lineIdx
        while (pEnd + 1 < lineCount &&
            scanned.lineInfos[pEnd + 1].kind == MarkdownLineKind.PARAGRAPH &&
            !scanned.lineInfos[pEnd + 1].resetsInlineState
        ) {
            pEnd++
        }
        var cur = lineIdx
        while (cur <= pEnd) {
            val defEnd = matchLinkReferenceDefinitionEndLine(
                source = source,
                lines = scanned.lines,
                lineInfos = scanned.lineInfos,
                startLineIdx = cur,
                endLineIdx = pEnd,
                onLabel = { labels.add(it) },
            ) ?: break
            cur = defEnd + 1
        }
        lineIdx = pEnd + 1
    }
    return labels
}

/**
 * Matches a CommonMark §4.7 link reference definition (`[label]: dest [title]`) starting at
 * [startLineIdx] within a paragraph spanning `startLineIdx..endLineIdx`.
 * Returns the inclusive end line index of the definition, or `null` if not a valid definition.
 */
internal fun matchLinkReferenceDefinitionEndLine(
    source: String,
    lines: List<MarkdownLineRecord>,
    lineInfos: List<MarkdownLineInfo>,
    startLineIdx: Int,
    endLineIdx: Int,
    onLabel: ((String) -> Unit)? = null,
): Int? {
    if (lineInfos[startLineIdx].relativeIndent > 3) return null
    var l = startLineIdx
    var p = lineInfos[l].contentStart.coerceIn(lines[l].start, lines[l].contentEnd)
    var lEnd = lines[l].contentEnd
    if (p >= lEnd || source[p] != '[') return null
    p++

    var labelChars = 0
    var labelHasNonSpace = false
    var labelClosed = false
    val labelBuilder = if (onLabel != null) StringBuilder() else null
    while (l <= endLineIdx && labelChars <= 999) {
        if (p >= lEnd) {
            if (l == endLineIdx) break
            l++
            p = lineInfos[l].contentStart.coerceIn(lines[l].start, lines[l].contentEnd)
            lEnd = lines[l].contentEnd
            labelChars++
            labelBuilder?.append('\n')
            continue
        }
        val c = source[p]
        when {
            c == '\\' && p + 1 < lEnd && source[p + 1].isAsciiPunctuation() -> {
                labelHasNonSpace = true
                labelBuilder?.append(c)?.append(source[p + 1])
                labelChars += 2
                p += 2
            }
            c == '[' -> return null
            c == ']' -> {
                p++
                labelClosed = true
                break
            }
            else -> {
                if (!c.isCommonMarkWhitespace()) labelHasNonSpace = true
                labelBuilder?.append(c)
                labelChars++
                p++
            }
        }
    }
    if (!labelClosed || !labelHasNonSpace || labelChars > 999) return null

    // Must be immediately followed by ':' on the same line.
    if (p >= lEnd || source[p] != ':') return null
    p++

    // Optional spaces/tabs and at most one line ending before the destination.
    while (p < lEnd && (source[p] == ' ' || source[p] == '\t')) p++
    if (p >= lEnd) {
        if (l == endLineIdx) return null
        l++
        p = lineInfos[l].contentStart.coerceIn(lines[l].start, lines[l].contentEnd)
        lEnd = lines[l].contentEnd
        while (p < lEnd && (source[p] == ' ' || source[p] == '\t')) p++
    }
    if (p >= lEnd) return null

    // Link destination: either `<...>` or balanced bare destination.
    if (source[p] == '<') {
        p++
        var closed = false
        while (p < lEnd) {
            val c = source[p]
            when {
                c == '>' -> {
                    p++
                    closed = true
                    break
                }
                c == '<' -> return null
                c == '\\' && p + 1 < lEnd && source[p + 1].isAsciiPunctuation() -> p += 2
                else -> p++
            }
        }
        if (!closed) return null
    } else {
        val destStart = p
        var parens = 0
        while (p < lEnd) {
            val c = source[p]
            when {
                c <= ' ' || c == '\u007F' -> break
                c == '\\' && p + 1 < lEnd && source[p + 1].isAsciiPunctuation() -> p += 2
                c == '(' -> {
                    parens++
                    if (parens > 32) return null
                    p++
                }
                c == ')' -> {
                    if (parens == 0) return null
                    parens--
                    p++
                }
                else -> p++
            }
        }
        if (parens != 0 || p == destStart) return null
    }

    val afterDestLine = l
    val afterDestPos = p
    var wsEnd = afterDestPos
    while (wsEnd < lEnd && (source[wsEnd] == ' ' || source[wsEnd] == '\t')) wsEnd++
    val destEndsAtEol = wsEnd == lEnd

    // Optional link title (preceded by whitespace or a single line break).
    var titleLine = afterDestLine
    var titlePos = wsEnd
    var titleLineEnd = lEnd
    var titleOnNextLine = false
    val hadWsBeforeTitle: Boolean
    if (destEndsAtEol) {
        if (titleLine < endLineIdx) {
            titleLine++
            titlePos = lineInfos[titleLine].contentStart.coerceIn(lines[titleLine].start, lines[titleLine].contentEnd)
            titleLineEnd = lines[titleLine].contentEnd
            while (titlePos < titleLineEnd && (source[titlePos] == ' ' || source[titlePos] == '\t')) titlePos++
            titleOnNextLine = true
            hadWsBeforeTitle = true
        } else {
            hadWsBeforeTitle = false
        }
    } else {
        hadWsBeforeTitle = wsEnd > afterDestPos
    }

    if (hadWsBeforeTitle && titlePos < titleLineEnd) {
        val openQuote = source[titlePos]
        val closeQuote = when (openQuote) {
            '"' -> '"'
            '\'' -> '\''
            '(' -> ')'
            else -> null
        }
        if (closeQuote != null) {
            titlePos++
            var titleClosed = false
            var invalidTitle = false
            while (titleLine <= endLineIdx) {
                if (titlePos >= titleLineEnd) {
                    if (titleLine == endLineIdx) break
                    titleLine++
                    titlePos = lineInfos[titleLine].contentStart.coerceIn(lines[titleLine].start, lines[titleLine].contentEnd)
                    titleLineEnd = lines[titleLine].contentEnd
                    continue
                }
                val c = source[titlePos]
                when {
                    c == '\\' && titlePos + 1 < titleLineEnd && source[titlePos + 1].isAsciiPunctuation() -> titlePos += 2
                    c == closeQuote -> {
                        titlePos++
                        titleClosed = true
                        break
                    }
                    openQuote == '(' && c == '(' -> {
                        invalidTitle = true
                        break
                    }
                    else -> titlePos++
                }
            }
            if (titleClosed && !invalidTitle) {
                while (titlePos < titleLineEnd && (source[titlePos] == ' ' || source[titlePos] == '\t')) titlePos++
                if (titlePos == titleLineEnd) {
                    labelBuilder?.let { onLabel?.invoke(normalizeLinkLabel(it, 0, it.length)) }
                    return titleLine
                }
            }
            return if (titleOnNextLine && destEndsAtEol) {
                labelBuilder?.let { onLabel?.invoke(normalizeLinkLabel(it, 0, it.length)) }
                afterDestLine
            } else {
                null
            }
        }
    }

    return if (destEndsAtEol) {
        labelBuilder?.let { onLabel?.invoke(normalizeLinkLabel(it, 0, it.length)) }
        afterDestLine
    } else {
        null
    }
}

private fun normalizeLinkLabel(text: CharSequence, start: Int, end: Int): String {
    val sb = StringBuilder(end - start)
    var inSpace = true
    for (i in start until end) {
        val c = text[i]
        if (c.isCommonMarkWhitespace()) {
            if (!inSpace) {
                sb.append(' ')
                inSpace = true
            }
        } else {
            sb.append(c)
            inSpace = false
        }
    }
    if (sb.isNotEmpty() && sb[sb.length - 1] == ' ') {
        sb.setLength(sb.length - 1)
    }
    return sb.toString().lowercase(Locale.ROOT)
}

/**
 * Invariant projection `g(s)` for CJK strong normalization: since normalization ONLY ever inserts
 * `' '` immediately after `"**"`, `g(normalized(s)) == g(s)` always holds. Comparing reference
 * keys under `g` guarantees normalization can neither break an existing reference target nor
 * accidentally collide an undefined label with an existing `[... ** x]` definition.
 */
private fun stripSpacesAfterDoubleStar(normalizedLabel: String): String {
    if (!normalizedLabel.contains("** ")) return normalizedLabel
    val sb = StringBuilder(normalizedLabel.length)
    var i = 0
    val len = normalizedLabel.length
    while (i < len) {
        val c = normalizedLabel[i]
        sb.append(c)
        if (c == '*' && sb.length >= 2 && sb[sb.length - 2] == '*') {
            while (i + 1 < len && normalizedLabel[i + 1] == ' ') {
                i++
            }
        }
        i++
    }
    return sb.toString()
}

private fun containsCjkIdeograph(source: String, start: Int, end: Int): Boolean {
    for (i in start until end) {
        val code = source[i].code
        if (code in 0x3400..0x9fff) return true
    }
    return false
}

private fun Char.isCjkPunctuation(): Boolean = this in "。，！？：；、）》】」』”’"
