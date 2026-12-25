package io.github.wenshiqi0.kite.ui

/**
 * Repair CJK strong-closing boundaries for display, leaving stored/copy-source text intact.
 *
 * Uses the shared CommonMark container/fence scanner so fenced code blocks and indented code
 * blocks nested inside lists or blockquotes are never rewritten, while normal continuation
 * lines after wide list markers (e.g. `100. `) are still normalized.
 */
internal fun normalizeCjkStrong(source: String): String {
    if (source.length < 4 || !source.contains("**") || !source.any(Char::isCjkPunctuation)) {
        return source
    }

    val scanned = scanMarkdownStructure(source)
    val out = StringBuilder(source.length + 8)
    var opener = -1
    var inlineTicks = 0

    for (lineIdx in scanned.lines.indices) {
        val line = scanned.lines[lineIdx]
        val info = scanned.lineInfos[lineIdx]

        if (info.resetsInlineState) {
            opener = -1
            inlineTicks = 0
        }

        when (info.kind) {
            MarkdownLineKind.BLANK,
            MarkdownLineKind.FENCED_CODE,
            MarkdownLineKind.INDENTED_CODE,
            MarkdownLineKind.HTML_BLOCK,
            MarkdownLineKind.THEMATIC_BREAK,
            MarkdownLineKind.SETEXT_HEADING,
            -> {
                out.append(source, line.start, line.end)
                opener = -1
                inlineTicks = 0
                continue
            }
            MarkdownLineKind.ATX_HEADING,
            MarkdownLineKind.TABLE,
            MarkdownLineKind.PARAGRAPH,
            -> {
                val contentStart = info.contentStart.coerceIn(line.start, line.contentEnd)
                out.append(source, line.start, contentStart)
                var i = contentStart
                while (i < line.contentEnd) {
                    val c = source[i]
                    if (c == '\\') {
                        val stop = minOf(i + 2, line.contentEnd)
                        out.append(source, i, stop)
                        i = stop
                        continue
                    }
                    if (c == '`') {
                        var end = i
                        while (end < line.contentEnd && source[end] == '`') end++
                        val count = end - i
                        if (inlineTicks == 0) inlineTicks = count else if (inlineTicks == count) inlineTicks = 0
                        out.append(source, i, end)
                        i = end
                        continue
                    }
                    if (info.kind == MarkdownLineKind.TABLE && inlineTicks == 0 && c == '|') {
                        opener = -1
                        out.append(c)
                        i++
                        continue
                    }
                    if (inlineTicks == 0 && (c == '<' || (c == ']' && i + 1 < line.contentEnd && source[i + 1] == '('))) {
                        val target = if (c == '<') '>' else ')'
                        val stop = source.indexOf(target, i + 1)
                        if (stop in (i + 1) until line.contentEnd) {
                            out.append(source, i, stop + 1)
                            i = stop + 1
                            continue
                        }
                    }
                    if (inlineTicks == 0 && c == '*') {
                        var end = i
                        while (end < line.contentEnd && source[end] == '*') end++
                        if (end - i == 2) {
                            val before = if (i > contentStart) source[i - 1] else if (!info.resetsInlineState && i > 0) source[i - 1] else null
                            val after = if (end < line.contentEnd) source[end] else null
                            val hasCjkBody = opener >= 0 && containsCjkIdeograph(source, opener + 2, i)
                            val cjkClose = opener >= 0 &&
                                before != null &&
                                before.isCjkPunctuation() &&
                                after?.isLetterOrDigit() == true &&
                                hasCjkBody
                            val closes = opener >= 0 &&
                                before != null &&
                                !before.isWhitespace() &&
                                (after == null || after.isWhitespace() || !before.isCjkPunctuation() || after.isCjkPunctuation())
                            out.append("**")
                            if (cjkClose) {
                                out.append(' ')
                                opener = -1
                            } else if (closes) {
                                opener = -1
                            } else if (after != null && !after.isWhitespace()) {
                                opener = i
                            }
                            i = end
                            continue
                        }
                        out.append(source, i, end)
                        i = end
                        continue
                    }
                    out.append(c)
                    i++
                }
                // Preserve exact original line break (LF, CRLF, CR, or none).
                out.append(source, line.contentEnd, line.end)
            }
        }
    }
    return out.toString()
}

private fun containsCjkIdeograph(source: String, start: Int, end: Int): Boolean {
    for (i in start until end) {
        val code = source[i].code
        if (code in 0x3400..0x9fff) return true
    }
    return false
}

private fun Char.isCjkPunctuation(): Boolean = this in "。，！？：；、）》】」』”’"
