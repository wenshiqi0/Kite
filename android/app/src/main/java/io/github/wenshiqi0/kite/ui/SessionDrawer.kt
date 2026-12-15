package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.ui.theme.KiteColors

import androidx.annotation.StringRes
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.DialogProperties
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*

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
@Composable fun sessionTitle(session: SessionInfo): String = session.title.ifBlank { providerLabel(session.provider) + " · " + stringResource(R.string.new_session_short) }

private data class DrawerSession(val host: HostRecord, val session: SessionInfo, val connected: Boolean) {
    fun matches(query: String): Boolean =
        query.isEmpty() ||
            listOf(
                host.host,
                session.title,
                session.preview,
                session.provider,
                session.gitWorkspace?.repoName.orEmpty(),
                session.gitWorkspace?.branch.orEmpty(),
            ).any { it.contains(query, ignoreCase = true) } ||
            session.subagents.any { task ->
                listOf(task.name, task.task, task.machine.orEmpty(), task.provider.orEmpty())
                    .any { it.contains(query, ignoreCase = true) }
            }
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
    inspectSubagent: ((String, String, SubagentInfo) -> Unit)? = null,
    openInbox: (() -> Unit)? = null,
    openControlRoom: (() -> Unit)? = null,
    handoffSession: ((String, SessionInfo) -> Unit)? = null,
) {
    var archived by rememberSaveable { mutableStateOf(false) }
    var groupByProject by rememberSaveable { mutableStateOf(false) }
    var query by rememberSaveable { mutableStateOf("") }
    var sortMenu by remember { mutableStateOf(false) }
    val search = query.trim()
    val hosts = state?.hosts.orEmpty().associateBy { it.id }
    val workspaces = state?.hostConnections.orEmpty().associateBy { it.hostId }
    val sessionsByHost = workspaces.mapValues { (_, workspace) -> workspace.sessions.associateBy { it.id } }
    val rows = state?.workspaceSessionOrder.orEmpty().mapNotNull { key ->
        val host = hosts[key.hostId] ?: return@mapNotNull null
        val session = sessionsByHost[key.hostId]?.get(key.sessionId) ?: return@mapNotNull null
        val selected = state?.selectedHost == host.id && state.selectedSession == session.id
        val visible = session.archived == archived && (search.isNotEmpty() || !session.delegatedChild || selected)
        val row = DrawerSession(host, session, workspaces[host.id]?.connection == ConnectionStatus.CONNECTED)
        row.takeIf { visible && it.matches(search) }
    }
    val projectGroups = remember(rows, groupByProject) {
        if (groupByProject) groupSessionsByProject(rows) { it.session.gitWorkspace } else emptyList()
    }
    val drawerInboxBadge = inboxBadge(
        state?.pendingActionCount?.toInt() ?: 0,
        state?.unreadCount?.toInt() ?: 0,
    )
    Column(Modifier.fillMaxHeight().width(310.dp)) {
        Row(Modifier.fillMaxWidth().height(44.dp).padding(start = 16.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(R.string.sessions_title), fontSize = 18.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
            if (openInbox != null) InboxBadgeButton(drawerInboxBadge, onClick = openInbox)
            val description = stringResource(R.string.close_navigation)
            IconButton(onClick = close, modifier = Modifier.semantics { contentDescription = description }) { ProductIcon(Mark.Close) }
        }
        SessionSearchRow(query, { query = it }, create,
            !vm.creatingAgent && !vm.sessionBusy && state?.hostConnections?.any { it.connection == ConnectionStatus.CONNECTED } == true)
        Row(Modifier.fillMaxWidth().padding(start = 10.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            listOf(false, true).forEach { filter ->
                TextButton(onClick = { archived = filter }, contentPadding = PaddingValues(horizontal = 8.dp)) {
                    Text(stringResource(if (filter) R.string.active_archive_label else R.string.active_session_label),
                        color = if (archived == filter) KiteColors.Accent else KiteColors.Muted, fontSize = 12.sp)
                }
            }
            Spacer(Modifier.weight(1f))
            val groupLabel = stringResource(R.string.group_by_project)
            Surface(
                onClick = { groupByProject = !groupByProject },
                color = if (groupByProject) KiteColors.AccentSurface else Color.Transparent,
                shape = RoundedCornerShape(8.dp),
                border = if (groupByProject) BorderStroke(1.dp, KiteColors.Accent.copy(alpha = 0.45f)) else null,
                modifier = Modifier.semantics { contentDescription = groupLabel },
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 6.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(3.dp),
                ) {
                    ProductIcon(Mark.Branch, color = if (groupByProject) KiteColors.Accent else KiteColors.Muted, modifier = Modifier.size(13.dp))
                    Text(groupLabel, fontSize = 11.sp, color = if (groupByProject) KiteColors.Accent else KiteColors.Muted)
                }
            }
            Box {
                val label = stringResource(R.string.session_sort)
                IconButton(onClick = { sortMenu = true }, modifier = Modifier.semantics { contentDescription = label }) { ProductIcon(Mark.Sort, modifier = Modifier.size(18.dp)) }
                DropdownMenu(sortMenu, { sortMenu = false }) {
                    SessionSortOrder.entries.forEach { order ->
                        DropdownMenuItem(text = { Text((if (state?.workspaceSessionSort == order) "✓ " else "") + stringResource(sessionSortLabel(order))) },
                            onClick = { sortMenu = false; vm.setSessionSort(order) }, enabled = !vm.sessionBusy)
                    }
                }
            }
        }
        LazyColumn(Modifier.weight(1f).fillMaxWidth(), contentPadding = PaddingValues(horizontal = 10.dp, vertical = 4.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            if (groupByProject && projectGroups.isNotEmpty()) {
                for (group in projectGroups) {
                    item(key = "group:${group.key}", contentType = "project-header") {
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(start = 8.dp, end = 8.dp, top = 8.dp, bottom = 2.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            if (group.repoName != null) {
                                ProductIcon(Mark.Branch, KiteColors.Accent, Modifier.size(13.dp))
                            }
                            Text(
                                text = group.repoName ?: stringResource(R.string.project_group_ungrouped),
                                fontSize = 11.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = if (group.repoName != null) KiteColors.Accent else KiteColors.Muted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f),
                            )
                            Text(
                                text = stringResource(R.string.project_group_meta, group.items.size),
                                fontSize = 10.sp,
                                color = KiteColors.Muted,
                            )
                        }
                    }
                    items(group.items, key = { it.host.id to it.session.id }, contentType = { "session" }) { row ->
                        SessionDrawerRow(vm, state, row, search, open, inspectSubagent, handoffSession)
                    }
                }
            } else {
                items(rows, key = { it.host.id to it.session.id }, contentType = { "session" }) { row ->
                    SessionDrawerRow(vm, state, row, search, open, inspectSubagent, handoffSession)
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
        HorizontalDivider()
        Row(Modifier.padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            TextButton(onClick = manageHosts, contentPadding = PaddingValues(horizontal = 8.dp)) {
                ProductIcon(Mark.Monitor, modifier = Modifier.size(17.dp))
                Spacer(Modifier.width(6.dp))
                Text(stringResource(R.string.hosts_title), fontSize = 13.sp)
            }
            if (openControlRoom != null) {
                TextButton(onClick = openControlRoom, contentPadding = PaddingValues(horizontal = 8.dp)) {
                    ProductIcon(Mark.Dashboard, KiteColors.Accent, Modifier.size(16.dp))
                    Spacer(Modifier.width(5.dp))
                    Text(stringResource(R.string.control_room_title), fontSize = 13.sp)
                }
            }
            TextButton(onClick = openUsage, contentPadding = PaddingValues(horizontal = 8.dp)) {
                Text(stringResource(R.string.usage_overview_open), fontSize = 13.sp)
            }
        }
    }
}

@Composable
private fun SessionDrawerRow(
    vm: HostCheckViewModel,
    state: CoreSnapshot?,
    row: DrawerSession,
    search: String,
    open: (String, String) -> Unit,
    inspectSubagent: ((String, String, SubagentInfo) -> Unit)?,
    handoffSession: ((String, SessionInfo) -> Unit)?,
) {
    val (host, session, connected) = row
    var menu by remember { mutableStateOf(false) }
    val selected = state?.selectedHost == host.id && state.selectedSession == session.id
    val status = when {
        selected && state?.question != null -> "question"
        selected && state?.approval != null -> "blocked"
        else -> session.status
    }
    Surface(color = if (selected) KiteColors.Selected else Color.Transparent, shape = RoundedCornerShape(9.dp), modifier = Modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth().semantics { this.selected = selected }.clickable(enabled = !vm.sessionBusy) { open(host.id, session.id) }.padding(start = 12.dp, top = 8.dp, bottom = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(sessionTitle(session), fontSize = 14.sp, fontWeight = if (selected) FontWeight.Medium else FontWeight.Normal, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                    HarnessIcon(session.provider, Modifier.size(15.dp))
                    Text(host.host, fontSize = 11.sp, color = KiteColors.Muted, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                    SessionStatusBadge(sessionStatus(status, connected))
                }
                session.gitWorkspace?.let { ws ->
                    GitWorkspaceBadgeRow(ws)
                }
                if (session.handoffOrigin != null || session.delegationPolicy != null) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        session.handoffOrigin?.let { origin ->
                            HandoffOriginBadge(origin, Modifier.weight(1f, fill = false))
                        }
                        PermissionPolicyBadge(session.delegationPolicy, session.inheritedFromParent)
                    }
                }
                if (session.preview.isNotBlank()) Text(session.preview, fontSize = 11.sp, color = KiteColors.Muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            Box {
                val label = stringResource(R.string.session_actions)
                IconButton(onClick = { menu = true }, modifier = Modifier.size(40.dp).semantics { contentDescription = label }) { ProductIcon(Mark.More, modifier = Modifier.size(17.dp)) }
                DropdownMenu(menu, { menu = false }) {
                    if (handoffSession != null) {
                        DropdownMenuItem(
                            text = { Text(stringResource(R.string.handoff_session_action)) },
                            leadingIcon = { ProductIcon(Mark.Handoff, modifier = Modifier.size(16.dp)) },
                            onClick = { menu = false; handoffSession(host.id, session) },
                            enabled = connected && !vm.sessionBusy && !session.archived,
                        )
                    }
                    DropdownMenuItem(text = { Text(stringResource(if (session.archived) R.string.restore_session else R.string.archive_session)) }, onClick = { menu = false; vm.archiveSession(session.id, !session.archived, host.id) }, enabled = connected && !vm.sessionBusy)
                    DropdownMenuItem(text = { Text(stringResource(R.string.delete_session), color = MaterialTheme.colorScheme.error) }, onClick = { menu = false; vm.requestSessionDeletion(session, host.id) }, enabled = connected && !vm.sessionBusy)
                }
            }
        }
    }
    AssociatedTasks("${host.id}/${session.id}/${search.isNotEmpty()}", session.subagents, session.subagentsError, connected,
        Modifier.padding(start = 16.dp, bottom = 4.dp), initiallyExpanded = search.isNotEmpty(),
        inspect = inspectSubagent?.let { inspect -> { child -> inspect(host.id, session.id, child) } },
        workflowSummary = session.workflowSummary)
}

@Composable
private fun GitWorkspaceBadgeRow(ws: GitWorkspaceInfo) {
    val label = gitWorkspaceBadgeText(ws)
    if (label.isEmpty()) return
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Surface(
            color = KiteColors.Raised,
            shape = RoundedCornerShape(6.dp),
            border = BorderStroke(1.dp, KiteColors.Line),
            modifier = Modifier.weight(1f, fill = false),
        ) {
            Row(
                modifier = Modifier.padding(horizontal = 5.dp, vertical = 1.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(3.dp),
            ) {
                ProductIcon(Mark.Branch, KiteColors.Accent, Modifier.size(10.dp))
                Text(
                    text = label,
                    fontSize = 10.sp,
                    color = KiteColors.Text,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        if (ws.linked) {
            Surface(color = KiteColors.AccentSurface, shape = RoundedCornerShape(5.dp)) {
                Text(
                    text = stringResource(R.string.worktree_linked_badge),
                    fontSize = 9.sp,
                    color = KiteColors.Accent,
                    modifier = Modifier.padding(horizontal = 4.dp, vertical = 1.dp),
                )
            }
        }
        if (ws.writeLocked) {
            Surface(color = KiteColors.WarningSurface, shape = RoundedCornerShape(5.dp)) {
                Row(
                    modifier = Modifier.padding(horizontal = 4.dp, vertical = 1.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    ProductIcon(Mark.Lock, KiteColors.Warning, Modifier.size(9.dp))
                    Text(
                        text = stringResource(R.string.worktree_write_locked_badge),
                        fontSize = 9.sp,
                        color = KiteColors.Warning,
                    )
                }
            }
        }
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
