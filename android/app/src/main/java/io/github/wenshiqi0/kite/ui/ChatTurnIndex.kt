package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole

const val MAX_QUESTION_PREVIEW_LENGTH = 80
const val MAX_ANSWER_PREVIEW_LENGTH = 96

/** One real user dialogue turn indexed by its stable user ChatEntry.key. */
data class TurnStop(
    val key: String,
    val question: String,
    val answer: String,
)

internal data class TurnUpdateOutcome(
    val turns: List<TurnStop>,
    val incremental: Boolean,
)

/**
 * Builds the chronological turn index from projected timeline rows.
 * Skips tool groups, tool/error roles, global instructions, pure skill context, and empty prompts.
 * Prefers the latest non-empty final assistant reply, falling back to the latest intermediate reply.
 */
fun buildTurns(rows: List<ChatEntry>): List<TurnStop> {
    if (rows.isEmpty()) return emptyList()
    val stops = ArrayList<TurnStop>()
    var currentFinalAnswer: String? = null
    var currentAnyAnswer: String? = null

    fun finalizeCurrentTurn() {
        if (stops.isEmpty()) return
        val answer = currentFinalAnswer ?: currentAnyAnswer ?: ""
        if (answer.isNotEmpty()) {
            val lastIndex = stops.lastIndex
            val current = stops[lastIndex]
            stops[lastIndex] = current.copy(answer = answer)
        }
        currentFinalAnswer = null
        currentAnyAnswer = null
    }

    for (entry in rows) {
        val item = (entry as? ChatEntry.Message)?.message ?: continue
        when (item.role) {
            ItemRole.USER -> {
                if (isIgnoredUserTurnItem(item)) continue
                if (!hasSubstantiveUserContent(item.blocks)) continue
                val question = userQuestionPreview(item.blocks)
                finalizeCurrentTurn()
                stops.add(TurnStop(key = entry.key, question = question, answer = ""))
            }
            ItemRole.ASSISTANT -> {
                if (stops.isEmpty() || item.isSkillContextOnly || item.tool != null) continue
                val preview = assistantAnswerPreview(item.blocks)
                if (preview.isEmpty()) continue
                currentAnyAnswer = preview
                if (!item.intermediate) {
                    currentFinalAnswer = preview
                }
            }
            ItemRole.TOOL, ItemRole.ERROR -> Unit
        }
    }

    finalizeCurrentTurn()
    return stops
}

/**
 * Updates an existing turn index using an explicit timeline change snapshot.
 * Only performs an O(trailing turn) update when `snapshot.change` proves an in-place tail-only
 * assistant update from a continuous base version; otherwise performs a full rebuild.
 */
fun updateTurns(old: List<TurnStop>, snapshot: TimelineSnapshot): List<TurnStop> =
    updateTurnsDetailed(old, snapshot.change.from, snapshot).turns

/**
 * Version-checked overload ensuring `snapshot.change.from` matches the caller's last indexed version
 * before taking the trailing-turn incremental fast path.
 */
fun updateTurns(
    old: List<TurnStop>,
    indexedVersion: TimelineVersion?,
    snapshot: TimelineSnapshot,
): List<TurnStop> = updateTurnsDetailed(old, indexedVersion, snapshot).turns

internal fun updateTurnsDetailed(
    old: List<TurnStop>,
    indexedVersion: TimelineVersion?,
    snapshot: TimelineSnapshot,
): TurnUpdateOutcome {
    val rows = snapshot.rows
    val change = snapshot.change
    if (!canTakeTrailingFastPath(old, indexedVersion, snapshot)) {
        return TurnUpdateOutcome(buildTurns(rows), incremental = false)
    }

    val lastStop = old.last()
    var currentFinalAnswer: String? = null
    var currentAnyAnswer: String? = null
    var foundStop = false

    for (index in rows.lastIndex downTo 0) {
        val entry = rows[index]
        if (entry.key == lastStop.key) {
            if (index == rows.lastIndex) {
                return TurnUpdateOutcome(buildTurns(rows), incremental = false)
            }
            val item = (entry as? ChatEntry.Message)?.message
                ?: return TurnUpdateOutcome(buildTurns(rows), incremental = false)
            if (item.role != ItemRole.USER || isIgnoredUserTurnItem(item)) {
                return TurnUpdateOutcome(buildTurns(rows), incremental = false)
            }
            foundStop = true
            break
        }
        val item = (entry as? ChatEntry.Message)?.message ?: continue
        when (item.role) {
            ItemRole.USER -> {
                if (!isIgnoredUserTurnItem(item) && hasSubstantiveUserContent(item.blocks)) {
                    return TurnUpdateOutcome(buildTurns(rows), incremental = false)
                }
            }
            ItemRole.ASSISTANT -> {
                if (item.isSkillContextOnly || item.tool != null) continue
                val preview = assistantAnswerPreview(item.blocks)
                if (preview.isEmpty()) continue
                if (currentAnyAnswer == null) {
                    currentAnyAnswer = preview
                }
                if (!item.intermediate && currentFinalAnswer == null) {
                    currentFinalAnswer = preview
                }
            }
            ItemRole.TOOL, ItemRole.ERROR -> Unit
        }
    }

    if (!foundStop) {
        return TurnUpdateOutcome(buildTurns(rows), incremental = false)
    }

    val nextAnswer = currentFinalAnswer ?: currentAnyAnswer ?: ""
    if (nextAnswer == lastStop.answer) {
        return TurnUpdateOutcome(old, incremental = true)
    }
    val updated = ArrayList<TurnStop>(old.size)
    for (i in 0 until old.lastIndex) {
        updated.add(old[i])
    }
    updated.add(lastStop.copy(answer = nextAnswer))
    return TurnUpdateOutcome(updated, incremental = true)
}

private fun canTakeTrailingFastPath(
    old: List<TurnStop>,
    indexedVersion: TimelineVersion?,
    snapshot: TimelineSnapshot,
): Boolean {
    val change = snapshot.change
    val rows = snapshot.rows
    if (old.isEmpty() || rows.isEmpty()) return false
    if (change.reset || !change.tailOnly) return false
    val from = change.from ?: return false
    if (indexedVersion == null || from != indexedVersion) return false
    if (from.context != change.to.context) return false
    if (change.prepended.isNotEmpty()) return false
    val tailIndex = rows.lastIndex
    if (change.edits.isNotEmpty()) {
        val allTailEdits = change.edits.all { edit ->
            !edit.oldRows.isEmpty() && !edit.newRows.isEmpty() &&
                edit.oldRows.first == tailIndex && edit.oldRows.last == tailIndex &&
                edit.newRows.first == tailIndex && edit.newRows.last == tailIndex
        }
        if (!allTailEdits) return false
    }
    val tailEntry = rows[tailIndex] as? ChatEntry.Message ?: return false
    if (tailEntry.message.role != ItemRole.ASSISTANT) return false
    if (tailEntry.key == old.last().key) return false
    return true
}

private fun isIgnoredUserTurnItem(item: ItemInfo): Boolean =
    isGlobalInstructionsMessage(item) || item.isSkillContextOnly || item.tool != null

private fun hasNonWhitespace(text: String): Boolean {
    var i = 0
    while (i < text.length) {
        val cp = text.codePointAt(i)
        if (!isPreviewWhitespace(cp)) return true
        i += Character.charCount(cp)
    }
    return false
}

private fun hasSubstantiveUserContent(blocks: List<BlockInfo>): Boolean {
    for (block in blocks) {
        when (block) {
            is BlockInfo.Text -> if (hasNonWhitespace(block.text)) return true
            is BlockInfo.QuestionReply -> if (hasNonWhitespace(block.reply.answer) || hasNonWhitespace(block.reply.question)) return true
            is BlockInfo.Attachment -> if (hasNonWhitespace(block.file.name)) return true
            is BlockInfo.SkillSelection -> if (block.names.any(::hasNonWhitespace)) return true
            else -> Unit
        }
    }
    return false
}

private fun userQuestionPreview(blocks: List<BlockInfo>): String {
    val prose = extractProsePreview(blocks, MAX_QUESTION_PREVIEW_LENGTH)
    if (prose.isNotEmpty()) return prose

    for (block in blocks) {
        if (block is BlockInfo.QuestionReply) {
            val answer = collapsedPreview(block.reply.answer, MAX_QUESTION_PREVIEW_LENGTH)
            if (answer.isNotEmpty()) return answer
            val question = collapsedPreview(block.reply.question, MAX_QUESTION_PREVIEW_LENGTH)
            if (question.isNotEmpty()) return question
        }
    }

    val attachments = blocks.mapNotNull { block ->
        (block as? BlockInfo.Attachment)?.file?.name?.trim()?.takeIf { it.isNotEmpty() }
    }
    if (attachments.isNotEmpty()) {
        return collapsedPlainText(attachments.joinToString(", "), MAX_QUESTION_PREVIEW_LENGTH)
    }

    val skills = blocks.flatMap { block ->
        if (block is BlockInfo.SkillSelection) {
            block.names.map { it.trim() }.filter { it.isNotEmpty() }
        } else {
            emptyList()
        }
    }
    if (skills.isNotEmpty()) {
        return collapsedPlainText(skills.joinToString(", "), MAX_QUESTION_PREVIEW_LENGTH)
    }

    return ""
}

private fun assistantAnswerPreview(blocks: List<BlockInfo>): String {
    val prose = extractProsePreview(blocks, MAX_ANSWER_PREVIEW_LENGTH)
    if (prose.isNotEmpty()) return prose

    for (block in blocks) {
        if (block is BlockInfo.QuestionReply) {
            val answer = collapsedPreview(block.reply.answer, MAX_ANSWER_PREVIEW_LENGTH)
            if (answer.isNotEmpty()) return answer
        }
    }

    val attachments = blocks.mapNotNull { block ->
        (block as? BlockInfo.Attachment)?.file?.name?.trim()?.takeIf { it.isNotEmpty() }
    }
    if (attachments.isNotEmpty()) {
        return collapsedPlainText(attachments.joinToString(", "), MAX_ANSWER_PREVIEW_LENGTH)
    }

    return ""
}

/**
 * Collapses whitespace runs to single ASCII spaces and truncates at `maxLength` Unicode code points
 * WITHOUT stripping Markdown syntax (used for literal attachment filenames and skill names).
 */
internal fun collapsedPlainText(text: String, maxLength: Int): String {
    if (maxLength <= 0 || text.isEmpty()) return ""
    val sliceLimit = previewSliceLimit(maxLength)
    val hadOverflow = text.length > sliceLimit
    val slice = safeSlicePrefix(text, sliceLimit)
    return collapseAndTruncatePreview(listOf(slice), maxLength, hadOverflow)
}

/**
 * Strips Markdown formatting (§4.4 plain-text previews), collapses whitespace runs to single
 * ASCII spaces, and truncates at `maxLength` Unicode code points in O(maxLength) bounded time
 * without splitting UTF-16 surrogate pairs.
 */
internal fun collapsedPreview(text: String, maxLength: Int): String {
    if (maxLength <= 0 || text.isEmpty()) return ""
    val sliceLimit = previewSliceLimit(maxLength)
    val hadOverflow = text.length > sliceLimit
    val cleaned = stripMarkdownForPreview(safeSlicePrefix(text, sliceLimit))
    return collapseAndTruncatePreview(listOf(cleaned), maxLength, hadOverflow)
}

private fun extractProsePreview(blocks: List<BlockInfo>, maxLength: Int): String {
    if (maxLength <= 0) return ""
    var remainingSource = previewSliceLimit(maxLength)
    val cleanedParts = ArrayList<String>(blocks.size)
    var hadOverflow = false
    for (block in blocks) {
        if (block !is BlockInfo.Text) continue
        val text = block.text
        if (text.isEmpty()) continue
        if (remainingSource <= 0) {
            hadOverflow = true
            break
        }
        val slice = if (text.length > remainingSource) {
            hadOverflow = true
            safeSlicePrefix(text, remainingSource)
        } else {
            text
        }
        remainingSource -= slice.length
        val cleaned = stripMarkdownForPreview(slice)
        if (cleaned.isNotEmpty()) {
            cleanedParts += cleaned
        }
        if (hadOverflow) break
    }
    if (cleanedParts.isEmpty()) return ""
    return collapseAndTruncatePreview(cleanedParts, maxLength, hadOverflow)
}

private fun previewSliceLimit(maxLength: Int): Int = maxOf(maxLength * 6, 1024)

private fun safeSlicePrefix(text: String, limit: Int): String {
    if (text.length <= limit) return text
    var end = limit
    if (end > 0 && Character.isHighSurrogate(text[end - 1])) {
        end--
    }
    return text.substring(0, end)
}

private fun collapseAndTruncatePreview(parts: List<String>, maxLength: Int, sourceHadMore: Boolean): String {
    val out = StringBuilder(maxLength + 2)
    var count = 0
    var pendingSpace = false
    var truncated = false

    outer@ for (text in parts) {
        var sawNonWhitespaceInPart = false
        var index = 0
        while (index < text.length) {
            val cp = text.codePointAt(index)
            index += Character.charCount(cp)
            if (isPreviewWhitespace(cp)) {
                if (count > 0) pendingSpace = true
                continue
            }
            if (!sawNonWhitespaceInPart && count > 0) {
                pendingSpace = true
            }
            sawNonWhitespaceInPart = true
            if (count >= maxLength) {
                truncated = true
                break@outer
            }
            if (pendingSpace) {
                if (count + 1 >= maxLength) {
                    truncated = true
                    break@outer
                }
                out.append(' ')
                count++
                pendingSpace = false
            }
            out.appendCodePoint(cp)
            count++
        }
    }

    if (truncated || (sourceHadMore && count >= maxLength)) {
        while (out.isNotEmpty() && out[out.length - 1] == ' ') {
            out.setLength(out.length - 1)
        }
        out.append('…')
    }
    return out.toString()
}

private val MD_STRIKE_REGEX = Regex("""~~(.+?)~~""")
private val MD_BOLD_ITALIC_STAR = Regex("""\*\*\*(\S(?:.*?\S)?)\*\*\*""")
private val MD_BOLD_STAR = Regex("""\*\*(\S(?:.*?\S)?)\*\*""")
private val MD_ITALIC_STAR = Regex("""(?<!\*)\*(\S(?:[^*]*?\S)?)\*(?!\*)""")
private val MD_BOLD_ITALIC_UNDER = Regex("""(?<![\p{L}\p{N}])___(\S(?:.*?\S)?)___(?![\p{L}\p{N}])""")
private val MD_BOLD_UNDER = Regex("""(?<![\p{L}\p{N}])__(\S(?:.*?\S)?)__(?![\p{L}\p{N}])""")
private val MD_ITALIC_UNDER = Regex("""(?<![\p{L}\p{N}_])_(\S(?:[^_]*?\S)?)_(?![\p{L}\p{N}_])""")
private val MD_ESCAPE_REGEX = Regex("""\\([\\`*_{}\[\]()#+\-.!>~|])""")
private val MD_HEADING_PREFIX = Regex("""^#{1,6}(?:[ \t]+|$)""")
private val MD_HEADING_SUFFIX = Regex("""[ \t]+#+$""")
private val MD_UNORDERED_LIST_PREFIX = Regex("""^[-*+][ \t]+(?:\[[ xX]][ \t]+)?""")
private val MD_ORDERED_LIST_PREFIX = Regex("""^\d+[.)][ \t]+""")
private val MD_HR_LINE = Regex("""^(?:-[ \t]*){3,}$|^(?:\*[ \t]*){3,}$|^(?:_[ \t]*){3,}$""")
private val MD_REF_DEF_LINE = Regex("""^\[[^\]]+]:[ \t]*\S.*$""")
private val MD_REF_DEF_LABEL_ONLY = Regex("""^\[[^\]]+]:$""")
private val MD_REF_DEST_LINE = Regex("""^(?:<[^<>\r\n]*>|\S+)(?:[ \t]+(?:"[^"]*"|'[^']*'|\([^)]*\)))?$""")

private fun stripLeadingBlockquotes(trimmedLine: String, maxCount: Int = Int.MAX_VALUE): Pair<String, Int> {
    var line = trimmedLine
    var stripped = 0
    while (stripped < maxCount && line.startsWith(">")) {
        line = line.substring(1).trimStart(' ', '\t')
        stripped++
    }
    return line to stripped
}

private fun hasPotentialMarkdownSyntax(text: String): Boolean {
    var lineStart = true
    for (ch in text) {
        if (ch == '\n' || ch == '\r') {
            lineStart = true
            continue
        }
        if (ch == '#' || ch == '*' || ch == '_' || ch == '`' || ch == '~' || ch == '[' || ch == '>' || ch == '\\') {
            return true
        }
        if (lineStart) {
            if (ch == ' ' || ch == '\t') continue
            if (ch == '-' || ch == '+' || ch in '0'..'9') return true
            lineStart = false
        }
    }
    return false
}

/**
 * CommonMark opening fence check: 3+ backticks whose info string contains NO backticks
 * (so inline triple-backtick code spans like ```ChatPane.swift``` are NOT treated as fences),
 * or 3+ tildes. Returns (fenceChar, fenceCount) or null.
 */
private fun parseFenceOpen(trimmedLine: String): Pair<Char, Int>? {
    if (trimmedLine.length < 3) return null
    val ch = trimmedLine[0]
    if (ch != '`' && ch != '~') return null
    var count = 0
    while (count < trimmedLine.length && trimmedLine[count] == ch) count++
    if (count < 3) return null
    if (ch == '`' && trimmedLine.indexOf('`', count) != -1) return null
    return ch to count
}

private fun isFenceClose(trimmedLine: String, fenceChar: Char, fenceCount: Int): Boolean {
    if (trimmedLine.length < fenceCount || trimmedLine[0] != fenceChar) return false
    var count = 0
    while (count < trimmedLine.length && trimmedLine[count] == fenceChar) count++
    return count >= fenceCount && count == trimmedLine.length
}

internal fun stripMarkdownForPreview(text: String): String {
    if (text.isEmpty() || !hasPotentialMarkdownSyntax(text)) return text
    val out = StringBuilder(text.length)
    val proseBuffer = StringBuilder(text.length)
    var fenceChar: Char? = null
    var fenceCount = 0
    var fenceQuoteDepth = 0
    var expectingRefDefDest = false

    fun flushProse() {
        if (proseBuffer.isEmpty()) return
        val cleaned = stripInlineMarkdown(proseBuffer.toString())
        proseBuffer.setLength(0)
        if (cleaned.isNotEmpty()) {
            if (out.isNotEmpty()) out.append(' ')
            out.append(cleaned)
        }
    }

    var lineStart = 0
    while (lineStart <= text.length) {
        var lineEnd = lineStart
        while (lineEnd < text.length && text[lineEnd] != '\n' && text[lineEnd] != '\r') {
            lineEnd++
        }
        val trimmed = text.substring(lineStart, lineEnd).trim()
        val activeFence = fenceChar
        if (activeFence != null) {
            expectingRefDefDest = false
            // Strip at most the opening fence's blockquote depth so literal code like `>= 10` is preserved.
            val unquoted = if (fenceQuoteDepth > 0) {
                stripLeadingBlockquotes(trimmed, maxCount = fenceQuoteDepth).first
            } else {
                trimmed
            }
            if (isFenceClose(unquoted, activeFence, fenceCount)) {
                fenceChar = null
                fenceCount = 0
                fenceQuoteDepth = 0
            } else if (unquoted.isNotEmpty()) {
                if (out.isNotEmpty()) out.append(' ')
                out.append(unquoted)
            }
        } else if (trimmed.isEmpty()) {
            expectingRefDefDest = false
        } else {
            val (unquoted, quoteDepth) = stripLeadingBlockquotes(trimmed)
            if (expectingRefDefDest) {
                expectingRefDefDest = false
                if (unquoted.isNotEmpty() &&
                    parseFenceOpen(unquoted) == null &&
                    !MD_HR_LINE.matches(unquoted) &&
                    !MD_HEADING_PREFIX.containsMatchIn(unquoted) &&
                    MD_REF_DEST_LINE.matches(unquoted)
                ) {
                    if (lineEnd >= text.length) break
                    lineStart = if (text[lineEnd] == '\r' && lineEnd + 1 < text.length && text[lineEnd + 1] == '\n') {
                        lineEnd + 2
                    } else {
                        lineEnd + 1
                    }
                    continue
                }
            }
            if (MD_REF_DEF_LABEL_ONLY.matches(unquoted)) {
                expectingRefDefDest = true
            } else {
                val openFence = parseFenceOpen(unquoted)
                if (openFence != null) {
                    flushProse()
                    fenceChar = openFence.first
                    fenceCount = openFence.second
                    fenceQuoteDepth = quoteDepth
                } else {
                    val strippedLine = stripBlockPrefixes(trimmed)
                    if (strippedLine.isNotEmpty()) {
                        val nestedFence = parseFenceOpen(strippedLine)
                        if (nestedFence != null) {
                            flushProse()
                            fenceChar = nestedFence.first
                            fenceCount = nestedFence.second
                            fenceQuoteDepth = quoteDepth
                        } else {
                            if (proseBuffer.isNotEmpty()) proseBuffer.append(' ')
                            proseBuffer.append(strippedLine)
                        }
                    }
                }
            }
        }
        if (lineEnd >= text.length) break
        lineStart = if (text[lineEnd] == '\r' && lineEnd + 1 < text.length && text[lineEnd + 1] == '\n') {
            lineEnd + 2
        } else {
            lineEnd + 1
        }
    }
    flushProse()
    return out.toString()
}

private fun stripBlockPrefixes(trimmedLine: String): String {
    var line = trimmedLine
    if (line.isEmpty() || MD_HR_LINE.matches(line) || MD_REF_DEF_LINE.matches(line) || MD_REF_DEF_LABEL_ONLY.matches(line)) return ""

    // Repeatedly strip nested block prefixes (e.g. "> - ### Heading", "1. > Title", "- ### Heading").
    var strippedBlock = true
    while (strippedBlock && line.isNotEmpty()) {
        strippedBlock = false
        if (MD_HR_LINE.matches(line) || MD_REF_DEF_LINE.matches(line) || MD_REF_DEF_LABEL_ONLY.matches(line)) return ""
        if (line.startsWith(">")) {
            line = line.substring(1).trimStart(' ', '\t')
            strippedBlock = true
            continue
        }
        if (line.startsWith("#")) {
            val withoutHeading = MD_HEADING_PREFIX.replace(line, "")
            if (withoutHeading.length != line.length) {
                line = MD_HEADING_SUFFIX.replace(withoutHeading, "").trimStart()
                strippedBlock = true
                continue
            }
        }
        val withoutUnordered = MD_UNORDERED_LIST_PREFIX.replace(line, "")
        if (withoutUnordered.length != line.length) {
            line = withoutUnordered.trimStart()
            strippedBlock = true
            continue
        }
        val withoutOrdered = MD_ORDERED_LIST_PREFIX.replace(line, "")
        if (withoutOrdered.length != line.length) {
            line = withoutOrdered.trimStart()
            strippedBlock = true
            continue
        }
    }
    return line
}

private fun stripInlineMarkdown(rawProse: String): String {
    var line = rawProse.trim()
    if (line.isEmpty()) return ""

    // Images & links first: supports nested labels (`[![Build](a.svg)](ci)`), balanced URL parens,
    // truncated destinations, and strict O(N) bracket/code-span matching.
    if ('[' in line) {
        line = stripLinksAndImages(line)
    }

    // Protect inline code spans from emphasis/escape stripping so `` `__init__.py` `` and `` `a*b*c` ``
    // remain intact while still allowing surrounding emphasis like `` **`__init__.py`** `` to strip cleanly.
    val codeLiterals = ArrayList<String>()
    if ('`' in line) {
        line = extractInlineCodeSpans(line, codeLiterals)
    }

    // Strikethrough & emphasis (runs over joined prose so multiline `**first\nsecond**` strips cleanly)
    if ('~' in line) {
        line = MD_STRIKE_REGEX.replace(line, "$1")
    }
    if ('*' in line) {
        line = MD_BOLD_ITALIC_STAR.replace(line, "$1")
        line = MD_BOLD_STAR.replace(line, "$1")
        line = MD_ITALIC_STAR.replace(line, "$1")
        if ("**" in line) {
            line = line.replace("**", "")
        }
    }
    if ('_' in line) {
        line = MD_BOLD_ITALIC_UNDER.replace(line, "$1")
        line = MD_BOLD_UNDER.replace(line, "$1")
        line = MD_ITALIC_UNDER.replace(line, "$1")
    }
    if ('\\' in line) {
        line = MD_ESCAPE_REGEX.replace(line, "$1")
    }
    if (codeLiterals.isNotEmpty()) {
        line = restoreInlineCodeSpans(line, codeLiterals)
    }
    return line.trim()
}

private const val CODE_SPAN_START = '\uE000'
private const val CODE_SPAN_END = '\uE001'

private fun extractInlineCodeSpans(line: String, literals: MutableList<String>): String {
    val canPlaceholder = CODE_SPAN_START !in line && CODE_SPAN_END !in line
    val spanEnd = precomputeCodeSpanEnds(line)
    val out = StringBuilder(line.length)
    var i = 0
    while (i < line.length) {
        val ch = line[i]
        if (ch == '\\' && i + 1 < line.length) {
            out.append(ch).append(line[i + 1])
            i += 2
            continue
        }
        if (ch == '`') {
            var tickEnd = i
            while (tickEnd < line.length && line[tickEnd] == '`') tickEnd++
            val ticks = tickEnd - i
            val closeEnd = spanEnd[i]
            if (closeEnd != -1) {
                val inner = line.substring(tickEnd, closeEnd - ticks)
                if (canPlaceholder) {
                    val idx = literals.size
                    literals.add(inner)
                    out.append(CODE_SPAN_START).append(idx).append(CODE_SPAN_END)
                } else {
                    out.append(inner)
                }
                i = closeEnd
            } else {
                // Unmatched/truncated backtick delimiter: drop bare backticks.
                i = tickEnd
            }
            continue
        }
        out.append(ch)
        i++
    }
    return out.toString()
}

private fun restoreInlineCodeSpans(text: String, literals: List<String>): String {
    val out = StringBuilder(text.length + 16)
    var i = 0
    while (i < text.length) {
        if (text[i] == CODE_SPAN_START) {
            val endIdx = text.indexOf(CODE_SPAN_END, i + 1)
            if (endIdx != -1) {
                val slot = text.substring(i + 1, endIdx).toIntOrNull()
                if (slot != null && slot in literals.indices) {
                    out.append(literals[slot])
                    i = endIdx + 1
                    continue
                }
            }
        }
        out.append(text[i])
        i++
    }
    return out.toString()
}

private fun stripLinksAndImages(line: String, depth: Int = 0): String {
    if (depth > 8 || '[' !in line) return line
    val codeSpanEnd = precomputeCodeSpanEnds(line)
    val matchingBracket = precomputeMatchingBrackets(line, codeSpanEnd)
    val out = StringBuilder(line.length)
    var i = 0
    while (i < line.length) {
        val ch = line[i]
        if (ch == '\\' && i + 1 < line.length) {
            out.append(ch).append(line[i + 1])
            i += 2
            continue
        }
        if (ch == '`') {
            val closeEnd = codeSpanEnd[i]
            if (closeEnd != -1) {
                out.append(line, i, closeEnd)
                i = closeEnd
            } else {
                var tickEnd = i
                while (tickEnd < line.length && line[tickEnd] == '`') tickEnd++
                out.append(line, i, tickEnd)
                i = tickEnd
            }
            continue
        }
        val isImage = ch == '!' && i + 1 < line.length && line[i + 1] == '['
        if (isImage || ch == '[') {
            val openIdx = if (isImage) i + 1 else i
            val labelEnd = matchingBracket[openIdx]
            if (labelEnd != -1 && labelEnd + 1 < line.length) {
                val next = line[labelEnd + 1]
                if (next == '(') {
                    val destEnd = findBalancedParenEnd(line, labelEnd + 2)
                    val label = stripLinksAndImages(line.substring(openIdx + 1, labelEnd), depth + 1)
                    out.append(label)
                    i = if (destEnd != -1) destEnd + 1 else line.length
                    continue
                }
                if (next == '[') {
                    val refEnd = matchingBracket[labelEnd + 1]
                    val label = stripLinksAndImages(line.substring(openIdx + 1, labelEnd), depth + 1)
                    out.append(label)
                    i = if (refEnd != -1) refEnd + 1 else line.length
                    continue
                }
            }
        }
        out.append(ch)
        i++
    }
    return out.toString()
}

/** O(N) code-span end matcher (stores exclusive end index for each opening backtick run). */
private fun precomputeCodeSpanEnds(text: String): IntArray {
    val spanEnd = IntArray(text.length) { -1 }
    if ('`' !in text) return spanEnd
    val runsByLen = HashMap<Int, ArrayDeque<Int>>()
    var i = 0
    while (i < text.length) {
        if (text[i] == '\\' && i + 1 < text.length) {
            i += 2
            continue
        }
        if (text[i] == '`') {
            var j = i
            while (j < text.length && text[j] == '`') j++
            val len = j - i
            runsByLen.getOrPut(len) { ArrayDeque() }.addLast(i)
            i = j
        } else {
            i++
        }
    }
    i = 0
    while (i < text.length) {
        if (text[i] == '\\' && i + 1 < text.length) {
            i += 2
            continue
        }
        if (text[i] == '`') {
            var j = i
            while (j < text.length && text[j] == '`') j++
            val len = j - i
            val queue = runsByLen[len]
            while (queue != null && queue.isNotEmpty() && queue.first() <= i) queue.removeFirst()
            val closeStart = queue?.firstOrNull()
            if (closeStart != null) {
                queue.removeFirst()
                spanEnd[i] = closeStart + len
                i = closeStart + len
            } else {
                i = j
            }
        } else {
            i++
        }
    }
    return spanEnd
}

/** O(N) stack-based bracket matching (skipping `\` escapes and inline code spans). */
private fun precomputeMatchingBrackets(text: String, codeSpanEnd: IntArray): IntArray {
    val match = IntArray(text.length) { -1 }
    val stack = IntArray(text.length)
    var top = 0
    var i = 0
    while (i < text.length) {
        val ch = text[i]
        if (ch == '\\' && i + 1 < text.length) {
            i += 2
            continue
        }
        if (ch == '`') {
            val closeEnd = codeSpanEnd[i]
            if (closeEnd != -1) {
                i = closeEnd
            } else {
                while (i < text.length && text[i] == '`') i++
            }
            continue
        }
        if (ch == '[') {
            stack[top++] = i
        } else if (ch == ']' && top > 0) {
            match[stack[--top]] = i
        }
        i++
    }
    return match
}

private fun findBalancedParenEnd(text: String, start: Int): Int {
    var depth = 1
    var i = start
    while (i < text.length) {
        val ch = text[i]
        if (ch == '\\' && i + 1 < text.length) {
            i += 2
            continue
        }
        if (ch == '(') {
            depth++
        } else if (ch == ')') {
            depth--
            if (depth == 0) return i
        }
        i++
    }
    return -1
}

private fun isPreviewWhitespace(codePoint: Int): Boolean =
    Character.isWhitespace(codePoint) || Character.isSpaceChar(codePoint)
