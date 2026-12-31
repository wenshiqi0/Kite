package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ReferenceInfo
import io.github.wenshiqi0.kite.core.ToolDetailInfo
import io.github.wenshiqi0.kite.core.ToolInfo
import java.util.Locale
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlin.coroutines.coroutineContext

/**
 * Row-level match summary returned in latest-first order.
 * `itemIds` records ONLY the specific ItemInfo IDs within the row that actually matched,
 * enabling accurate boundary-merged work-group attribution for N3.
 */
data class FindHit(
    val rowKey: String,
    val count: Int,
    val itemIds: Set<String>,
)

/**
 * Searches loaded timeline rows for literal case-insensitive matches in latest-first order.
 * - Always skips global instruction envelopes.
 * - Default mode scans text, question replies, attachment names, and selected skill names.
 * - `includeTools == true` additionally scans tool groups, inline tool metadata/arguments/output,
 *   and skill context blocks without ever fetching deferred remote attachments or tool details.
 * - Cooperatively checks cancellation on every row, work-group item, and block.
 */
suspend fun search(
    rows: List<ChatEntry>,
    query: String,
    includeTools: Boolean,
): List<FindHit> {
    val needle = query.trim()
    if (needle.isEmpty() || rows.isEmpty()) return emptyList()

    val job = coroutineContext[Job]
    val hits = ArrayList<FindHit>()
    for (index in rows.lastIndex downTo 0) {
        job?.ensureActive()
        val hit = matchRow(rows[index], needle, includeTools, job)
        if (hit != null) {
            hits.add(hit)
        }
    }
    return hits
}

/** Computes the next/previous cyclic hit index for a result list of size `count`. */
internal fun steppedHitIndex(current: Int?, count: Int, forward: Boolean): Int? {
    if (count <= 0) return null
    if (current == null || current !in 0 until count) {
        return if (forward) 0 else count - 1
    }
    return if (forward) {
        (current + 1) % count
    } else {
        (current - 1 + count) % count
    }
}

private fun matchRow(
    entry: ChatEntry,
    needle: String,
    includeTools: Boolean,
    job: Job?,
): FindHit? = when (entry) {
    is ChatEntry.Message -> {
        val item = entry.message
        if (isGlobalInstructionsMessage(item)) {
            null
        } else {
            val count = countItemMatches(item, needle, includeTools, job)
            if (count > 0) FindHit(rowKey = entry.key, count = count, itemIds = setOf(item.id)) else null
        }
    }
    is ChatEntry.Work -> {
        if (!includeTools) {
            null
        } else {
            var total = 0
            var matchedIds: LinkedHashSet<String>? = null
            for (item in entry.messages) {
                job?.ensureActive()
                val itemCount = countItemMatches(item, needle, includeTools = true, job = job)
                if (itemCount > 0) {
                    total += itemCount
                    val ids = matchedIds ?: LinkedHashSet<String>().also { matchedIds = it }
                    ids.add(item.id)
                }
            }
            val ids = matchedIds
            if (total > 0 && ids != null) {
                FindHit(rowKey = entry.key, count = total, itemIds = ids)
            } else {
                null
            }
        }
    }
}

private fun countItemMatches(
    item: ItemInfo,
    needle: String,
    includeTools: Boolean,
    job: Job?,
): Int = countBlocksMatches(item.blocks, needle, includeTools, job)

private fun countBlocksMatches(
    blocks: List<BlockInfo>,
    needle: String,
    includeTools: Boolean,
    job: Job?,
): Int {
    var count = 0
    for (block in blocks) {
        job?.ensureActive()
        count += when (block) {
            is BlockInfo.Text -> countLiteralMatches(block.text, needle, job)
            is BlockInfo.QuestionReply ->
                countLiteralMatches(block.reply.question, needle, job) +
                    countLiteralMatches(block.reply.answer, needle, job)
            is BlockInfo.SkillSelection -> {
                var sum = 0
                for (name in block.names) {
                    sum += countLiteralMatches(name, needle, job)
                }
                sum
            }
            is BlockInfo.Attachment -> countLiteralMatches(block.file.name, needle, job)
            is BlockInfo.Tool -> if (includeTools) countToolMatches(block.tool, needle, job) else 0
            is BlockInfo.SkillContext -> if (includeTools) {
                countLiteralMatches(block.name, needle, job) +
                    countLiteralMatches(block.path, needle, job) +
                    countLiteralMatches(block.content, needle, job)
            } else {
                0
            }
            is BlockInfo.Embed -> when (val ref = block.reference) {
                is ReferenceInfo.Snapshot -> countBlocksMatches(ref.blocks, needle, includeTools, job)
                is ReferenceInfo.Live -> 0
            }
        }
    }
    return count
}

private fun countToolMatches(tool: ToolInfo, needle: String, job: Job?): Int {
    var count = 0
    val seenMetadata = HashSet<String>(6)
    val detailText = when (val detail = tool.detail) {
        is ToolDetailInfo.Directory -> detail.path
        is ToolDetailInfo.Filter -> detail.pattern
        is ToolDetailInfo.DiffStat, null -> null
    }
    val metadata = listOfNotNull(tool.name, tool.intent, tool.target, tool.extraTarget, detailText)
    for (raw in metadata) {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) continue
        if (seenMetadata.add(trimmed.lowercase(Locale.ROOT))) {
            count += countLiteralMatches(trimmed, needle, job)
        }
    }
    // Only scan already-present inline arguments/output; never fetch deferred tool files.
    count += countLiteralMatches(tool.arguments, needle, job)
    count += countLiteralMatches(tool.output, needle, job)
    return count
}

private fun countLiteralMatches(text: String, needle: String, job: Job?): Int {
    if (text.isEmpty() || needle.isEmpty() || text.length < needle.length) return 0
    var count = 0
    var start = 0
    val limit = text.length - needle.length
    while (start <= limit) {
        if ((count and 15) == 0) {
            job?.ensureActive()
        }
        val idx = text.indexOf(needle, startIndex = start, ignoreCase = true)
        if (idx < 0) break
        count++
        start = idx + needle.length
    }
    return count
}
