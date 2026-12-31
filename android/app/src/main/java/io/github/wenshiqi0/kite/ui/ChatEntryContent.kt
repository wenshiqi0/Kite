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

/** Current conversation context scoping per-message reveal coordinators & Markdown prefix memos (A-P3). */
internal val LocalConversationContext = compositionLocalOf { "" }

/** Optional LazyColumn viewport bounds in window coordinates for accurate clip visibility checks (A-P1). */
internal val LocalStreamingViewportBounds = compositionLocalOf<Rect?> { null }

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

internal fun activeStreamingAssistantEntryKey(
    entries: List<ChatEntry>,
    responsePhase: ResponsePhase?,
): String? {
    if (responsePhase != ResponsePhase.RESPONDING) return null
    val tail = entries.lastOrNull() as? ChatEntry.Message ?: return null
    return tail.takeIf { it.message.role == ItemRole.ASSISTANT }?.key
}

/** Main chat and read-only task history share the entire row, including notices. */
@Composable
internal fun ChatEntryContent(
    entry: ChatEntry,
    streaming: Boolean = false,
    startStreamingFromZero: Boolean = false,
    inspect: () -> Unit = {},
    desktop: () -> Unit = {},
    desktopEnabled: Boolean = true,
    showTakeoverChip: Boolean = false,
    loadToolText: (suspend (String) -> String)? = null,
    turnIntent: String? = null,
    streamingCoordinatorOverride: StreamingMessageRevealCoordinator? = null,
    onStreamingCoordinatorReady: ((StreamingMessageRevealCoordinator) -> Unit)? = null,
    attachment: @Composable (List<AttachmentInfo>, String?) -> Unit,
) {
    when (entry) {
        is ChatEntry.Work -> ToolGroupCard(
            group = entry,
            inspect = inspect,
            desktop = desktop,
            desktopEnabled = desktopEnabled,
            loadToolText = loadToolText,
            turnIntent = turnIntent,
        )
        is ChatEntry.Message -> ChatMessageCard(
            entryKey = entry.key,
            message = entry.message,
            streaming = streaming,
            startStreamingFromZero = startStreamingFromZero,
            inspect = inspect,
            desktop = desktop,
            desktopEnabled = desktopEnabled,
            showTakeoverChip = showTakeoverChip,
            loadToolText = loadToolText,
            streamingCoordinatorOverride = streamingCoordinatorOverride,
            onStreamingCoordinatorReady = onStreamingCoordinatorReady,
            attachment = attachment,
        )
    }
}

@Composable
private fun ChatMessageCard(
    entryKey: String,
    message: ItemInfo,
    streaming: Boolean,
    startStreamingFromZero: Boolean,
    inspect: () -> Unit,
    desktop: () -> Unit,
    desktopEnabled: Boolean,
    showTakeoverChip: Boolean,
    loadToolText: (suspend (String) -> String)?,
    streamingCoordinatorOverride: StreamingMessageRevealCoordinator?,
    onStreamingCoordinatorReady: ((StreamingMessageRevealCoordinator) -> Unit)?,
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
            ItemContent(message, streaming, inspect, desktop, desktopEnabled, loadToolText, attachment = attachment)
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
    val conversationContext = LocalConversationContext.current
    val viewportBounds = LocalStreamingViewportBounds.current
    val bubbleBoundsReporter = LocalChatBubbleBoundsReporter.current
    val scopedMessageKey = remember(conversationContext, entryKey) { conversationContext to entryKey }
    val revealCoordinator = streamingCoordinatorOverride ?: remember(scopedMessageKey) {
        StreamingMessageRevealCoordinator(
            messageKey = scopedMessageKey,
            initialMessageStartFromZero = startStreamingFromZero,
        )
    }
    if (streaming && onStreamingCoordinatorReady != null) {
        onStreamingCoordinatorReady(revealCoordinator)
    }
    var rowInViewport by remember(scopedMessageKey) { mutableStateOf(true) }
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
                    val intersectsViewport = if (viewportBounds != null && !viewportBounds.isEmpty) {
                        bounds.bottom > viewportBounds.top && bounds.top < viewportBounds.bottom
                    } else {
                        true
                    }
                    val visibleNow = coords.isAttached && !bounds.isEmpty && intersectsViewport
                    if (rowInViewport != visibleNow) rowInViewport = visibleNow
                    bubbleBoundsReporter?.invoke(message.id, bounds)
                },
        ) {
            CompositionLocalProvider(
                LocalMarkdownMaxContentWidth provides maxContentWidth,
                LocalStreamingMessageKey provides scopedMessageKey,
                LocalStreamingRevealCoordinator provides if (streaming) revealCoordinator else null,
                LocalStreamingRowVisible provides rowInViewport,
                LocalStreamingStartFromZero provides startStreamingFromZero,
            ) {
                Column(Modifier.padding(horizontal = horizontalBubblePadding, vertical = if (user) 10.dp else 11.dp)) {
                    ItemContent(message, streaming, inspect, desktop, desktopEnabled, loadToolText, attachment = attachment)
                    if (!user && desktopEnabled && showTakeoverChip) {
                        Spacer(Modifier.height(8.dp))
                        DesktopTakeoverChip(onClick = desktop)
                    }
                }
            }
        }
    }
}
