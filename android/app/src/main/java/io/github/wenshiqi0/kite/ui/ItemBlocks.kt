package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.QuestionReplyInfo
import io.github.wenshiqi0.kite.core.ToolInfo

/** Presentation reads of one item's typed blocks; Rust owns what the blocks are. */
val ItemInfo.text:String get()=blocks.filterIsInstance<BlockInfo.Text>().joinToString("\n"){it.text}
val ItemInfo.isSkillContextOnly: Boolean
    get() = blocks.isNotEmpty() && blocks.all { it is BlockInfo.SkillContext }
/** Only a pure tool item may be collapsed; mixed content stays visible in order. */
val ItemInfo.tool:ToolInfo? get()=(blocks.singleOrNull() as? BlockInfo.Tool)?.tool
val ItemInfo.attachments:List<AttachmentInfo> get()=blocks.filterIsInstance<BlockInfo.Attachment>().map{it.file}
val ItemInfo.questionReplies:List<QuestionReplyInfo> get()=blocks.filterIsInstance<BlockInfo.QuestionReply>().map{it.reply}

internal data class ItemContentRun(val start: Int, val blocks: List<BlockInfo>)

internal fun isInlineFile(file: AttachmentInfo): Boolean = when (attachmentPreviewKind(file.mime, file.name)) {
    AttachmentPreviewKind.Text, AttachmentPreviewKind.Other -> true
    else -> false
}

private fun BlockInfo.isInlineContent(): Boolean = this is BlockInfo.Text || this is BlockInfo.Attachment && isInlineFile(file)

/** Keep prose and document references in one Markdown layout; media keeps its position. */
internal fun itemContentRuns(blocks: List<BlockInfo>): List<ItemContentRun> = buildList {
    var index = 0
    while (index < blocks.size) {
        val start = index
        if (blocks[index].isInlineContent()) {
            index++
            while (index < blocks.size && blocks[index].isInlineContent()) {
                // Distinct provider text blocks still start separate layouts.
                if (blocks[index - 1] is BlockInfo.Text && blocks[index] is BlockInfo.Text) break
                index++
            }
            add(ItemContentRun(start, blocks.subList(start, index)))
            continue
        }
        if (blocks[index] !is BlockInfo.Attachment) {
            add(ItemContentRun(index, listOf(blocks[index])))
            index++
            continue
        }
        val files = mutableListOf(blocks[index++])
        while (index < blocks.size) {
            when {
                blocks[index] is BlockInfo.Attachment && !blocks[index].isInlineContent() -> files.add(blocks[index++])
                blocks[index] is BlockInfo.Text && (blocks[index] as BlockInfo.Text).text.isBlank() -> {
                    var next = index
                    while (blocks.getOrNull(next) is BlockInfo.Text && (blocks[next] as BlockInfo.Text).text.isBlank()) next++
                    if (blocks.getOrNull(next) is BlockInfo.Attachment && !blocks[next].isInlineContent()) index = next else break
                }
                else -> break
            }
        }
        add(ItemContentRun(start, files))
    }
}

private const val INLINE_ATTACHMENT_LINK_MIDDLE = "](kite-attachment:"

private fun isFileLabelPunctuation(c: Char): Boolean =
    c in '!'..'/' || c in ':'..'@' || c in '['..'`' || c in '{'..'~'

private fun nonNegativeDecimalDigits(value: Int): Int {
    var n = value
    var digits = 1
    while (n >= 10) {
        n /= 10
        digits++
    }
    return digits
}

/**
 * Exact UTF-16 character length that [inlineFileMarkdown] emits for a single inline attachment
 * without allocating any intermediate strings.
 */
internal fun inlineAttachmentMarkdownLength(fileName: String, fileIndex: Int, previousFile: Boolean): Int {
    var escapedLen = fileName.length
    for (i in fileName.indices) {
        val c = fileName[i]
        if (c != '\n' && c != '\r' && isFileLabelPunctuation(c)) {
            escapedLen++
        }
    }
    // `[` + escapedLabel + INLINE_ATTACHMENT_LINK_MIDDLE + digits(fileIndex) + `)` + optional space
    return (if (previousFile) 1 else 0) + 2 + INLINE_ATTACHMENT_LINK_MIDDLE.length + escapedLen +
        nonNegativeDecimalDigits(fileIndex)
}

/** The destinations are scoped to this rendered run, never paths or external URLs. */
internal fun inlineFileMarkdown(blocks: List<BlockInfo>): String = buildString {
    var fileIndex = 0
    var previousFile = false
    for (block in blocks) {
        when (block) {
            is BlockInfo.Text -> {
                append(block.text)
                previousFile = false
            }
            is BlockInfo.Attachment -> {
                if (previousFile) append(' ')
                append('[')
                val name = block.file.name
                for (i in name.indices) {
                    val c = name[i]
                    when {
                        c == '\n' || c == '\r' -> append(' ')
                        isFileLabelPunctuation(c) -> {
                            append('\\')
                            append(c)
                        }
                        else -> append(c)
                    }
                }
                append(INLINE_ATTACHMENT_LINK_MIDDLE).append(fileIndex++).append(')')
                previousFile = true
            }
            else -> error("Only text and inline files belong in a Markdown run")
        }
    }
}
