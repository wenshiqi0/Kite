package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.key
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors

/** Render every supported block in its original position, including mixed items. */
@Composable
internal fun ItemContent(
    message: ItemInfo,
    streaming: Boolean = false,
    inspect: () -> Unit = {},
    desktop: () -> Unit = {},
    desktopEnabled: Boolean = true,
    loadToolText: (suspend (String) -> String)? = null,
    attachment: @Composable (List<AttachmentInfo>, String?) -> Unit,
) {
    Column {
        itemContentRuns(message.blocks).forEach { run ->
            val index = run.start
            val block = run.blocks.first()
            key(index) {
                val files = run.blocks.filterIsInstance<BlockInfo.Attachment>().map { it.file }
                when (block) {
                    is BlockInfo.Text, is BlockInfo.Attachment -> {
                        if (block is BlockInfo.Attachment && !isInlineFile(block.file)) attachment(files, null)
                        else {
                            val markdown = inlineFileMarkdown(run.blocks)
                            if (files.isNotEmpty()) attachment(files, markdown)
                            else if (markdown.isNotBlank()) MarkdownMessage(markdown, streaming = streaming, onInspect = inspect)
                        }
                    }
                    is BlockInfo.SkillSelection -> MessageSkillTags(
                        block.names,
                        Modifier.padding(bottom = if (index < message.blocks.lastIndex) 8.dp else 0.dp),
                    )
                    is BlockInfo.SkillContext -> SkillContextCard(block)
                    is BlockInfo.QuestionReply -> AnsweredQuestions(listOf(block.reply))
                    is BlockInfo.Tool -> ToolGroupCard(
                        ChatEntry.Work(listOf(message.copy(id = "${message.id}:block:$index", blocks = listOf(block)))),
                        streaming, inspect, desktop, desktopEnabled, loadToolText,
                    )
                    // Reserved until the snapshot protocol lands in phase 3.
                    is BlockInfo.Embed -> Text(stringResource(R.string.chat_reference_pending), color = KiteColors.Muted)
                }
            }
        }
    }
}
