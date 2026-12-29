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
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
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
 * Full-height native ModalBottomSheet for cross-host / cross-provider session task handoff (§5.6).
 * Target Host and Provider use native radio lists (or Search+List sheet when >8 hosts);
 * Worktree / Repository selection uses native Search+List sheets. Zero DropdownMenus.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SessionHandoffDialog(
    vm: HostCheckViewModel,
    state: CoreSnapshot?,
    source: SessionHandoffTarget,
    onCompleted: (SessionHandoffResultInfo) -> Unit,
    onDismiss: () -> Unit,
    previewBrief: SessionHandoffBriefInfo? = null,
    previewWorktrees: WorktreeInventoryInfo? = null,
) {
    val scope = rememberCoroutineScope()
    val currentOnCompleted by rememberUpdatedState(onCompleted)
    val sourceKey = "${source.hostId}/${source.session.id}"
    val currentSourceKey by rememberUpdatedState(sourceKey)
    val closeLabel = stringResource(R.string.dismiss)

    val hostConnectionsById = remember(state?.hostConnections) {
        state?.hostConnections.orEmpty().associateBy { it.hostId }
    }
    val connectedHosts = remember(state?.hosts, hostConnectionsById) {
        state?.hosts.orEmpty().filter { machine ->
            hostConnectionsById[machine.id]?.connection == ConnectionStatus.CONNECTED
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

    val targetWorkspace = hostConnectionsById[targetHostId]
    val targetConnected = targetWorkspace?.connection == ConnectionStatus.CONNECTED
    val targetProviders = if (targetConnected) targetWorkspace?.providers.orEmpty() else emptyList()

    var targetProvider by remember(sourceKey) { mutableStateOf(source.session.provider) }
    LaunchedEffect(targetHostId, targetProviders) {
        if (targetProviders.none { it.id == targetProvider }) {
            targetProvider = defaultHandoffTargetProvider(targetProviders, source.session.provider)
        }
    }

    var brief by remember(sourceKey, previewBrief) { mutableStateOf(previewBrief) }
    var loadingBrief by remember(sourceKey, previewBrief) { mutableStateOf(previewBrief == null) }
    var loadFailed by remember(sourceKey) { mutableStateOf(false) }
    var reloadNonce by remember(sourceKey) { mutableIntStateOf(0) }

    var titleDraft by remember(sourceKey, previewBrief) {
        mutableStateOf(previewBrief?.title?.takeIf { it.isNotBlank() } ?: source.session.title)
    }
    var targetCwd by remember(sourceKey, previewBrief) {
        mutableStateOf(
            if (targetHostId == source.hostId) {
                previewBrief?.cwd ?: source.session.cwd.orEmpty()
            } else {
                ""
            },
        )
    }
    var promptDraft by remember(sourceKey, previewBrief) {
        mutableStateOf(previewBrief?.suggestedPrompt.orEmpty())
    }

    var worktreeBusy by remember(targetHostId) { mutableStateOf(false) }
    var executing by remember(sourceKey) { mutableStateOf(false) }
    var executeFailed by remember(sourceKey) { mutableStateOf(false) }
    var confirmImmediateSend by remember(sourceKey) { mutableStateOf(false) }

    LaunchedEffect(source.hostId, source.session.id, reloadNonce, previewBrief) {
        if (previewBrief != null) {
            brief = previewBrief
            loadingBrief = false
            loadFailed = false
            return@LaunchedEffect
        }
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

    ModalBottomSheet(
        onDismissRequest = { if (!executing && !worktreeBusy) onDismiss() },
        modifier = Modifier.statusBarsPadding(),
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        dragHandle = { BottomSheetDefaults.DragHandle(color = KiteColors.Outline) },
        contentWindowInsets = {
            WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom)
        },
        containerColor = KiteColors.Surface,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight()
                .navigationBarsPadding()
                .imePadding()
                .nestedScroll(SheetListScrollBoundary),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = 16.dp, end = 4.dp, bottom = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                ProductIcon(Mark.Handoff, KiteColors.Link, Modifier.size(19.dp))
                Text(
                    text = stringResource(R.string.handoff_session_title),
                    fontSize = 18.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = KiteColors.Text,
                    modifier = Modifier.weight(1f),
                )
                IconButton(
                    onClick = { if (!executing && !worktreeBusy) onDismiss() },
                    enabled = !executing && !worktreeBusy,
                    modifier = Modifier.semantics { contentDescription = closeLabel },
                ) {
                    ProductIcon(Mark.Close, KiteColors.Muted, Modifier.size(19.dp))
                }
            }

            HorizontalDivider(color = KiteColors.Line)

            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f)
                    .verticalScroll(rememberScrollState())
                    .padding(horizontal = 16.dp, vertical = 14.dp),
                verticalArrangement = Arrangement.spacedBy(14.dp),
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
                        modifier = Modifier.padding(12.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Text(
                            text = stringResource(R.string.handoff_session_source_label),
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Medium,
                            color = KiteColors.Muted,
                        )
                        Text(
                            text = "${sessionTitle(source.session)} · $sourceHostName · ${providerLabel(source.session.provider)}",
                            fontSize = 13.sp,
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
                                    ProductIcon(Mark.Branch, KiteColors.Link, Modifier.size(12.dp))
                                    Text(wsBadge, fontSize = 12.sp, color = KiteColors.Link, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                            }
                        }
                        if (loadingBrief) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                CircularProgressIndicator(Modifier.size(13.dp), strokeWidth = 1.5.dp, color = KiteColors.Running)
                                Text(stringResource(R.string.handoff_session_loading), fontSize = 12.sp, color = KiteColors.Muted)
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
                                    fontSize = 12.sp,
                                    color = KiteColors.Error,
                                    modifier = Modifier.weight(1f),
                                )
                                TextButton(
                                    onClick = { reloadNonce++ },
                                    enabled = !loadingBrief && !executing,
                                    contentPadding = PaddingValues(horizontal = 6.dp, vertical = 0.dp),
                                ) {
                                    Text(stringResource(R.string.retry), fontSize = 12.sp, color = KiteColors.Link)
                                }
                            }
                        }
                        loadedBrief?.gitStatusSummary?.takeIf { it.isNotBlank() }?.let { statusText ->
                            Text(
                                text = stringResource(R.string.handoff_session_git_status_label),
                                fontSize = 11.sp,
                                color = KiteColors.Muted,
                                modifier = Modifier.padding(top = 4.dp),
                            )
                            Text(
                                text = statusText,
                                fontFamily = FontFamily.Monospace,
                                fontSize = 11.sp,
                                color = KiteColors.Text,
                                maxLines = 4,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        loadedBrief?.gitDiffStat?.takeIf { it.isNotBlank() }?.let { diffStat ->
                            Text(
                                text = stringResource(R.string.handoff_session_git_diff_label),
                                fontSize = 11.sp,
                                color = KiteColors.Muted,
                                modifier = Modifier.padding(top = 4.dp),
                            )
                            Text(
                                text = diffStat,
                                fontFamily = FontFamily.Monospace,
                                fontSize = 11.sp,
                                color = KiteColors.Muted,
                                maxLines = 4,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }

                HostSelectorSection(
                    title = stringResource(R.string.handoff_session_target_host),
                    hosts = connectedHosts,
                    hostConnectionsById = hostConnectionsById,
                    selectedHostId = targetHostId,
                    recommendedHostId = recommendedHostId,
                    enabled = !executing && !worktreeBusy,
                    emptyText = stringResource(R.string.handoff_session_no_connected_hosts),
                    emptyColor = KiteColors.Warning,
                    onSelectHost = { hostId ->
                        if (targetHostId != hostId) {
                            targetHostId = hostId
                            targetCwd = if (hostId == source.hostId) {
                                brief?.cwd ?: source.session.cwd.orEmpty()
                            } else {
                                ""
                            }
                        }
                    },
                )

                HorizontalDivider(color = KiteColors.Line)

                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    HarnessChoices(
                        providers = targetProviders,
                        selected = targetProvider,
                        select = { targetProvider = it },
                        enabled = !executing && !worktreeBusy,
                    )
                }

                HorizontalDivider(color = KiteColors.Line)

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
                        previewInventory = previewWorktrees,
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
                        Text(stringResource(R.string.handoff_session_sending), fontSize = 12.sp, color = KiteColors.Muted)
                    }
                }
                if (executeFailed) {
                    Text(
                        text = stringResource(R.string.handoff_session_execute_failed),
                        fontSize = 12.sp,
                        color = KiteColors.Error,
                    )
                }
            }

            HorizontalDivider(color = KiteColors.Line)

            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 12.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Button(
                    onClick = { submit(sendImmediately = false) },
                    enabled = canSubmit,
                    shape = RoundedCornerShape(10.dp),
                    modifier = Modifier.weight(1f),
                ) {
                    Text(
                        stringResource(R.string.handoff_session_draft_action),
                        fontSize = 13.sp,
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
                        fontSize = 13.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }
    }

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
