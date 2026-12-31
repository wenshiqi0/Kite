package io.github.wenshiqi0.kite.ui

import android.content.Intent
import android.provider.Settings
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AgentNoticeInfo
import io.github.wenshiqi0.kite.core.AgentNoticeKind
import io.github.wenshiqi0.kite.core.CoreSnapshot
import io.github.wenshiqi0.kite.core.InboxPendingActionInfo
import io.github.wenshiqi0.kite.core.InboxPendingActionKind
import io.github.wenshiqi0.kite.data.SystemPush
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import java.text.DateFormat
import java.util.Date

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AgentNotificationCenter(
    vm: HostCheckViewModel,
    state: CoreSnapshot?,
    inbox: List<AgentNoticeInfo>,
    onOpen: (String) -> Unit,
    onClose: () -> Unit,
    onOpenTarget: (String, String) -> Unit = { hostId, sessionId ->
        onClose()
        vm.openInboxTarget(hostId, sessionId)
    },
) {
    val context = LocalContext.current
    val pendingActions = state?.pendingActions.orEmpty()
    val pendingCount = state?.pendingActionCount?.toInt() ?: pendingActions.size
    val unreadTotal = state?.unreadTotal?.toInt() ?: inbox.count { !it.read }
    val hostsById = remember(state?.hosts) { state?.hosts.orEmpty().associateBy { it.id } }
    val hostAliasesById = remember(state?.controlRoom?.hosts) {
        state?.controlRoom?.hosts.orEmpty()
            .mapNotNull { info -> info.hostLabel.trim().takeIf { it.isNotEmpty() }?.let { info.hostId to it } }
            .toMap()
    }

    var selectedFilter by rememberSaveable { mutableStateOf(defaultInboxFilter()) }
    var settingsExpanded by rememberSaveable { mutableStateOf(false) }
    var notificationsEnabled by remember { mutableStateOf(vm.engine.agentNotifications.enabled) }
    val systemPush = vm.engine.systemPush
    var endpointDraft by remember(systemPush.channel, systemPush.endpoint) { mutableStateOf(systemPush.endpoint) }

    val filteredNotices = remember(selectedFilter, inbox) { filterInboxNotices(selectedFilter, inbox) }
    val showPending = showPendingActionsSection(selectedFilter, pendingActions.size)
    val settingsLabel = stringResource(R.string.inbox_settings)
    val closeLabel = stringResource(R.string.dismiss)

    ModalBottomSheet(
        onDismissRequest = onClose,
        modifier = Modifier.statusBarsPadding(),
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        // Keep the expanded anchor independent of the sheet offset as a fling settles.
        contentWindowInsets = { WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom) },
        containerColor = KiteColors.Surface,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.86f)
                .padding(horizontal = 16.dp)
                .nestedScroll(SheetListScrollBoundary),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.inbox_title),
                    fontSize = 18.sp,
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.weight(1f),
                )
                if (unreadTotal > 0 || inbox.any { !it.read }) {
                    TextButton(onClick = vm::markAllNotificationsRead) {
                        Text(stringResource(R.string.inbox_mark_all_read), fontSize = 12.sp)
                    }
                }
                IconButton(
                    onClick = { settingsExpanded = !settingsExpanded },
                    modifier = Modifier.semantics { contentDescription = settingsLabel },
                ) {
                    ProductIcon(
                        mark = Mark.Settings,
                        color = if (settingsExpanded) KiteColors.Accent else KiteColors.Muted,
                        modifier = Modifier.size(19.dp),
                    )
                }
                IconButton(
                    onClick = onClose,
                    modifier = Modifier.semantics { contentDescription = closeLabel },
                ) {
                    ProductIcon(Mark.Close, modifier = Modifier.size(19.dp))
                }
            }

            if (!notificationsEnabled || !vm.engine.agentNotifications.permissionGranted()) {
                Surface(
                    color = KiteColors.WarningSurface,
                    shape = RoundedCornerShape(12.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .clickable { settingsExpanded = true },
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            text = stringResource(
                                if (!notificationsEnabled) R.string.notice_push_disabled
                                else R.string.notice_permission_missing,
                            ),
                            fontSize = 12.sp,
                            color = KiteColors.Warning,
                            modifier = Modifier.weight(1f),
                        )
                        Text(
                            text = stringResource(R.string.inbox_settings),
                            fontSize = 12.sp,
                            fontWeight = FontWeight.Medium,
                            color = KiteColors.Accent,
                        )
                    }
                }
            }

            if (settingsExpanded) {
                InboxPushSettingsCard(
                    enabled = notificationsEnabled,
                    permissionGranted = vm.engine.agentNotifications.permissionGranted(),
                    systemPush = systemPush,
                    endpointDraft = endpointDraft,
                    onEndpointDraftChange = { endpointDraft = it },
                    onToggleEnabled = {
                        notificationsEnabled = it
                        vm.engine.enableAgentNotifications(it)
                    },
                    onOpenSystemSettings = {
                        context.startActivity(
                            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                                .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName),
                        )
                    },
                )
            }

            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                InboxFilter.entries.forEach { filter ->
                    val count = when (filter) {
                        InboxFilter.PENDING -> pendingCount
                        InboxFilter.ALL -> inbox.size + pendingCount
                    }
                    val base = stringResource(filter.label)
                    val label = if (count > 0 && filter == InboxFilter.PENDING) {
                        stringResource(R.string.inbox_filter_count, base, count)
                    } else {
                        base
                    }
                    val active = selectedFilter == filter
                    Surface(
                        onClick = { selectedFilter = filter },
                        color = if (active) KiteColors.AccentSurface else KiteColors.Raised,
                        shape = RoundedCornerShape(16.dp),
                        border = BorderStroke(
                            1.dp,
                            if (active) KiteColors.Accent else KiteColors.Line,
                        ),
                    ) {
                        Text(
                            text = label,
                            fontSize = 12.sp,
                            fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal,
                            color = if (active) KiteColors.Accent else KiteColors.Text,
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                        )
                    }
                }
            }

            val isEmpty = !showPending && filteredNotices.isEmpty()
            if (isEmpty) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(vertical = 32.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = stringResource(
                            when (selectedFilter) {
                                InboxFilter.PENDING -> R.string.inbox_empty_pending
                                InboxFilter.ALL -> R.string.notice_empty
                            },
                        ),
                        color = KiteColors.Muted,
                        fontSize = 13.sp,
                    )
                }
            } else {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f),
                    contentPadding = PaddingValues(bottom = 16.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    if (showPending) {
                        item(key = "pending-header") {
                            Row(
                                modifier = Modifier.fillMaxWidth().padding(top = 2.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                Box(Modifier.size(7.dp).background(KiteColors.Warning, RoundedCornerShape(7.dp)))
                                Text(
                                    text = stringResource(R.string.inbox_pending_actions_header),
                                    fontSize = 12.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = KiteColors.Warning,
                                )
                            }
                        }
                        items(
                            items = pendingActions,
                            key = { "pending:${it.hostId}/${it.sessionId}/${it.kind.name}" },
                        ) { action ->
                            val hostLabel = formatInboxHostLabel(
                                hostLabel = action.hostLabel,
                                hostAddress = hostsById[action.hostId]?.host,
                                hostAlias = hostAliasesById[action.hostId],
                            )
                            PendingActionRow(action, hostLabel) {
                                onOpenTarget(action.hostId, action.sessionId)
                            }
                        }
                    }

                    if (filteredNotices.isNotEmpty()) {
                        item(key = "events-header") {
                            Text(
                                text = stringResource(R.string.inbox_events_header),
                                fontSize = 12.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = KiteColors.Muted,
                                modifier = Modifier.padding(top = if (showPending) 6.dp else 2.dp),
                            )
                        }
                        items(filteredNotices, key = { it.id }) { notice ->
                            val hostLabel = formatInboxHostLabel(
                                hostLabel = notice.hostLabel,
                                hostAddress = hostsById[notice.hostId]?.host,
                                hostAlias = hostAliasesById[notice.hostId],
                            )
                            NoticeRow(notice, hostLabel) { onOpen(notice.id) }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun PendingActionRow(
    action: InboxPendingActionInfo,
    hostLabel: String,
    onClick: () -> Unit,
) {
    val kindLabel = stringResource(
        when (action.kind) {
            InboxPendingActionKind.APPROVAL -> R.string.inbox_pending_approval
            InboxPendingActionKind.QUESTION -> R.string.inbox_pending_question
        },
    )
    val title = action.sessionTitle.trim().ifEmpty { stringResource(R.string.session_untitled) }
    val timeText = remember(action.updatedMs) {
        if (action.updatedMs > 0L) {
            DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT).format(Date(action.updatedMs))
        } else {
            ""
        }
    }
    Surface(
        modifier = Modifier.fillMaxWidth().clickable(onClick = onClick),
        shape = RoundedCornerShape(14.dp),
        color = KiteColors.WarningSurface,
        border = BorderStroke(1.dp, KiteColors.Warning.copy(alpha = 0.55f)),
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Surface(
                    color = KiteColors.Warning.copy(alpha = 0.2f),
                    shape = RoundedCornerShape(6.dp),
                ) {
                    Text(
                        text = kindLabel,
                        fontSize = 10.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = KiteColors.Warning,
                        modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                    )
                }
                Text(
                    text = title,
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                    color = KiteColors.Text,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
            }
            if (action.summary.isNotBlank()) {
                Text(
                    text = action.summary,
                    style = MaterialTheme.typography.bodySmall,
                    color = KiteColors.Text,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            val meta = listOf(
                hostLabel,
                providerLabel(action.provider),
                timeText,
            ).filter { it.isNotBlank() }.joinToString(" · ")
            Text(
                text = meta,
                style = MaterialTheme.typography.labelSmall,
                color = KiteColors.Muted,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

@Composable
private fun NoticeRow(
    notice: AgentNoticeInfo,
    hostLabel: String,
    onClick: () -> Unit,
) {
    val timeText = remember(notice.createdMs) {
        DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT).format(Date(notice.createdMs))
    }
    Surface(
        modifier = Modifier.fillMaxWidth().clickable(onClick = onClick),
        shape = RoundedCornerShape(12.dp),
        color = KiteColors.Raised,
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                if (!notice.read) {
                    Box(
                        modifier = Modifier
                            .size(6.dp)
                            .background(KiteColors.Link, CircleShape),
                    )
                }
                Text(
                    text = notice.title.trim().ifEmpty { stringResource(R.string.session_untitled) },
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = if (!notice.read) FontWeight.SemiBold else FontWeight.Medium,
                    color = KiteColors.Text,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
            }
            Text(
                text = stringResource(
                    when (notice.kind) {
                        AgentNoticeKind.COMPLETED -> R.string.notice_completed
                        AgentNoticeKind.QUESTION -> R.string.notice_question
                        AgentNoticeKind.ATTENTION -> R.string.notice_attention
                        AgentNoticeKind.FAILED -> R.string.notice_failed
                    },
                ),
                style = MaterialTheme.typography.bodySmall,
                color = KiteColors.Muted,
            )
            listOfNotNull(notice.command, notice.cwd, notice.question).forEach { detail ->
                Text(
                    text = detail,
                    style = MaterialTheme.typography.bodySmall,
                    color = KiteColors.Muted,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            val meta = listOf(hostLabel, timeText).filter { it.isNotBlank() }.joinToString(" · ")
            Text(
                text = meta,
                style = MaterialTheme.typography.labelSmall,
                color = KiteColors.Muted,
            )
        }
    }
}

@Composable
private fun InboxPushSettingsCard(
    enabled: Boolean,
    permissionGranted: Boolean,
    systemPush: SystemPush,
    endpointDraft: String,
    onEndpointDraftChange: (String) -> Unit,
    onToggleEnabled: (Boolean) -> Unit,
    onOpenSystemSettings: () -> Unit,
) {
    Surface(
        color = KiteColors.Raised,
        shape = RoundedCornerShape(14.dp),
        border = BorderStroke(1.dp, KiteColors.Line),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.notice_enabled),
                    fontSize = 14.sp,
                    modifier = Modifier.weight(1f),
                )
                Switch(checked = enabled, onCheckedChange = onToggleEnabled)
            }
            if (enabled && !permissionGranted) {
                Text(
                    text = stringResource(R.string.notice_permission_missing),
                    style = MaterialTheme.typography.bodySmall,
                    color = KiteColors.Warning,
                )
            }
            TextButton(
                onClick = onOpenSystemSettings,
                contentPadding = PaddingValues(horizontal = 4.dp, vertical = 0.dp),
            ) {
                Text(stringResource(R.string.notice_system_settings), fontSize = 12.sp)
            }
            HorizontalDivider(color = KiteColors.Line)
            Text(
                text = stringResource(R.string.inbox_push_channel_label),
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium,
                color = KiteColors.Muted,
            )
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                PushChannelOption.entries.forEach { option ->
                    val selected = systemPush.channel == option
                    Surface(
                        onClick = { systemPush.selectChannel(option) },
                        color = if (selected) KiteColors.AccentSurface else KiteColors.Surface,
                        shape = RoundedCornerShape(10.dp),
                        border = BorderStroke(1.dp, if (selected) KiteColors.Accent else KiteColors.Line),
                    ) {
                        Text(
                            text = stringResource(option.label),
                            fontSize = 12.sp,
                            color = if (selected) KiteColors.Accent else KiteColors.Text,
                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
                        )
                    }
                }
            }

            if (systemPush.channel == PushChannelOption.UNIFIED_PUSH) {
                LaunchedEffect(systemPush.channel) {
                    systemPush.refreshUnifiedPushDistributors()
                }
                UnifiedPushDistributorSection(
                    enabled = enabled,
                    systemPush = systemPush,
                    onClearDraft = { onEndpointDraftChange("") },
                )
            }

            if (systemPush.channel.selfHosted) {
                OutlinedTextField(
                    value = endpointDraft,
                    onValueChange = onEndpointDraftChange,
                    label = { Text(stringResource(R.string.inbox_push_endpoint_label)) },
                    placeholder = { Text(stringResource(R.string.inbox_push_endpoint_hint), fontSize = 12.sp) },
                    singleLine = true,
                    enabled = enabled,
                    modifier = Modifier.fillMaxWidth(),
                )
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Button(
                        onClick = { systemPush.saveSelfHostedEndpoint(systemPush.channel, endpointDraft) },
                        enabled = enabled && endpointDraft.isNotBlank(),
                        shape = RoundedCornerShape(10.dp),
                    ) {
                        Text(stringResource(R.string.inbox_push_save), fontSize = 12.sp)
                    }
                    if (systemPush.endpoint.isNotBlank() || endpointDraft.isNotBlank()) {
                        OutlinedButton(
                            onClick = {
                                onEndpointDraftChange("")
                                systemPush.clearSelfHostedEndpoint()
                            },
                            enabled = enabled,
                            shape = RoundedCornerShape(10.dp),
                        ) {
                            Text(stringResource(R.string.inbox_push_clear), fontSize = 12.sp)
                        }
                    }
                }
            }

            val statusRes = when (systemPush.status) {
                SystemPush.Status.READY -> if (systemPush.channel.selfHosted) R.string.inbox_push_self_hosted_ready else R.string.notice_push_ready
                SystemPush.Status.NO_PLAY_SERVICES -> R.string.notice_push_no_play
                SystemPush.Status.REGISTERING -> R.string.notice_push_registering
                SystemPush.Status.HOST_UNCONFIGURED -> R.string.notice_push_host_missing
                SystemPush.Status.RETRY -> R.string.notice_push_retry
                SystemPush.Status.PERMISSION -> R.string.notice_permission_missing
                SystemPush.Status.DISABLED -> R.string.notice_push_disabled
                SystemPush.Status.INVALID_ENDPOINT -> R.string.inbox_push_invalid_endpoint
                SystemPush.Status.DISTRIBUTOR_FAILED -> R.string.inbox_push_up_failed
                SystemPush.Status.DISTRIBUTOR_REFUSED -> R.string.inbox_push_up_refused
                SystemPush.Status.UNCONFIGURED -> if (systemPush.channel == PushChannelOption.UNIFIED_PUSH) {
                    R.string.inbox_push_up_unconfigured
                } else if (systemPush.channel.selfHosted) {
                    R.string.inbox_push_self_hosted_unconfigured
                } else {
                    R.string.notice_push_unconfigured
                }
            }
            Text(
                text = stringResource(statusRes),
                style = MaterialTheme.typography.bodySmall,
                color = when (systemPush.status) {
                    SystemPush.Status.READY -> KiteColors.Success
                    SystemPush.Status.INVALID_ENDPOINT,
                    SystemPush.Status.DISTRIBUTOR_FAILED,
                    SystemPush.Status.DISTRIBUTOR_REFUSED,
                    -> MaterialTheme.colorScheme.error
                    else -> KiteColors.Muted
                },
            )
            if (!systemPush.channel.selfHosted && systemPush.status == SystemPush.Status.NO_PLAY_SERVICES) {
                Text(
                    text = stringResource(R.string.inbox_push_no_play_hint),
                    style = MaterialTheme.typography.labelSmall,
                    color = KiteColors.Accent,
                )
            }
        }
    }
}

@Composable
private fun UnifiedPushDistributorSection(
    enabled: Boolean,
    systemPush: SystemPush,
    onClearDraft: () -> Unit,
) {
    val distributors = systemPush.unifiedPushDistributors
    val activePackage = systemPush.unifiedPushDistributor
    val rescanLabel = stringResource(R.string.inbox_push_up_rescan)
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = stringResource(R.string.inbox_push_up_distributors_label),
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium,
                color = KiteColors.Muted,
                modifier = Modifier.weight(1f),
            )
            TextButton(
                onClick = systemPush::refreshUnifiedPushDistributors,
                contentPadding = PaddingValues(horizontal = 6.dp, vertical = 0.dp),
            ) {
                Text(rescanLabel, fontSize = 11.sp)
            }
        }
        if (distributors.isEmpty()) {
            Text(
                text = stringResource(R.string.inbox_push_up_no_distributor),
                style = MaterialTheme.typography.bodySmall,
                color = KiteColors.Muted,
            )
        } else {
            distributors.forEach { distributor ->
                val paired = activePackage == distributor.packageName
                Surface(
                    color = if (paired) KiteColors.AccentSurface else KiteColors.Surface,
                    shape = RoundedCornerShape(10.dp),
                    border = BorderStroke(1.dp, if (paired) KiteColors.Accent else KiteColors.Line),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(1.dp)) {
                            Text(
                                text = distributor.label,
                                fontSize = 12.sp,
                                fontWeight = FontWeight.Medium,
                                color = if (paired) KiteColors.Accent else KiteColors.Text,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            Text(
                                text = distributor.packageName,
                                fontSize = 10.sp,
                                color = KiteColors.Muted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        if (paired) {
                            OutlinedButton(
                                onClick = {
                                    onClearDraft()
                                    systemPush.disconnectUnifiedPushDistributor()
                                },
                                enabled = enabled,
                                contentPadding = PaddingValues(horizontal = 10.dp, vertical = 0.dp),
                                shape = RoundedCornerShape(8.dp),
                            ) {
                                Text(stringResource(R.string.inbox_push_up_disconnect), fontSize = 11.sp)
                            }
                        } else {
                            Button(
                                onClick = { systemPush.connectUnifiedPushDistributor(distributor.packageName) },
                                enabled = enabled,
                                contentPadding = PaddingValues(horizontal = 10.dp, vertical = 0.dp),
                                shape = RoundedCornerShape(8.dp),
                            ) {
                                Text(stringResource(R.string.inbox_push_up_connect), fontSize = 11.sp)
                            }
                        }
                    }
                }
            }
        }
    }
}
