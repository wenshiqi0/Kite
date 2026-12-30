package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.key
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ReferenceInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors

internal const val MAX_EMBED_DEPTH = 4

internal fun formatLiveReferenceLabel(conversation: String, item: String): String {
    val conv = conversation.trim().substringAfterLast('/')
    val refItem = item.trim()
    return listOf(conv, refItem).filter { it.isNotEmpty() }.joinToString(" · ")
}

/** Render every supported block in its original position, including mixed items. */
@Composable
internal fun ItemContent(
    message: ItemInfo,
    streaming: Boolean = false,
    inspect: () -> Unit = {},
    desktop: () -> Unit = {},
    desktopEnabled: Boolean = true,
    loadToolText: (suspend (String) -> String)? = null,
    embedDepth: Int = 0,
    attachment: @Composable (List<AttachmentInfo>, String?) -> Unit,
) {
    val runs = itemContentRuns(message.blocks)
    // Seed ONLY non-empty initial markdown runs so initially empty snapshot blocks start from 0
    // and never flash their entire first append (§5.7 Blocker 8).
    val nonEmptyMarkdownRunIndices = runs.mapNotNull { run ->
        val first = run.blocks.first()
        val isMarkdown = (first is BlockInfo.Text) || (first is BlockInfo.Attachment && isInlineFile(first.file))
        if (isMarkdown && inlineFileMarkdown(run.blocks).isNotBlank()) run.start else null
    }
    // Only the true final run of the message is trailing (A-C4); text before a trailing tool/media block is complete.
    val lastRunStart = runs.lastOrNull()?.start
    val coordinator = LocalStreamingRevealCoordinator.current
    if (streaming && embedDepth == 0 && coordinator != null) {
        coordinator.seedInitialBlocksIfNeeded(nonEmptyMarkdownRunIndices)
    }

    Column {
        runs.forEach { run ->
            val index = run.start
            val block = run.blocks.first()
            val isTrailingMarkdownRun = index == lastRunStart
            key(index) {
                val files = run.blocks.filterIsInstance<BlockInfo.Attachment>().map { it.file }
                when (block) {
                    is BlockInfo.Text, is BlockInfo.Attachment -> {
                        if (block is BlockInfo.Attachment && !isInlineFile(block.file)) attachment(files, null)
                        else {
                            val markdown = inlineFileMarkdown(run.blocks)
                            CompositionLocalProvider(
                                LocalStreamingBlockIndex provides index,
                                LocalStreamingIsTrailingBlock provides isTrailingMarkdownRun,
                            ) {
                                if (files.isNotEmpty()) attachment(files, markdown)
                                else if (markdown.isNotBlank()) MarkdownMessage(markdown, streaming = streaming && embedDepth == 0, onInspect = inspect)
                            }
                        }
                    }
                    is BlockInfo.SkillSelection -> MessageSkillTags(
                        block.names,
                        Modifier.padding(bottom = if (index < message.blocks.lastIndex) 8.dp else 0.dp),
                    )
                    is BlockInfo.SkillContext -> SkillContextCard(block)
                    is BlockInfo.QuestionReply -> AnsweredQuestions(listOf(block.reply))
                    is BlockInfo.Tool -> if (!block.tool.hidden) {
                        ToolGroupCard(
                            group = ChatEntry.Work(listOf(message.copy(id = "${message.id}:block:$index", blocks = listOf(block)))),
                            inspect = inspect,
                            desktop = desktop,
                            desktopEnabled = desktopEnabled,
                            loadToolText = loadToolText,
                        )
                    }
                    is BlockInfo.Embed -> EmbedBlockContent(
                        parentMessage = message,
                        blockIndex = index,
                        reference = block.reference,
                        embedDepth = embedDepth,
                        inspect = inspect,
                        desktop = desktop,
                        desktopEnabled = desktopEnabled,
                        loadToolText = loadToolText,
                        attachment = attachment,
                    )
                }
            }
        }
    }
}

@Composable
private fun EmbedBlockContent(
    parentMessage: ItemInfo,
    blockIndex: Int,
    reference: ReferenceInfo,
    embedDepth: Int,
    inspect: () -> Unit,
    desktop: () -> Unit,
    desktopEnabled: Boolean,
    loadToolText: (suspend (String) -> String)?,
    attachment: @Composable (List<AttachmentInfo>, String?) -> Unit,
) {
    when (reference) {
        is ReferenceInfo.Snapshot -> {
            if (embedDepth < MAX_EMBED_DEPTH && reference.blocks.isNotEmpty()) {
                Surface(
                    color = KiteColors.Raised,
                    shape = RoundedCornerShape(10.dp),
                    border = BorderStroke(1.dp, KiteColors.Line),
                    modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
                ) {
                    Column(Modifier.padding(10.dp)) {
                        CompositionLocalProvider(
                            LocalStreamingRevealCoordinator provides null,
                        ) {
                            ItemContent(
                                message = parentMessage.copy(
                                    id = "${parentMessage.id}:embed:$blockIndex:$embedDepth",
                                    blocks = reference.blocks,
                                ),
                                streaming = false,
                                inspect = inspect,
                                desktop = desktop,
                                desktopEnabled = desktopEnabled,
                                loadToolText = loadToolText,
                                embedDepth = embedDepth + 1,
                                attachment = attachment,
                            )
                        }
                    }
                }
            } else {
                Text(
                    text = stringResource(R.string.chat_reference_pending),
                    color = KiteColors.Muted,
                    fontSize = 12.sp,
                )
            }
        }
        is ReferenceInfo.Live -> {
            val label = formatLiveReferenceLabel(reference.conversation, reference.item)
            Surface(
                color = KiteColors.Raised,
                shape = RoundedCornerShape(8.dp),
                border = BorderStroke(1.dp, KiteColors.Line),
                modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
            ) {
                Text(
                    text = if (label.isNotEmpty()) {
                        stringResource(R.string.chat_reference_live, label)
                    } else {
                        stringResource(R.string.chat_reference_live_fallback)
                    },
                    color = KiteColors.Muted,
                    fontSize = 12.sp,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
                )
            }
        }
    }
}
