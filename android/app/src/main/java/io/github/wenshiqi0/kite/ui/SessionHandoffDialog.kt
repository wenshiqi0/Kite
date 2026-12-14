package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

internal data class SessionHandoffTarget(
    val hostId: String,
    val session: SessionInfo,
)

/**
 * Cross-host / cross-provider session task handoff dialog.
 * Prepares a bounded read-only brief via Core, lets the user review/edit target host,
 * provider, worktree cwd, and prompt, and defaults to safe draft-first creation.
 */
@Composable
internal fun SessionHandoffDialog(
    vm: HostCheckViewModel,
    state: CoreSnapshot?,
    source: SessionHandoffTarget,
    onCompleted: (SessionHandoffResultInfo) -> Unit,
    onDismiss: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val currentOnCompleted by rememberUpdatedState(onCompleted)
    val sourceKey = "${source.hostId}/${source.session.id}"
    val currentSourceKey by rememberUpdatedState(sourceKey)

    val connectedHosts = remember(state?.hosts, state?.hostConnections) {
        state?.hosts.orEmpty().filter { machine ->
            state?.hostConnections?.any {
                it.hostId == machine.id && it.connection == ConnectionStatus.CONNECTED
            } == true
        }
    }
    val connectedHostIds = remember(connectedHosts) { connectedHosts.map { it.id } }
    val recommendedHostId = state?.controlRoom?.recommendedHostId

    var targetHostId by remember(sourceKey) {
        mutableStateOf(defaultHandoffTargetHost(recommendedHostId, connectedHostIds, source.hostId))
    }
    LaunchedEffect(connectedHostIds, recommendedHostId) {
        if (targetHostId.isEmpty() || targetHostId !in connectedHostIds) {
            targetHostId = defaultHandoffTargetHost(recommendedHostId, connectedHostIds, source.hostId)
        }
    }

    val targetWorkspace = state?.hostConnections?.find { it.hostId == targetHostId }
    val targetConnected = targetWorkspace?.connection == ConnectionStatus.CONNECTED
    val targetProviders = if (targetConnected) targetWorkspace?.providers.orEmpty() else emptyList()

    var targetProvider by remember(sourceKey) { mutableStateOf(source.session.provider) }
    LaunchedEffect(targetHostId, targetProviders) {
        if (targetProviders.none { it.id == targetProvider }) {
            targetProvider = defaultHandoffTargetProvider(targetProviders, source.session.provider)
        }
    }

    var brief by remember(sourceKey) { mutableStateOf<SessionHandoffBriefInfo?>(null) }
    var loadingBrief by remember(sourceKey) { mutableStateOf(true) }
    var loadFailed by remember(sourceKey) { mutableStateOf(false) }
    var reloadNonce by remember(sourceKey) { mutableIntStateOf(0) }

    var titleDraft by remember(sourceKey) { mutableStateOf(source.session.title) }
    var targetCwd by remember(sourceKey) { mutableStateOf(if (targetHostId == source.hostId) source.session.cwd.orEmpty() else "") }
    var promptDraft by remember(sourceKey) { mutableStateOf("") }

    var machinesMenu by remember { mutableStateOf(false) }
    var worktreeBusy by remember(targetHostId) { mutableStateOf(false) }
    var executing by remember(sourceKey) { mutableStateOf(false) }
    var executeFailed by remember(sourceKey) { mutableStateOf(false) }
    var confirmImmediateSend by remember(sourceKey) { mutableStateOf(false) }

    LaunchedEffect(source.hostId, source.session.id, reloadNonce) {
        loadingBrief = true
        loadFailed = false
        try {
            val loaded = vm.prepareSessionHandoff(source.hostId, source.session.id)
            brief = loaded
            if (titleDraft.isBlank()) titleDraft = loaded.title
            if (promptDraft.isBlank()) promptDraft = loaded.suggestedPrompt
            if (targetHostId == source.hostId && targetCwd.isBlank()) {
                targetCwd = loaded.cwd.orEmpty()
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            loadFailed = true
        } finally {
            loadingBrief = false
        }
    }

    val canSubmit = canExecuteSessionHandoff(
        targetHostId = targetHostId,
        targetProvider = targetProvider,
        availableProviders = targetProviders,
        prompt = promptDraft,
        busy = executing || worktreeBusy || loadingBrief,
    )

    fun submit(sendImmediately: Boolean) {
        if (!canSubmit) return
        val expectedKey = sourceKey
        val request = ExecuteSessionHandoffRequestInfo(
            sourceHostId = source.hostId,
            sourceSessionId = source.session.id,
            targetHostId = targetHostId,
            targetProvider = targetProvider,
            targetCwd = targetCwd.trim().takeIf { it.isNotEmpty() },
            title = titleDraft.trim().takeIf { it.isNotEmpty() },
            prompt = promptDraft.trim(),
            sendImmediately = sendImmediately,
        )
        scope.launch {
            executing = true
            executeFailed = false
            confirmImmediateSend = false
            try {
                val result = vm.executeSessionHandoff(request)
                if (currentSourceKey == expectedKey) {
                    currentOnCompleted(result)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                if (currentSourceKey == expectedKey) {
                    executeFailed = true
                }
            } finally {
                if (currentSourceKey == expectedKey) {
                    executing = false
                }
            }
        }
    }

    AlertDialog(
        onDismissRequest = { if (!executing && !worktreeBusy) onDismiss() },
        title = {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                ProductIcon(Mark.Handoff, KiteColors.Accent, Modifier.size(19.dp))
                Text(stringResource(R.string.handoff_session_title))
            }
        },
        text = {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(max = 520.dp)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                val loadedBrief = brief
                val sourceHostName = loadedBrief?.sourceHostLabel?.takeIf { it.isNotBlank() }
                    ?: state?.hosts?.find { it.id == source.hostId }?.host
                    ?: source.hostId
                val sourceWorkspace = loadedBrief?.gitWorkspace ?: source.session.gitWorkspace

                Surface(
                    color = KiteColors.Raised,
                    shape = RoundedCornerShape(10.dp),
                    border = BorderStroke(1.dp, KiteColors.Line),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Column(
                        modifier = Modifier.padding(10.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Text(
                            text = stringResource(R.string.handoff_session_source_label),
                            fontSize = 10.sp,
                            fontWeight = FontWeight.Medium,
                            color = KiteColors.Muted,
                        )
                        Text(
                            text = "${sessionTitle(source.session)} · $sourceHostName · ${providerLabel(source.session.provider)}",
                            fontSize = 12.sp,
                            fontWeight = FontWeight.Medium,
                            color = KiteColors.Text,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                        if (sourceWorkspace != null) {
                            val wsBadge = gitWorkspaceBadgeText(sourceWorkspace)
                            if (wsBadge.isNotEmpty()) {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                ) {
                                    ProductIcon(Mark.Branch, KiteColors.Accent, Modifier.size(11.dp))
                                    Text(wsBadge, fontSize = 11.sp, color = KiteColors.Accent, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                            }
                        }
                        if (loadingBrief) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                CircularProgressIndicator(Modifier.size(13.dp), strokeWidth = 1.5.dp, color = KiteColors.Running)
                                Text(stringResource(R.string.handoff_session_loading), fontSize = 11.sp, color = KiteColors.Muted)
                            }
                        }
                        if (loadFailed) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Text(
                                    stringResource(R.string.handoff_session_load_failed),
                                    fontSize = 11.sp,
                                    color = MaterialTheme.colorScheme.error,
                                    modifier = Modifier.weight(1f),
                                )
                                TextButton(
                                    onClick = { reloadNonce++ },
                                    enabled = !loadingBrief && !executing,
                                    contentPadding = PaddingValues(horizontal = 6.dp, vertical = 0.dp),
                                ) {
                                    Text(stringResource(R.string.retry), fontSize = 11.sp)
                                }
                            }
                        }
                        loadedBrief?.gitStatusSummary?.takeIf { it.isNotBlank() }?.let { statusText ->
                            Text(
                                text = stringResource(R.string.handoff_session_git_status_label),
                                fontSize = 10.sp,
                                color = KiteColors.Muted,
                                modifier = Modifier.padding(top = 4.dp),
                            )
                            Text(
                                text = statusText,
                                fontFamily = FontFamily.Monospace,
                                fontSize = 10.sp,
                                color = KiteColors.Text,
                                maxLines = 4,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        loadedBrief?.gitDiffStat?.takeIf { it.isNotBlank() }?.let { diffStat ->
                            Text(
                                text = stringResource(R.string.handoff_session_git_diff_label),
                                fontSize = 10.sp,
                                color = KiteColors.Muted,
                                modifier = Modifier.padding(top = 4.dp),
                            )
                            Text(
                                text = diffStat,
                                fontFamily = FontFamily.Monospace,
                                fontSize = 10.sp,
                                color = KiteColors.Muted,
                                maxLines = 4,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }

                if (connectedHosts.isEmpty()) {
                    Text(
                        text = stringResource(R.string.handoff_session_no_connected_hosts),
                        fontSize = 12.sp,
                        color = KiteColors.Warning,
                    )
                } else {
                    Text(
                        text = stringResource(R.string.handoff_session_target_host),
                        fontSize = 11.sp,
                        fontWeight = FontWeight.Medium,
                        color = KiteColors.Muted,
                    )
                    Box {
                        OutlinedButton(
                            onClick = { machinesMenu = true },
                            enabled = !executing && !worktreeBusy,
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            ProductIcon(Mark.Monitor, modifier = Modifier.size(17.dp))
                            Spacer(Modifier.width(8.dp))
                            val label = connectedHosts.find { it.id == targetHostId }?.host
                                ?: stringResource(R.string.session_machine)
                            Text(label, modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                            if (targetHostId.isNotEmpty() && targetHostId == recommendedHostId) {
                                Text(
                                    stringResource(R.string.control_room_recommended_badge),
                                    fontSize = 10.sp,
                                    color = KiteColors.Accent,
                                    fontWeight = FontWeight.SemiBold,
                                )
                            }
                        }
                        DropdownMenu(machinesMenu, { machinesMenu = false }) {
                            connectedHosts.forEach { machine ->
                                val hostConn = state?.hostConnections?.find { it.hostId == machine.id }
                                DropdownMenuItem(
                                    text = {
                                        Row(
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                                        ) {
                                            Text(machine.host)
                                            if (machine.id == recommendedHostId) {
                                                Text(
                                                    stringResource(R.string.control_room_recommended_badge),
                                                    fontSize = 10.sp,
                                                    color = KiteColors.Accent,
                                                )
                                            }
                                            hostConn?.let { TerminalBackendBadge(it.terminalBackend) }
                                        }
                                    },
                                    onClick = {
                                        if (targetHostId != machine.id) {
                                            targetHostId = machine.id
                                            targetCwd = if (machine.id == source.hostId) {
                                                brief?.cwd ?: source.session.cwd.orEmpty()
                                            } else {
                                                ""
                                            }
                                        }
                                        machinesMenu = false
                                    },
                                )
                            }
                        }
                    }
                }

                Text(
                    text = stringResource(R.string.handoff_session_target_provider),
                    fontSize = 11.sp,
                    fontWeight = FontWeight.Medium,
                    color = KiteColors.Muted,
                )
                HarnessChoices(targetProviders, targetProvider) { targetProvider = it }

                OutlinedTextField(
                    value = titleDraft,
                    onValueChange = { titleDraft = it },
                    label = { Text(stringResource(R.string.handoff_session_target_title)) },
                    singleLine = true,
                    enabled = !executing,
                    modifier = Modifier.fillMaxWidth(),
                )

                if (targetConnected) {
                    WorktreeSelectorSection(
                        vm = vm,
                        selectedHost = targetHostId,
                        hostConnected = targetConnected,
                        project = targetCwd,
                        onProjectChange = { targetCwd = it },
                        onBusyChange = { worktreeBusy = it },
                    )
                }

                OutlinedTextField(
                    value = targetCwd,
                    onValueChange = { targetCwd = it },
                    label = { Text(stringResource(R.string.project_directory)) },
                    singleLine = true,
                    enabled = !executing,
                    modifier = Modifier.fillMaxWidth(),
                )

                OutlinedTextField(
                    value = promptDraft,
                    onValueChange = { promptDraft = it },
                    label = { Text(stringResource(R.string.handoff_session_prompt_label)) },
                    minLines = 4,
                    maxLines = 8,
                    enabled = !executing,
                    modifier = Modifier.fillMaxWidth(),
                )

                if (executing) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 1.5.dp, color = KiteColors.Running)
                        Text(stringResource(R.string.handoff_session_sending), fontSize = 11.sp, color = KiteColors.Muted)
                    }
                }
                if (executeFailed) {
                    Text(
                        text = stringResource(R.string.handoff_session_execute_failed),
                        fontSize = 11.sp,
                        color = MaterialTheme.colorScheme.error,
                    )
                }

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Button(
                        onClick = { submit(sendImmediately = false) },
                        enabled = canSubmit,
                        shape = RoundedCornerShape(10.dp),
                        modifier = Modifier.weight(1f),
                    ) {
                        Text(
                            stringResource(R.string.handoff_session_draft_action),
                            fontSize = 12.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    OutlinedButton(
                        onClick = { confirmImmediateSend = true },
                        enabled = canSubmit,
                        shape = RoundedCornerShape(10.dp),
                        modifier = Modifier.weight(1f),
                    ) {
                        Text(
                            stringResource(R.string.handoff_session_send_action),
                            fontSize = 12.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        },
        confirmButton = {},
        dismissButton = {
            TextButton(onClick = onDismiss, enabled = !executing && !worktreeBusy) {
                Text(stringResource(R.string.cancel))
            }
        },
    )

    if (confirmImmediateSend) {
        val targetHostLabel = connectedHosts.find { it.id == targetHostId }?.host ?: targetHostId
        val targetProviderLabel = providerLabel(targetProvider)
        AlertDialog(
            onDismissRequest = { if (!executing) confirmImmediateSend = false },
            title = { Text(stringResource(R.string.handoff_session_send_confirm_title)) },
            text = {
                Text(
                    stringResource(
                        R.string.handoff_session_send_confirm_body,
                        targetHostLabel,
                        targetProviderLabel,
                    ),
                )
            },
            confirmButton = {
                TextButton(
                    onClick = { submit(sendImmediately = true) },
                    enabled = canSubmit,
                ) {
                    Text(stringResource(R.string.handoff_session_send_action))
                }
            },
            dismissButton = {
                TextButton(
                    onClick = { confirmImmediateSend = false },
                    enabled = !executing,
                ) {
                    Text(stringResource(R.string.cancel))
                }
            },
        )
    }
}
