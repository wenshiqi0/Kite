package io.github.wenshiqi0.kite.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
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
 * Full-height single-layer native ModalBottomSheet for creating a new session (§5.6 & §6).
 * Host and Harness use radio lists (Host opens an internal Search+List sub-view when >8 hosts);
 * Repository, Branch, Worktree, and Worktree removal confirmation render as internal sub-views
 * inside this SAME ModalBottomSheet so at most ONE modal layer is open at any time.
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

    var subView by remember { mutableStateOf<SessionFormSubView>(SessionFormSubView.Main) }
    val mainScrollState = rememberScrollState()
    var hostPickerQuery by remember { mutableStateOf("") }
    val hostPickerListState = rememberLazyListState()
    var worktreePickerQuery by remember(selectedHost) { mutableStateOf("") }
    val worktreePickerListState = remember(selectedHost) { LazyListState() }
    var repoPickerQuery by remember(selectedHost) { mutableStateOf("") }
    val repoPickerListState = remember(selectedHost) { LazyListState() }
    val worktreeState = rememberWorktreeFormState(
        vm = vm,
        selectedHost = selectedHost,
        hostConnected = hostConnected,
        project = project,
        onProjectChange = onProjectChange,
        collapsible = true,
        previewInventory = previewWorktrees,
    )
    val busy = vm.creatingAgent || worktreeState.busy

    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    LaunchedEffect(subView, sheetState.currentValue) {
        if (sheetState.currentValue == SheetValue.Hidden) {
            runCatching { sheetState.show() }
        }
    }

    ModalBottomSheet(
        onDismissRequest = {
            if (busy) return@ModalBottomSheet
            val parent = popSessionFormSubView(subView)
            if (parent != null) subView = parent else onDismiss()
        },
        modifier = Modifier.statusBarsPadding(),
        sheetState = sheetState,
        dragHandle = { BottomSheetDefaults.DragHandle(color = KiteColors.Outline) },
        contentWindowInsets = {
            WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom)
        },
        containerColor = KiteColors.Surface,
    ) {
        BackHandler(enabled = subView != SessionFormSubView.Main) {
            if (!busy) {
                subView = popSessionFormSubView(subView) ?: SessionFormSubView.Main
            }
        }

        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight()
                .navigationBarsPadding()
                .imePadding()
                .nestedScroll(SheetListScrollBoundary),
        ) {
            when (val activeView = subView) {
                SessionFormSubView.Main -> {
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
                            onClick = { if (!busy) onDismiss() },
                            enabled = !busy,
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
                            .verticalScroll(mainScrollState)
                            .padding(horizontal = 16.dp, vertical = 14.dp),
                        verticalArrangement = Arrangement.spacedBy(16.dp),
                    ) {
                        HostSelectorSection(
                            title = stringResource(R.string.session_machine),
                            hosts = connectedHosts,
                            hostConnectionsById = hostConnectionsById,
                            selectedHostId = selectedHost,
                            recommendedHostId = recommendedHostId,
                            enabled = !busy,
                            emptyText = stringResource(R.string.host_picker_empty),
                            onSelectHost = { hostId ->
                                onSelectHost(hostId)
                                onProjectChange("")
                            },
                            onOpenHostPicker = { subView = SessionFormSubView.HostPicker },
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
                                enabled = !busy,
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
                            WorktreeSelectorCard(
                                state = worktreeState,
                                project = project,
                                onOpenWorktreePicker = {
                                    worktreeState.requestLoad()
                                    subView = SessionFormSubView.WorktreePicker
                                },
                                onOpenRepoPicker = { subView = SessionFormSubView.RepoPicker },
                            )
                        }

                        OutlinedTextField(
                            value = project,
                            onValueChange = onProjectChange,
                            label = { Text(stringResource(R.string.project_directory)) },
                            singleLine = true,
                            enabled = !busy,
                            modifier = Modifier.fillMaxWidth(),
                        )

                        OutlinedTextField(
                            value = sessionName,
                            onValueChange = onSessionNameChange,
                            label = { Text(stringResource(R.string.session_name)) },
                            singleLine = true,
                            enabled = !busy,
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
                            enabled = !busy,
                        ) {
                            Text(stringResource(R.string.cancel))
                        }
                        Spacer(Modifier.weight(1f))
                        Button(
                            colors = newSessionButtonColors(),
                            onClick = onConfirm,
                            enabled = !busy && !vm.sessionBusy && providers.any { it.id == provider },
                            shape = RoundedCornerShape(10.dp),
                        ) {
                            Text(stringResource(if (provider == "claude") R.string.save_session else R.string.start_session))
                        }
                    }
                }

                SessionFormSubView.HostPicker -> {
                    HostPickerSubView(
                        hosts = connectedHosts,
                        hostConnectionsById = hostConnectionsById,
                        selectedHostId = selectedHost,
                        recommendedHostId = recommendedHostId,
                        query = hostPickerQuery,
                        onQueryChange = { hostPickerQuery = it },
                        listState = hostPickerListState,
                        onSelect = { hostId ->
                            onSelectHost(hostId)
                            onProjectChange("")
                            subView = SessionFormSubView.Main
                        },
                        onBack = { subView = SessionFormSubView.Main },
                    )
                }

                SessionFormSubView.WorktreePicker -> {
                    WorktreePickerSubView(
                        repos = worktreeState.repos,
                        selectedPath = project.trim(),
                        loading = worktreeState.loadingWorktrees,
                        errorRes = worktreeState.worktreeError,
                        busy = worktreeState.busy,
                        query = worktreePickerQuery,
                        onQueryChange = { worktreePickerQuery = it },
                        listState = worktreePickerListState,
                        onRefresh = worktreeState::refresh,
                        onSelect = { path ->
                            onProjectChange(path)
                            subView = SessionFormSubView.Main
                        },
                        onRequestRemove = { repo, wt ->
                            subView = SessionFormSubView.ConfirmRemoveWorktree(
                                repo = repo,
                                worktree = wt,
                                returnTo = SessionFormSubView.WorktreePicker,
                            )
                        },
                        onBack = { subView = SessionFormSubView.Main },
                    )
                }

                SessionFormSubView.RepoPicker -> {
                    RepoPickerSubView(
                        repos = worktreeState.repos,
                        selectedRepoRoot = worktreeState.effectiveRepoRoot,
                        query = repoPickerQuery,
                        onQueryChange = { repoPickerQuery = it },
                        listState = repoPickerListState,
                        onSelect = { root ->
                            worktreeState.createRepoRoot = root
                            subView = SessionFormSubView.Main
                        },
                        onBack = { subView = SessionFormSubView.Main },
                    )
                }

                is SessionFormSubView.ConfirmRemoveWorktree -> {
                    WorktreeRemoveConfirmSubView(
                        repo = activeView.repo,
                        worktree = activeView.worktree,
                        removing = worktreeState.removingWorktree,
                        onConfirm = {
                            worktreeState.removeWorktree(activeView.worktree) {
                                subView = activeView.returnTo
                            }
                        },
                        onCancel = {
                            if (!worktreeState.removingWorktree) {
                                subView = activeView.returnTo
                            }
                        },
                    )
                }

                SessionFormSubView.ConfirmImmediateSend -> {
                    LaunchedEffect(Unit) { subView = SessionFormSubView.Main }
                }
            }
        }
    }
}

/**
 * Shared §5.6 Host selector: inline radio list when <= 8 connected hosts,
 * or an explicit trigger opening the in-sheet HostPickerSubView when > 8 hosts.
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
    onOpenHostPicker: () -> Unit,
    emptyColor: Color = KiteColors.Muted,
) {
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
                        .clickable(enabled = enabled, role = Role.Button, onClick = onOpenHostPicker),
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

/** In-sheet Search + List sub-view for >8 connected hosts (zero nested modal windows). */
@Composable
internal fun HostPickerSubView(
    hosts: List<HostRecord>,
    hostConnectionsById: Map<String, HostConnectionInfo>,
    selectedHostId: String,
    recommendedHostId: String?,
    query: String,
    onQueryChange: (String) -> Unit,
    listState: LazyListState,
    onSelect: (String) -> Unit,
    onBack: () -> Unit,
) {
    var searchFocused by remember { mutableStateOf(false) }
    val filtered = remember(hosts, query) { filterHosts(hosts, query) }
    val pinnedSelected = remember(filtered, selectedHostId) { filtered.filter { it.id == selectedHostId } }
    val remaining = remember(filtered, selectedHostId) { filtered.filterNot { it.id == selectedHostId } }

    Column(Modifier.fillMaxSize()) {
        SubViewHeader(
            title = stringResource(R.string.host_picker_title),
            onBack = onBack,
        )

        SheetSearchBar(
            query = query,
            hint = stringResource(R.string.host_picker_search),
            focused = searchFocused,
            onQueryChange = onQueryChange,
            onClear = { onQueryChange("") },
            onFocusChange = { searchFocused = it },
        )

        HorizontalDivider(color = KiteColors.Line)

        if (filtered.isEmpty()) {
            SheetEmptyState(
                message = stringResource(R.string.host_picker_no_match),
                hasQuery = query.isNotBlank(),
                onClearQuery = { onQueryChange("") },
            )
        } else {
            LazyColumn(
                state = listState,
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f),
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

/**
 * State holder for Project Git Worktree discovery, inline creation, and guarded removal
 * shared by NewSessionDialog and SessionHandoffDialog across single-sheet sub-view transitions.
 */
internal class WorktreeFormState(
    private val vm: HostCheckViewModel,
    private val scope: kotlinx.coroutines.CoroutineScope,
    private val selectedHostProvider: () -> String,
    private val projectProvider: () -> String,
    private val onProjectChangeProvider: () -> (String) -> Unit,
    initialInventory: WorktreeInventoryInfo?,
) {
    var inventory by mutableStateOf(initialInventory)
    var loadingWorktrees by mutableStateOf(false)
    var worktreeError by mutableStateOf<Int?>(null)
    var loadRequested by mutableStateOf(false)
    var refreshNonce by mutableIntStateOf(0)

    var createExpanded by mutableStateOf(false)
    var createRepoRoot by mutableStateOf(initialInventory?.repos?.firstOrNull()?.repoRoot.orEmpty())
    var branchDraft by mutableStateOf("")
    var baseRefDraft by mutableStateOf("")
    var creatingWorktree by mutableStateOf(false)
    var removingWorktree by mutableStateOf(false)

    val repos: List<WorktreeRepoInfo> get() = inventory?.repos.orEmpty()
    val effectiveRepoRoot: String get() = createRepoRoot.ifBlank { repos.firstOrNull()?.repoRoot.orEmpty() }
    val busy: Boolean get() = creatingWorktree || removingWorktree

    fun requestLoad() {
        loadRequested = true
    }

    fun refresh() {
        loadRequested = true
        refreshNonce++
    }

    fun createWorktree() {
        val repo = effectiveRepoRoot
        val branch = branchDraft.trim()
        val targetHost = selectedHostProvider()
        if (repo.isEmpty() || branch.isEmpty() || targetHost.isEmpty() || creatingWorktree) return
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
                if (selectedHostProvider() == targetHost) {
                    onProjectChangeProvider().invoke(created.path)
                    branchDraft = ""
                    baseRefDraft = ""
                    createExpanded = false
                    refresh()
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                if (selectedHostProvider() == targetHost) {
                    worktreeError = R.string.worktree_create_failed
                }
            } finally {
                if (selectedHostProvider() == targetHost) {
                    creatingWorktree = false
                }
            }
        }
    }

    fun removeWorktree(wt: WorktreeInfo, onDone: () -> Unit) {
        val targetHost = selectedHostProvider()
        val targetPath = wt.path
        if (targetHost.isEmpty() || removingWorktree) return
        val needsForce = worktreeRequiresForceRemoval(wt)
        scope.launch {
            removingWorktree = true
            worktreeError = null
            try {
                vm.removeWorktree(targetHost, targetPath, force = needsForce)
                if (selectedHostProvider() == targetHost) {
                    if (projectProvider().trim() == targetPath) {
                        onProjectChangeProvider().invoke("")
                    }
                    refresh()
                    onDone()
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                if (selectedHostProvider() == targetHost) {
                    worktreeError = R.string.worktree_remove_failed
                    onDone()
                }
            } finally {
                if (selectedHostProvider() == targetHost) {
                    removingWorktree = false
                }
            }
        }
    }
}

@Composable
internal fun rememberWorktreeFormState(
    vm: HostCheckViewModel,
    selectedHost: String,
    hostConnected: Boolean,
    project: String,
    onProjectChange: (String) -> Unit,
    collapsible: Boolean,
    previewInventory: WorktreeInventoryInfo?,
): WorktreeFormState {
    val scope = rememberCoroutineScope()
    val currentHost by rememberUpdatedState(selectedHost)
    val currentProject by rememberUpdatedState(project)
    val currentOnProjectChange by rememberUpdatedState(onProjectChange)

    val state = remember(selectedHost, previewInventory) {
        WorktreeFormState(
            vm = vm,
            scope = scope,
            selectedHostProvider = { currentHost },
            projectProvider = { currentProject },
            onProjectChangeProvider = { currentOnProjectChange },
            initialInventory = previewInventory,
        )
    }

    val shouldLoad = previewInventory == null && (state.loadRequested || !collapsible || state.refreshNonce > 0)
    LaunchedEffect(selectedHost, hostConnected, shouldLoad, state.refreshNonce, previewInventory) {
        if (previewInventory != null) {
            state.inventory = previewInventory
            if (previewInventory.repos.none { it.repoRoot == state.createRepoRoot }) {
                state.createRepoRoot = previewInventory.repos.firstOrNull()?.repoRoot.orEmpty()
            }
            state.loadingWorktrees = false
            state.worktreeError = null
            return@LaunchedEffect
        }
        if (!hostConnected || selectedHost.isEmpty() || !shouldLoad) {
            if (!hostConnected || selectedHost.isEmpty()) {
                state.inventory = null
                state.loadingWorktrees = false
                state.worktreeError = null
            }
            return@LaunchedEffect
        }
        state.loadingWorktrees = true
        state.worktreeError = null
        try {
            val loaded = vm.listWorktrees(selectedHost)
            state.inventory = loaded
            if (loaded.repos.none { it.repoRoot == state.createRepoRoot }) {
                state.createRepoRoot = loaded.repos.firstOrNull()?.repoRoot.orEmpty()
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            state.worktreeError = R.string.worktree_load_failed
        } finally {
            state.loadingWorktrees = false
        }
    }
    return state
}

/**
 * Reusable Project Git Worktree selector card & inline creator inside NewSessionDialog / SessionHandoffDialog.
 * Delegates picker and removal confirmation to internal sub-views inside the single ModalBottomSheet.
 */
@Composable
internal fun WorktreeSelectorCard(
    state: WorktreeFormState,
    project: String,
    onOpenWorktreePicker: () -> Unit,
    onOpenRepoPicker: () -> Unit,
) {
    val repos = state.repos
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
                .clickable(enabled = !state.busy, role = Role.Button, onClick = onOpenWorktreePicker),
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
                if (state.loadingWorktrees) {
                    CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 1.5.dp, color = KiteColors.Running)
                } else {
                    ProductIcon(Mark.Chevron, KiteColors.Muted, Modifier.size(16.dp))
                }
            }
        }

        state.worktreeError?.let { errRes ->
            Text(stringResource(errRes), fontSize = 12.sp, color = KiteColors.Error)
        }

        if (repos.isNotEmpty()) {
            if (!state.createExpanded) {
                TextButton(
                    onClick = { state.createExpanded = true; state.worktreeError = null },
                    enabled = !state.busy,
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
                            val selectedRepo = repos.find { it.repoRoot == state.effectiveRepoRoot } ?: repos.first()
                            Surface(
                                color = KiteColors.Field,
                                shape = RoundedCornerShape(10.dp),
                                border = BorderStroke(1.dp, KiteColors.Outline),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = 48.dp)
                                    .clip(RoundedCornerShape(10.dp))
                                    .clickable(enabled = !state.creatingWorktree, role = Role.Button, onClick = onOpenRepoPicker),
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
                            value = state.branchDraft,
                            onValueChange = { state.branchDraft = it },
                            label = { Text(stringResource(R.string.worktree_branch_label)) },
                            placeholder = { Text(stringResource(R.string.worktree_branch_placeholder), fontSize = 12.sp) },
                            singleLine = true,
                            enabled = !state.creatingWorktree,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        OutlinedTextField(
                            value = state.baseRefDraft,
                            onValueChange = { state.baseRefDraft = it },
                            label = { Text(stringResource(R.string.worktree_base_ref_label)) },
                            singleLine = true,
                            enabled = !state.creatingWorktree,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Button(
                                onClick = state::createWorktree,
                                enabled = !state.creatingWorktree && state.branchDraft.isNotBlank() && state.effectiveRepoRoot.isNotBlank(),
                                shape = RoundedCornerShape(10.dp),
                            ) {
                                if (state.creatingWorktree) {
                                    CircularProgressIndicator(Modifier.size(13.dp), strokeWidth = 1.5.dp, color = KiteColors.OnAccent)
                                    Spacer(Modifier.width(6.dp))
                                    Text(stringResource(R.string.worktree_creating), fontSize = 12.sp)
                                } else {
                                    Text(stringResource(R.string.worktree_create_submit), fontSize = 12.sp)
                                }
                            }
                            TextButton(
                                onClick = { state.createExpanded = false },
                                enabled = !state.creatingWorktree,
                            ) {
                                Text(stringResource(R.string.cancel), fontSize = 12.sp)
                            }
                        }
                    }
                }
            }
        }
    }
}

/** In-sheet §5.6 Search + List sub-view for selecting a Repository / Branch / Worktree (zero stacked modals). */
@Composable
internal fun WorktreePickerSubView(
    repos: List<WorktreeRepoInfo>,
    selectedPath: String,
    loading: Boolean,
    errorRes: Int?,
    busy: Boolean,
    query: String,
    onQueryChange: (String) -> Unit,
    listState: LazyListState,
    onRefresh: () -> Unit,
    onSelect: (String) -> Unit,
    onRequestRemove: (WorktreeRepoInfo, WorktreeInfo) -> Unit,
    onBack: () -> Unit,
) {
    var searchFocused by remember { mutableStateOf(false) }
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

    Column(Modifier.fillMaxSize()) {
        SubViewHeader(
            title = stringResource(R.string.worktree_picker_title),
            onBack = onBack,
            trailing = {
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
            },
        )

        SheetSearchBar(
            query = query,
            hint = stringResource(R.string.worktree_picker_search),
            focused = searchFocused,
            onQueryChange = onQueryChange,
            onClear = { onQueryChange("") },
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
                onClearQuery = { onQueryChange("") },
            )
        } else if (filtered.isNotEmpty()) {
            LazyColumn(
                state = listState,
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f),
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

/** In-sheet §5.6 Search + List sub-view for selecting a Repository when creating a worktree. */
@Composable
internal fun RepoPickerSubView(
    repos: List<WorktreeRepoInfo>,
    selectedRepoRoot: String,
    query: String,
    onQueryChange: (String) -> Unit,
    listState: LazyListState,
    onSelect: (String) -> Unit,
    onBack: () -> Unit,
) {
    var searchFocused by remember { mutableStateOf(false) }
    val filtered = remember(repos, query) { filterWorktreeRepos(repos, query) }

    Column(Modifier.fillMaxSize()) {
        SubViewHeader(
            title = stringResource(R.string.repo_picker_title),
            onBack = onBack,
        )

        SheetSearchBar(
            query = query,
            hint = stringResource(R.string.repo_picker_search),
            focused = searchFocused,
            onQueryChange = onQueryChange,
            onClear = { onQueryChange("") },
            onFocusChange = { searchFocused = it },
        )

        HorizontalDivider(color = KiteColors.Line)

        if (filtered.isEmpty()) {
            SheetEmptyState(
                message = stringResource(R.string.repo_picker_no_match),
                hasQuery = query.isNotBlank(),
                onClearQuery = { onQueryChange("") },
            )
        } else {
            LazyColumn(
                state = listState,
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f),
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

/** In-sheet destructive worktree removal confirmation (§6: zero stacked AlertDialog, explicit verb). */
@Composable
internal fun WorktreeRemoveConfirmSubView(
    repo: WorktreeRepoInfo,
    worktree: WorktreeInfo,
    removing: Boolean,
    onConfirm: () -> Unit,
    onCancel: () -> Unit,
) {
    val needsForce = worktreeRequiresForceRemoval(worktree)
    Column(Modifier.fillMaxSize()) {
        SubViewHeader(
            title = stringResource(R.string.worktree_remove_confirm_title),
            onBack = onCancel,
            backEnabled = !removing,
        )
        HorizontalDivider(color = KiteColors.Line)
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp, vertical = 16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(
                text = stringResource(
                    R.string.worktree_remove_confirm_body,
                    formatWorktreeDisplayPath(worktree.path, repo.repoRoot),
                    worktree.branch.ifBlank { worktree.headSha.take(7) },
                ),
                fontSize = 14.sp,
                lineHeight = 20.sp,
                color = KiteColors.Text,
            )
            if (needsForce) {
                Surface(
                    color = KiteColors.WarningSurface,
                    shape = RoundedCornerShape(10.dp),
                    border = BorderStroke(1.dp, KiteColors.Warning.copy(alpha = 0.35f)),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(
                        text = stringResource(R.string.worktree_remove_force_body),
                        color = KiteColors.Warning,
                        fontSize = 13.sp,
                        lineHeight = 18.sp,
                        modifier = Modifier.padding(12.dp),
                    )
                }
            }
        }
        HorizontalDivider(color = KiteColors.Line)
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp, vertical = 12.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            TextButton(onClick = onCancel, enabled = !removing) {
                Text(stringResource(R.string.cancel))
            }
            Spacer(Modifier.weight(1f))
            Button(
                onClick = onConfirm,
                enabled = !removing,
                colors = ButtonDefaults.buttonColors(
                    containerColor = KiteColors.Error,
                    contentColor = KiteColors.Background,
                ),
                shape = RoundedCornerShape(10.dp),
            ) {
                Text(
                    stringResource(
                        when {
                            removing -> R.string.worktree_removing
                            needsForce -> R.string.worktree_remove_force_action
                            else -> R.string.worktree_remove
                        },
                    ),
                )
            }
        }
    }
}

@Composable
internal fun SubViewHeader(
    title: String,
    onBack: () -> Unit,
    backEnabled: Boolean = true,
    trailing: (@Composable RowScope.() -> Unit)? = null,
) {
    val backLabel = stringResource(R.string.back)
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = 4.dp, end = 4.dp, bottom = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconButton(
            onClick = onBack,
            enabled = backEnabled,
            modifier = Modifier
                .size(48.dp)
                .semantics { contentDescription = backLabel },
        ) {
            ProductIcon(Mark.Back, KiteColors.Text, Modifier.size(20.dp))
        }
        Text(
            text = title,
            fontSize = 18.sp,
            fontWeight = FontWeight.SemiBold,
            color = KiteColors.Text,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
        trailing?.invoke(this)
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
