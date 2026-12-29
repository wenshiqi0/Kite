package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

@Composable
internal fun newSessionButtonColors() = ButtonDefaults.buttonColors(
    containerColor = KiteColors.Action,
    contentColor = KiteColors.OnAction,
)

/**
 * Full-height native ModalBottomSheet for creating a new session (§5.6).
 * Host and Harness use radio lists (Host switches to a Search+List sheet when >8 hosts);
 * Repository, Branch, and Worktree use native Search+List sheets. Zero DropdownMenus.
 */
@OptIn(ExperimentalMaterial3Api::class)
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
    previewWorktrees: WorktreeInventoryInfo? = null,
) {
    val connectedHosts = remember(state?.hosts, state?.hostConnections) {
        state?.hosts.orEmpty().filter { machine ->
            state?.hostConnections?.any {
                it.hostId == machine.id && it.connection == ConnectionStatus.CONNECTED
            } == true
        }
    }
    val hostConnectionsById = remember(state?.hostConnections) {
        state?.hostConnections.orEmpty().associateBy { it.hostId }
    }
    val workspace = hostConnectionsById[selectedHost]
    val hostConnected = workspace?.connection == ConnectionStatus.CONNECTED
    val providers = if (hostConnected) workspace?.providers.orEmpty() else emptyList()
    val recommendedHostId = state?.controlRoom?.recommendedHostId
    val closeLabel = stringResource(R.string.dismiss)

    var worktreeBusy by remember(selectedHost) { mutableStateOf(false) }

    ModalBottomSheet(
        onDismissRequest = { if (!vm.creatingAgent && !worktreeBusy) onDismiss() },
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
            ) {
                Text(
                    text = stringResource(R.string.new_session),
                    fontSize = 18.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = KiteColors.Text,
                    modifier = Modifier.weight(1f),
                )
                IconButton(
                    onClick = { if (!vm.creatingAgent && !worktreeBusy) onDismiss() },
                    enabled = !vm.creatingAgent && !worktreeBusy,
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
                verticalArrangement = Arrangement.spacedBy(16.dp),
            ) {
                HostSelectorSection(
                    title = stringResource(R.string.session_machine),
                    hosts = connectedHosts,
                    hostConnectionsById = hostConnectionsById,
                    selectedHostId = selectedHost,
                    recommendedHostId = recommendedHostId,
                    enabled = !worktreeBusy && !vm.creatingAgent,
                    emptyText = stringResource(R.string.host_picker_empty),
                    onSelectHost = { hostId ->
                        onSelectHost(hostId)
                        onProjectChange("")
                    },
                )

                HorizontalDivider(color = KiteColors.Line)

                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (selectedHost.isNotEmpty() && providers.isEmpty()) {
                        Text(
                            stringResource(R.string.session_machine_offline),
                            fontSize = 12.sp,
                            color = KiteColors.Muted,
                        )
                    }
                    HarnessChoices(
                        providers = providers,
                        selected = provider,
                        select = onSelectProvider,
                        enabled = !worktreeBusy && !vm.creatingAgent,
                    )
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
                }

                HorizontalDivider(color = KiteColors.Line)

                if (hostConnected) {
                    WorktreeSelectorSection(
                        vm = vm,
                        selectedHost = selectedHost,
                        hostConnected = hostConnected,
                        project = project,
                        onProjectChange = onProjectChange,
                        onBusyChange = { worktreeBusy = it },
                        collapsible = true,
                        previewInventory = previewWorktrees,
                    )
                }

                OutlinedTextField(
                    value = project,
                    onValueChange = onProjectChange,
                    label = { Text(stringResource(R.string.project_directory)) },
                    singleLine = true,
                    enabled = !vm.creatingAgent && !worktreeBusy,
                    modifier = Modifier.fillMaxWidth(),
                )

                OutlinedTextField(
                    value = sessionName,
                    onValueChange = onSessionNameChange,
                    label = { Text(stringResource(R.string.session_name)) },
                    singleLine = true,
                    enabled = !vm.creatingAgent && !worktreeBusy,
                    modifier = Modifier.fillMaxWidth(),
                )
            }

            HorizontalDivider(color = KiteColors.Line)

            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 12.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                TextButton(
                    onClick = onDismiss,
                    enabled = !vm.creatingAgent && !worktreeBusy,
                ) {
                    Text(stringResource(R.string.cancel))
                }
                Spacer(Modifier.weight(1f))
                Button(
                    colors = newSessionButtonColors(),
                    onClick = onConfirm,
                    enabled = !vm.creatingAgent && !vm.sessionBusy && !worktreeBusy && providers.any { it.id == provider },
                    shape = RoundedCornerShape(10.dp),
                ) {
                    Text(stringResource(if (provider == "claude") R.string.save_session else R.string.start_session))
                }
            }
        }
    }
}

/**
 * Shared §5.6 Host selector: inline radio list when <= 8 connected hosts,
 * or an explicit trigger opening a native Search + List ModalBottomSheet when > 8 hosts.
 */
@Composable
internal fun HostSelectorSection(
    title: String,
    hosts: List<HostRecord>,
    hostConnectionsById: Map<String, HostConnectionInfo>,
    selectedHostId: String,
    recommendedHostId: String?,
    enabled: Boolean,
    emptyText: String,
    onSelectHost: (String) -> Unit,
    emptyColor: Color = KiteColors.Muted,
) {
    var pickerOpen by remember { mutableStateOf(false) }

    Column(
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(
            text = title,
            fontSize = 12.sp,
            fontWeight = FontWeight.SemiBold,
            color = KiteColors.Muted,
            modifier = Modifier.padding(bottom = 2.dp),
        )
        when {
            hosts.isEmpty() -> {
                Text(emptyText, fontSize = 13.sp, color = emptyColor)
            }
            hosts.size <= RADIO_LIST_MAX_INLINE_ITEMS -> {
                hosts.forEach { machine ->
                    val isSelected = machine.id == selectedHostId
                    HostRadioRow(
                        machine = machine,
                        hostConn = hostConnectionsById[machine.id],
                        isSelected = isSelected,
                        isRecommended = machine.id == recommendedHostId,
                        enabled = enabled,
                        minHeightDp = 48,
                        onClick = { onSelectHost(machine.id) },
                    )
                }
            }
            else -> {
                val selectedHost = hosts.find { it.id == selectedHostId }
                Surface(
                    color = KiteColors.Field,
                    shape = RoundedCornerShape(10.dp),
                    border = BorderStroke(1.dp, KiteColors.Outline),
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 48.dp)
                        .clip(RoundedCornerShape(10.dp))
                        .clickable(enabled = enabled, role = Role.Button) { pickerOpen = true },
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 12.dp, vertical = 10.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        ProductIcon(Mark.Monitor, KiteColors.Muted, Modifier.size(18.dp))
                        Text(
                            text = selectedHost?.host ?: stringResource(R.string.host_picker_title),
                            fontSize = 14.sp,
                            color = KiteColors.Text,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f),
                        )
                        if (selectedHost != null && selectedHost.id == recommendedHostId) {
                            Text(
                                text = stringResource(R.string.control_room_recommended_badge),
                                fontSize = 10.sp,
                                color = KiteColors.Link,
                                fontWeight = FontWeight.SemiBold,
                            )
                        }
                        ProductIcon(Mark.Chevron, KiteColors.Muted, Modifier.size(16.dp))
                    }
                }
            }
        }
    }

    if (pickerOpen) {
        HostPickerSheet(
            hosts = hosts,
            hostConnectionsById = hostConnectionsById,
            selectedHostId = selectedHostId,
            recommendedHostId = recommendedHostId,
            onSelect = { hostId ->
                onSelectHost(hostId)
                pickerOpen = false
            },
            onDismiss = { pickerOpen = false },
        )
    }
}

@Composable
private fun HostRadioRow(
    machine: HostRecord,
    hostConn: HostConnectionInfo?,
    isSelected: Boolean,
    isRecommended: Boolean,
    enabled: Boolean,
    minHeightDp: Int,
    onClick: () -> Unit,
) {
    val shape = RoundedCornerShape(10.dp)
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = minHeightDp.dp)
            .clip(shape)
            .background(if (isSelected) KiteColors.Selected else Color.Transparent, shape)
            .selectable(
                selected = isSelected,
                enabled = enabled,
                role = Role.RadioButton,
                onClick = onClick,
            )
            .padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        ProductIcon(
            Mark.Monitor,
            color = if (isSelected) KiteColors.Link else KiteColors.Muted,
            modifier = Modifier.size(18.dp),
        )
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Text(
                    text = machine.host,
                    fontSize = 14.sp,
                    fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Normal,
                    color = KiteColors.Text,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false),
                )
                if (isRecommended) {
                    Text(
                        text = stringResource(R.string.control_room_recommended_badge),
                        fontSize = 10.sp,
                        color = KiteColors.Link,
                        fontWeight = FontWeight.SemiBold,
                    )
                }
                hostConn?.let { TerminalBackendBadge(it.terminalBackend) }
            }
            if (machine.username.isNotBlank()) {
                Text(
                    text = machine.username,
                    fontSize = 12.sp,
                    color = KiteColors.Muted,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        if (isSelected) {
            ProductIcon(Mark.Check, KiteColors.Link, Modifier.size(18.dp))
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun HostPickerSheet(
    hosts: List<HostRecord>,
    hostConnectionsById: Map<String, HostConnectionInfo>,
    selectedHostId: String,
    recommendedHostId: String?,
    onSelect: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    var query by remember { mutableStateOf("") }
    var searchFocused by remember { mutableStateOf(false) }
    val screenHeightDp = LocalConfiguration.current.screenHeightDp
    val filtered = remember(hosts, query) { filterHosts(hosts, query) }
    val pinnedSelected = remember(filtered, selectedHostId) { filtered.filter { it.id == selectedHostId } }
    val remaining = remember(filtered, selectedHostId) { filtered.filterNot { it.id == selectedHostId } }
    val closeLabel = stringResource(R.string.dismiss)

    ModalBottomSheet(
        onDismissRequest = onDismiss,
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
                .then(
                    if (searchFocused) Modifier.fillMaxHeight()
                    else Modifier.heightIn(max = (screenHeightDp * 0.60f).dp),
                )
                .navigationBarsPadding()
                .imePadding()
                .nestedScroll(SheetListScrollBoundary),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = 16.dp, end = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.host_picker_title),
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

            SheetSearchBar(
                query = query,
                hint = stringResource(R.string.host_picker_search),
                focused = searchFocused,
                onQueryChange = { query = it },
                onClear = { query = "" },
                onFocusChange = { searchFocused = it },
            )

            HorizontalDivider(color = KiteColors.Line)

            if (filtered.isEmpty()) {
                SheetEmptyState(
                    message = stringResource(R.string.host_picker_no_match),
                    hasQuery = query.isNotBlank(),
                    onClearQuery = { query = "" },
                )
            } else {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f, fill = searchFocused),
                    contentPadding = PaddingValues(start = 8.dp, end = 8.dp, top = 8.dp, bottom = 16.dp),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    if (pinnedSelected.isNotEmpty()) {
                        item(key = "host:selected:header") {
                            Text(
                                text = stringResource(R.string.skills_selected_section),
                                fontSize = 12.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = KiteColors.Muted,
                                modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                            )
                        }
                        items(pinnedSelected, key = { "sel:${it.id}" }) { machine ->
                            HostRadioRow(
                                machine = machine,
                                hostConn = hostConnectionsById[machine.id],
                                isSelected = true,
                                isRecommended = machine.id == recommendedHostId,
                                enabled = true,
                                minHeightDp = 56,
                                onClick = { onSelect(machine.id) },
                            )
                        }
                        if (remaining.isNotEmpty()) {
                            item(key = "host:selected:divider") {
                                HorizontalDivider(
                                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                                    color = KiteColors.Line,
                                )
                            }
                        }
                    }
                    items(remaining, key = { it.id }) { machine ->
                        HostRadioRow(
                            machine = machine,
                            hostConn = hostConnectionsById[machine.id],
                            isSelected = false,
                            isRecommended = machine.id == recommendedHostId,
                            enabled = true,
                            minHeightDp = 56,
                            onClick = { onSelect(machine.id) },
                        )
                    }
                }
            }
        }
    }
}

/**
 * Reusable Project Git Worktree selector, inline creator, and guarded linked-worktree remover
 * shared by NewSessionDialog and SessionHandoffDialog (§5.6 Search + List sheets, zero DropdownMenus).
 */
@Composable
internal fun WorktreeSelectorSection(
    vm: HostCheckViewModel,
    selectedHost: String,
    hostConnected: Boolean,
    project: String,
    onProjectChange: (String) -> Unit,
    onBusyChange: (Boolean) -> Unit = {},
    collapsible: Boolean = false,
    previewInventory: WorktreeInventoryInfo? = null,
) {
    val scope = rememberCoroutineScope()
    val currentHost by rememberUpdatedState(selectedHost)
    val currentProject by rememberUpdatedState(project)
    val currentOnProjectChange by rememberUpdatedState(onProjectChange)
    val currentOnBusyChange by rememberUpdatedState(onBusyChange)

    var inventory by remember(selectedHost, previewInventory) { mutableStateOf(previewInventory) }
    var loadingWorktrees by remember(selectedHost) { mutableStateOf(false) }
    var worktreeError by remember(selectedHost) { mutableStateOf<Int?>(null) }
    var refreshNonce by remember(selectedHost) { mutableIntStateOf(0) }
    var pickerOpen by remember(selectedHost) { mutableStateOf(false) }

    var createExpanded by remember(selectedHost) { mutableStateOf(false) }
    var createRepoRoot by remember(selectedHost) { mutableStateOf(previewInventory?.repos?.firstOrNull()?.repoRoot.orEmpty()) }
    var repoPickerOpen by remember(selectedHost) { mutableStateOf(false) }
    var branchDraft by remember(selectedHost) { mutableStateOf("") }
    var baseRefDraft by remember(selectedHost) { mutableStateOf("") }
    var creatingWorktree by remember(selectedHost) { mutableStateOf(false) }

    var removeCandidate by remember(selectedHost) { mutableStateOf<Pair<WorktreeRepoInfo, WorktreeInfo>?>(null) }
    var removingWorktree by remember(selectedHost) { mutableStateOf(false) }

    val busy = creatingWorktree || removingWorktree
    LaunchedEffect(busy) { currentOnBusyChange(busy) }

    val shouldLoad = previewInventory == null && (pickerOpen || !collapsible || refreshNonce > 0)
    LaunchedEffect(selectedHost, hostConnected, shouldLoad, refreshNonce) {
        if (previewInventory != null) {
            inventory = previewInventory
            if (previewInventory.repos.none { it.repoRoot == createRepoRoot }) {
                createRepoRoot = previewInventory.repos.firstOrNull()?.repoRoot.orEmpty()
            }
            loadingWorktrees = false
            worktreeError = null
            return@LaunchedEffect
        }
        if (!hostConnected || selectedHost.isEmpty() || !shouldLoad) {
            if (!hostConnected || selectedHost.isEmpty()) {
                inventory = null
                loadingWorktrees = false
                worktreeError = null
            }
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

    val repos = inventory?.repos.orEmpty()
    val selectedEntry = remember(repos, project) {
        val trimmed = project.trim()
        if (trimmed.isEmpty()) null
        else repos.firstNotNullOfOrNull { repo ->
            repo.worktrees.firstOrNull { it.path == trimmed }?.let { WorktreePickerEntry(repo, it) }
        }
    }

    Column(
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text(
            text = stringResource(R.string.worktree_section_title),
            fontSize = 12.sp,
            fontWeight = FontWeight.SemiBold,
            color = KiteColors.Muted,
        )

        Surface(
            color = KiteColors.Field,
            shape = RoundedCornerShape(10.dp),
            border = BorderStroke(1.dp, KiteColors.Outline),
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 52.dp)
                .clip(RoundedCornerShape(10.dp))
                .clickable(enabled = !busy, role = Role.Button) { pickerOpen = true },
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                ProductIcon(
                    Mark.Branch,
                    color = if (selectedEntry != null) KiteColors.Link else KiteColors.Muted,
                    modifier = Modifier.size(18.dp),
                )
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    if (selectedEntry != null) {
                        val branchTitle = selectedEntry.worktree.branch.ifBlank { selectedEntry.worktree.headSha.take(7) }
                        Text(
                            text = "${selectedEntry.repo.repoName} @ $branchTitle",
                            fontSize = 14.sp,
                            fontWeight = FontWeight.Medium,
                            color = KiteColors.Text,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        Text(
                            text = formatWorktreeDisplayPath(selectedEntry.worktree.path, selectedEntry.repo.repoRoot),
                            fontSize = 12.sp,
                            color = KiteColors.Muted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    } else {
                        Text(
                            text = stringResource(R.string.worktree_picker_action),
                            fontSize = 14.sp,
                            color = KiteColors.Muted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                if (loadingWorktrees && !pickerOpen) {
                    CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 1.5.dp, color = KiteColors.Running)
                } else {
                    ProductIcon(Mark.Chevron, KiteColors.Muted, Modifier.size(16.dp))
                }
            }
        }

        worktreeError?.let { errRes ->
            Text(stringResource(errRes), fontSize = 12.sp, color = KiteColors.Error)
        }

        if (repos.isNotEmpty()) {
            if (!createExpanded) {
                TextButton(
                    onClick = { createExpanded = true; worktreeError = null },
                    enabled = !busy,
                    contentPadding = PaddingValues(horizontal = 6.dp, vertical = 0.dp),
                ) {
                    ProductIcon(Mark.Plus, KiteColors.Link, Modifier.size(14.dp))
                    Spacer(Modifier.width(4.dp))
                    Text(stringResource(R.string.worktree_create), fontSize = 12.sp, color = KiteColors.Link)
                }
            } else {
                Surface(
                    color = KiteColors.Raised,
                    shape = RoundedCornerShape(10.dp),
                    border = BorderStroke(1.dp, KiteColors.Line),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Column(
                        modifier = Modifier.padding(12.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        if (repos.size > 1) {
                            val selectedRepo = repos.find { it.repoRoot == createRepoRoot } ?: repos.first()
                            Surface(
                                color = KiteColors.Field,
                                shape = RoundedCornerShape(10.dp),
                                border = BorderStroke(1.dp, KiteColors.Outline),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = 48.dp)
                                    .clip(RoundedCornerShape(10.dp))
                                    .clickable(enabled = !creatingWorktree, role = Role.Button) { repoPickerOpen = true },
                            ) {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(horizontal = 12.dp, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                ) {
                                    ProductIcon(Mark.Branch, KiteColors.Muted, Modifier.size(16.dp))
                                    Text(
                                        text = selectedRepo.repoName,
                                        fontSize = 13.sp,
                                        color = KiteColors.Text,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                    ProductIcon(Mark.Chevron, KiteColors.Muted, Modifier.size(16.dp))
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

    if (pickerOpen) {
        WorktreePickerSheet(
            repos = repos,
            selectedPath = project.trim(),
            loading = loadingWorktrees,
            errorRes = worktreeError,
            busy = busy,
            onRefresh = { refreshNonce++ },
            onSelect = { path ->
                onProjectChange(path)
                pickerOpen = false
            },
            onRequestRemove = { repo, wt -> removeCandidate = repo to wt },
            onDismiss = { pickerOpen = false },
        )
    }

    if (repoPickerOpen) {
        RepoPickerSheet(
            repos = repos,
            selectedRepoRoot = createRepoRoot.ifBlank { repos.firstOrNull()?.repoRoot.orEmpty() },
            onSelect = { root ->
                createRepoRoot = root
                repoPickerOpen = false
            },
            onDismiss = { repoPickerOpen = false },
        )
    }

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
                    colors = ButtonDefaults.textButtonColors(contentColor = KiteColors.Error),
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

/** Native §5.6 Search + List ModalBottomSheet for selecting a Repository / Branch / Worktree. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun WorktreePickerSheet(
    repos: List<WorktreeRepoInfo>,
    selectedPath: String,
    loading: Boolean,
    errorRes: Int?,
    busy: Boolean,
    onRefresh: () -> Unit,
    onSelect: (String) -> Unit,
    onRequestRemove: (WorktreeRepoInfo, WorktreeInfo) -> Unit,
    onDismiss: () -> Unit,
) {
    var query by remember { mutableStateOf("") }
    var searchFocused by remember { mutableStateOf(false) }
    val screenHeightDp = LocalConfiguration.current.screenHeightDp
    val filtered = remember(repos, query) { filterWorktreeEntries(repos, query) }
    val pinnedSelected = remember(filtered, selectedPath) {
        if (selectedPath.isEmpty()) emptyList()
        else filtered.filter { it.worktree.path == selectedPath }
    }
    val remaining = remember(filtered, selectedPath) {
        if (selectedPath.isEmpty()) filtered
        else filtered.filterNot { it.worktree.path == selectedPath }
    }
    val refreshLabel = stringResource(R.string.control_room_refresh)

    ModalBottomSheet(
        onDismissRequest = onDismiss,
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
                .then(
                    if (searchFocused) Modifier.fillMaxHeight()
                    else Modifier.heightIn(max = (screenHeightDp * 0.62f).dp),
                )
                .navigationBarsPadding()
                .imePadding()
                .nestedScroll(SheetListScrollBoundary),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = 16.dp, end = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.worktree_picker_title),
                    fontSize = 18.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = KiteColors.Text,
                    modifier = Modifier.weight(1f),
                )
                IconButton(
                    onClick = onRefresh,
                    enabled = !loading && !busy,
                    modifier = Modifier
                        .size(48.dp)
                        .semantics { contentDescription = refreshLabel },
                ) {
                    if (loading && repos.isNotEmpty()) {
                        CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 1.5.dp, color = KiteColors.Running)
                    } else {
                        ProductIcon(Mark.Refresh, KiteColors.Muted, Modifier.size(20.dp))
                    }
                }
            }

            SheetSearchBar(
                query = query,
                hint = stringResource(R.string.worktree_picker_search),
                focused = searchFocused,
                onQueryChange = { query = it },
                onClear = { query = "" },
                onFocusChange = { searchFocused = it },
            )

            HorizontalDivider(color = KiteColors.Line)

            if (loading && repos.isEmpty()) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 16.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = KiteColors.Running)
                    Text(stringResource(R.string.worktree_loading), fontSize = 13.sp, color = KiteColors.Muted)
                }
            }

            errorRes?.let { err ->
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(stringResource(err), fontSize = 12.sp, color = KiteColors.Error, modifier = Modifier.weight(1f))
                    TextButton(onClick = onRefresh, enabled = !loading && !busy) {
                        Text(stringResource(R.string.retry), fontSize = 12.sp, color = KiteColors.Link)
                    }
                }
            }

            if (!loading && filtered.isEmpty() && errorRes == null) {
                SheetEmptyState(
                    message = stringResource(if (query.isNotBlank()) R.string.worktree_picker_no_match else R.string.worktree_empty),
                    hasQuery = query.isNotBlank(),
                    onClearQuery = { query = "" },
                )
            } else if (filtered.isNotEmpty()) {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f, fill = searchFocused),
                    contentPadding = PaddingValues(start = 8.dp, end = 8.dp, top = 8.dp, bottom = 16.dp),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    if (pinnedSelected.isNotEmpty()) {
                        item(key = "wt:selected:header") {
                            Text(
                                text = stringResource(R.string.skills_selected_section),
                                fontSize = 12.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = KiteColors.Muted,
                                modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                            )
                        }
                        items(pinnedSelected, key = { "sel:${it.worktree.path}" }) { entry ->
                            WorktreePickerRow(
                                entry = entry,
                                isSelected = true,
                                enabled = !busy,
                                onSelect = { onSelect(entry.worktree.path) },
                                onRemove = if (canRemoveWorktreeSafely(entry.worktree)) {
                                    { onRequestRemove(entry.repo, entry.worktree) }
                                } else {
                                    null
                                },
                            )
                        }
                        if (remaining.isNotEmpty()) {
                            item(key = "wt:selected:divider") {
                                HorizontalDivider(
                                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                                    color = KiteColors.Line,
                                )
                            }
                        }
                    }
                    items(remaining, key = { it.worktree.path }) { entry ->
                        WorktreePickerRow(
                            entry = entry,
                            isSelected = false,
                            enabled = !busy,
                            onSelect = { onSelect(entry.worktree.path) },
                            onRemove = if (canRemoveWorktreeSafely(entry.worktree)) {
                                { onRequestRemove(entry.repo, entry.worktree) }
                            } else {
                                null
                            },
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun WorktreePickerRow(
    entry: WorktreePickerEntry,
    isSelected: Boolean,
    enabled: Boolean,
    onSelect: () -> Unit,
    onRemove: (() -> Unit)?,
) {
    val wt = entry.worktree
    val repo = entry.repo
    val shape = RoundedCornerShape(10.dp)
    val removeLabel = stringResource(R.string.worktree_remove)
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 56.dp)
            .clip(shape)
            .background(if (isSelected) KiteColors.Selected else Color.Transparent, shape)
            .selectable(
                selected = isSelected,
                enabled = enabled,
                role = Role.RadioButton,
                onClick = onSelect,
            )
            .padding(start = 12.dp, end = if (onRemove != null) 4.dp else 12.dp, top = 10.dp, bottom = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        ProductIcon(
            Mark.Branch,
            color = if (isSelected) KiteColors.Link else KiteColors.Muted,
            modifier = Modifier.size(18.dp),
        )
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(3.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                Text(
                    text = "${repo.repoName} @ ${wt.branch.ifBlank { wt.headSha.take(7) }}",
                    fontSize = 14.sp,
                    fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Medium,
                    color = KiteColors.Text,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false),
                )
                if (wt.linked) {
                    WorktreeTag(stringResource(R.string.worktree_linked_badge), KiteColors.Link)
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
                    WorktreeTag(stringResource(R.string.worktree_active_badge), KiteColors.Running)
                }
            }
            Text(
                text = formatWorktreeDisplayPath(wt.path, repo.repoRoot),
                fontSize = 12.sp,
                color = KiteColors.Muted,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        if (isSelected) {
            ProductIcon(Mark.Check, KiteColors.Link, Modifier.size(18.dp))
        }
        if (onRemove != null) {
            IconButton(
                onClick = onRemove,
                enabled = enabled,
                modifier = Modifier
                    .size(40.dp)
                    .semantics { contentDescription = removeLabel },
            ) {
                ProductIcon(Mark.Close, KiteColors.Muted, Modifier.size(15.dp))
            }
        }
    }
}

/** Native §5.6 Search + List ModalBottomSheet for selecting a Repository when creating a worktree. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun RepoPickerSheet(
    repos: List<WorktreeRepoInfo>,
    selectedRepoRoot: String,
    onSelect: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    var query by remember { mutableStateOf("") }
    var searchFocused by remember { mutableStateOf(false) }
    val screenHeightDp = LocalConfiguration.current.screenHeightDp
    val filtered = remember(repos, query) { filterWorktreeRepos(repos, query) }
    val closeLabel = stringResource(R.string.dismiss)

    ModalBottomSheet(
        onDismissRequest = onDismiss,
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
                .then(
                    if (searchFocused) Modifier.fillMaxHeight()
                    else Modifier.heightIn(max = (screenHeightDp * 0.56f).dp),
                )
                .navigationBarsPadding()
                .imePadding()
                .nestedScroll(SheetListScrollBoundary),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = 16.dp, end = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.repo_picker_title),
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

            SheetSearchBar(
                query = query,
                hint = stringResource(R.string.repo_picker_search),
                focused = searchFocused,
                onQueryChange = { query = it },
                onClear = { query = "" },
                onFocusChange = { searchFocused = it },
            )

            HorizontalDivider(color = KiteColors.Line)

            if (filtered.isEmpty()) {
                SheetEmptyState(
                    message = stringResource(R.string.repo_picker_no_match),
                    hasQuery = query.isNotBlank(),
                    onClearQuery = { query = "" },
                )
            } else {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f, fill = searchFocused),
                    contentPadding = PaddingValues(start = 8.dp, end = 8.dp, top = 8.dp, bottom = 16.dp),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    items(filtered, key = { it.repoRoot }) { repo ->
                        val isSelected = repo.repoRoot == selectedRepoRoot
                        val shape = RoundedCornerShape(10.dp)
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = 56.dp)
                                .clip(shape)
                                .background(if (isSelected) KiteColors.Selected else Color.Transparent, shape)
                                .selectable(
                                    selected = isSelected,
                                    role = Role.RadioButton,
                                    onClick = { onSelect(repo.repoRoot) },
                                )
                                .padding(horizontal = 12.dp, vertical = 10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            ProductIcon(
                                Mark.Branch,
                                color = if (isSelected) KiteColors.Link else KiteColors.Muted,
                                modifier = Modifier.size(18.dp),
                            )
                            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Text(
                                    text = repo.repoName,
                                    fontSize = 14.sp,
                                    fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Medium,
                                    color = KiteColors.Text,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                Text(
                                    text = repo.repoRoot,
                                    fontSize = 12.sp,
                                    color = KiteColors.Muted,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            if (isSelected) {
                                ProductIcon(Mark.Check, KiteColors.Link, Modifier.size(18.dp))
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SheetSearchBar(
    query: String,
    hint: String,
    focused: Boolean,
    onQueryChange: (String) -> Unit,
    onClear: () -> Unit,
    onFocusChange: (Boolean) -> Unit,
) {
    val clearLabel = stringResource(R.string.chat_find_clear)
    Surface(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 8.dp)
            .height(40.dp),
        color = KiteColors.Field,
        shape = RoundedCornerShape(10.dp),
        border = BorderStroke(1.dp, if (focused) KiteColors.Focus else KiteColors.Outline),
    ) {
        Row(
            modifier = Modifier
                .fillMaxSize()
                .padding(start = 12.dp, end = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            ProductIcon(Mark.Search, KiteColors.Muted, Modifier.size(16.dp))
            BasicTextField(
                value = query,
                onValueChange = onQueryChange,
                singleLine = true,
                textStyle = TextStyle(color = KiteColors.Text, fontSize = 14.sp, lineHeight = 20.sp),
                cursorBrush = SolidColor(KiteColors.Focus),
                modifier = Modifier
                    .weight(1f)
                    .onFocusChanged { onFocusChange(it.isFocused) }
                    .semantics { contentDescription = hint },
                decorationBox = { inner ->
                    Box(contentAlignment = Alignment.CenterStart) {
                        if (query.isEmpty()) {
                            Text(
                                text = hint,
                                color = KiteColors.Muted,
                                fontSize = 14.sp,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        inner()
                    }
                },
            )
            if (query.isNotEmpty()) {
                IconButton(
                    onClick = onClear,
                    modifier = Modifier
                        .size(32.dp)
                        .semantics { contentDescription = clearLabel },
                ) {
                    ProductIcon(Mark.Close, KiteColors.Muted, Modifier.size(15.dp))
                }
            }
        }
    }
}

@Composable
private fun SheetEmptyState(
    message: String,
    hasQuery: Boolean,
    onClearQuery: () -> Unit,
) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 24.dp, vertical = 32.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        Text(text = message, color = KiteColors.Muted, fontSize = 14.sp)
        if (hasQuery) {
            Spacer(Modifier.height(8.dp))
            TextButton(onClick = onClearQuery) {
                Text(stringResource(R.string.skills_clear_search), color = KiteColors.Link, fontSize = 13.sp)
            }
        }
    }
}

@Composable
private fun WorktreeTag(label: String, color: Color) {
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
