package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/**
 * New Session creation dialog integrating host recommendation, provider selection,
 * and Project Git Worktree discovery / creation / safe linked removal.
 */
@Composable
internal fun NewSessionDialog(
    vm: HostCheckViewModel,
    state: CoreSnapshot?,
    selectedHost: String,
    onSelectHost: (String) -> Unit,
    provider: String,
    onSelectProvider: (String) -> Unit,
    sessionName: String,
    onSessionNameChange: (String) -> Unit,
    project: String,
    onProjectChange: (String) -> Unit,
    onConfirm: () -> Unit,
    onDismiss: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val currentHost by rememberUpdatedState(selectedHost)
    val currentProject by rememberUpdatedState(project)
    val currentOnProjectChange by rememberUpdatedState(onProjectChange)
    val workspace = state?.hostConnections?.find { it.hostId == selectedHost }
    val hostConnected = workspace?.connection == ConnectionStatus.CONNECTED
    val providers = if (hostConnected) workspace?.providers.orEmpty() else emptyList()
    val recommendedHostId = state?.controlRoom?.recommendedHostId

    var machinesMenu by remember { mutableStateOf(false) }
    var inventory by remember(selectedHost) { mutableStateOf<WorktreeInventoryInfo?>(null) }
    var loadingWorktrees by remember(selectedHost) { mutableStateOf(false) }
    var worktreeError by remember(selectedHost) { mutableStateOf<Int?>(null) }
    var refreshNonce by remember(selectedHost) { mutableIntStateOf(0) }

    var createExpanded by remember(selectedHost) { mutableStateOf(false) }
    var createRepoRoot by remember(selectedHost) { mutableStateOf("") }
    var repoMenu by remember { mutableStateOf(false) }
    var branchDraft by remember(selectedHost) { mutableStateOf("") }
    var baseRefDraft by remember(selectedHost) { mutableStateOf("") }
    var creatingWorktree by remember(selectedHost) { mutableStateOf(false) }

    var removeCandidate by remember(selectedHost) { mutableStateOf<Pair<WorktreeRepoInfo, WorktreeInfo>?>(null) }
    var removingWorktree by remember(selectedHost) { mutableStateOf(false) }

    LaunchedEffect(selectedHost, hostConnected, refreshNonce) {
        if (!hostConnected || selectedHost.isEmpty()) {
            inventory = null
            loadingWorktrees = false
            worktreeError = null
            return@LaunchedEffect
        }
        loadingWorktrees = true
        worktreeError = null
        try {
            val loaded = vm.listWorktrees(selectedHost)
            inventory = loaded
            if (loaded.repos.none { it.repoRoot == createRepoRoot }) {
                createRepoRoot = loaded.repos.firstOrNull()?.repoRoot.orEmpty()
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            worktreeError = R.string.worktree_load_failed
        } finally {
            loadingWorktrees = false
        }
    }

    AlertDialog(
        onDismissRequest = { if (!vm.creatingAgent && !creatingWorktree && !removingWorktree) onDismiss() },
        title = { Text(stringResource(R.string.new_session)) },
        text = {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(max = 520.dp)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Box {
                    OutlinedButton(
                        onClick = { machinesMenu = true },
                        enabled = !creatingWorktree && !removingWorktree,
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        ProductIcon(Mark.Monitor, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(8.dp))
                        val label = state?.hosts?.find { it.id == selectedHost }?.host
                            ?: stringResource(R.string.session_machine)
                        Text(label, modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                        if (selectedHost.isNotEmpty() && selectedHost == recommendedHostId) {
                            Text(
                                stringResource(R.string.control_room_recommended_badge),
                                fontSize = 10.sp,
                                color = KiteColors.Accent,
                                fontWeight = FontWeight.SemiBold,
                            )
                        }
                    }
                    DropdownMenu(machinesMenu, { machinesMenu = false }) {
                        state?.hosts.orEmpty()
                            .filter { machine ->
                                state?.hostConnections?.any {
                                    it.hostId == machine.id && it.connection == ConnectionStatus.CONNECTED
                                } == true
                            }
                            .forEach { machine ->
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
                                        onSelectHost(machine.id)
                                        onProjectChange("")
                                        machinesMenu = false
                                    },
                                )
                            }
                    }
                }

                if (selectedHost.isNotEmpty() && providers.isEmpty()) {
                    Text(stringResource(R.string.session_machine_offline), fontSize = 12.sp, color = KiteColors.Muted)
                }
                HarnessChoices(providers, provider, onSelectProvider)
                if (providers.isNotEmpty()) {
                    Text(
                        stringResource(
                            when {
                                providers.none { it.id == provider } -> R.string.harness_unavailable
                                provider == "claude" -> R.string.claude_draft_hint
                                provider == "codex" -> R.string.codex_session_hint
                                else -> R.string.harness_session_hint
                            },
                        ),
                        fontSize = 12.sp,
                        color = KiteColors.Muted,
                    )
                }

                OutlinedTextField(
                    value = sessionName,
                    onValueChange = onSessionNameChange,
                    label = { Text(stringResource(R.string.session_name)) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )

                if (hostConnected) {
                    Surface(
                        color = KiteColors.Raised,
                        shape = RoundedCornerShape(12.dp),
                        border = BorderStroke(1.dp, KiteColors.Line),
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Column(
                            modifier = Modifier.padding(10.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                ProductIcon(Mark.Branch, KiteColors.Accent, Modifier.size(16.dp))
                                Spacer(Modifier.width(6.dp))
                                Text(
                                    text = stringResource(R.string.worktree_section_title),
                                    fontSize = 12.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    modifier = Modifier.weight(1f),
                                )
                                val refreshLabel = stringResource(R.string.control_room_refresh)
                                IconButton(
                                    onClick = { refreshNonce++ },
                                    enabled = !loadingWorktrees && !creatingWorktree && !removingWorktree,
                                    modifier = Modifier.size(32.dp).semantics { contentDescription = refreshLabel },
                                ) {
                                    ProductIcon(Mark.Refresh, KiteColors.Muted, Modifier.size(15.dp))
                                }
                            }

                            if (loadingWorktrees) {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                ) {
                                    CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 1.5.dp, color = KiteColors.Accent)
                                    Text(stringResource(R.string.worktree_loading), fontSize = 11.sp, color = KiteColors.Muted)
                                }
                            }
                            worktreeError?.let { errRes ->
                                Text(stringResource(errRes), fontSize = 11.sp, color = MaterialTheme.colorScheme.error)
                            }

                            val repos = inventory?.repos.orEmpty()
                            if (!loadingWorktrees && repos.isEmpty() && worktreeError == null) {
                                Text(stringResource(R.string.worktree_empty), fontSize = 11.sp, color = KiteColors.Muted)
                            }

                            repos.forEach { repo ->
                                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                    Text(
                                        text = repo.repoName,
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.Medium,
                                        color = KiteColors.Muted,
                                    )
                                    repo.worktrees.forEach { wt ->
                                        val isSelected = project.trim() == wt.path
                                        val canRemove = canRemoveWorktreeSafely(wt)
                                        Surface(
                                            color = if (isSelected) KiteColors.AccentSurface else KiteColors.Surface,
                                            shape = RoundedCornerShape(9.dp),
                                            border = BorderStroke(
                                                1.dp,
                                                if (isSelected) KiteColors.Accent else KiteColors.Line,
                                            ),
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .clickable(enabled = !creatingWorktree && !removingWorktree) {
                                                    onProjectChange(wt.path)
                                                },
                                        ) {
                                            Row(
                                                modifier = Modifier.padding(horizontal = 8.dp, vertical = 6.dp),
                                                verticalAlignment = Alignment.CenterVertically,
                                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                            ) {
                                                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                                    Row(
                                                        verticalAlignment = Alignment.CenterVertically,
                                                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                                                    ) {
                                                        Text(
                                                            text = wt.branch.ifBlank { wt.headSha.take(7) },
                                                            fontSize = 12.sp,
                                                            fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Medium,
                                                            color = if (isSelected) KiteColors.Accent else KiteColors.Text,
                                                            maxLines = 1,
                                                            overflow = TextOverflow.Ellipsis,
                                                            modifier = Modifier.weight(1f, fill = false),
                                                        )
                                                        if (wt.linked) {
                                                            WorktreeTag(stringResource(R.string.worktree_linked_badge), KiteColors.Accent)
                                                        } else {
                                                            WorktreeTag(stringResource(R.string.worktree_main_badge), KiteColors.Muted)
                                                        }
                                                        if (wt.writeLockedBy != null) {
                                                            WorktreeTag(stringResource(R.string.worktree_write_locked_badge), KiteColors.Warning)
                                                        }
                                                        if (wt.dirty) {
                                                            WorktreeTag(stringResource(R.string.worktree_dirty_badge), KiteColors.Warning)
                                                        }
                                                        if (wt.activeSessionIds.isNotEmpty()) {
                                                            WorktreeTag(stringResource(R.string.worktree_active_badge), KiteColors.Success)
                                                        }
                                                    }
                                                    Text(
                                                        text = formatWorktreeDisplayPath(wt.path, repo.repoRoot),
                                                        fontSize = 10.sp,
                                                        color = KiteColors.Muted,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis,
                                                    )
                                                }
                                                if (canRemove) {
                                                    val removeLabel = stringResource(R.string.worktree_remove)
                                                    IconButton(
                                                        onClick = { removeCandidate = repo to wt },
                                                        enabled = !creatingWorktree && !removingWorktree,
                                                        modifier = Modifier.size(30.dp).semantics { contentDescription = removeLabel },
                                                    ) {
                                                        ProductIcon(Mark.Close, KiteColors.Muted, Modifier.size(13.dp))
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            if (repos.isNotEmpty()) {
                                if (!createExpanded) {
                                    TextButton(
                                        onClick = { createExpanded = true; worktreeError = null },
                                        enabled = !creatingWorktree && !removingWorktree,
                                        contentPadding = PaddingValues(horizontal = 6.dp, vertical = 0.dp),
                                    ) {
                                        ProductIcon(Mark.Plus, KiteColors.Accent, Modifier.size(14.dp))
                                        Spacer(Modifier.width(4.dp))
                                        Text(stringResource(R.string.worktree_create), fontSize = 12.sp)
                                    }
                                } else {
                                    HorizontalDivider(color = KiteColors.Line)
                                    if (repos.size > 1) {
                                        Box {
                                            OutlinedButton(
                                                onClick = { repoMenu = true },
                                                enabled = !creatingWorktree,
                                                modifier = Modifier.fillMaxWidth(),
                                            ) {
                                                Text(
                                                    repos.find { it.repoRoot == createRepoRoot }?.repoName
                                                        ?: stringResource(R.string.worktree_repo_label),
                                                    fontSize = 12.sp,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                            }
                                            DropdownMenu(repoMenu, { repoMenu = false }) {
                                                repos.forEach { repo ->
                                                    DropdownMenuItem(
                                                        text = { Text(repo.repoName) },
                                                        onClick = { createRepoRoot = repo.repoRoot; repoMenu = false },
                                                    )
                                                }
                                            }
                                        }
                                    }
                                    OutlinedTextField(
                                        value = branchDraft,
                                        onValueChange = { branchDraft = it },
                                        label = { Text(stringResource(R.string.worktree_branch_label)) },
                                        placeholder = { Text(stringResource(R.string.worktree_branch_placeholder), fontSize = 12.sp) },
                                        singleLine = true,
                                        enabled = !creatingWorktree,
                                        modifier = Modifier.fillMaxWidth(),
                                    )
                                    OutlinedTextField(
                                        value = baseRefDraft,
                                        onValueChange = { baseRefDraft = it },
                                        label = { Text(stringResource(R.string.worktree_base_ref_label)) },
                                        singleLine = true,
                                        enabled = !creatingWorktree,
                                        modifier = Modifier.fillMaxWidth(),
                                    )
                                    val effectiveRepoRoot = createRepoRoot.ifBlank { repos.firstOrNull()?.repoRoot.orEmpty() }
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        Button(
                                            onClick = {
                                                val repo = effectiveRepoRoot
                                                val branch = branchDraft.trim()
                                                val targetHost = selectedHost
                                                if (repo.isEmpty() || branch.isEmpty() || targetHost.isEmpty()) return@Button
                                                scope.launch {
                                                    creatingWorktree = true
                                                    worktreeError = null
                                                    try {
                                                        val created = vm.createWorktree(
                                                            hostId = targetHost,
                                                            request = CreateWorktreeRequestInfo(
                                                                repoRoot = repo,
                                                                branch = branch,
                                                                baseRef = baseRefDraft.trim().takeIf { it.isNotEmpty() },
                                                                path = null,
                                                                createBranch = true,
                                                            ),
                                                        )
                                                        if (currentHost == targetHost) {
                                                            currentOnProjectChange(created.path)
                                                            branchDraft = ""
                                                            baseRefDraft = ""
                                                            createExpanded = false
                                                            refreshNonce++
                                                        }
                                                    } catch (cancelled: CancellationException) {
                                                        throw cancelled
                                                    } catch (_: Exception) {
                                                        if (currentHost == targetHost) {
                                                            worktreeError = R.string.worktree_create_failed
                                                        }
                                                    } finally {
                                                        if (currentHost == targetHost) {
                                                            creatingWorktree = false
                                                        }
                                                    }
                                                }
                                            },
                                            enabled = !creatingWorktree && branchDraft.isNotBlank() && effectiveRepoRoot.isNotBlank(),
                                            shape = RoundedCornerShape(10.dp),
                                        ) {
                                            if (creatingWorktree) {
                                                CircularProgressIndicator(Modifier.size(13.dp), strokeWidth = 1.5.dp, color = KiteColors.OnAccent)
                                                Spacer(Modifier.width(6.dp))
                                                Text(stringResource(R.string.worktree_creating), fontSize = 12.sp)
                                            } else {
                                                Text(stringResource(R.string.worktree_create_submit), fontSize = 12.sp)
                                            }
                                        }
                                        TextButton(
                                            onClick = { createExpanded = false },
                                            enabled = !creatingWorktree,
                                        ) {
                                            Text(stringResource(R.string.cancel), fontSize = 12.sp)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                OutlinedTextField(
                    value = project,
                    onValueChange = onProjectChange,
                    label = { Text(stringResource(R.string.project_directory)) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = onConfirm,
                enabled = !vm.creatingAgent && !vm.sessionBusy && !creatingWorktree && !removingWorktree && providers.any { it.id == provider },
            ) {
                Text(stringResource(if (provider == "claude") R.string.save_session else R.string.start_session))
            }
        },
        dismissButton = {
            TextButton(
                onClick = onDismiss,
                enabled = !creatingWorktree && !removingWorktree,
            ) {
                Text(stringResource(R.string.cancel))
            }
        },
    )

    removeCandidate?.let { (repo, wt) ->
        val needsForce = worktreeRequiresForceRemoval(wt)
        AlertDialog(
            onDismissRequest = { if (!removingWorktree) removeCandidate = null },
            title = { Text(stringResource(R.string.worktree_remove_confirm_title)) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        stringResource(
                            R.string.worktree_remove_confirm_body,
                            formatWorktreeDisplayPath(wt.path, repo.repoRoot),
                            wt.branch.ifBlank { wt.headSha.take(7) },
                        ),
                    )
                    if (needsForce) {
                        Text(
                            stringResource(R.string.worktree_remove_force_body),
                            color = KiteColors.Warning,
                            fontSize = 12.sp,
                        )
                    }
                }
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        val targetHost = selectedHost
                        val targetPath = wt.path
                        if (targetHost.isEmpty()) return@TextButton
                        scope.launch {
                            removingWorktree = true
                            worktreeError = null
                            try {
                                vm.removeWorktree(targetHost, targetPath, force = needsForce)
                                if (currentHost == targetHost) {
                                    if (currentProject.trim() == targetPath) currentOnProjectChange("")
                                    removeCandidate = null
                                    refreshNonce++
                                }
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (_: Exception) {
                                if (currentHost == targetHost) {
                                    worktreeError = R.string.worktree_remove_failed
                                    removeCandidate = null
                                }
                            } finally {
                                if (currentHost == targetHost) {
                                    removingWorktree = false
                                }
                            }
                        }
                    },
                    enabled = !removingWorktree,
                    colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                ) {
                    Text(
                        stringResource(
                            when {
                                removingWorktree -> R.string.worktree_removing
                                needsForce -> R.string.worktree_remove_force_action
                                else -> R.string.worktree_remove
                            },
                        ),
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { removeCandidate = null }, enabled = !removingWorktree) {
                    Text(stringResource(R.string.cancel))
                }
            },
        )
    }
}

@Composable
private fun WorktreeTag(label: String, color: androidx.compose.ui.graphics.Color) {
    Surface(
        color = color.copy(alpha = 0.14f),
        shape = RoundedCornerShape(5.dp),
    ) {
        Text(
            text = label,
            fontSize = 9.sp,
            color = color,
            fontWeight = FontWeight.Medium,
            maxLines = 1,
            modifier = Modifier.padding(horizontal = 5.dp, vertical = 1.dp),
        )
    }
}
