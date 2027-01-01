package io.github.wenshiqi0.kite.ui

import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import androidx.annotation.StringRes
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.DialogProperties
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

@StringRes
internal fun providerLabelRes(provider: String): Int? = when (provider) {
    "codex" -> R.string.provider_codex
    "claude" -> R.string.provider_claude
    "dsh" -> R.string.provider_dsh
    "ply" -> R.string.provider_ply
    "antigravity" -> R.string.provider_antigravity
    "pi" -> R.string.provider_pi
    else -> null
}

@Composable fun providerLabel(provider: String): String =
    providerLabelRes(provider)?.let { stringResource(it) } ?: provider

@Composable fun sessionTitle(session: SessionInfo): String =
    session.title.trim().ifEmpty { stringResource(R.string.session_untitled) }

private data class DrawerSession(
    val host: HostRecord,
    val session: SessionInfo,
    val connected: Boolean,
    val effectiveStatus: SessionStatus,
    val effectiveArchived: Boolean,
) {
    fun matches(query: String): Boolean = sessionMatchesSearchQuery(host.host, session, query)
}

@Composable
fun SessionDrawer(
    vm: HostCheckViewModel,
    state: CoreSnapshot?,
    close: () -> Unit,
    open: (String, String) -> Unit,
    create: () -> Unit,
    manageHosts: () -> Unit,
    openUsage: () -> Unit,
    openInbox: (() -> Unit)? = null,
    openControlRoom: (() -> Unit)? = null,
    handoffSession: ((String, SessionInfo) -> Unit)? = null,
    isViewingConversation: Boolean = false,
) {
    var archived by rememberSaveable { mutableStateOf(false) }
    var filter by rememberSaveable { mutableStateOf(SessionListFilter.ALL) }
    var groupByProject by rememberSaveable { mutableStateOf(false) }
    var query by rememberSaveable { mutableStateOf("") }
    var optionsMenu by remember { mutableStateOf(false) }
    var sortSubmenu by remember { mutableStateOf(false) }
    var renameTarget by remember { mutableStateOf<Pair<String, SessionInfo>?>(null) }
    var nowMs by remember { mutableLongStateOf(System.currentTimeMillis()) }

    LaunchedEffect(Unit) {
        while (true) {
            delay(30_000L)
            nowMs = System.currentTimeMillis()
        }
    }

    val unreadTotal = state?.unreadTotal?.toInt() ?: 0

    val criteria = SessionListFilterCriteria(
        showArchived = archived,
        filter = filter,
        groupByProject = groupByProject,
        query = query,
    )
    SideEffect { vm.updateSessionListCriteria(criteria) }

    val search = query.trim()
    val hosts = state?.hosts.orEmpty().associateBy { it.id }
    val hostConnections = state?.hostConnections.orEmpty()
    val workspaces = hostConnections.associateBy { it.hostId }
    val sessionsByHost = workspaces.mapValues { (_, workspace) -> workspace.sessions.associateBy { it.id } }
    val showHostLabels = remember(hostConnections) { shouldShowSessionRowHost(hostConnections) }
    val hostAliases = remember(state?.controlRoom?.hosts) {
        state?.controlRoom?.hosts.orEmpty()
            .mapNotNull { info -> info.hostLabel.trim().takeIf { it.isNotEmpty() }?.let { info.hostId to it } }
            .toMap()
    }

    val archiveOverrides = vm.pendingArchiveOverrides
    val selectionCleared = vm.selectionCleared
    val selectedLive = if (selectionCleared) null else selectedSessionLiveStatus(state, vm.sending)
    val baseRows = state?.workspaceSessionOrder.orEmpty().mapNotNull { key ->
        val host = hosts[key.hostId] ?: return@mapNotNull null
        val session = sessionsByHost[key.hostId]?.get(key.sessionId) ?: return@mapNotNull null
        val effectiveArchived = archiveOverrides[key] ?: session.archived
        val selected = !selectionCleared && state?.selectedHost == host.id && state.selectedSession == session.id
        val visible = effectiveArchived == archived && (search.isNotEmpty() || !session.delegatedChild || selected)
        if (!visible) return@mapNotNull null
        val connected = workspaces[host.id]?.connection == ConnectionStatus.CONNECTED
        val effectiveStatus = resolveEffectiveSessionStatus(
            hostId = host.id,
            sessionId = session.id,
            rawStatus = session.status,
            connected = connected,
            selectedLive = selectedLive,
        )
        val row = DrawerSession(host, session, connected, effectiveStatus, effectiveArchived)
        row.takeIf { it.matches(search) }
    }

    val runningCount = remember(baseRows) {
        baseRows.count { sessionMatchesFilter(it.effectiveStatus, SessionListFilter.RUNNING) }
    }
    val pendingCount = remember(baseRows) {
        baseRows.count { sessionMatchesFilter(it.effectiveStatus, SessionListFilter.PENDING) }
    }
    val rows = remember(baseRows, archived, filter) {
        if (archived || filter == SessionListFilter.ALL) {
            baseRows
        } else {
            baseRows.filter { sessionMatchesFilter(it.effectiveStatus, filter) }
        }
    }
    val projectGroups = remember(rows, groupByProject) {
        if (groupByProject) groupSessionsByProject(rows) { it.session.gitWorkspace } else emptyList()
    }
    val visualOrder = remember(rows, projectGroups, groupByProject) {
        if (groupByProject && projectGroups.isNotEmpty()) {
            projectGroups.flatMap { group -> group.items.map { WorkspaceSessionKey(it.host.id, it.session.id) } }
        } else {
            rows.map { WorkspaceSessionKey(it.host.id, it.session.id) }
        }
    }
    val drawerInboxBadge = drawerInboxBadge(
        pendingActionCount = state?.pendingActionCount?.toInt() ?: 0,
        unreadTotal = unreadTotal,
    )
    val openControlRoomAction = openControlRoom ?: openUsage

    Column(Modifier.fillMaxHeight().width(310.dp)) {
        Row(
            Modifier.fillMaxWidth().height(48.dp).padding(start = 16.dp, end = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                stringResource(R.string.sessions_title),
                fontSize = 18.sp,
                fontWeight = FontWeight.SemiBold,
                modifier = Modifier.weight(1f),
            )
            if (openInbox != null) InboxBadgeButton(drawerInboxBadge, onClick = openInbox)
            val description = stringResource(R.string.close_navigation)
            IconButton(onClick = close, modifier = Modifier.semantics { contentDescription = description }) {
                ProductIcon(Mark.Close)
            }
        }
        SessionSearchRow(
            query = query,
            change = { query = it },
            create = create,
            canCreate = !vm.creatingAgent && !vm.sessionBusy &&
                state?.hostConnections?.any { it.connection == ConnectionStatus.CONNECTED } == true,
        )
        Row(
            Modifier.fillMaxWidth().height(44.dp).padding(start = 12.dp, end = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            if (archived) {
                Text(
                    text = stringResource(R.string.session_archived_header),
                    fontSize = 12.sp,
                    fontWeight = FontWeight.Medium,
                    color = KiteColors.Muted,
                )
                TextButton(
                    onClick = { archived = false },
                    contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                ) {
                    Text(stringResource(R.string.back), fontSize = 12.sp, color = KiteColors.Link)
                }
                Spacer(Modifier.weight(1f))
            } else {
                SessionListFilter.entries.forEach { option ->
                    val count = when (option) {
                        SessionListFilter.ALL -> 0
                        SessionListFilter.RUNNING -> runningCount
                        SessionListFilter.PENDING -> pendingCount
                    }
                    val base = stringResource(option.labelRes)
                    val label = if (count > 0 && option != SessionListFilter.ALL) {
                        stringResource(R.string.session_filter_count, base, count)
                    } else {
                        base
                    }
                    val active = filter == option
                    Surface(
                        onClick = { filter = option },
                        color = if (active) KiteColors.Selected else Color.Transparent,
                        shape = RoundedCornerShape(6.dp),
                        modifier = Modifier.semantics { selected = active },
                    ) {
                        Text(
                            text = label,
                            fontSize = 12.sp,
                            fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal,
                            color = if (active) KiteColors.Link else KiteColors.Muted,
                            maxLines = 1,
                            modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
                        )
                    }
                }
                Spacer(Modifier.weight(1f))
            }
            Box {
                val optionsLabel = stringResource(R.string.session_list_options)
                IconButton(
                    onClick = {
                        sortSubmenu = false
                        optionsMenu = true
                    },
                    modifier = Modifier.semantics { contentDescription = optionsLabel },
                ) {
                    ProductIcon(
                        Mark.Sliders,
                        color = if (groupByProject || archived) KiteColors.Link else KiteColors.Muted,
                        modifier = Modifier.size(18.dp),
                    )
                }
                DropdownMenu(
                    expanded = optionsMenu,
                    onDismissRequest = {
                        optionsMenu = false
                        sortSubmenu = false
                    },
                ) {
                    if (!sortSubmenu) {
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.group_by_project)) },
                            leadingIcon = { ProductIcon(Mark.Branch, modifier = Modifier.size(18.dp)) },
                            trailingIcon = {
                                if (groupByProject) ProductIcon(Mark.Check, KiteColors.Link, Modifier.size(16.dp))
                            },
                            onClick = {
                                groupByProject = !groupByProject
                                optionsMenu = false
                            },
                        )
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.session_sort)) },
                            leadingIcon = { ProductIcon(Mark.Sort, modifier = Modifier.size(18.dp)) },
                            trailingIcon = {
                                ProductIcon(Mark.Chevron, KiteColors.Muted, Modifier.size(14.dp).rotate(-90f))
                            },
                            onClick = { sortSubmenu = true },
                            enabled = !vm.sessionBusy,
                        )
                        HorizontalDivider(color = KiteColors.Line)
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.session_show_archived)) },
                            leadingIcon = { ProductIcon(Mark.Archive, modifier = Modifier.size(18.dp)) },
                            trailingIcon = {
                                if (archived) ProductIcon(Mark.Check, KiteColors.Link, Modifier.size(16.dp))
                            },
                            onClick = {
                                archived = !archived
                                optionsMenu = false
                            },
                        )
                        if (unreadTotal > 0) {
                            HorizontalDivider(color = KiteColors.Line)
                            DropdownMenuItem(
                                text = { Text(stringResource(R.string.inbox_mark_all_read)) },
                                leadingIcon = { ProductIcon(Mark.Check, KiteColors.Link, Modifier.size(18.dp)) },
                                onClick = {
                                    optionsMenu = false
                                    vm.markAllNotificationsRead()
                                },
                            )
                        }
                    } else {
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.session_sort), color = KiteColors.Muted, fontSize = 12.sp) },
                            leadingIcon = { ProductIcon(Mark.Back, KiteColors.Muted, Modifier.size(16.dp)) },
                            onClick = { sortSubmenu = false },
                        )
                        HorizontalDivider(color = KiteColors.Line)
                        SessionSortOrder.entries.forEach { order ->
                            val isCurrent = state?.workspaceSessionSort == order
                            DropdownMenuItem(
                                text = { Text(stringResource(sessionSortLabel(order))) },
                                leadingIcon = { ProductIcon(Mark.Sort, modifier = Modifier.size(18.dp)) },
                                trailingIcon = {
                                    if (isCurrent) ProductIcon(Mark.Check, KiteColors.Link, Modifier.size(16.dp))
                                },
                                onClick = {
                                    sortSubmenu = false
                                    optionsMenu = false
                                    vm.setSessionSort(order)
                                },
                                enabled = !vm.sessionBusy,
                            )
                        }
                    }
                }
            }
        }
        BoxWithConstraints(Modifier.weight(1f).fillMaxWidth()) {
            val textColumnWidthDp = (maxWidth.value - SESSION_DRAWER_NON_TEXT_WIDTH_DP).coerceAtLeast(0f)
            val hostLabelMaxWidth = sessionRowHostMaxWidthDp(textColumnWidthDp).dp
            LazyColumn(
                Modifier.fillMaxSize(),
                contentPadding = PaddingValues(horizontal = 8.dp, vertical = 4.dp),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                if (groupByProject && projectGroups.isNotEmpty()) {
                    for (group in projectGroups) {
                        item(key = "group:${group.key}", contentType = "project-header") {
                            Row(
                                modifier = Modifier.fillMaxWidth().padding(start = 12.dp, end = 12.dp, top = 8.dp, bottom = 4.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Text(
                                    text = group.repoName ?: stringResource(R.string.project_group_other),
                                    fontSize = 12.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = KiteColors.Muted,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f),
                                )
                                Text(
                                    text = group.items.size.toString(),
                                    fontSize = 11.sp,
                                    color = KiteColors.Muted,
                                    style = LocalTextStyle.current.copy(fontFeatureSettings = "tnum"),
                                )
                            }
                        }
                        items(group.items, key = { it.host.id to it.session.id }, contentType = { "session" }) { row ->
                            val selected = !selectionCleared && state?.selectedHost == row.host.id && state.selectedSession == row.session.id
                            val unreadCount = sessionRowUnreadCount(row.session, isSelected = selected, isViewingConversation = isViewingConversation)
                            val hostLabel = if (showHostLabels) {
                                formatSessionRowHostLabel(row.host.host, alias = hostAliases[row.host.id])
                            } else {
                                null
                            }
                            SessionDrawerRow(
                                vm = vm,
                                row = row,
                                selected = selected,
                                unreadCount = unreadCount,
                                hostLabel = hostLabel,
                                hostLabelMaxWidth = hostLabelMaxWidth,
                                nowMs = nowMs,
                                visualOrder = visualOrder,
                                open = open,
                                handoffSession = handoffSession,
                                onRenameRequest = { renameTarget = row.host.id to row.session },
                            )
                        }
                    }
                } else {
                    items(rows, key = { it.host.id to it.session.id }, contentType = { "session" }) { row ->
                        val selected = !selectionCleared && state?.selectedHost == row.host.id && state.selectedSession == row.session.id
                        val unreadCount = sessionRowUnreadCount(row.session, isSelected = selected, isViewingConversation = isViewingConversation)
                        val hostLabel = if (showHostLabels) {
                            formatSessionRowHostLabel(row.host.host, alias = hostAliases[row.host.id])
                        } else {
                            null
                        }
                        SessionDrawerRow(
                            vm = vm,
                            row = row,
                            selected = selected,
                            unreadCount = unreadCount,
                            hostLabel = hostLabel,
                            hostLabelMaxWidth = hostLabelMaxWidth,
                            nowMs = nowMs,
                            visualOrder = visualOrder,
                            open = open,
                            handoffSession = handoffSession,
                            onRenameRequest = { renameTarget = row.host.id to row.session },
                        )
                    }
                }
                if (rows.isEmpty()) item {
                    val message = when {
                        search.isNotEmpty() -> R.string.no_session_matches
                        hosts.isEmpty() -> R.string.hosts_empty
                        archived -> R.string.no_archived_sessions
                        else -> R.string.no_active_sessions
                    }
                    Text(stringResource(message), color = KiteColors.Muted, fontSize = 13.sp, modifier = Modifier.padding(12.dp))
                }
            }
        }
        HorizontalDivider(color = KiteColors.Line)
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            TextButton(onClick = manageHosts, contentPadding = PaddingValues(horizontal = 10.dp)) {
                ProductIcon(Mark.Monitor, modifier = Modifier.size(18.dp))
                Spacer(Modifier.width(6.dp))
                Text(stringResource(R.string.hosts_title), fontSize = 13.sp)
            }
            TextButton(onClick = openControlRoomAction, contentPadding = PaddingValues(horizontal = 10.dp)) {
                ProductIcon(Mark.Dashboard, KiteColors.Link, Modifier.size(18.dp))
                Spacer(Modifier.width(6.dp))
                Text(stringResource(R.string.control_room_title), fontSize = 13.sp)
            }
        }
    }

    renameTarget?.let { (hostId, targetSession) ->
        RenameSessionSheet(
            initialTitle = targetSession.title,
            onRename = { newTitle -> vm.renameSession(hostId, targetSession.id, newTitle) },
            onDismiss = { renameTarget = null },
        )
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun SessionDrawerRow(
    vm: HostCheckViewModel,
    row: DrawerSession,
    selected: Boolean,
    unreadCount: Int,
    hostLabel: String?,
    hostLabelMaxWidth: Dp,
    nowMs: Long,
    visualOrder: List<WorkspaceSessionKey>,
    open: (String, String) -> Unit,
    handoffSession: ((String, SessionInfo) -> Unit)?,
    onRenameRequest: () -> Unit,
) {
    val (host, session, connected, effectiveStatus, effectiveArchived) = row
    val rowKey = WorkspaceSessionKey(host.id, session.id)
    val isRowArchiving = rowKey in vm.archivingKeys
    val model = remember(session, effectiveStatus, unreadCount, hostLabel) {
        buildSessionRowPresentation(session, effectiveStatus, unreadCount = unreadCount, hostLabel = hostLabel)
    }
    var menu by remember { mutableStateOf(false) }
    val haptic = LocalHapticFeedback.current
    val titleText = model.title ?: stringResource(R.string.session_untitled)
    val statusLabelText = model.status.labelRes?.let { stringResource(it) }
    val runningA11yText = model.status.dotA11yRes?.let { stringResource(it) }
    val timeText = formatRelativeTime(model.updatedMs, nowMs)
    val rowBg = if (selected) KiteColors.Selected else Color.Transparent
    val rowStateDesc = listOfNotNull(
        statusLabelText ?: runningA11yText,
        host.host.takeIf { it.isNotBlank() },
    ).joinToString(" · ")
    val menuItems = remember(unreadCount, handoffSession != null, effectiveArchived) {
        buildSessionRowMenuItems(
            unreadCount = unreadCount,
            includeHandoff = handoffSession != null,
            archived = effectiveArchived,
        )
    }

    Box(Modifier.fillMaxWidth()) {
        Surface(
            color = rowBg,
            shape = RoundedCornerShape(9.dp),
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = SESSION_ROW_HEIGHT_DP.dp),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = SESSION_ROW_HEIGHT_DP.dp)
                    .semantics {
                        this.selected = selected
                        if (rowStateDesc.isNotEmpty()) stateDescription = rowStateDesc
                    }
                    .combinedClickable(
                        enabled = !vm.sessionBusy,
                        onClick = { open(host.id, session.id) },
                        onLongClick = {
                            haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                            menu = true
                        },
                    )
                    .padding(horizontal = 12.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                SessionHarnessAvatar(
                    provider = model.provider,
                    indicator = model.status,
                    avatarSize = 32.dp,
                    dotBorderColor = if (selected) KiteColors.Selected else KiteColors.Surface,
                    unreadCount = model.unreadCount,
                )
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        CrossfadingSessionTitle(
                            title = titleText,
                            fontSize = 14.sp,
                            lineHeight = 20.sp,
                            fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                            color = KiteColors.Text,
                            maxLines = 1,
                            modifier = Modifier.weight(1f),
                        )
                        if (timeText.isNotEmpty()) {
                            Text(
                                text = timeText,
                                fontSize = 11.sp,
                                lineHeight = 16.sp,
                                color = KiteColors.Muted,
                                maxLines = 1,
                                softWrap = false,
                                style = LocalTextStyle.current.copy(fontFeatureSettings = "tnum"),
                            )
                        }
                    }
                    Row(
                        modifier = Modifier.fillMaxWidth().heightIn(min = 18.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        val line2 = buildAnnotatedString {
                            if (statusLabelText != null) {
                                withStyle(SpanStyle(color = statusIndicatorTextColor(model.status))) {
                                    append(statusLabelText)
                                }
                                if (model.preview.isNotEmpty()) {
                                    withStyle(SpanStyle(color = KiteColors.Muted)) {
                                        append(" · ")
                                        append(model.preview)
                                    }
                                }
                            } else if (model.preview.isNotEmpty()) {
                                withStyle(SpanStyle(color = KiteColors.Muted)) {
                                    append(model.preview)
                                }
                            }
                        }
                        Text(
                            text = line2,
                            fontSize = 12.sp,
                            lineHeight = 16.sp,
                            color = KiteColors.Muted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f),
                        )
                        val renderedHostLabel = model.hostLabel
                        if (renderedHostLabel != null && hostLabelMaxWidth > 0.dp) {
                            Text(
                                text = renderedHostLabel,
                                fontSize = 11.sp,
                                lineHeight = 16.sp,
                                fontWeight = FontWeight.Normal,
                                color = KiteColors.Muted,
                                textAlign = TextAlign.End,
                                maxLines = 1,
                                softWrap = false,
                                overflow = TextOverflow.MiddleEllipsis,
                                style = LocalTextStyle.current.copy(fontFeatureSettings = "tnum"),
                                modifier = Modifier.widthIn(max = hostLabelMaxWidth),
                            )
                        }
                    }
                }
            }
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            var lastGroup: Int? = null
            menuItems.forEach { item ->
                if (lastGroup != null && lastGroup != item.groupIndex) {
                    HorizontalDivider(color = KiteColors.Line)
                }
                lastGroup = item.groupIndex
                when (item.action) {
                    SessionRowMenuAction.MARK_READ -> {
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.session_mark_read)) },
                            leadingIcon = { ProductIcon(item.icon, KiteColors.Link, Modifier.size(18.dp)) },
                            onClick = {
                                menu = false
                                vm.engine.markSessionNotificationsRead(host.id, session.id)
                            },
                            enabled = unreadCount > 0,
                        )
                    }
                    SessionRowMenuAction.RENAME -> {
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.session_rename_menu)) },
                            leadingIcon = { ProductIcon(item.icon, modifier = Modifier.size(18.dp)) },
                            onClick = {
                                menu = false
                                onRenameRequest()
                            },
                            enabled = connected && !vm.sessionBusy && !isRowArchiving,
                        )
                    }
                    SessionRowMenuAction.HANDOFF -> {
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.handoff_session_menu_action)) },
                            leadingIcon = { ProductIcon(item.icon, modifier = Modifier.size(18.dp)) },
                            onClick = {
                                menu = false
                                handoffSession?.invoke(host.id, session)
                            },
                            enabled = connected && !vm.sessionBusy && !isRowArchiving && !effectiveArchived,
                        )
                    }
                    SessionRowMenuAction.ARCHIVE_OR_RESTORE -> {
                        DropdownMenuItem(
                            text = {
                                Text(
                                    stringResource(
                                        if (effectiveArchived) R.string.restore_session_short else R.string.archive_session_short,
                                    ),
                                )
                            },
                            leadingIcon = { ProductIcon(item.icon, modifier = Modifier.size(18.dp)) },
                            onClick = {
                                menu = false
                                vm.archiveSession(session.id, !effectiveArchived, host.id, visibleOrder = visualOrder)
                            },
                            enabled = connected && !isRowArchiving,
                        )
                    }
                    SessionRowMenuAction.DELETE -> {
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.delete_session_menu_action), color = KiteColors.Error) },
                            leadingIcon = { ProductIcon(item.icon, KiteColors.Error, Modifier.size(18.dp)) },
                            onClick = {
                                menu = false
                                vm.requestSessionDeletion(session, host.id)
                            },
                            enabled = connected && !vm.sessionBusy && !isRowArchiving,
                        )
                    }
                }
            }
        }
    }
}

@Composable
internal fun SessionHarnessAvatar(
    provider: String?,
    indicator: SessionStatusIndicator?,
    avatarSize: Dp,
    dotBorderColor: Color,
    modifier: Modifier = Modifier,
    unreadCount: Int = 0,
) {
    val dotColor = indicator?.dotTone?.let(::sessionDotToneColor)
    val dotA11y = indicator?.dotA11yRes?.let { stringResource(it) }
    val alpha = if (indicator?.offlineDimmed == true) 0.4f else 1f
    val tiled = avatarSize >= 28.dp
    val unreadLabel = if (tiled) formatUnreadCountBadge(unreadCount) else ""
    val unreadDesc = if (unreadLabel.isNotEmpty()) {
        stringResource(R.string.session_unread_badge_description, unreadCount)
    } else {
        null
    }
    Box(modifier.size(avatarSize), contentAlignment = Alignment.Center) {
        if (provider != null) {
            if (tiled) {
                val tileShape = RoundedCornerShape(8.dp)
                Box(
                    modifier = Modifier
                        .size(avatarSize)
                        .alpha(alpha)
                        .background(KiteColors.Field, tileShape)
                        .border(1.dp, KiteColors.Line, tileShape),
                    contentAlignment = Alignment.Center,
                ) {
                    HarnessIcon(
                        provider = provider,
                        modifier = Modifier.size(avatarSize - 10.dp),
                    )
                }
            } else {
                HarnessIcon(
                    provider = provider,
                    modifier = Modifier.size(avatarSize).alpha(alpha),
                )
            }
        }
        if (unreadLabel.isNotEmpty()) {
            UnreadCountBadge(
                label = unreadLabel,
                ringColor = dotBorderColor,
                contentDescription = unreadDesc,
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    // Offset outer 2dp-ringed container by (+6dp, -6dp) so the inner Link pill
                    // sits at exact top = avatar.top - 4dp and right = avatar.right + 4dp (§2.1).
                    .offset(x = 6.dp, y = (-6).dp)
                    .wrapContentSize(align = Alignment.TopEnd, unbounded = true),
            )
        }
        if (dotColor != null) {
            Box(
                Modifier
                    .align(if (provider == null) Alignment.Center else Alignment.BottomEnd)
                    .size(12.dp)
                    .background(dotBorderColor, CircleShape)
                    .padding(2.dp)
                    .background(dotColor, CircleShape)
                    .semantics {
                        if (dotA11y != null) contentDescription = dotA11y
                    },
            )
        }
    }
}

internal fun sessionDotToneColor(tone: SessionDotTone): Color = when (tone) {
    SessionDotTone.RUNNING -> KiteColors.Running
    SessionDotTone.WARNING -> KiteColors.Warning
    SessionDotTone.ERROR -> KiteColors.Error
}

internal fun statusIndicatorTextColor(indicator: SessionStatusIndicator): Color = when {
    indicator.offlineDimmed -> KiteColors.Muted
    indicator.dotTone == SessionDotTone.WARNING -> KiteColors.Warning
    indicator.dotTone == SessionDotTone.ERROR -> KiteColors.Error
    indicator.dotTone == SessionDotTone.RUNNING -> KiteColors.Running
    else -> KiteColors.Muted
}

@Composable
private fun formatRelativeTime(updatedMs: Long, nowMs: Long): String = when (val bucket = classifyRelativeTime(updatedMs, nowMs)) {
    RelativeTimeBucket.Empty -> ""
    RelativeTimeBucket.JustNow -> stringResource(R.string.time_just_now)
    is RelativeTimeBucket.Minutes -> stringResource(R.string.time_minutes_ago, bucket.count)
    is RelativeTimeBucket.Hours -> stringResource(R.string.time_hours_ago, bucket.count)
    is RelativeTimeBucket.Days -> stringResource(R.string.time_days_ago, bucket.count)
    is RelativeTimeBucket.DateFallback -> remember(bucket.updatedMs) {
        SimpleDateFormat("M/d", Locale.getDefault()).format(Date(bucket.updatedMs))
    }
}

/** A 40dp visual field keeps a 48dp touch row; creation shares its row. */
@Composable
internal fun SessionSearchRow(query: String, change: (String) -> Unit, create: () -> Unit, canCreate: Boolean) {
    var focused by remember { mutableStateOf(false) }
    val searchLabel = stringResource(R.string.search_sessions)
    val createLabel = stringResource(R.string.new_session)
    Row(Modifier.fillMaxWidth().padding(start = 12.dp, end = 4.dp).height(48.dp), verticalAlignment = Alignment.CenterVertically) {
        Surface(
            modifier = Modifier.weight(1f).height(40.dp),
            color = KiteColors.Field,
            shape = RoundedCornerShape(8.dp),
            border = BorderStroke(1.dp, if (focused) KiteColors.Focus else KiteColors.Outline),
        ) {
            Row(Modifier.padding(horizontal = 10.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                ProductIcon(Mark.Search, modifier = Modifier.size(17.dp))
                androidx.compose.foundation.text.BasicTextField(query, change, singleLine = true,
                    textStyle = LocalTextStyle.current.copy(color = KiteColors.Text, fontSize = 13.sp),
                    cursorBrush = androidx.compose.ui.graphics.SolidColor(KiteColors.Focus),
                    modifier = Modifier.weight(1f).onFocusChanged { focused = it.isFocused }.semantics { contentDescription = searchLabel },
                    decorationBox = { field -> Box(contentAlignment = Alignment.CenterStart) { if (query.isEmpty()) Text(searchLabel, fontSize = 13.sp, color = KiteColors.Muted); field() } })
            }
        }
        IconButton(onClick = create, enabled = canCreate, modifier = Modifier.size(48.dp).semantics { contentDescription = createLabel }) {
            PrimaryActionIcon(Mark.Plus, canCreate, 30.dp)
        }
    }
}

internal fun sessionSortLabel(order: SessionSortOrder): Int = when (order) {
    SessionSortOrder.NEWEST -> R.string.sort_newest
    SessionSortOrder.OLDEST -> R.string.sort_oldest
    SessionSortOrder.RECENT_ACTIVITY -> R.string.sort_activity
    SessionSortOrder.TITLE -> R.string.sort_title
}

internal fun sessionStatusColor(status: SessionStatus) = when (status) {
    SessionStatus.Running, SessionStatus.Starting -> KiteColors.Running
    SessionStatus.Question, SessionStatus.Attention, SessionStatus.Paused -> KiteColors.Warning
    SessionStatus.Completed -> KiteColors.Success
    SessionStatus.Failed -> KiteColors.Error
    else -> KiteColors.Muted
}

@Composable
internal fun SessionStatusBadge(status: SessionStatus) {
    val color = sessionStatusColor(status)
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        Box(Modifier.size(6.dp).background(color, RoundedCornerShape(3.dp)))
        Text(stringResource(status.label), fontSize = 11.sp, color = color)
    }
}

@Composable
internal fun ArchivedReleaseControls(enabled: Boolean, releasing: Boolean, result: String?, onRelease: () -> Unit) {
    Column {
        TextButton(onClick = onRelease, enabled = enabled && !releasing, modifier = Modifier.padding(horizontal = 14.dp)) {
            if (releasing) { CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 1.5.dp); Spacer(Modifier.width(8.dp)) }
            Text(stringResource(if (releasing) R.string.archived_releasing else R.string.release_archived_processes))
        }
        result?.let { Text(it, fontSize = 12.sp, color = KiteColors.Muted, modifier = Modifier.padding(horizontal = 24.dp, vertical = 4.dp)) }
    }
}

@Composable
internal fun DeleteSessionDialog(
    title: String,
    hostName: String,
    enabled: Boolean,
    deleting: Boolean,
    failure: String?,
    onDelete: () -> Unit,
    onDismiss: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(dismissOnBackPress = !deleting, dismissOnClickOutside = !deleting),
        title = { Text(stringResource(R.string.delete_session)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(stringResource(R.string.delete_session_confirmation, title))
                Text(stringResource(R.string.delete_session_host, hostName))
                failure?.let {
                    Text(
                        stringResource(R.string.delete_session_failed, it),
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                        color = MaterialTheme.colorScheme.error,
                    )
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = onDelete,
                enabled = enabled && !deleting,
                colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
            ) {
                if (deleting) {
                    CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 1.5.dp)
                    Spacer(Modifier.width(8.dp))
                }
                val label = when {
                    deleting -> R.string.delete_session_in_progress
                    failure != null -> R.string.retry
                    else -> R.string.delete_session
                }
                Text(stringResource(label))
            }
        },
        dismissButton = { TextButton(onClick = onDismiss, enabled = !deleting) { Text(stringResource(R.string.cancel)) } },
    )
}

/** §2.3 single-input bottom Sheet for manual session rename; rejects empty with inline error. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun RenameSessionSheet(
    initialTitle: String,
    onRename: suspend (String) -> Result<Unit>,
    onDismiss: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    var titleDraft by remember(initialTitle) { mutableStateOf(initialTitle.trim()) }
    var errorMessage by remember { mutableStateOf<String?>(null) }
    var saving by remember { mutableStateOf(false) }
    val emptyError = stringResource(R.string.session_rename_empty_error)
    val genericError = stringResource(R.string.error_action)
    val closeLabel = stringResource(R.string.dismiss)

    fun submit() {
        if (saving) return
        val clean = validateSessionRenameTitle(titleDraft)
        if (clean == null) {
            errorMessage = emptyError
            return
        }
        saving = true
        errorMessage = null
        scope.launch {
            val result = onRename(clean)
            saving = false
            result.onSuccess {
                onDismiss()
            }.onFailure { err ->
                errorMessage = err.message?.takeIf { it.isNotBlank() } ?: genericError
            }
        }
    }

    ModalBottomSheet(
        onDismissRequest = { if (!saving) onDismiss() },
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
                .imePadding()
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.session_rename_title),
                    fontSize = 18.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = KiteColors.Text,
                    modifier = Modifier.weight(1f),
                )
                IconButton(
                    onClick = { if (!saving) onDismiss() },
                    enabled = !saving,
                    modifier = Modifier.semantics { contentDescription = closeLabel },
                ) {
                    ProductIcon(Mark.Close, KiteColors.Muted, Modifier.size(19.dp))
                }
            }

            OutlinedTextField(
                value = titleDraft,
                onValueChange = {
                    titleDraft = it
                    if (errorMessage != null) errorMessage = null
                },
                placeholder = { Text(stringResource(R.string.session_rename_placeholder), fontSize = 14.sp) },
                singleLine = true,
                enabled = !saving,
                isError = errorMessage != null,
                supportingText = errorMessage?.let { err ->
                    { Text(err, color = KiteColors.Error, fontSize = 12.sp) }
                },
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { submit() }),
                modifier = Modifier.fillMaxWidth(),
            )

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.End,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                TextButton(
                    onClick = onDismiss,
                    enabled = !saving,
                ) {
                    Text(stringResource(R.string.cancel))
                }
                Spacer(Modifier.width(8.dp))
                Button(
                    onClick = ::submit,
                    enabled = !saving,
                    shape = RoundedCornerShape(10.dp),
                ) {
                    if (saving) {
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
    }
}
