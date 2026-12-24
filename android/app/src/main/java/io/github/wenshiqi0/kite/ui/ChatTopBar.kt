package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.ui.theme.KiteColors

internal enum class ChatPanel { Tasks, Swarm }

internal data class SwarmEntry(val ready: Boolean, val activeCount: Int, val hasAlert: Boolean)

@Composable
internal fun ChatTopBar(
    title: String,
    provider: String?,
    status: SessionStatus?,
    syncing: Boolean,
    inbox: InboxBadge,
    swarm: SwarmEntry?,
    taskCount: Int?,
    openPanel: ChatPanel?,
    desktopConnected: Boolean,
    desktopVisible: Boolean,
    stopTakeover: Boolean,
    onDrawer: () -> Unit,
    togglePanel: (ChatPanel) -> Unit,
    onInbox: () -> Unit,
    onControlRoom: () -> Unit,
    onDesktop: () -> Unit,
    moreActions: @Composable ColumnScope.(dismiss: () -> Unit) -> Unit,
) {
    var more by remember { mutableStateOf(false) }
    var showTitle by remember(title) { mutableStateOf(false) }
    val menuLabel = stringResource(R.string.navigation_menu)
    val moreLabel = stringResource(R.string.more_actions)
    val titleLabel = stringResource(R.string.chat_show_title)
    val roomLabel = stringResource(R.string.control_room_title)
    val desktopLabel = stringResource(if (stopTakeover) R.string.stop_takeover else R.string.takeover_desktop)
    val desktopIcon = if (stopTakeover) Mark.Pointer else Mark.Monitor
    val statusLabel = status?.let { stringResource(it.label) }

    // Use the actual chat pane width, including during a tablet's Swarm split animation.
    BoxWithConstraints(Modifier.fillMaxWidth().height(48.dp)) {
        val panelCount = listOfNotNull(swarm, taskCount).size
        val inlineInbox = panelCount == 0 || maxWidth >= (336 + 48 * panelCount).dp
        val wide = maxWidth >= 600.dp
        Row(Modifier.fillMaxSize(), verticalAlignment = Alignment.CenterVertically) {
            IconButton(onClick = onDrawer, modifier = Modifier.semantics { contentDescription = menuLabel }) {
                ProductIcon(Mark.Menu)
            }
            Row(
                Modifier.weight(1f).fillMaxHeight()
                    .clickable(onClickLabel = titleLabel) { showTitle = true }
                    .semantics { if (statusLabel != null) stateDescription = statusLabel }
                    .padding(end = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (provider != null || status != null) {
                    Box(Modifier.size(22.dp), contentAlignment = Alignment.Center) {
                        if (provider != null) HarnessIcon(provider)
                        if (status != null) {
                            Box(
                                Modifier.align(if (provider == null) Alignment.Center else Alignment.BottomEnd)
                                    .size(9.dp).background(KiteColors.Surface, CircleShape)
                                    .padding(1.dp).background(sessionStatusColor(status), CircleShape),
                            )
                        }
                    }
                    Spacer(Modifier.width(7.dp))
                }
                Text(
                    title,
                    fontSize = 16.sp,
                    lineHeight = 20.sp,
                    fontWeight = FontWeight.Medium,
                    maxLines = if (LocalDensity.current.fontScale <= 1.15f) 2 else 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            if (taskCount != null) {
                val open = openPanel == ChatPanel.Tasks
                OrchestrationEntryButton(
                    active = false, open = open, activeCount = taskCount, hasAlert = false,
                    contentDesc = stringResource(if (open) R.string.associated_tasks_collapse else R.string.associated_tasks_open),
                    onClick = { togglePanel(ChatPanel.Tasks) },
                ) { TaskPanelIcon(running = taskCount > 0, active = open) }
            }
            if (swarm != null) {
                val open = openPanel == ChatPanel.Swarm
                OrchestrationEntryButton(
                    active = swarm.ready, open = open, activeCount = swarm.activeCount, hasAlert = swarm.hasAlert,
                    contentDesc = stringResource(if (open) R.string.swarm_collapse_panel else R.string.swarm_open_panel),
                    onClick = { togglePanel(ChatPanel.Swarm) },
                ) {
                    SwarmBeeSprite(
                        name = "coordinator",
                        state = if (swarm.ready && swarm.activeCount > 0) BeeVisualState.Working else BeeVisualState.Waiting,
                        width = 24.dp,
                    )
                }
            }
            if (wide) {
                IconButton(onClick = onControlRoom, modifier = Modifier.semantics { contentDescription = roomLabel }) {
                    ProductIcon(Mark.Dashboard, KiteColors.Muted, Modifier.size(20.dp))
                }
                IconButton(
                    onClick = onDesktop,
                    enabled = desktopConnected,
                    modifier = Modifier.semantics { contentDescription = desktopLabel },
                ) {
                    ProductIcon(desktopIcon, when {
                        !desktopConnected -> KiteColors.Muted.copy(alpha = .4f)
                        desktopVisible -> KiteColors.Accent
                        else -> KiteColors.Text
                    })
                }
            }
            if (inlineInbox) InboxBadgeButton(inbox, onInbox)
            Box(Modifier.size(48.dp)) {
                val hasBadge = !inlineInbox && inbox.visible
                val inboxLabel = if (inbox.visible) stringResource(R.string.inbox_badge_description, inbox.total)
                    else stringResource(R.string.inbox_title)
                IconButton(
                    onClick = { more = true },
                    modifier = Modifier.semantics {
                        contentDescription = moreLabel
                        if (!inlineInbox && inbox.visible) stateDescription = inboxLabel
                    },
                ) {
                    ProductIcon(Mark.More, modifier = Modifier.offset(x = if (hasBadge) (-4).dp else 0.dp).size(22.dp))
                }
                // Keep the count outside the circular IconButton clip.
                if (hasBadge) InboxCount(inbox, Modifier.align(Alignment.TopEnd).padding(end = 3.dp, top = 2.dp))
                DropdownMenu(expanded = more, onDismissRequest = { more = false }) {
                    if (!inlineInbox) {
                        DropdownMenuItem(
                            text = { Text(inboxLabel) },
                            leadingIcon = { ProductIcon(Mark.Bell) },
                            onClick = { more = false; onInbox() },
                        )
                    }
                    if (!wide) {
                        DropdownMenuItem(
                            text = { Text(roomLabel) },
                            leadingIcon = { ProductIcon(Mark.Dashboard) },
                            onClick = { more = false; onControlRoom() },
                        )
                        DropdownMenuItem(
                            text = { Text(desktopLabel) },
                            leadingIcon = { ProductIcon(desktopIcon) },
                            enabled = desktopConnected,
                            onClick = { more = false; onDesktop() },
                        )
                        HorizontalDivider()
                    }
                    moreActions { more = false }
                }
            }
        }
        if (syncing) {
            LinearProgressIndicator(
                modifier = Modifier.align(Alignment.BottomCenter).fillMaxWidth().height(2.dp),
                color = KiteColors.Running,
            )
        } else {
            HorizontalDivider(Modifier.align(Alignment.BottomCenter), thickness = .5.dp, color = KiteColors.Line)
        }
    }
    if (showTitle) {
        AlertDialog(
            onDismissRequest = { showTitle = false },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        if (provider != null) {
                            HarnessIcon(provider, decorative = true)
                            Text(providerLabel(provider), color = KiteColors.Muted)
                        }
                        if (status != null) SessionStatusBadge(status)
                    }
                    SelectionContainer { Text(title, style = MaterialTheme.typography.titleMedium) }
                }
            },
            confirmButton = { TextButton(onClick = { showTitle = false }) { Text(stringResource(R.string.dismiss)) } },
        )
    }
}
