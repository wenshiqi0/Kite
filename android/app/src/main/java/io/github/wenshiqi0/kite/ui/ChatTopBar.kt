package io.github.wenshiqi0.kite.ui

import android.content.ClipData
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.ConnectionStatus
import io.github.wenshiqi0.kite.core.GitWorkspaceInfo
import io.github.wenshiqi0.kite.core.SessionHandoffOriginInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import kotlinx.coroutines.launch

internal const val SESSION_TITLE_CROSSFADE_MS = 150

/** 150 ms crossfade on session title change, respecting system reduced motion (§2.4 / Issue 4). */
@Composable
internal fun CrossfadingSessionTitle(
    title: String,
    fontSize: TextUnit,
    lineHeight: TextUnit,
    fontWeight: FontWeight,
    color: androidx.compose.ui.graphics.Color = KiteColors.Text,
    maxLines: Int = 1,
    modifier: Modifier = Modifier,
) {
    val reduceMotion = rememberDynamicReduceMotion(override = null)
    if (reduceMotion) {
        Text(
            text = title,
            fontSize = fontSize,
            lineHeight = lineHeight,
            fontWeight = fontWeight,
            color = color,
            maxLines = maxLines,
            overflow = TextOverflow.Ellipsis,
            modifier = modifier,
        )
    } else {
        AnimatedContent(
            targetState = title,
            transitionSpec = {
                fadeIn(animationSpec = tween(SESSION_TITLE_CROSSFADE_MS)) togetherWith
                    fadeOut(animationSpec = tween(SESSION_TITLE_CROSSFADE_MS))
            },
            label = "session-title-crossfade",
            modifier = modifier,
        ) { target ->
            Text(
                text = target,
                fontSize = fontSize,
                lineHeight = lineHeight,
                fontWeight = fontWeight,
                color = color,
                maxLines = maxLines,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

internal enum class ChatPanel { Tasks, Swarm }

internal data class SwarmEntry(val ready: Boolean, val activeCount: Int, val hasAlert: Boolean)

internal data class SessionInfoSheetData(
    val title: String,
    val provider: String?,
    val hostName: String?,
    val hostConnection: ConnectionStatus?,
    val status: SessionStatus?,
    val gitWorkspace: GitWorkspaceInfo?,
    val cwd: String?,
    val delegationPolicy: String?,
    val inheritedFromParent: Boolean,
    val handoffOrigin: SessionHandoffOriginInfo?,
    val diagnosticsText: String?,
    val sessionKey: String? = null,
    val rawTitle: String = title,
    val canRename: Boolean = false,
)

@OptIn(ExperimentalMaterial3Api::class)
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
    hasSession: Boolean,
    sessionArchived: Boolean,
    sessionBusy: Boolean,
    connected: Boolean,
    canPause: Boolean,
    agentPaused: Boolean,
    hasTerminal: Boolean,
    sessionInfo: SessionInfoSheetData?,
    onDrawer: () -> Unit,
    togglePanel: (ChatPanel) -> Unit,
    onInbox: () -> Unit,
    onDesktop: () -> Unit,
    onMenuAction: (ChatMoreMenuAction) -> Unit,
    onOpenHostSettings: () -> Unit,
    onOpenHandoffSource: ((String, String) -> Unit)? = null,
    onRenameSession: (suspend (String) -> Result<Unit>)? = null,
    drawerUnreadCount: Int = 0,
) {
    var more by remember { mutableStateOf(false) }
    var showSessionInfo by remember(sessionInfo?.sessionKey) { mutableStateOf(false) }
    val menuLabel = stringResource(R.string.navigation_menu)
    val drawerBadgeLabel = formatUnreadCountBadge(drawerUnreadCount)
    val drawerDesc = if (drawerUnreadCount > 0) {
        stringResource(R.string.navigation_menu_unread_description, drawerUnreadCount)
    } else {
        menuLabel
    }
    val moreLabel = stringResource(R.string.more_actions)
    val titleLabel = stringResource(R.string.session_info_title)
    val desktopLabel = stringResource(
        when {
            stopTakeover -> R.string.desktop_stop_operate
            desktopVisible -> R.string.desktop_return
            else -> R.string.desktop_title
        },
    )
    val desktopIcon = if (stopTakeover) Mark.Pointer else Mark.Monitor
    val statusIndicator = status?.let(::sessionStatusIndicator)
    val statusStateDesc = (statusIndicator?.labelRes ?: statusIndicator?.dotA11yRes)?.let { stringResource(it) }

    // Use the actual chat pane width, including during a tablet's Swarm split animation.
    BoxWithConstraints(Modifier.fillMaxWidth().height(48.dp)) {
        val actionLayout = computeChatTopBarActionLayout(
            widthDp = maxWidth.value,
            inboxVisible = inbox.visible,
            hasTasks = taskCount != null,
            hasSwarm = swarm != null,
        )
        val menuSpec = buildChatMoreMenuSpec(
            wide = actionLayout.wide,
            overflowInbox = actionLayout.overflowInbox,
            desktopConnected = desktopConnected,
            desktopVisible = desktopVisible,
            stopTakeover = stopTakeover,
            hasSession = hasSession,
            sessionArchived = sessionArchived,
            sessionBusy = sessionBusy,
            connected = connected,
            canPause = canPause,
            agentPaused = agentPaused,
            hasTerminal = hasTerminal,
        )

        Row(Modifier.fillMaxSize(), verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.size(48.dp), contentAlignment = Alignment.Center) {
                IconButton(onClick = onDrawer, modifier = Modifier.semantics { contentDescription = drawerDesc }) {
                    ProductIcon(Mark.Menu)
                }
                if (drawerBadgeLabel.isNotEmpty()) {
                    UnreadCountBadge(
                        label = drawerBadgeLabel,
                        ringColor = KiteColors.Surface,
                        modifier = Modifier
                            .align(Alignment.TopEnd)
                            .padding(end = 3.dp, top = 2.dp)
                            .wrapContentSize(align = Alignment.TopEnd, unbounded = true),
                    )
                }
            }
            Row(
                Modifier.weight(1f).fillMaxHeight()
                    .clickable(onClickLabel = titleLabel) { showSessionInfo = true }
                    .semantics { if (statusStateDesc != null) stateDescription = statusStateDesc }
                    .padding(end = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (provider != null || statusIndicator?.dotTone != null) {
                    SessionHarnessAvatar(
                        provider = provider,
                        indicator = statusIndicator,
                        avatarSize = 22.dp,
                        dotBorderColor = KiteColors.Surface,
                    )
                    Spacer(Modifier.width(8.dp))
                }
                CrossfadingSessionTitle(
                    title = title,
                    fontSize = 16.sp,
                    lineHeight = 20.sp,
                    fontWeight = FontWeight.Medium,
                    maxLines = if (LocalDensity.current.fontScale <= 1.15f) 2 else 1,
                )
            }

            actionLayout.inlineSlots.forEach { slot ->
                when (slot) {
                    TopBarSlot.INBOX -> InboxBadgeButton(inbox, onInbox)
                    TopBarSlot.TASKS -> taskCount?.let { count ->
                        val open = openPanel == ChatPanel.Tasks
                        OrchestrationEntryButton(
                            active = false,
                            open = open,
                            activeCount = count,
                            hasAlert = false,
                            contentDesc = stringResource(if (open) R.string.associated_tasks_collapse else R.string.associated_tasks_open),
                            onClick = { togglePanel(ChatPanel.Tasks) },
                        ) { TaskPanelIcon(running = count > 0, active = open) }
                    }
                    TopBarSlot.SWARM -> swarm?.let { entry ->
                        val open = openPanel == ChatPanel.Swarm
                        OrchestrationEntryButton(
                            active = entry.ready,
                            open = open,
                            activeCount = entry.activeCount,
                            hasAlert = entry.hasAlert,
                            contentDesc = stringResource(if (open) R.string.swarm_collapse_panel else R.string.swarm_open_panel),
                            onClick = { togglePanel(ChatPanel.Swarm) },
                        ) {
                            SwarmBeeSprite(
                                name = "coordinator",
                                state = if (entry.ready && entry.activeCount > 0) BeeVisualState.Working else BeeVisualState.Waiting,
                                width = 24.dp,
                            )
                        }
                    }
                    TopBarSlot.DESKTOP -> IconButton(
                        onClick = onDesktop,
                        enabled = desktopConnected,
                        modifier = Modifier.semantics { contentDescription = desktopLabel },
                    ) {
                        ProductIcon(
                            desktopIcon,
                            when {
                                !desktopConnected -> KiteColors.Muted.copy(alpha = .4f)
                                desktopVisible -> KiteColors.Link
                                else -> KiteColors.Text
                            },
                        )
                    }
                    TopBarSlot.MORE -> Box(Modifier.size(48.dp)) {
                        val hasBadge = actionLayout.overflowInbox && inbox.visible
                        val inboxOverflowLabel = if (inbox.visible) {
                            stringResource(R.string.inbox_badge_description, inbox.pendingActionCount)
                        } else {
                            stringResource(R.string.inbox_title)
                        }
                        IconButton(
                            onClick = { more = true },
                            modifier = Modifier.semantics {
                                contentDescription = moreLabel
                                if (hasBadge) stateDescription = inboxOverflowLabel
                            },
                        ) {
                            ProductIcon(
                                Mark.More,
                                modifier = Modifier.offset(x = if (hasBadge) (-4).dp else 0.dp).size(22.dp),
                            )
                        }
                        if (hasBadge) InboxCount(inbox, Modifier.align(Alignment.TopEnd).padding(end = 3.dp, top = 2.dp))
                        DropdownMenu(
                            expanded = more,
                            onDismissRequest = { more = false },
                            offset = DpOffset(x = (-10).dp, y = 0.dp),
                        ) {
                            menuSpec.overflowInboxItem?.let { item ->
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.inbox_title), color = KiteColors.Text) },
                                    leadingIcon = { ProductIcon(item.icon, KiteColors.Muted, modifier = Modifier.size(18.dp)) },
                                    trailingIcon = { InboxCount(inbox) },
                                    onClick = {
                                        more = false
                                        onInbox()
                                    },
                                    modifier = Modifier.semantics { contentDescription = inboxOverflowLabel },
                                )
                                if (menuSpec.groups.isNotEmpty()) {
                                    HorizontalDivider(color = KiteColors.Line)
                                }
                            }
                            menuSpec.groups.forEachIndexed { groupIndex, group ->
                                if (groupIndex > 0) {
                                    HorizontalDivider(color = KiteColors.Line)
                                }
                                group.forEach { item ->
                                    val textColor = when {
                                        item.destructive -> KiteColors.Error
                                        !item.enabled -> KiteColors.Muted.copy(alpha = 0.4f)
                                        else -> KiteColors.Text
                                    }
                                    val iconColor = when {
                                        item.destructive -> KiteColors.Error
                                        !item.enabled -> KiteColors.Muted.copy(alpha = 0.4f)
                                        else -> KiteColors.Muted
                                    }
                                    DropdownMenuItem(
                                        text = { Text(stringResource(item.labelRes), color = textColor) },
                                        leadingIcon = { ProductIcon(item.icon, iconColor, Modifier.size(18.dp)) },
                                        enabled = item.enabled,
                                        onClick = {
                                            more = false
                                            onMenuAction(item.action)
                                        },
                                    )
                                }
                            }
                        }
                    }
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

    if (showSessionInfo) {
        val info = sessionInfo ?: SessionInfoSheetData(
            title = title,
            provider = provider,
            hostName = null,
            hostConnection = null,
            status = status,
            gitWorkspace = null,
            cwd = null,
            delegationPolicy = null,
            inheritedFromParent = false,
            handoffOrigin = null,
            diagnosticsText = null,
        )
        SessionInfoSheet(
            info = info,
            onOpenHostSettings = {
                showSessionInfo = false
                onOpenHostSettings()
            },
            onOpenHandoffSource = onOpenHandoffSource?.let { handler ->
                { hostId, sessionId ->
                    showSessionInfo = false
                    handler(hostId, sessionId)
                }
            },
            onRenameSession = onRenameSession,
            onDismiss = { showSessionInfo = false },
        )
    }
}

/** §3.5 Session Info sheet holding all metadata demoted out of session rows and chat header. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SessionInfoSheet(
    info: SessionInfoSheetData,
    onOpenHostSettings: () -> Unit,
    onOpenHandoffSource: ((String, String) -> Unit)? = null,
    onRenameSession: (suspend (String) -> Result<Unit>)? = null,
    onDismiss: () -> Unit,
) {
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    var copiedTitle by remember { mutableStateOf(false) }
    var copiedDiagnostics by remember { mutableStateOf(false) }
    var editingTitle by remember(info.sessionKey) { mutableStateOf(false) }
    var titleDraft by remember(info.sessionKey, info.rawTitle) { mutableStateOf(info.rawTitle.trim()) }
    var renameError by remember(info.sessionKey) { mutableStateOf<String?>(null) }
    var renaming by remember(info.sessionKey) { mutableStateOf(false) }
    val closeLabel = stringResource(R.string.dismiss)
    val emptyTitleError = stringResource(R.string.session_rename_empty_error)
    val genericRenameError = stringResource(R.string.error_action)

    fun submitRename() {
        val handler = onRenameSession ?: return
        if (renaming) return
        val clean = validateSessionRenameTitle(titleDraft)
        if (clean == null) {
            renameError = emptyTitleError
            return
        }
        renaming = true
        renameError = null
        scope.launch {
            val result = handler(clean)
            renaming = false
            result.onSuccess {
                editingTitle = false
                renameError = null
            }.onFailure { err ->
                renameError = err.message?.takeIf { it.isNotBlank() } ?: genericRenameError
            }
        }
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        modifier = Modifier.statusBarsPadding(),
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        contentWindowInsets = {
            WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom)
        },
        containerColor = KiteColors.Surface,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.session_info_title),
                    fontSize = 18.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = KiteColors.Text,
                    modifier = Modifier.weight(1f),
                )
                IconButton(
                    onClick = onDismiss,
                    modifier = Modifier.semantics { contentDescription = closeLabel },
                ) {
                    ProductIcon(Mark.Close, KiteColors.Muted, Modifier.size(19.dp))
                }
            }

            if (editingTitle && onRenameSession != null) {
                Column(
                    modifier = Modifier.fillMaxWidth(),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    OutlinedTextField(
                        value = titleDraft,
                        onValueChange = {
                            titleDraft = it
                            if (renameError != null) renameError = null
                        },
                        placeholder = { Text(stringResource(R.string.session_rename_placeholder), fontSize = 13.sp) },
                        singleLine = true,
                        enabled = !renaming,
                        isError = renameError != null,
                        supportingText = renameError?.let { err ->
                            { Text(err, color = KiteColors.Error, fontSize = 12.sp) }
                        },
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                        keyboardActions = KeyboardActions(onDone = { submitRename() }),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.End,
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        TextButton(
                            onClick = {
                                editingTitle = false
                                renameError = null
                                titleDraft = info.rawTitle.trim()
                            },
                            enabled = !renaming,
                        ) {
                            Text(stringResource(R.string.cancel))
                        }
                        Spacer(Modifier.width(8.dp))
                        Button(
                            onClick = ::submitRename,
                            enabled = !renaming,
                            shape = RoundedCornerShape(10.dp),
                        ) {
                            if (renaming) {
                                CircularProgressIndicator(
                                    Modifier.size(14.dp),
                                    strokeWidth = 1.5.dp,
                                    color = KiteColors.OnAction,
                                )
                                Spacer(Modifier.width(6.dp))
                            }
                            Text(stringResource(R.string.save))
                        }
                    }
                }
            } else {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.Top,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    SelectionContainer(Modifier.weight(1f)) {
                        Text(
                            text = info.title,
                            fontSize = 15.sp,
                            lineHeight = 22.sp,
                            fontWeight = FontWeight.Medium,
                            color = KiteColors.Text,
                        )
                    }
                    Row(
                        modifier = Modifier
                            .clip(RoundedCornerShape(6.dp))
                            .clickable(role = Role.Button) {
                                scope.launch {
                                    clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("session title", info.title)))
                                    copiedTitle = true
                                }
                            }
                            .padding(horizontal = 6.dp, vertical = 2.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        ProductIcon(Mark.Copy, KiteColors.Link, Modifier.size(15.dp))
                        Text(
                            text = stringResource(if (copiedTitle) R.string.session_info_copied else R.string.session_info_copy),
                            fontSize = 12.sp,
                            lineHeight = 18.sp,
                            fontWeight = FontWeight.Medium,
                            color = KiteColors.Link,
                        )
                    }
                    if (info.canRename && onRenameSession != null) {
                        Row(
                            modifier = Modifier
                                .clip(RoundedCornerShape(6.dp))
                                .clickable(role = Role.Button) {
                                    titleDraft = info.rawTitle.trim()
                                    renameError = null
                                    editingTitle = true
                                }
                                .padding(horizontal = 6.dp, vertical = 2.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            ProductIcon(Mark.Edit, KiteColors.Link, Modifier.size(15.dp))
                            Text(
                                text = stringResource(R.string.session_rename_action),
                                fontSize = 12.sp,
                                lineHeight = 18.sp,
                                fontWeight = FontWeight.Medium,
                                color = KiteColors.Link,
                            )
                        }
                    }
                }
            }

            HorizontalDivider(color = KiteColors.Line)

            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                info.provider?.takeIf { it.isNotBlank() }?.let { providerId ->
                    SessionInfoRow(stringResource(R.string.session_info_provider)) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            HarnessIcon(providerId, Modifier.size(16.dp), decorative = true)
                            Text(providerLabel(providerId), fontSize = 13.sp, color = KiteColors.Text)
                        }
                    }
                }

                info.hostName?.takeIf { it.isNotBlank() }?.let { host ->
                    val connLabel = info.hostConnection?.let { conn ->
                        stringResource(
                            when (conn) {
                                ConnectionStatus.CONNECTED -> R.string.host_online
                                ConnectionStatus.CONNECTING -> R.string.host_connecting
                                ConnectionStatus.RECONNECTING -> R.string.connection_reconnecting
                                ConnectionStatus.AWAITING_TRUST -> R.string.host_confirm
                                ConnectionStatus.FAILED -> R.string.host_failed
                                ConnectionStatus.DISCONNECTED -> R.string.host_not_connected
                            },
                        )
                    }
                    val hostText = if (connLabel != null) "$host · $connLabel" else host
                    SessionInfoRow(stringResource(R.string.session_info_host)) {
                        Text(hostText, fontSize = 13.sp, color = KiteColors.Text)
                    }
                }

                info.status?.let { sessionStatus ->
                    val indicator = sessionStatusIndicator(sessionStatus)
                    val labelRes = indicator.labelRes ?: indicator.dotA11yRes
                    if (labelRes != null) {
                        val color = statusIndicatorTextColor(indicator)
                        SessionInfoRow(stringResource(R.string.session_info_status)) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                indicator.dotTone?.let { tone ->
                                    Box(Modifier.size(6.dp).background(sessionDotToneColor(tone), CircleShape))
                                }
                                Text(stringResource(labelRes), fontSize = 13.sp, color = color)
                            }
                        }
                    }
                }

                val projectSummary = buildProjectInfoText(info.gitWorkspace, info.cwd)
                if (projectSummary != null) {
                    SessionInfoRow(stringResource(R.string.session_info_project)) {
                        SelectionContainer {
                            Text(projectSummary, fontSize = 13.sp, color = KiteColors.Text)
                        }
                    }
                }

                delegationPermissionBadge(info.delegationPolicy, info.inheritedFromParent)?.let { badge ->
                    SessionInfoRow(stringResource(R.string.session_info_permission)) {
                        Text(stringResource(badge.labelRes), fontSize = 13.sp, color = KiteColors.Text)
                    }
                }

                info.handoffOrigin?.let { origin ->
                    val summary = handoffOriginSummary(origin, providerLabel(origin.fromProvider))
                    val fromHostId = origin.fromHostId?.takeIf { it.isNotBlank() }
                    val fromSessionId = origin.fromSessionId.takeIf { it.isNotBlank() }
                    val jumpTarget = if (onOpenHandoffSource != null && fromHostId != null && fromSessionId != null) {
                        fromHostId to fromSessionId
                    } else {
                        null
                    }
                    SessionInfoRow(stringResource(R.string.session_info_handoff)) {
                        Text(
                            text = summary,
                            fontSize = 13.sp,
                            color = if (jumpTarget != null) KiteColors.Link else KiteColors.Text,
                            modifier = if (jumpTarget != null) {
                                Modifier.clickable(role = Role.Button) {
                                    onOpenHandoffSource?.invoke(jumpTarget.first, jumpTarget.second)
                                }
                            } else {
                                Modifier
                            },
                        )
                    }
                }
            }

            HorizontalDivider(color = KiteColors.Line)

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                info.diagnosticsText?.takeIf { it.isNotBlank() }?.let { diag ->
                    TextButton(
                        onClick = {
                            scope.launch {
                                clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("Kite diagnostics", diag)))
                                copiedDiagnostics = true
                            }
                        },
                        contentPadding = PaddingValues(horizontal = 8.dp),
                    ) {
                        ProductIcon(Mark.Copy, KiteColors.Link, Modifier.size(16.dp))
                        Spacer(Modifier.width(6.dp))
                        Text(
                            stringResource(if (copiedDiagnostics) R.string.session_info_copied else R.string.copy_diagnostics),
                            fontSize = 13.sp,
                            color = KiteColors.Link,
                        )
                    }
                }
                Spacer(Modifier.weight(1f))
                TextButton(
                    onClick = onOpenHostSettings,
                    contentPadding = PaddingValues(horizontal = 8.dp),
                ) {
                    ProductIcon(Mark.Settings, KiteColors.Link, Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text(stringResource(R.string.host_settings_menu), fontSize = 13.sp, color = KiteColors.Link)
                }
            }
        }
    }
}

@Composable
private fun SessionInfoRow(
    label: String,
    value: @Composable () -> Unit,
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.Top,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Text(
            text = label,
            fontSize = 12.sp,
            color = KiteColors.Muted,
            modifier = Modifier.width(72.dp),
        )
        Box(Modifier.weight(1f)) {
            value()
        }
    }
}

@Composable
private fun buildProjectInfoText(ws: GitWorkspaceInfo?, cwd: String?): String? {
    if (ws != null) {
        val base = gitWorkspaceBadgeText(ws)
        val extras = buildList {
            if (ws.linked) add("linked")
            if (ws.writeLocked) add(stringResource(R.string.worktree_write_locked_badge))
        }
        val parts = buildList {
            if (base.isNotEmpty()) add(base)
            addAll(extras)
        }
        if (parts.isNotEmpty()) return parts.joinToString(" · ")
    }
    return cwd?.trim()?.takeIf { it.isNotEmpty() }
}
