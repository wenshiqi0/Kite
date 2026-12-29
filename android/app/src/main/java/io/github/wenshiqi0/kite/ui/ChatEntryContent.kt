package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.unit.dp
import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.ResponsePhase
import io.github.wenshiqi0.kite.ui.theme.KiteColors

/** Optional test hook reporting the exact measured [Surface] bubble bounds in window coordinates (§5.7). */
internal val LocalChatBubbleBoundsReporter = compositionLocalOf<((String, Rect) -> Unit)?> { null }

/**
 * Strictly gates active §5.7 streaming pacing on the trailing assistant message item only.
 * Earlier assistant messages followed by user messages or tool rows render immediately without pacing.
 */
internal fun activeStreamingAssistantMessageId(
    entries: List<ChatEntry>,
    responsePhase: ResponsePhase?,
): String? {
    if (responsePhase != ResponsePhase.RESPONDING) return null
    val tail = entries.lastOrNull() as? ChatEntry.Message ?: return null
    return tail.message.takeIf { it.role == ItemRole.ASSISTANT }?.id
}

/** Main chat and read-only task history share the entire row, including notices. */
@Composable
internal fun ChatEntryContent(
    entry: ChatEntry,
    working: Boolean = false,
    streaming: Boolean = false,
    startStreamingFromZero: Boolean = false,
    inspect: () -> Unit = {},
    desktop: () -> Unit = {},
    desktopEnabled: Boolean = true,
    showTakeoverChip: Boolean = false,
    loadToolText: (suspend (String) -> String)? = null,
    attachment: @Composable (List<AttachmentInfo>, String?) -> Unit,
) {
    when (entry) {
        is ChatEntry.Work -> ToolGroupCard(entry, working, inspect, desktop, desktopEnabled, loadToolText)
        is ChatEntry.Message -> ChatMessageCard(
            entry.message,
            streaming,
            startStreamingFromZero,
            inspect,
            desktop,
            desktopEnabled,
            showTakeoverChip,
            loadToolText,
            attachment,
        )
    }
}

@Composable
private fun ChatMessageCard(
    message: ItemInfo,
    streaming: Boolean,
    startStreamingFromZero: Boolean,
    inspect: () -> Unit,
    desktop: () -> Unit,
    desktopEnabled: Boolean,
    showTakeoverChip: Boolean,
    loadToolText: (suspend (String) -> String)?,
    attachment: @Composable (List<AttachmentInfo>, String?) -> Unit,
) {
    if (message.isSkillContextOnly) {
        ItemContent(message, attachment = attachment)
        return
    }
    if (remember(message) { isGlobalInstructionsMessage(message) }) {
        GlobalInstructionsNotice()
        return
    }
    if (message.role == ItemRole.ERROR) {
        TurnFailureMessage(message.text)
        return
    }
    // A tool result with media keeps the same work-card width as its neighbors.
    if (message.role == ItemRole.TOOL) {
        Column(Modifier.fillMaxWidth()) {
            ItemContent(message, streaming, inspect, desktop, desktopEnabled, loadToolText, attachment)
        }
        return
    }
    val user = message.role == ItemRole.USER
    val bubbleShape = RoundedCornerShape(19.dp)
    val horizontalBubblePadding = if (user) 12.dp else 15.dp
    // Avoid per-row SubcomposeLayout (BoxWithConstraints) so LazyColumn prepend anchoring stays zero-drift.
    val screenWidthDp = LocalConfiguration.current.screenWidthDp
    val availableRowWidthDp = (screenWidthDp - 24).coerceAtLeast(200)
    val maxBubbleWidth = if (user) {
        minOf(USER_BUBBLE_MAX_WIDTH_DP.dp, (availableRowWidthDp * 0.85f).dp)
    } else {
        minOf(ASSISTANT_BUBBLE_MAX_WIDTH_DP.dp, availableRowWidthDp.dp)
    }
    val maxContentWidth = (maxBubbleWidth - horizontalBubblePadding * 2).coerceAtLeast(120.dp)
    val bubbleBoundsReporter = LocalChatBubbleBoundsReporter.current
    val revealCoordinator = remember(message.id) {
        StreamingMessageRevealCoordinator(
            messageKey = message.id,
            initialMessageStartFromZero = startStreamingFromZero,
        )
    }
    var rowInViewport by remember(message.id) { mutableStateOf(true) }
    Row(Modifier.fillMaxWidth(), horizontalArrangement = if (user) Arrangement.End else Arrangement.Start) {
        Surface(
            color = if (user) KiteColors.UserBubble else KiteColors.AssistantBubble,
            contentColor = if (user) KiteColors.OnUserBubble else KiteColors.Text,
            shape = bubbleShape,
            modifier = Modifier
                .widthIn(max = maxBubbleWidth)
                .clip(bubbleShape)
                .onGloballyPositioned { coords ->
                    val bounds = coords.boundsInWindow()
                    val visibleNow = coords.isAttached && !bounds.isEmpty
                    if (rowInViewport != visibleNow) rowInViewport = visibleNow
                    bubbleBoundsReporter?.invoke(message.id, bounds)
                },
        ) {
            CompositionLocalProvider(
                LocalMarkdownMaxContentWidth provides maxContentWidth,
                LocalStreamingMessageKey provides message.id,
                LocalStreamingRevealCoordinator provides if (streaming) revealCoordinator else null,
                LocalStreamingRowVisible provides rowInViewport,
                LocalStreamingStartFromZero provides startStreamingFromZero,
            ) {
                Column(Modifier.padding(horizontal = horizontalBubblePadding, vertical = if (user) 10.dp else 11.dp)) {
                    ItemContent(message, streaming, inspect, desktop, desktopEnabled, loadToolText, attachment)
                    if (!user && desktopEnabled && showTakeoverChip) {
                        Spacer(Modifier.height(8.dp))
                        DesktopTakeoverChip(onClick = desktop)
                    }
                }
            }
        }
    }
}
