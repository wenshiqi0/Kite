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
                val question = userQuestionPreview(item.blocks)
                if (question.isEmpty()) continue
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
                if (!isIgnoredUserTurnItem(item) && userQuestionPreview(item.blocks).isNotEmpty()) {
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
        return collapsedPreview(attachments.joinToString(", "), MAX_QUESTION_PREVIEW_LENGTH)
    }

    val skills = blocks.flatMap { block ->
        if (block is BlockInfo.SkillSelection) {
            block.names.map { it.trim() }.filter { it.isNotEmpty() }
        } else {
            emptyList()
        }
    }
    if (skills.isNotEmpty()) {
        return collapsedPreview(skills.joinToString(", "), MAX_QUESTION_PREVIEW_LENGTH)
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
        return collapsedPreview(attachments.joinToString(", "), MAX_ANSWER_PREVIEW_LENGTH)
    }

    return ""
}

/**
 * Collapses whitespace runs to single ASCII spaces and truncates at `maxLength` Unicode code points
 * in O(maxLength) time without splitting UTF-16 surrogate pairs.
 */
internal fun collapsedPreview(text: String, maxLength: Int): String {
    if (maxLength <= 0 || text.isEmpty()) return ""
    val out = StringBuilder(minOf(text.length, maxLength + 2))
    var count = 0
    var pendingSpace = false
    var truncated = false
    var index = 0
    while (index < text.length) {
        val cp = text.codePointAt(index)
        index += Character.charCount(cp)
        if (isPreviewWhitespace(cp)) {
            if (count > 0) pendingSpace = true
            continue
        }
        if (count >= maxLength) {
            truncated = true
            break
        }
        if (pendingSpace) {
            if (count + 1 >= maxLength) {
                truncated = true
                break
            }
            out.append(' ')
            count++
            pendingSpace = false
        }
        out.appendCodePoint(cp)
        count++
    }
    if (truncated) {
        while (out.isNotEmpty() && out[out.length - 1] == ' ') {
            out.setLength(out.length - 1)
        }
        out.append('…')
    }
    return out.toString()
}

private fun extractProsePreview(blocks: List<BlockInfo>, maxLength: Int): String {
    if (maxLength <= 0) return ""
    val out = StringBuilder(maxLength + 2)
    var count = 0
    var pendingSpace = false
    var truncated = false

    outer@ for (block in blocks) {
        if (block !is BlockInfo.Text) continue
        val text = block.text
        var sawNonWhitespaceInBlock = false
        var index = 0
        while (index < text.length) {
            val cp = text.codePointAt(index)
            index += Character.charCount(cp)
            if (isPreviewWhitespace(cp)) {
                if (count > 0) pendingSpace = true
                continue
            }
            if (!sawNonWhitespaceInBlock && count > 0) {
                pendingSpace = true
            }
            sawNonWhitespaceInBlock = true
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

    if (truncated) {
        while (out.isNotEmpty() && out[out.length - 1] == ' ') {
            out.setLength(out.length - 1)
        }
        out.append('…')
    }
    return out.toString()
}

private fun isPreviewWhitespace(codePoint: Int): Boolean =
    Character.isWhitespace(codePoint) || Character.isSpaceChar(codePoint)
