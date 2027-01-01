package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.ui.theme.KiteColors

import android.content.Context
import android.content.res.Configuration
import android.graphics.Rect
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.interaction.collectIsDraggedAsState
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.horizontalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerId
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*
import io.github.wenshiqi0.kite.media.VideoSurface
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.merge
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import kotlin.math.roundToInt
import java.lang.ref.WeakReference

private val Ink = KiteColors.Text
private val Muted = KiteColors.Muted
private val Paper = KiteColors.Surface
private val Blue = KiteColors.Accent
private val Line = KiteColors.Line

@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
fun KiteWorkspace(vm: HostCheckViewModel, enterPip: () -> Unit, updatePip: () -> Unit) {
    val current by vm.engine.state.collectAsState()
    val state = current
    val selectionCleared = vm.selectionCleared
    val agent = if (selectionCleared) null else state?.agents?.find { it.id == state.selectedAgent }
    val presentationPhase = responsePresentationPhase(state?.responsePhase ?: ResponsePhase.IDLE, vm.sending, state?.question != null, state?.approval != null)
    val responseInProgress = isResponseInProgress(presentationPhase)
    val currentSession = if (selectionCleared) null else state?.sessions?.find { it.id == state.selectedSession }
    val currentSessionArchived = currentSession?.let { vm.effectiveSessionArchived(state?.selectedHost, it) } == true
    val currentSessionArchiving = currentSession != null && vm.isSessionArchiving(state?.selectedHost, currentSession.id)
    val inboxBadge = inboxBadge(state?.pendingActionCount?.toInt() ?: 0)
    val context = LocalContext.current
    val sendTextFailure = stringResource(R.string.error_send_text)
    val restoreDesktop = stringResource(R.string.restore_desktop)
    val returnChat = stringResource(R.string.return_chat)
    val splitDescription = stringResource(R.string.resize_split)
    val addDescription = stringResource(R.string.compose_add)
    val frameCounts = stringResource(R.string.video_frame_counts, state?.desktop?.receivedFrames?.toLong() ?: 0L, state?.desktop?.renderedFrames?.toLong() ?: 0L)
    val drawer = rememberDrawerState(DrawerValue.Closed)
    val drawerActive = drawer.currentValue != DrawerValue.Closed || drawer.targetValue != DrawerValue.Closed
    val scope = rememberCoroutineScope()
    var inspectedTask by remember(state?.selectedHost, state?.selectedSession) { mutableStateOf<AssociatedTaskTarget?>(null) }
    val swarmProvider = currentSession?.provider?.takeIf {
        !vm.creatingAgent && state?.selectedHost != null && (it == "antigravity" || it == "codex")
    }
    val isAntigravitySession = swarmProvider == "antigravity"
    val connected = state?.connection == ConnectionStatus.CONNECTED
    val tasks = currentSession?.takeIf { !vm.creatingAgent && state?.selectedHost != null }?.let { session ->
        remember(session.subagents, session.subagentsError, connected) {
            AssociatedTaskList(session.subagents, session.subagentsError, connected).takeIf { it.hasContent }
        }
    }
    // Keep the destination during the closing slide. A session change resets both the
    // destination and the open state, without restarting the Antigravity board watcher.
    var panel by remember(state?.selectedHost, currentSession?.id, currentSession?.provider, vm.creatingAgent) {
        mutableStateOf<ChatPanel?>(null)
    }
    var panelOpen by remember(state?.selectedHost, currentSession?.id, currentSession?.provider, vm.creatingAgent, vm.desktopOpenSequence) {
        mutableStateOf(false)
    }
    val destination = panel ?: if (tasks != null) ChatPanel.Tasks else ChatPanel.Swarm
    val openPanel = destination.takeIf { panelOpen }
    val swarmOpen = openPanel == ChatPanel.Swarm
    LaunchedEffect(tasks != null) {
        if (tasks == null && panel == ChatPanel.Tasks) {
            panelOpen = false
            panel = null
        }
    }
    val codexSwarm = if (swarmProvider == "codex" && currentSession != null) {
        remember(currentSession.subagents, currentSession.subagentsError, connected) {
            codexSwarmPresentation(currentSession.subagents, currentSession.subagentsError, connected)
        }
    } else null
    var inspectedSwarmMember by remember(state?.selectedHost, currentSession?.id, swarmProvider) {
        mutableStateOf<SwarmMemberInfo?>(null)
    }
    val landscape = LocalConfiguration.current.orientation == Configuration.ORIENTATION_LANDSCAPE
    var newSession by remember { mutableStateOf(false) }
    var newSessionHost by remember { mutableStateOf("") }
    val newSessionWorkspace=state?.hostConnections?.find { it.hostId==newSessionHost }
    val newSessionProviders=if(newSessionWorkspace?.connection==ConnectionStatus.CONNECTED)newSessionWorkspace.providers else emptyList()
    var gestureHelp by remember { mutableStateOf(false) }
    var provider by remember { mutableStateOf("codex") }
    val availableProviders = if (state?.connection == ConnectionStatus.CONNECTED) state.providers else emptyList()
    val providerInfo = availableProviders.find { it.id == agent?.agent }
    var project by remember { mutableStateOf("") }
    fun showNewSession() {
        val recommended = vm.engine.core.recommendSessionHost().orEmpty()
        if (newSessionHost != recommended) project = ""
        newSessionHost = recommended
        newSession = true
    }
    LaunchedEffect(newSession) {
        if (!newSession) return@LaunchedEffect
        val originalHost = newSessionHost
        val recommended = vm.engine.core.refreshSessionHostRecommendation().orEmpty()
        if (newSession && newSessionHost == originalHost && originalHost.isEmpty()) {
            newSessionHost = recommended
        }
    }
    LaunchedEffect(newSessionHost,newSessionProviders) {
        if(newSessionProviders.none { it.id==provider })provider=newSessionProviders.firstOrNull { it.id=="codex" }?.id?:newSessionProviders.firstOrNull()?.id.orEmpty()
    }
    var modelSettings by remember { mutableStateOf(false) }
    var usageDialog by remember { mutableStateOf(false) }
    var controlRoomOpen by remember { mutableStateOf(false) }
    fun openControlRoom() {
        controlRoomOpen = true
        vm.refreshControlRoom()
        if (drawerActive) scope.launch { drawer.close() }
    }
    var handoffTarget by remember { mutableStateOf<SessionHandoffTarget?>(null) }
    var noticeCenter by remember { mutableStateOf(false) }
    val videoReference=remember { mutableStateOf<VideoSurface?>(null) }
    var videoArea by remember { mutableStateOf(androidx.compose.ui.geometry.Rect.Zero) }
    var mouseBounds by remember { mutableStateOf(emptyList<androidx.compose.ui.geometry.Rect>()) }
    val chromeBounds=remember { mutableStateMapOf<String,androidx.compose.ui.geometry.Rect>() }
    var footerHeight by remember { mutableStateOf(60.dp) }
    var chatBarsHeight by remember { mutableStateOf(0.dp) }
    val focusManager=LocalFocusManager.current
    val softwareKeyboard=LocalSoftwareKeyboardController.current
    val inputDensity=LocalDensity.current
    val imeVisible=WindowInsets.ime.getBottom(inputDensity)>0
    var terminal by remember { mutableStateOf(false) }
    var diagnostics by remember { mutableStateOf(false) }
    LaunchedEffect(state?.selectedHost, state?.selectedSession, state?.selectedAgent) {
        modelSettings = false; usageDialog = false; terminal = false
    }
    LaunchedEffect(state?.selectedHost, currentSession?.id, swarmProvider) {
        // Antigravity has a separate board. Codex follows the session snapshot.
        val boardKey = if (isAntigravitySession) "${state?.selectedHost}/${currentSession?.id}" else null
        vm.resetSwarmContext(boardKey)
    }
    var skillSheetState by remember(state?.selectedHost, state?.selectedSession, state?.selectedAgent) {
        mutableStateOf(SkillPickerSheetUiState())
    }
    var restoreImeAfterSkillPick by remember { mutableStateOf(false) }
    val draftFocusRequester = remember { FocusRequester() }
    var draftFocusToken by remember { mutableIntStateOf(0) }
    var draftFieldValue by remember(state?.selectedHost, state?.selectedSession, state?.selectedAgent) {
        mutableStateOf(TextFieldValue(vm.draft, TextRange(vm.draft.length)))
    }
    var answerRequest by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(state?.selectedHost, state?.selectedSession, state?.question?.id) { if (answerRequest != state?.question?.id) answerRequest = null }
    var arrows by remember { mutableStateOf(false) }
    var warning by remember { mutableStateOf<String?>(null) }
    val timeline=vm.engine.timeline
    val entries = if (selectionCleared) emptyList() else timeline.rows
    val initializingSession = vm.sessionStartup == SessionStartupPhase.INITIALIZING
    val editDraft = !initializingSession || vm.canEditStartingDraft(
        state?.selectedHost, currentSession?.id, currentSession?.provider
    )
    val visibleDraftText = if (editDraft) vm.draft else ""
    if (draftFieldValue.text != visibleDraftText) {
        draftFieldValue = TextFieldValue(visibleDraftText, TextRange(visibleDraftText.length))
    }
    LaunchedEffect(draftFocusToken) {
        if (draftFocusToken > 0 && editDraft) {
            withFrameNanos {}
            runCatching { draftFocusRequester.requestFocus() }
            if (restoreImeAfterSkillPick) {
                softwareKeyboard?.show()
                restoreImeAfterSkillPick = false
            }
        }
    }
    val canUseSkills = editDraft &&
        !initializingSession &&
        agent != null &&
        providerInfo?.skills == true &&
        state?.connection == ConnectionStatus.CONNECTED &&
        state.composer.ready
    val skillDraft = state?.composer?.skills
    val skillsInteractive = canUseSkills && !vm.sending && !vm.skillBusy
    fun openSkillSheet() {
        if (!canUseSkills) return
        skillSheetState = reduceSkillPickerSheet(skillSheetState, SkillPickerAction.Open(imeVisible))
    }
    LaunchedEffect(skillSheetState.open, agent?.id) {
        if (skillSheetState.open && agent != null && skillDraft != null &&
            (!skillDraft.loaded || skillDraft.details.isNotBlank()) && !skillDraft.loading
        ) {
            vm.refreshSkills(agent.id)
        }
    }
    fun updateDraftField(next: TextFieldValue) {
        draftFieldValue = next
        if (vm.draft != next.text) vm.draft = next.text
    }
    fun toggleSkillFromSheet(skill: ChatSkillInfo, selected: Boolean) {
        val id = agent?.id ?: return
        if (!skillsInteractive) return
        val shouldRestoreIme = skillSheetState.restoreImeOnClose
        vm.selectSkill(id, skill.path, selected)
        skillSheetState = reduceSkillPickerSheet(skillSheetState, SkillPickerAction.Selected(skill))
        restoreImeAfterSkillPick = shouldRestoreIme
        draftFocusToken++
    }
    val initializationFailed = vm.sessionStartup == SessionStartupPhase.FAILED
    val showInitialization = (initializingSession || initializationFailed) && (vm.creatingAgent || entries.isEmpty())
    val conversationContext=timeline.context
    val timelineVersion = timeline.version
    val streamingId = activeStreamingAssistantMessageId(entries, state?.responsePhase)
    val streamingEntryKey = activeStreamingAssistantEntryKey(entries, state?.responsePhase)
    var chatViewportBounds by remember(conversationContext) { mutableStateOf<androidx.compose.ui.geometry.Rect?>(null) }
    val hasAgentStartFailure = !selectionCleared && state?.failure?.kind == FailureKind.AGENT_START
    val showEmptyWelcome = agent == null && currentSession == null
    val hasOlderHistory = !selectionCleared && state?.history?.hasOlder == true
    val leadingChatRows = countLeadingChatRows(hasAgentStartFailure, showEmptyWelcome, hasOlderHistory)
    val chatScroll = key(conversationContext) { rememberLazyListState(cacheWindow = ChatHistoryCacheWindow) }
    val followMachine = remember(conversationContext) {
        val gen = vm.bumpChatNavigationGeneration()
        ChatViewportFollowStateMachine(
            onAdvanceNavigationGeneration = vm::bumpChatNavigationGeneration,
            initialNavigationGeneration = gen,
        )
    }
    val discreteGestureCoordinator = remember(conversationContext, scope) {
        DiscreteGestureIdleCoordinator(scope)
    }
    var followTail by remember(conversationContext){mutableStateOf(true)}
    var touchingHistory by remember(conversationContext){mutableStateOf(false)}
    var explicitReturnToken by remember(conversationContext) { mutableLongStateOf(0L) }
    var latestVisible by remember(conversationContext){mutableStateOf(false)}
    var olderRequestInFlight by remember(conversationContext) { mutableStateOf(false) }
    val transcriptHolder = remember(conversationContext) { WorkspaceTranscriptHolder() }
    val anchorTracker = remember(conversationContext) { ChatAnchorTracker() }
    val bookmarkStore = remember(context) { SharedPrefsBookmarkStore(context) }
    var perfHudEnabled by remember { mutableStateOf(false) }
    val perfStats = remember { ChatPerformanceStats() }
    var currentTurnKey by remember(conversationContext) { mutableStateOf<String?>(null) }
    val currentCoreSnapshot = rememberUpdatedState(state)
    val currentConversationContext = rememberUpdatedState(conversationContext)
    val currentResponsePhase = rememberUpdatedState(state?.responsePhase)

    SideEffect {
        transcriptHolder.leadingRows = leadingChatRows
        transcriptHolder.rowCount = entries.size
        // Seed initial snapshot IDs once per conversation so pre-existing history and
        // opening an already-streaming thread render immediately without replay (§5.7),
        // while brand-new trailing assistant messages start revealing from offset 0.
        if (!transcriptHolder.seededInitialMessages && (timeline.appliedContext == conversationContext || entries.isNotEmpty())) {
            transcriptHolder.seededInitialMessages = true
            entries.forEach { entry ->
                (entry as? ChatEntry.Message)?.message?.id?.let(transcriptHolder.seenMessageIds::add)
            }
        }
    }

    val layoutMetricsCallback: ((Long) -> Unit)? = remember(perfHudEnabled, perfStats, transcriptHolder) {
        if (perfHudEnabled) {
            { durationNs -> perfStats.recordLayout(durationNs, transcriptHolder.rowCount) }
        } else {
            null
        }
    }

    fun jumpToRow(key: String) {
        val targetContext = currentConversationContext.value
        if (targetContext.isEmpty() || timeline.context != targetContext) return
        if (timeline.rowIndexOf(key) == null) return
        followMachine.onManualDetach()
        followTail = false
        transcriptHolder.detachedAnchors = emptyList()
        transcriptHolder.detachedAnchorContext = ""
        anchorTracker.clear()
        transcriptHolder.anchorBaseVersion = null
        transcriptHolder.jumpJob?.cancel()
        transcriptHolder.jumpJob = scope.launch {
            transcriptHolder.programmaticScroll = true
            try {
                if (timeline.context != targetContext || currentConversationContext.value != targetContext) return@launch
                val freshRow = timeline.rowIndexOf(key) ?: return@launch
                val targetIndex = transcriptHolder.leadingRows + freshRow
                chatScroll.scrollToItem(targetIndex, 0)
            } finally {
                transcriptHolder.programmaticScroll = false
                followMachine.onProgrammaticNavigation()
                transcriptHolder.detachedAnchors = captureVisibleAnchors(chatScroll.layoutInfo, timeline::rowIndexOf)
                transcriptHolder.detachedAnchorContext = targetContext
            }
        }
    }

    val currentJumpToRow = rememberUpdatedState(::jumpToRow)
    val findController = remember(conversationContext, bookmarkStore) {
        ChatFindController(
            scope = scope,
            store = bookmarkStore,
            onJump = { key -> currentJumpToRow.value(key) },
        ).also { it.resetForContext(conversationContext) }
    }

    fun recordUserScrolled() {
        transcriptHolder.userScrollGeneration += 1L
        anchorTracker.onUserMoved()
        transcriptHolder.anchorBaseVersion = null
        findController.noteManualNavigation()
        transcriptHolder.activeContinuePage?.let { pending ->
            transcriptHolder.activeContinuePage = null
            findController.finishContinue(pending, null)
        }
    }

    fun requestOlder(page: FindPage?) {
        val snapshotState = currentCoreSnapshot.value
        val targetContext = currentConversationContext.value
        val valid = transcriptHolder.activeOlderRequestId == 0L &&
            targetContext.isNotEmpty() &&
            snapshotState != null &&
            snapshotState.connection == ConnectionStatus.CONNECTED &&
            snapshotState.conversationContext == targetContext &&
            snapshotState.history.hasOlder &&
            !snapshotState.history.loading &&
            timeline.context == targetContext &&
            (page == null || page.base.context == targetContext)
        if (!valid) {
            if (page != null) {
                findController.finishContinue(page, null)
            }
            return
        }

        val baseVersion = page?.base ?: timeline.version
        val requestId = ++transcriptHolder.nextOlderRequestId
        val startUserScrollGen = transcriptHolder.userScrollGeneration
        transcriptHolder.activeOlderRequestId = requestId
        transcriptHolder.activeContinuePage = page
        transcriptHolder.anchorBaseVersion = baseVersion
        transcriptHolder.anchorCapturedLeadingRows = transcriptHolder.leadingRows
        transcriptHolder.anchorUserScrollGen = startUserScrollGen
        olderRequestInFlight = true
        followMachine.onManualDetach()
        followTail = false
        anchorTracker.capture(chatScroll.layoutInfo, timeline::rowIndexOf)

        var commandDone = false
        var commandFailed = false
        vm.engine.command {
            try {
                vm.engine.core.loadOlderHistory(targetContext)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                commandFailed = true
                throw error
            } finally {
                commandDone = true
            }
        }

        transcriptHolder.olderJob?.cancel()
        transcriptHolder.olderJob = scope.launch {
            var resolved = false
            var sawLoadingTrue = snapshotState.history.loading
            var settledWithoutPrependAtMs: Long? = null
            var commandDoneAtMs: Long? = null
            var lastCheckedVersion = baseVersion
            val startedAtMs = System.nanoTime() / 1_000_000L

            fun readTick(): OlderWatchTick {
                val s = currentCoreSnapshot.value
                return OlderWatchTick(
                    timelineContext = timeline.context,
                    timelineVersion = timeline.version,
                    timelineAppliedContext = timeline.appliedContext,
                    timelineRevision = timeline.revision,
                    snapshotContext = s?.conversationContext,
                    snapshotRevision = s?.conversationRevision,
                    connected = s?.connection == ConnectionStatus.CONNECTED,
                    hasOlder = s?.history?.hasOlder == true,
                    loading = s?.history?.loading == true,
                    failed = s?.history?.failed == true,
                )
            }

            try {
                withTimeoutOrNull(OLDER_REQUEST_TIMEOUT_MS) {
                    val ticks = merge(
                        snapshotFlow { readTick() },
                        flow {
                            while (true) {
                                delay(OLDER_POLL_INTERVAL_MS)
                                emit(readTick())
                            }
                        },
                    )

                    ticks.first { tick ->
                        if (transcriptHolder.activeOlderRequestId != requestId) {
                            return@first true
                        }
                        val nowMs = System.nanoTime() / 1_000_000L
                        if (commandDone && commandDoneAtMs == null) {
                            commandDoneAtMs = nowMs
                        }

                        if (tick.timelineContext != targetContext ||
                            tick.snapshotContext != targetContext ||
                            !tick.connected ||
                            tick.failed ||
                            commandFailed
                        ) {
                            resolved = true
                            if (page != null) findController.finishContinue(page, null)
                            anchorTracker.clear()
                            transcriptHolder.anchorBaseVersion = null
                            return@first true
                        }

                        if (tick.loading) {
                            sawLoadingTrue = true
                            settledWithoutPrependAtMs = null
                        }

                        if (tick.timelineVersion != lastCheckedVersion) {
                            lastCheckedVersion = tick.timelineVersion
                            val snap = timeline.snapshotSince(baseVersion)
                            if (snap.change.reset) {
                                resolved = true
                                if (page != null) findController.finishContinue(page, null)
                                anchorTracker.clear()
                                transcriptHolder.anchorBaseVersion = null
                                return@first true
                            }
                            if (snap.change.prepended.isNotEmpty()) {
                                resolved = true
                                transcriptHolder.lastPrependVersion = tick.timelineVersion
                                val userMoved = transcriptHolder.userScrollGeneration != startUserScrollGen
                                if (userMoved) {
                                    anchorTracker.clear()
                                    transcriptHolder.anchorBaseVersion = null
                                    if (page != null) findController.finishContinue(page, null)
                                } else if (page != null) {
                                    findController.finishContinue(page, snap)
                                }
                                return@first true
                            }
                        }

                        val caughtUp = tick.snapshotRevision != null &&
                            tick.timelineAppliedContext == targetContext &&
                            tick.timelineRevision >= tick.snapshotRevision
                        val doneAt = commandDoneAtMs
                        if (sawLoadingTrue && !tick.loading && caughtUp) {
                            val since = settledWithoutPrependAtMs ?: nowMs.also { settledWithoutPrependAtMs = it }
                            if (nowMs - since >= OLDER_SETTLE_GRACE_MS) {
                                resolved = true
                                if (page != null) findController.finishContinue(page, null)
                                anchorTracker.clear()
                                transcriptHolder.anchorBaseVersion = null
                                return@first true
                            }
                        } else if (!sawLoadingTrue && !tick.loading && doneAt != null) {
                            val grace = if (!tick.hasOlder && caughtUp) OLDER_SETTLE_GRACE_MS else OLDER_NOOP_GRACE_MS
                            if (nowMs - doneAt >= grace) {
                                resolved = true
                                if (page != null) findController.finishContinue(page, null)
                                anchorTracker.clear()
                                transcriptHolder.anchorBaseVersion = null
                                return@first true
                            }
                        } else if (nowMs - startedAtMs >= OLDER_REQUEST_TIMEOUT_MS) {
                            resolved = true
                            if (page != null) findController.finishContinue(page, null)
                            anchorTracker.clear()
                            transcriptHolder.anchorBaseVersion = null
                            return@first true
                        }
                        false
                    }
                }
            } finally {
                if (!resolved) {
                    if (page != null) findController.finishContinue(page, null)
                    if (transcriptHolder.activeOlderRequestId == requestId) {
                        anchorTracker.clear()
                        transcriptHolder.anchorBaseVersion = null
                    }
                }
                if (transcriptHolder.activeOlderRequestId == requestId) {
                    transcriptHolder.activeOlderRequestId = 0L
                    transcriptHolder.activeContinuePage = null
                    transcriptHolder.olderJob = null
                    olderRequestInFlight = false
                }
            }
        }
    }

    LaunchedEffect(conversationContext, findController, timelineVersion) {
        if (timeline.context != conversationContext) return@LaunchedEffect
        val previous = transcriptHolder.lastFindVersion
        if (previous == timelineVersion) return@LaunchedEffect
        val snapshot = timeline.snapshotSince(previous)
        transcriptHolder.lastFindVersion = timelineVersion
        if (!snapshot.change.reset && snapshot.change.prepended.isNotEmpty()) {
            transcriptHolder.lastPrependVersion = timelineVersion
        }
        findController.refresh(snapshot)
    }

    LaunchedEffect(conversationContext, chatScroll, findController.turnsOpen, findController.turns) {
        snapshotFlow {
            val layout = chatScroll.layoutInfo
            val visible = layout.visibleItemsInfo.map {
                VisibleChatItem(it.index, it.key, it.offset, it.size)
            }
            resolveCurrentTurnKey(
                turns = findController.turns,
                visibleItems = visible,
                rowIndexOf = timeline::rowIndexOf,
                leadingRows = transcriptHolder.leadingRows,
                viewportStartOffset = layout.viewportStartOffset,
                viewportEndOffset = layout.viewportEndOffset,
            )
        }.collectLatest { key ->
            if (!followTail || currentTurnKey == null || findController.turnsOpen) {
                currentTurnKey = key
            }
        }
    }

    LaunchedEffect(conversationContext, chatScroll) {
        snapshotFlow {
            val layout = chatScroll.layoutInfo
            val rows = timeline.rows
            PrewarmWindow(
                scrolling = chatScroll.isScrollInProgress,
                firstVisibleIndex = layout.visibleItemsInfo.firstOrNull()?.index,
                lastVisibleIndex = layout.visibleItemsInfo.lastOrNull()?.index,
                leadingRows = transcriptHolder.leadingRows,
                rowCount = rows.size,
                firstRowKey = rows.firstOrNull()?.key,
                lastRowKey = rows.lastOrNull()?.key,
            )
        }.collectLatest { window ->
            if (window.scrolling) return@collectLatest
            val firstIdx = window.firstVisibleIndex ?: return@collectLatest
            val lastIdx = window.lastVisibleIndex ?: return@collectLatest
            val rows = timeline.rows
            if (rows.isEmpty()) return@collectLatest
            val activeStreamingId = activeStreamingAssistantMessageId(rows, currentResponsePhase.value)
            val nearby = collectNearbyNonStreamingItems(
                rows = rows,
                firstVisibleListIndex = firstIdx,
                lastVisibleListIndex = lastIdx,
                leadingRows = window.leadingRows,
                streamingMessageId = activeStreamingId,
            )
            if (nearby.isNotEmpty()) {
                prewarmMarkdown(context, nearby)
            }
        }
    }

    DisposableEffect(conversationContext, findController, transcriptHolder) {
        onDispose {
            transcriptHolder.jumpJob?.cancel()
            transcriptHolder.jumpJob = null
            transcriptHolder.olderJob?.cancel()
            transcriptHolder.olderJob = null
            discreteGestureCoordinator.cancel()
            transcriptHolder.activeContinuePage?.let { pending ->
                transcriptHolder.activeContinuePage = null
                findController.finishContinue(pending, null)
            }
            transcriptHolder.activeOlderRequestId = 0L
            transcriptHolder.anchorBaseVersion = null
            transcriptHolder.detachedAnchors = emptyList()
            transcriptHolder.detachedAnchorContext = ""
            anchorTracker.clear()
            findController.close()
        }
    }

    val loadOlder by rememberUpdatedState(newValue = { requestOlder(null) })
    val onUserScrolled by rememberUpdatedState(newValue = ::recordUserScrolled)
    val draggingHistory by chatScroll.interactionSource.collectIsDraggedAsState()
    val currentDraggingHistory by rememberUpdatedState(draggingHistory)

    fun measureCurrentTail(): ChatTailMeasurement? {
        val layout = chatScroll.layoutInfo
        val item = layout.visibleItemsInfo.lastOrNull() ?: return null
        return chatTailMeasurementPx(
            lastIndex = item.index,
            totalItems = layout.totalItemsCount,
            lastBottomPx = item.offset + item.size,
            viewportEndPx = layout.viewportEndOffset,
            afterPaddingPx = layout.afterContentPadding,
            density = inputDensity.density,
        )
    }

    fun scheduleDiscreteInputEnd() {
        discreteGestureCoordinator.schedule(
            isContinuousTouchActive = { currentDraggingHistory || touchingHistory },
            isProgrammaticScroll = { transcriptHolder.programmaticScroll },
            onPromoteToContinuous = { followMachine.promoteDiscreteToContinuousGesture() },
            onIdleEnd = {
                val m = measureCurrentTail()
                if (followMachine.onUserGestureEnded(m, hasEntries = entries.isNotEmpty(), density = inputDensity.density)) {
                    followTail = true
                    latestVisible = false
                    transcriptHolder.detachedAnchors = emptyList()
                    transcriptHolder.detachedAnchorContext = ""
                } else {
                    latestVisible = followMachine.latestButtonVisible
                    if (!followTail) {
                        transcriptHolder.detachedAnchors = captureVisibleAnchors(chatScroll.layoutInfo, timeline::rowIndexOf)
                        transcriptHolder.detachedAnchorContext = currentConversationContext.value
                    }
                }
            },
        )
    }

    val historyScroll = remember(conversationContext, inputDensity.density) {
        object : NestedScrollConnection {
            override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
                if (transcriptHolder.programmaticScroll) return Offset.Zero
                if (source == NestedScrollSource.UserInput) {
                    val deltaDp = available.y / inputDensity.density
                    if (deltaDp > 0f) {
                        // Zero-threshold immediate upward detach BEFORE native movement (single-counted, §5.8 Blocker 1).
                        val isDiscrete = !currentDraggingHistory && !touchingHistory
                        followMachine.onUpwardUserInput(
                            deltaTowardOlderDp = deltaDp,
                            isDiscrete = isDiscrete,
                            measurement = measureCurrentTail(),
                            density = inputDensity.density,
                        )
                        followTail = false
                        transcriptHolder.detachedAnchors = emptyList()
                        transcriptHolder.detachedAnchorContext = ""
                        onUserScrolled()
                        if (isDiscrete) scheduleDiscreteInputEnd()
                    } else if (deltaDp < 0f) {
                        // Record downward user intent pre-scroll; actual eligibility arming happens
                        // ONLY after genuine downward consumption in onPostScroll (§5.8 Blocker 2).
                        val isDiscrete = !currentDraggingHistory && !touchingHistory
                        followMachine.onDownwardUserInput(
                            deltaTowardLatestDp = -deltaDp,
                            measurement = null,
                            density = inputDensity.density,
                            isDiscrete = isDiscrete,
                            armEligibilityFromMeasurement = false,
                        )
                        transcriptHolder.detachedAnchors = emptyList()
                        transcriptHolder.detachedAnchorContext = ""
                        onUserScrolled()
                        if (isDiscrete) scheduleDiscreteInputEnd()
                    }
                }
                return Offset.Zero
            }

            override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
                if (transcriptHolder.programmaticScroll) return Offset.Zero
                if (consumed.y != 0f) {
                    transcriptHolder.detachedAnchors = emptyList()
                    transcriptHolder.detachedAnchorContext = ""
                    onUserScrolled()
                }
                // Arm reattach eligibility ONLY on genuine downward user movement (consumed.y < 0f);
                // never double-count upward delta in onPostScroll (§5.8 Blockers 1 & 2).
                if (consumed.y < 0f && (source == NestedScrollSource.UserInput || followMachine.movedTowardLatestInGesture)) {
                    val isDiscrete = (!currentDraggingHistory && !touchingHistory) &&
                        (source == NestedScrollSource.UserInput || followMachine.discreteInputPendingEnd)
                    followMachine.onDownwardUserInput(
                        deltaTowardLatestDp = -consumed.y / inputDensity.density,
                        measurement = measureCurrentTail(),
                        density = inputDensity.density,
                        isDiscrete = isDiscrete,
                        armEligibilityFromMeasurement = true,
                    )
                    if (isDiscrete) scheduleDiscreteInputEnd()
                }
                // A prepend keeps the stable row key at the same viewport offset. Layout,
                // programmatic tail-follow and one long fling must not drain the history.
                if (!transcriptHolder.requestedOlderInGesture && !olderRequestInFlight &&
                    (consumed.y > 0 || available.y > 0) &&
                    (source == NestedScrollSource.UserInput || !followTail) &&
                    chatScroll.firstVisibleItemIndex <= 1 &&
                    chatScroll.firstVisibleItemScrollOffset < inputDensity.density * 120
                ) {
                    transcriptHolder.requestedOlderInGesture = true
                    loadOlder()
                }
                latestVisible = followMachine.latestButtonVisible
                return Offset.Zero
            }
        }
    }

    fun pauseHistory() {
        followMachine.onManualDetach()
        followTail = false
        transcriptHolder.detachedAnchors = captureVisibleAnchors(chatScroll.layoutInfo, timeline::rowIndexOf)
        transcriptHolder.detachedAnchorContext = currentConversationContext.value
        latestVisible = followMachine.latestButtonVisible
    }

    fun jumpToLatest() {
        findController.noteManualNavigation()
        transcriptHolder.jumpJob?.cancel()
        transcriptHolder.jumpJob = null
        discreteGestureCoordinator.cancel()
        anchorTracker.clear()
        transcriptHolder.anchorBaseVersion = null
        transcriptHolder.detachedAnchors = emptyList()
        transcriptHolder.detachedAnchorContext = ""
        followMachine.onExplicitReturnToLatest()
        latestVisible = false
        followTail = true
        explicitReturnToken += 1L
    }

    // Observe layout, scroll, touch, and drag transitions together so finger release ALWAYS
    // emits a sample and settles any active user gesture cleanly (§5.8 Blocker 3).
    LaunchedEffect(conversationContext, chatScroll, inputDensity.density) {
        snapshotFlow {
            val layout = chatScroll.layoutInfo
            val measurement = layout.visibleItemsInfo.lastOrNull()?.let { item ->
                chatTailMeasurementPx(
                    lastIndex = item.index,
                    totalItems = layout.totalItemsCount,
                    lastBottomPx = item.offset + item.size,
                    viewportEndPx = layout.viewportEndOffset,
                    afterPaddingPx = layout.afterContentPadding,
                    density = inputDensity.density,
                )
            }
            ChatTailSample(
                following = followTail,
                scrolling = chatScroll.isScrollInProgress,
                touching = touchingHistory,
                dragging = draggingHistory,
                canForward = chatScroll.canScrollForward,
                measurement = measurement,
            )
        }.collectLatest { (_, scrolling, touching, dragging, _, measurement) ->
            val programmatic = transcriptHolder.programmaticScroll
            if ((touching || dragging) && followMachine.discreteInputPendingEnd) {
                discreteGestureCoordinator.cancel()
                followMachine.promoteDiscreteToContinuousGesture()
            }
            val reattached = followMachine.observeLayout(
                measurement = measurement,
                isUserScrolling = scrolling || dragging || touching,
                hasEntries = entries.isNotEmpty(),
                density = inputDensity.density,
                programmaticScroll = programmatic,
            )
            if (reattached) {
                followTail = true
                latestVisible = false
                transcriptHolder.detachedAnchors = emptyList()
                transcriptHolder.detachedAnchorContext = ""
            } else {
                followTail = followMachine.isAttached
                latestVisible = followMachine.latestButtonVisible
                if (!followTail && !scrolling && !dragging && !touching && !programmatic && !followMachine.activeUserGesture) {
                    if (transcriptHolder.detachedAnchors.isEmpty() || transcriptHolder.detachedAnchorContext != conversationContext) {
                        transcriptHolder.detachedAnchors = captureVisibleAnchors(chatScroll.layoutInfo, timeline::rowIndexOf)
                        transcriptHolder.detachedAnchorContext = conversationContext
                    }
                }
            }
        }
    }

    // §5.8 F7 & Blocker 6: Return to latest ONLY on confirmed prompt/answer submission matching
    // conversationContext and monotonic global navigationGeneration (survives A -> B -> A).
    LaunchedEffect(vm.lastConfirmedSubmission, conversationContext) {
        val event = vm.lastConfirmedSubmission
        if (shouldApplyConfirmedSubmissionReturn(
                event = event,
                currentContext = conversationContext,
                currentNavigationGeneration = vm.currentChatNavigationGeneration,
                lastHandledSequence = vm.lastHandledSubmissionSequence,
            )
        ) {
            vm.lastHandledSubmissionSequence = event!!.sequence
            jumpToLatest()
        }
    }

    ChatTailFollow(
        state = chatScroll,
        context = conversationContext,
        explicitReturnToken = explicitReturnToken,
        onProgrammaticScroll = { active ->
            transcriptHolder.programmaticScroll = active
            if (active && !followMachine.activeUserGesture) {
                discreteGestureCoordinator.cancel()
                followMachine.onProgrammaticNavigation()
            }
        },
        enabled = { followTail && !touchingHistory && !followMachine.activeUserGesture && !vm.inPip && !vm.pipTransition && entries.isNotEmpty() },
    )
    val attachments = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        vm.externalActivity = false
        updatePip()
        vm.attachFiles(uris)
    }
    fun pickAttachments(types: Array<String>) {
        vm.externalActivity = true
        updatePip()
        runCatching { attachments.launch(types) }.onFailure { vm.externalActivity = false; updatePip(); warning = it.message }
    }
    val hideChrome = vm.inPip || vm.pipTransition
    val isViewingConversation = vm.engine.appVisible &&
        !drawerActive &&
        !noticeCenter &&
        !controlRoomOpen &&
        !vm.settingsVisible &&
        !hideChrome &&
        vm.layout != DesktopLayout.Fullscreen &&
        state?.selectedHost != null &&
        state.selectedSession != null &&
        !selectionCleared
    val otherSessionsUnreadCount = remember(state, isViewingConversation) {
        computeTopBarDrawerUnreadCount(state, isViewingConversation)
    }
    LaunchedEffect(state?.initialized, state?.selectedHost, state?.selectedSession, isViewingConversation) {
        if (state?.initialized == true) {
            vm.engine.updateViewingConversation(state.selectedHost, state.selectedSession, isViewingConversation)
        }
    }
    DisposableEffect(Unit) {
        onDispose { vm.engine.updateViewingConversation(null, null, visible = false) }
    }
    LaunchedEffect(
        state?.selectedHost,
        currentSession?.id,
        isAntigravitySession,
        state?.connection,
        swarmOpen,
        hideChrome,
    ) {
        val hostId = state?.selectedHost ?: return@LaunchedEffect
        val sessionId = currentSession?.id ?: return@LaunchedEffect
        if (!isAntigravitySession || state.connection != ConnectionStatus.CONNECTED || hideChrome) return@LaunchedEffect
        vm.observeSwarm(hostId, sessionId, swarmOpen)
    }
    val bridgeActive=desktopTakeoverActive(state?.connection,state?.desktop?.takeover==true,hideChrome,vm.settingsVisible)&&!drawerActive
    fun toggleRemoteKeyboard(){
        vm.hideTouchpad()
        val surface = videoReference.value
        if(surface?.remoteKeyboardActive==true&&imeVisible){surface.closeRemoteKeyboard()}
        else if(bridgeActive){
            focusManager.clearFocus(force = true)
            surface?.openRemoteKeyboard()
        }
    }
    fun toggleTouchpad(){
        videoReference.value?.closeRemoteKeyboard()
        softwareKeyboard?.hide();focusManager.clearFocus()
        vm.toggleTouchpad()
    }
    // A hidden IME can be an intermediate frame while switching local/remote editors.
    // Keep the editor active, like an EditText after Back; focus/control changes close it.
    LaunchedEffect(imeVisible){if(imeVisible)vm.hideTouchpad()}
    LaunchedEffect(bridgeActive){if(!bridgeActive){videoReference.value?.closeRemoteKeyboard();vm.releaseMouseButtons()}}
    ClipboardBridge(vm,blocked=hideChrome || vm.settingsVisible || drawerActive)
    LaunchedEffect(hideChrome) { drawer.close(); if (hideChrome) { terminal = false; diagnostics = false; arrows = false; newSession = false; gestureHelp = false; usageDialog = false; controlRoomOpen = false; handoffTarget = null; noticeCenter = false; skillSheetState = reduceSkillPickerSheet(skillSheetState, SkillPickerAction.Dismiss) } }
    LaunchedEffect(hideChrome, vm.layout == DesktopLayout.Fullscreen, vm.settingsVisible) {
        if (hideChrome || vm.layout == DesktopLayout.Fullscreen || vm.settingsVisible) {
            transcriptHolder.jumpJob?.cancel()
            transcriptHolder.jumpJob = null
            anchorTracker.clear()
            transcriptHolder.anchorBaseVersion = null
            findController.close()
        }
    }
    LaunchedEffect(state?.pendingHostKey) { if (state?.pendingHostKey != null) controlRoomOpen = false }
    LaunchedEffect(vm.layout, vm.inPip, state?.desktop?.status, state?.desktop?.sourceWidth, state?.desktop?.sourceHeight) { updatePip() }
    LaunchedEffect(vm.settingsVisible) { if (vm.settingsVisible) vm.exitTakeover() }
    BackHandler(enabled = vm.settingsVisible || terminal || diagnostics || findController.hasOpenOverlay || vm.showDesktop || panelOpen) {
        when {
            videoReference.value?.remoteKeyboardActive==true&&imeVisible -> videoReference.value?.closeRemoteKeyboard()
            terminal -> terminal = false
            diagnostics -> diagnostics = false
            vm.settingsVisible && vm.hostEditorVisible -> vm.hostEditorVisible = false
            vm.settingsVisible -> vm.settingsVisible = false
            vm.layout == DesktopLayout.Fullscreen -> vm.returnToChat()
            findController.turnsOpen -> findController.closeTurns()
            findController.findOpen -> findController.closeFind()
            panelOpen -> panelOpen = false
            vm.showDesktop -> enterPip()
        }
    }
    BackHandler(enabled = drawerActive) { scope.launch { drawer.close() } }
    ModalNavigationDrawer(drawerState = drawer, scrimColor = if (hideChrome) Color.Transparent else DrawerDefaults.scrimColor, gesturesEnabled = drawerActive, drawerContent = {
        ModalDrawerSheet(drawerState = drawer, modifier = Modifier.width(310.dp), drawerContainerColor = KiteColors.Surface) {
            SessionDrawer(vm, state, close = { scope.launch { drawer.close() } }, open = { host, id -> vm.openSession(id, host); scope.launch { drawer.close() } }, create = { showNewSession(); scope.launch { drawer.close() } }, manageHosts = { vm.openHostManager(); scope.launch { drawer.close() } },
                openUsage = ::openControlRoom,
                openInbox = { noticeCenter = true; vm.engine.refreshAgentNotifications(); scope.launch { drawer.close() } },
                openControlRoom = ::openControlRoom,
                handoffSession = { hostId, session -> handoffTarget = SessionHandoffTarget(hostId, session); scope.launch { drawer.close() } },
                isViewingConversation = isViewingConversation)
        }
    }) {
        BoxWithConstraints(Modifier.fillMaxSize().background(if (vm.layout == DesktopLayout.Fullscreen || vm.inPip) Paper else KiteColors.Surface).pointerInput(vm.target,bridgeActive){
            if(!bridgeActive)return@pointerInput
            var canvasFinger:PointerId?=null
            try{awaitPointerEventScope{
                while(true){
                    val event=awaitPointerEvent(PointerEventPass.Initial)
                    if(canvasFinger==null&&vm.heldMouseButtons!=0){
                        canvasFinger=event.changes.firstOrNull{it.pressed&&!it.previousPressed&&videoArea.contains(it.position)&&mouseBounds.none{b->b.contains(it.position)}&&chromeBounds.values.none{b->b.contains(it.position)}}?.id
                    }
                    event.changes.firstOrNull{it.id==canvasFinger}?.let{finger->
                        if(finger.pressed)videoReference.value?.bridgePointer(finger.position.x-videoArea.left,finger.position.y-videoArea.top)
                        else{videoReference.value?.finishBridgedPointer();canvasFinger=null}
                        finger.consume()
                    }
                }
            }}finally{if(canvasFinger!=null)videoReference.value?.finishBridgedPointer()}
        }) {
            val density = LocalDensity.current
            val availableWidth = maxWidth
            val availableHeight = maxHeight
            val fullscreen = vm.layout == DesktopLayout.Fullscreen || vm.inPip
            val railWidth=if(vm.layout==DesktopLayout.Fullscreen&&!hideChrome)64.dp else 0.dp
            val desktopWidth=(availableWidth-railWidth).coerceAtLeast(1.dp)
            val takeover = desktopTakeoverActive(state?.connection, state?.desktop?.takeover == true, hideChrome, vm.settingsVisible)
            val split = vm.layout == DesktopLayout.Split && !fullscreen
            val aspect=if(state!=null&&state.desktop.sourceWidth>0u&&state.desktop.sourceHeight>0u)(state.desktop.sourceWidth.toFloat()/state.desktop.sourceHeight.toFloat()).coerceIn(.1f,10f)else 16f/9f
            val safeTop=with(density){WindowInsets.safeDrawing.getTop(this).toDp()}
            val safeBottom=with(density){maxOf(WindowInsets.safeDrawing.getBottom(this),WindowInsets.ime.getBottom(this)).toDp()}
            val usableHeight=(availableHeight-safeTop-safeBottom).coerceAtLeast(0.dp)
            val systemBottom = with(density) {
                WindowInsets.systemBars.union(WindowInsets.displayCutout).getBottom(this).toDp()
            }
            val geometry = WorkspaceGeometry.split(
                width = availableWidth.value, usableHeight = usableHeight.value, aspect = aspect,
                footer = footerHeight.value, chatBarsHeight = chatBarsHeight.value, adjustment = vm.splitAdjustment,
                padRequested = split && vm.touchpadVisible && takeover && !imeVisible,
                heightWithoutIme = (availableHeight - safeTop - systemBottom).value,
            )
            val padVisible = geometry.padHeight > 0f
            val splitHeight = geometry.videoHeight.dp
            LaunchedEffect(geometry.padAvailable, split) {
                if (split && !geometry.padAvailable) vm.hideTouchpad()
            }
            val orchestrationEnabled = (swarmProvider != null || tasks != null) && !fullscreen && !hideChrome && !vm.settingsVisible
            val panelCoversDesktop = orchestrationEnabled && panelOpen
            val orchestrationSplitMode = shouldSplitOrchestrationPane(availableWidth.value)
            val swarmEntry = when {
                isAntigravitySession -> {
                    val ready = vm.swarmSnapshot?.takeIf { it.status == SwarmStatusInfo.READY }
                    SwarmEntry(ready != null, ready?.counts?.active?.toInt() ?: 0, ready?.alerts?.isNotEmpty() == true)
                }
                else -> codexSwarm?.entry
            }
            fun setPanelOpen(open: Boolean, target: ChatPanel = destination) {
                if (open && !orchestrationSplitMode) {
                    focusManager.clearFocus()
                    softwareKeyboard?.hide()
                }
                if (open) panel = target
                panelOpen = open
            }
            fun inspectTask(child: SubagentInfo) {
                val host = state?.selectedHost ?: return
                val parent = currentSession?.id ?: return
                inspectedTask = AssociatedTaskTarget(host, parent, child)
            }
            if (!fullscreen && !hideChrome) HarnessOrchestrationContainer(
                enabled = orchestrationEnabled,
                open = panelOpen,
                gestureAllowed = orchestrationEnabled && !drawerActive && !takeover && !vm.showDesktop,
                onOpenChange = { setPanelOpen(it) },
                mainContent = { paneModifier ->
                    Column(paneModifier.windowInsetsPadding(WindowInsets.safeDrawing).imePadding()) {
                val showStatus = !initializingSession && !showInitialization
                val topBarTitle = if (vm.creatingAgent) stringResource(R.string.new_session)
                    else currentSession?.let { sessionTitle(it) } ?: agent?.let { agentTitle(it) } ?: stringResource(R.string.app_name)
                val topBarProvider = if (vm.creatingAgent) null else currentSession?.provider ?: agent?.agent
                val topBarLiveStatus = selectedSessionLiveStatus(state, vm.sending, fallbackSessionId = agent?.id)
                val topBarStatus = if (!showStatus || agent == null) {
                    null
                } else {
                    resolveEffectiveSessionStatus(
                        hostId = state?.selectedHost.orEmpty(),
                        sessionId = state?.selectedSession ?: agent.id,
                        rawStatus = agent.status,
                        connected = connected,
                        selectedLive = topBarLiveStatus,
                    )
                }
                val selectedHostRecord = state?.hosts?.find { it.id == state.selectedHost }
                val selectedHostConn = state?.hostConnections?.find { it.hostId == state.selectedHost }
                val sessionInfoData = SessionInfoSheetData(
                    title = topBarTitle,
                    provider = topBarProvider,
                    hostName = selectedHostRecord?.host,
                    hostConnection = selectedHostConn?.connection ?: state?.connection,
                    status = topBarStatus,
                    gitWorkspace = currentSession?.gitWorkspace,
                    cwd = currentSession?.cwd ?: agent?.cwd,
                    delegationPolicy = currentSession?.delegationPolicy,
                    inheritedFromParent = currentSession?.inheritedFromParent == true,
                    handoffOrigin = currentSession?.handoffOrigin,
                    diagnosticsText = state?.let { s ->
                        buildString {
                            append(connectionDiagnostics(s))
                            currentSession?.id?.let { append("\nsession=$it") }
                        }
                    },
                    sessionKey = currentSession?.let { "${state?.selectedHost}/${it.id}" },
                    rawTitle = currentSession?.title.orEmpty(),
                    canRename = currentSession != null && connected && !vm.sessionBusy && !currentSessionArchiving,
                )
                val showChatHeader = if (split && !panelCoversDesktop) geometry.showHeader
                    else !imeVisible || usableHeight >= 48.dp + footerHeight.coerceAtLeast(66.dp) + chatBarsHeight
                if (showChatHeader) ChatTopBar(
                    provider = topBarProvider,
                    title = topBarTitle,
                    status = topBarStatus,
                    syncing = showStatus && !selectionCleared && state?.history?.loading == true,
                    inbox = inboxBadge,
                    swarm = swarmEntry,
                    taskCount = tasks?.activeCount,
                    openPanel = openPanel,
                    desktopConnected = connected,
                    desktopVisible = takeover || vm.showDesktop,
                    stopTakeover = split && takeover,
                    hasSession = currentSession != null,
                    sessionArchived = currentSessionArchived,
                    sessionBusy = vm.sessionBusy || currentSessionArchiving,
                    connected = connected,
                    canPause = agent?.canPause == true,
                    agentPaused = state?.agentPause == AgentPauseStatus.PAUSED,
                    hasTerminal = providerInfo?.terminal == true,
                    sessionInfo = sessionInfoData,
                    onDrawer = { scope.launch { drawer.open() } },
                    togglePanel = { target -> setPanelOpen(openPanel != target, target) },
                    onInbox = { noticeCenter = true; vm.engine.refreshAgentNotifications() },
                    onDesktop = {
                        setPanelOpen(false)
                        if (split && state?.desktop?.status == DesktopStatus.STREAMING) vm.takeOver(!takeover)
                        else vm.takeOverDesktop()
                    },
                    onMenuAction = { action ->
                        when (action) {
                            ChatMoreMenuAction.INBOX_OVERFLOW -> {
                                noticeCenter = true
                                vm.engine.refreshAgentNotifications()
                            }
                            ChatMoreMenuAction.FIND -> findController.openFind()
                            ChatMoreMenuAction.TURNS_AND_BOOKMARKS -> findController.openTurns()
                            ChatMoreMenuAction.REMOTE_DESKTOP -> {
                                setPanelOpen(false)
                                if (split && state?.desktop?.status == DesktopStatus.STREAMING) vm.takeOver(!takeover)
                                else vm.takeOverDesktop()
                            }
                            ChatMoreMenuAction.HANDOFF -> {
                                val session = currentSession
                                val hostId = state?.selectedHost
                                if (session != null && hostId != null) {
                                    handoffTarget = SessionHandoffTarget(hostId, session)
                                }
                            }
                            ChatMoreMenuAction.PAUSE_OR_RESUME -> agent?.id?.let(vm::pauseAgent)
                            ChatMoreMenuAction.TERMINAL -> terminal = true
                            ChatMoreMenuAction.ARCHIVE_OR_RESTORE -> currentSession?.let { session ->
                                vm.archiveSession(session.id, !currentSessionArchived, state?.selectedHost)
                            }
                            ChatMoreMenuAction.DELETE -> {
                                val session = currentSession
                                val hostId = state?.selectedHost
                                if (session != null && hostId != null) {
                                    vm.requestSessionDeletion(session, hostId)
                                }
                            }
                        }
                    },
                    onOpenHostSettings = { vm.openMachineSettings() },
                    onOpenHandoffSource = { hostId, sessionId -> vm.openSession(sessionId, hostId) },
                    onRenameSession = currentSession?.let { session ->
                        state?.selectedHost?.let { hostId ->
                            { newTitle -> vm.renameSession(hostId, session.id, newTitle) }
                        }
                    },
                    drawerUnreadCount = otherSessionsUnreadCount,
                )
                if (split && !panelCoversDesktop && geometry.showToolbar) {
                    Spacer(Modifier.height(splitHeight))
                    val streaming = state?.desktop?.status == DesktopStatus.STREAMING
                    val audioEnabled = vm.engine.desktopAudioEnabled
                    // Keep six 48 dp buttons visible on narrow phones before resorting to scrolling.
                    val handleWidth = (availableWidth - 48.dp * 6).coerceIn(32.dp, 48.dp)
                    Row(
                        Modifier.fillMaxWidth().height(48.dp).background(Paper).horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.SpaceEvenly,
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Box(Modifier.size(handleWidth, 48.dp).semantics{contentDescription=splitDescription}.pointerInput(availableHeight){
                            detectDragGestures{change,amount->change.consume();vm.splitAdjustment=(vm.splitAdjustment+amount.y/density.density).coerceIn(-240f,240f)}
                        },contentAlignment=Alignment.Center){Box(Modifier.size(24.dp,3.dp).background(Muted.copy(alpha=.5f),RoundedCornerShape(3.dp)))}
                        if (streaming) {
                            DesktopModeSwitch(takeover, connected, vm::takeOver)
                        } else {
                            Text(stringResource(desktopStatusLabel(state?.desktop?.status ?: DesktopStatus.IDLE)), color = Muted, fontSize = 11.sp, maxLines = 1)
                        }
                        SplitToolbarButton(
                            Mark.Touchpad, R.string.trackpad,
                            enabled = takeover && streaming && geometry.padAvailable,
                            active = padVisible,
                            onClick = ::toggleTouchpad,
                        )
                        SplitToolbarButton(
                            mark = if (audioEnabled) Mark.Audio else Mark.AudioMute,
                            label = if (audioEnabled) R.string.desktop_audio_mute else R.string.desktop_audio_enable,
                        ) { vm.engine.setDesktopAudio(!vm.engine.desktopAudioEnabled) }
                        SplitToolbarButton(Mark.Keyboard, R.string.keyboard, enabled = takeover, onClick = ::toggleRemoteKeyboard)
                        SplitToolbarButton(Mark.Expand, R.string.mode_fullscreen) { vm.changeLayout(DesktopLayout.Fullscreen) }
                        SplitToolbarButton(Mark.Close, R.string.desktop_disconnect) {
                            videoReference.value?.closeRemoteKeyboard()
                            softwareKeyboard?.hide()
                            focusManager.clearFocus()
                            vm.closeDesktop()
                            updatePip()
                        }
                    }
                    if (padVisible) TouchpadPanel(vm, geometry.padHeight.dp, bridgeActive, vm::hideTouchpad)
                }
                // In every layout, measure the composer before allocating space to notices or history.
                Column(Modifier.weight(1f).fillMaxWidth().background(KiteColors.Background)) {
                val chatBarsModifier = if (split && !panelCoversDesktop) {
                    Modifier.heightIn(max = geometry.maxChatBarsHeight.dp)
                } else Modifier
                Column(
                    Modifier.fillMaxWidth()
                        .then(chatBarsModifier)
                        .verticalScroll(rememberScrollState())
                        // Measure the content inside the scroll viewport, even when temporarily clipped.
                        .onSizeChanged { chatBarsHeight = with(density) { it.height.toDp() } },
                ) {
                    if (state == null || !state.initialized) LinearProgressIndicator(Modifier.fillMaxWidth(), color = KiteColors.Running)
                    state?.let { WorkspaceConnectionNotice(it, {diagnostics=true}, {vm.openMachineSettings()}, vm::disconnect) }
                    if (showStatus && state?.history?.failed == true && entries.isNotEmpty()) {
                        Row(
                            Modifier.fillMaxWidth().background(KiteColors.ErrorSurface).padding(start = 12.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(stringResource(R.string.history_sync_failed), Modifier.weight(1f), color = KiteColors.Error, fontSize = 12.sp)
                            TextButton(onClick = { vm.engine.command { vm.engine.core.retryHistory() } }) {
                                Text(stringResource(R.string.retry_sync))
                            }
                        }
                    }
                    ChatFindBar(
                        controller = findController,
                        hasOlder = hasOlderHistory,
                        loading = state?.history?.loading == true || olderRequestInFlight,
                        onContinue = {
                            val page = findController.beginContinue(timeline.version)
                            if (page != null) {
                                requestOlder(page)
                            }
                        },
                    )
                    ResourceWarning(
                        state?.hostResources?.takeIf { connected },
                        Modifier.align(Alignment.CenterHorizontally).padding(start = 12.dp, end = 12.dp, top = 4.dp),
                    ) {
                        state?.selectedHost?.let(vm::openResourceDetails)
                    }
                }
                val anchorCorrection: () -> ChatPlacement? = {
                    val primary = anchorTracker.primaryAnchor
                    val baseVersion = transcriptHolder.anchorBaseVersion
                    val layoutInfo = chatScroll.layoutInfo
                    val leading = transcriptHolder.leadingRows
                    val explicitPrependPlacement = if (primary == null || baseVersion == null) {
                        null
                    } else if (transcriptHolder.userScrollGeneration != transcriptHolder.anchorUserScrollGen) {
                        anchorTracker.clear()
                        transcriptHolder.anchorBaseVersion = null
                        null
                    } else {
                        val versionChanged = timeline.version != baseVersion
                        val newRowIndex = timeline.rowIndexOf(primary.key)
                        val oldVisible = layoutInfo.visibleItemsInfo.firstOrNull { it.key == primary.key }
                        val expectedIndex = newRowIndex?.let { leading + it }
                        val leadingChanged = leading != transcriptHolder.anchorCapturedLeadingRows
                        val shifted = expectedIndex == null ||
                            oldVisible == null ||
                            oldVisible.index != expectedIndex ||
                            itemTopPx(oldVisible.offset, layoutInfo.viewportStartOffset) != primary.yPx
                        val prependedConfirmed = versionChanged && (
                            transcriptHolder.lastPrependVersion == timeline.version ||
                                (oldVisible != null && newRowIndex != null &&
                                    newRowIndex != oldVisible.index - transcriptHolder.anchorCapturedLeadingRows)
                            )
                        when {
                            prependedConfirmed -> {
                                transcriptHolder.anchorBaseVersion = null
                                transcriptHolder.anchorCapturedLeadingRows = leading
                                anchorTracker.consumeCorrection(timeline::rowIndexOf, leading, layoutInfo)
                            }
                            leadingChanged && shifted -> {
                                transcriptHolder.anchorCapturedLeadingRows = leading
                                anchorCorrectionNeeded(
                                    anchor = primary,
                                    rowIndex = newRowIndex,
                                    leadingRows = leading,
                                    beforePaddingPx = layoutInfo.beforeContentPadding,
                                    visibleItems = layoutInfo.visibleItemsInfo.map {
                                        VisibleChatItem(it.index, it.key, it.offset, it.size)
                                    },
                                    viewportStartOffset = layoutInfo.viewportStartOffset,
                                    userMoved = false,
                                )
                            }
                            else -> null
                        }
                    }
                    // §5.8 F4: Continuous detached anchor preservation with surviving-neighbor fallback
                    // across above-fold reflows, row deletion, leading-row removal, tool merges, and resize (0 px drift).
                    explicitPrependPlacement ?: run {
                        val anchors = transcriptHolder.detachedAnchors
                        if (followTail ||
                            touchingHistory ||
                            currentDraggingHistory ||
                            transcriptHolder.programmaticScroll ||
                            anchors.isEmpty() ||
                            transcriptHolder.detachedAnchorContext != conversationContext
                        ) {
                            null
                        } else {
                            val surviving = resolveSurvivingAnchor(
                                anchors = anchors,
                                rowIndexOf = timeline::rowIndexOf,
                                leadingRows = leading,
                                beforePaddingPx = layoutInfo.beforeContentPadding,
                            ) ?: return@run null
                            val (anchor, _) = surviving
                            anchorCorrectionNeeded(
                                anchor = anchor,
                                rowIndex = timeline.rowIndexOf(anchor.key),
                                leadingRows = leading,
                                beforePaddingPx = layoutInfo.beforeContentPadding,
                                visibleItems = layoutInfo.visibleItemsInfo.map {
                                    VisibleChatItem(it.index, it.key, it.offset, it.size)
                                },
                                viewportStartOffset = layoutInfo.viewportStartOffset,
                                userMoved = false,
                            )
                        }
                    }
                }
                ChatViewport(
                    state = chatScroll,
                    context = conversationContext,
                    following = { followTail && !touchingHistory && !followMachine.activeUserGesture && !vm.inPip && !vm.pipTransition },
                    modifier = Modifier.weight(1f).fillMaxWidth(),
                    anchorCorrection = anchorCorrection,
                    itemKeyAt = { idx ->
                        val rowIdx = idx - transcriptHolder.leadingRows
                        timeline.rows.getOrNull(rowIdx)?.key
                    },
                    anchorEpoch = timelineVersion to leadingChatRows,
                ) {
                if (showInitialization) Box(Modifier.fillMaxSize(),contentAlignment=Alignment.Center) {
                    val details = state?.failure?.takeIf { it.kind == FailureKind.AGENT_START }?.details
                        ?: state?.composer?.details
                    SessionInitializationMessage(
                        modifier = Modifier.verticalScroll(rememberScrollState()),
                        failed = initializationFailed,
                        draftAvailable = editDraft,
                        details = details,
                        retryEnabled = !vm.sessionBusy,
                        onRetry = {
                            if (currentSession != null && (agent == null || state?.failure?.kind == FailureKind.AGENT_START)) {
                                vm.resumeSession(currentSession.id)
                            } else if (agent != null) {
                                vm.engine.command { vm.engine.core.reloadComposer() }
                            } else {
                                newSession = true
                            }
                        },
                    )
                }
                else {
                val chatHistoryLabel = stringResource(R.string.chat_history_label)
                val trailingStreamingEntry = if (streamingEntryKey != null) {
                    (entries.lastOrNull() as? ChatEntry.Message)?.takeIf { it.key == streamingEntryKey }
                } else {
                    null
                }
                if (trailingStreamingEntry != null) {
                    val prevKey = transcriptHolder.activeStreamingEntryKey
                    if (prevKey != null && prevKey != trailingStreamingEntry.key) {
                        val carried = carryOverStreamingCoordinatorOnIdSwap(
                            previousCoordinator = transcriptHolder.activeStreamingCoordinator,
                            previousBlocks = transcriptHolder.activeStreamingBlocks,
                            nextMessageKey = conversationContext to trailingStreamingEntry.key,
                            nextBlocks = trailingStreamingEntry.message.blocks,
                        )
                        if (carried != null) {
                            transcriptHolder.carriedOverCoordinators[trailingStreamingEntry.key] = carried
                            transcriptHolder.seenMessageIds.add(trailingStreamingEntry.message.id)
                            transcriptHolder.activeStreamingCoordinator = carried
                        }
                    }
                    transcriptHolder.activeStreamingEntryKey = trailingStreamingEntry.key
                    transcriptHolder.activeStreamingBlocks = trailingStreamingEntry.message.blocks
                } else {
                    transcriptHolder.activeStreamingEntryKey = null
                    transcriptHolder.activeStreamingBlocks = emptyList()
                    transcriptHolder.activeStreamingCoordinator = null
                    transcriptHolder.carriedOverCoordinators.clear()
                }
                val interiorGapRow = if (state?.history?.interiorGapFailed == true) {
                    interiorGapRowIndex(
                        messages = timeline.messages,
                        entries = entries,
                        gapItemIndex = state.history.interiorGapIndex?.toInt() ?: timeline.messages.size,
                    )
                } else {
                    null
                }
                CompositionLocalProvider(
                    LocalConversationContext provides conversationContext,
                    LocalStreamingViewportBounds provides chatViewportBounds,
                ) {
                LazyColumn(
                    Modifier
                        .fillMaxSize()
                        .onGloballyPositioned { coords ->
                            val b = coords.boundsInWindow()
                            if (chatViewportBounds != b) chatViewportBounds = b
                        }
                        .chatLayoutMetrics(layoutMetricsCallback)
                        .onPreviewKeyEvent { keyEvent ->
                            if (keyEvent.type == KeyEventType.KeyDown) {
                                when (keyEvent.key) {
                                    Key.DirectionUp, Key.PageUp, Key.MoveHome -> {
                                        followMachine.onUpwardUserInput(
                                            deltaTowardOlderDp = 1f,
                                            isDiscrete = true,
                                            measurement = measureCurrentTail(),
                                            density = inputDensity.density,
                                        )
                                        followTail = false
                                        transcriptHolder.detachedAnchors = emptyList()
                                        transcriptHolder.detachedAnchorContext = ""
                                        onUserScrolled()
                                        scheduleDiscreteInputEnd()
                                    }
                                    Key.DirectionDown, Key.PageDown, Key.MoveEnd -> {
                                        // Record downward keyboard intent only; arm eligibility ONLY after
                                        // genuine post-movement downward scroll progress in onPostScroll (§5.8 Blocker 2).
                                        followMachine.onDownwardUserInput(
                                            deltaTowardLatestDp = 1f,
                                            measurement = null,
                                            density = inputDensity.density,
                                            isDiscrete = true,
                                            armEligibilityFromMeasurement = false,
                                        )
                                        transcriptHolder.detachedAnchors = emptyList()
                                        transcriptHolder.detachedAnchorContext = ""
                                        onUserScrolled()
                                        scheduleDiscreteInputEnd()
                                    }
                                }
                            }
                            false
                        }
                        .nestedScroll(historyScroll)
                        .semantics { contentDescription = chatHistoryLabel }
                        .pointerInput(conversationContext) {
                            awaitEachGesture {
                                awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                                transcriptHolder.requestedOlderInGesture = false
                                touchingHistory = true
                                try {
                                    do { val event = awaitPointerEvent(PointerEventPass.Initial) } while (event.changes.any { it.pressed })
                                } finally {
                                    touchingHistory = false
                                }
                            }
                        },
                    state = chatScroll,
                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 10.dp),
                    verticalArrangement = Arrangement.spacedBy(CHAT_ROW_SPACING_DP.dp),
                ) {
                    if (hasAgentStartFailure) item {
                        Surface(color = KiteColors.ErrorSurface, shape = RoundedCornerShape(16.dp)) {
                            Column(Modifier.padding(16.dp)) {
                                Text(stringResource(R.string.agent_start_failed), color = KiteColors.Error)
                                Text(state?.failure?.details.orEmpty(), fontFamily = FontFamily.Monospace, fontSize = 12.sp)
                                currentSession?.let { session -> TextButton(onClick = { vm.resumeSession(session.id) }, enabled = !vm.sessionBusy) { Text(stringResource(R.string.retry)) } }
                                TextButton(onClick = { vm.engine.command { vm.engine.core.clearFailure() } }) { Text(stringResource(R.string.dismiss)) }
                            }
                        }
                    }

                    if (showEmptyWelcome) item {
                        Column(Modifier.fillMaxWidth().padding(top = 48.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                            ProductIcon(Mark.Monitor, Muted, Modifier.size(36.dp))
                            Text(stringResource(if (state?.connection == ConnectionStatus.CONNECTED) R.string.no_active_sessions else R.string.workspace_welcome), color = Muted, modifier = Modifier.padding(16.dp))
                            if (state?.connection == ConnectionStatus.CONNECTED) {
                                val preparing = state.connectionStep == ConnectionStep.AGENT && state.failure == null
                                Button(onClick = { showNewSession() }, enabled = !preparing && !vm.creatingAgent && !vm.sessionBusy, colors = newSessionButtonColors()) { Text(stringResource(if (preparing) R.string.connection_agent else R.string.new_session)) }
                                TextButton(onClick = vm::openDesktop) { Text(stringResource(R.string.open_desktop)) }
                            } else Button(onClick = { vm.openMachineSettings() }) { Text(stringResource(R.string.open_host_settings)) }
                        }
                    }
                    if (hasOlderHistory) item(key = "history:older") {
                        val olderBusy = olderRequestInFlight || state?.history?.loading == true
                        Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                            TextButton(
                                onClick = { requestOlder(null) },
                                enabled = !olderBusy && state?.connection == ConnectionStatus.CONNECTED,
                            ) {
                                Text(stringResource(if (olderBusy) R.string.history_syncing else R.string.load_older_history))
                            }
                        }
                    }
                    val hasRecentComputerTool = timeline.messages.takeLast(12).any { it.tool?.computer == true }
                    val latestAssistantId = timeline.messages.lastOrNull { it.role == ItemRole.ASSISTANT }?.id
                    val waitingOnUser = state?.approval != null || state?.question != null || agent?.status == "blocked" || !responseInProgress
                    val desktopReadyForAction = state?.connection == ConnectionStatus.CONNECTED
                    items(entries, key = { it.key },contentType={if(it is ChatEntry.Work)"work" else "item"}) { entry ->
                        val rowIdx = timeline.rowIndexOf(entry.key)
                        val showGapBefore = interiorGapRow != null && rowIdx != null && rowIdx == interiorGapRow
                        val messageId = (entry as? ChatEntry.Message)?.message?.id
                        val rowStreaming = entry.key == streamingEntryKey
                        val startFromZero = remember(conversationContext, entry.key) {
                            if (messageId == null || !transcriptHolder.seededInitialMessages) {
                                false
                            } else {
                                val isNewMessage = transcriptHolder.seenMessageIds.add(messageId)
                                isNewMessage && rowStreaming
                            }
                        }
                        val showTakeoverChip = shouldShowAssistantDesktopChip(
                            isLatestAssistant = messageId != null && messageId == latestAssistantId,
                            hasRecentComputerTool = hasRecentComputerTool,
                            waitingOnUser = waitingOnUser,
                            desktopEnabled = desktopReadyForAction,
                        )
                        val carriedCoordinator = if (rowStreaming) transcriptHolder.carriedOverCoordinators[entry.key] else null
                        Column(Modifier.fillMaxWidth()) {
                            if (showGapBefore) {
                                InteriorGapRetryDivider(
                                    loading = state?.history?.loading == true,
                                    enabled = state?.connection == ConnectionStatus.CONNECTED,
                                    onRetry = { vm.engine.command { vm.engine.core.retryHistory() } },
                                    modifier = Modifier.padding(bottom = CHAT_ROW_SPACING_DP.dp),
                                )
                            }
                            ChatEntryContent(
                                entry = entry,
                                streaming = rowStreaming,
                                startStreamingFromZero = startFromZero,
                                inspect = ::pauseHistory,
                                desktop = vm::takeOverDesktop,
                                desktopEnabled = desktopReadyForAction,
                                showTakeoverChip = showTakeoverChip,
                                loadToolText = { id -> vm.engine.toolText(conversationContext, id) },
                                turnIntent = state?.turnIntent,
                                streamingCoordinatorOverride = carriedCoordinator,
                                onStreamingCoordinatorReady = if (rowStreaming) {
                                    { coord -> transcriptHolder.activeStreamingCoordinator = coord }
                                } else {
                                    null
                                },
                            ) { files, markdown ->
                                MessageAttachments(vm, files, updatePip, ::pauseHistory, inlineMarkdown = markdown, streaming = rowStreaming)
                            }
                        }
                    }
                    if (interiorGapRow != null && interiorGapRow >= entries.size) {
                        item(key = "history:interior-gap-tail") {
                            InteriorGapRetryDivider(
                                loading = state?.history?.loading == true,
                                enabled = state?.connection == ConnectionStatus.CONNECTED,
                                onRetry = { vm.engine.command { vm.engine.core.retryHistory() } },
                            )
                        }
                    }
                    state?.approval?.takeIf { !selectionCleared }?.let { approval -> item { ApprovalCard(approval, state.agentPause == AgentPauseStatus.RUNNING) { state.selectedAgent?.let { id -> vm.respond(id, approval.id, it) } } } }
                    state?.question?.takeIf { !selectionCleared }?.let { question -> item(key = "question:${question.id}") { ModelQuestionCard(vm, question, state.connection == ConnectionStatus.CONNECTED && state.agentPause == AgentPauseStatus.RUNNING) } }
                    if (!selectionCleared && state?.connection == ConnectionStatus.CONNECTED &&
                        showResponseFeedback(presentationPhase, state.composer.failureItemId, timeline.messages)
                    ) {
                        item(key = "response-feedback") {
                            ResponseFeedback(
                                phase = presentationPhase,
                                sending = vm.sending,
                                waitingForApproval = state.question == null && state.approval != null,
                                waitingForParent = currentSession?.delegatedChild == true,
                                details = state.composer.details,
                                activeTool = state.activeTool,
                                turnIntent = state.turnIntent,
                            )
                        }
                    }
                    if (agent?.status == "blocked" && state?.approval == null && state?.question == null && !responseInProgress) item {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            if (providerInfo?.terminal == true) {
                                TextButton(onClick = { terminal = true }) { Text(stringResource(R.string.agent_waiting_open_terminal), color = KiteColors.Warning) }
                            }
                            if (shouldShowBlockedGuiTakeoverChip(agent.status, state?.approval != null, state?.question != null, responseInProgress, desktopReadyForAction)) {
                                DesktopTakeoverChip(onClick = vm::takeOverDesktop)
                            }
                        }
                    }
                    item(key = "conversation-tail") { Spacer(Modifier.height(CHAT_TAIL_SPACER_DP.dp)) }
                }
                }
                if(entries.isEmpty()&&currentSession!=null&&state?.selectedSession!=null&&state.question==null&&state.approval==null&&(state.history.loading||state.history.failed||state.history.waiting)){
                    Column(Modifier.align(Alignment.Center).padding(24.dp),horizontalAlignment=Alignment.CenterHorizontally,verticalArrangement=Arrangement.spacedBy(12.dp)){
                        if(state.history.loading)CircularProgressIndicator(Modifier.size(20.dp),strokeWidth=2.dp,color=KiteColors.Running)
                        Text(stringResource(when{state.history.failed->R.string.history_sync_failed;state.history.waiting->if(state.composer.ready)R.string.new_session_ready else R.string.composer_starting;else->R.string.history_syncing}),color=if(state.history.failed) KiteColors.Error else Muted,fontSize=13.sp)
                        if(state.history.failed)TextButton(onClick={vm.engine.command{vm.engine.core.retryHistory()}}){Text(stringResource(R.string.retry))}
                    }
                }
                if(!followTail&&latestVisible&&entries.isNotEmpty())LatestMessageButton(::jumpToLatest,Modifier.align(Alignment.BottomCenter).padding(bottom = 12.dp))
                if (perfHudEnabled) {
                    ChatPerformanceHud(
                        enabled = true,
                        stats = perfStats,
                        rowCount = entries.size,
                        modifier = Modifier
                            .align(Alignment.TopEnd)
                            .padding(8.dp),
                    )
                }
                }
                }
                }
                Column(Modifier.fillMaxWidth().onSizeChanged{footerHeight=with(density){it.height.toDp()}}){
                val composeReason = when {
                    state?.connection != ConnectionStatus.CONNECTED -> R.string.composer_no_connection
                    currentSessionArchived -> R.string.session_archived_hint
                    agent == null -> if (currentSession == null) R.string.composer_no_agent else null
                    providerInfo == null -> R.string.harness_unavailable
                    agent.launchPending -> R.string.composer_starting
                    providerInfo?.managedChat == true && !state.composer.ready -> if(state.composer.loading)R.string.composer_starting else R.string.composer_backend_unavailable
                    state.agentPause == AgentPauseStatus.PAUSED -> R.string.composer_paused
                    agent.status == "blocked" && state.question == null && !responseInProgress ->
                        if (currentSession?.delegatedChild == true) R.string.response_waiting_parent else R.string.composer_blocked_hint
                    state.agentPause != AgentPauseStatus.RUNNING -> R.string.composer_checking
                    else -> null
                }
                val resumingCurrent = currentSession != null && vm.isOpeningSession(state?.selectedHost, currentSession.id)
                Column(Modifier.fillMaxWidth().weight(1f, fill = false).verticalScroll(rememberScrollState())) {
                    if (!initializingSession && !showInitialization && currentSession != null && (currentSessionArchived || agent == null)) {
                        Row(Modifier.fillMaxWidth().background(Paper).padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                            Text(stringResource(if (availableProviders.none { it.id == currentSession.provider }) R.string.harness_unavailable else if (currentSessionArchived) R.string.session_archived_hint else if (currentSession.provider == "claude" && !currentSession.recorded) R.string.claude_not_connected else R.string.session_recorded), fontSize = 12.sp, color = Muted, modifier = Modifier.weight(1f))
                            if (availableProviders.any { it.id == currentSession.provider }) TextButton(onClick = { vm.resumeSession(currentSession.id, state?.selectedHost) }, enabled = state?.connection == ConnectionStatus.CONNECTED && !vm.sessionBusy && !resumingCurrent && !currentSessionArchiving) {
                                if (resumingCurrent) CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 1.5.dp, color = KiteColors.Running) else Text(stringResource(if (currentSessionArchived) R.string.restore_and_continue else if (currentSession.provider == "claude" && !currentSession.recorded) R.string.connect_claude else R.string.continue_session))
                            }
                        }
                    }
                    if (initializingSession && !showInitialization) SessionInitializationMessage(Modifier.align(Alignment.CenterHorizontally), draftAvailable = editDraft)
                    val composeHint = composeReason ?: state?.question?.takeIf { !selectionCleared }?.let { R.string.question_continue_hint }
                    if (!initializingSession && !showInitialization && composeHint != null && !currentSessionArchived) Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text(stringResource(composeHint), color = Muted, fontSize = 12.sp, modifier = Modifier.weight(1f))
                        if (!selectionCleared && state?.question != null) TextButton(onClick = { answerRequest = state.question?.id }) { Text(stringResource(R.string.go_answer)) }
                        else if(composeReason==R.string.composer_backend_unavailable)TextButton(onClick={vm.engine.command{vm.engine.core.reloadComposer()}}){Text(stringResource(R.string.retry))}
                    }
                    AttachmentDrafts(vm, if (selectionCleared) emptyList() else state?.composer?.uploads.orEmpty(), onExternalActivityChanged = updatePip, inspect = ::pauseHistory)
                }
                Row(Modifier.widthIn(max=680.dp).fillMaxWidth().align(Alignment.CenterHorizontally).padding(horizontal=10.dp,vertical=6.dp).padding(bottom=6.dp), verticalAlignment = Alignment.Bottom) {
                    val hasSkills = providerInfo?.skills == true
                    val hasAttachments = providerInfo?.attachments == true
                    if (hasSkills || hasAttachments) Box {
                        var plus by remember { mutableStateOf(false) }
                        val directSkillOnly = hasSkills && !hasAttachments
                        IconButton(
                            onClick = {
                                if (directSkillOnly) openSkillSheet() else plus = true
                            },
                            enabled = !initializingSession && (!directSkillOnly || (state?.composer?.ready == true && !vm.sending)),
                            modifier = Modifier.semantics { contentDescription = addDescription },
                        ) { ProductIcon(Mark.Plus) }
                        if (!directSkillOnly) DropdownMenu(plus, { plus = false }) {
                            if (hasSkills) DropdownMenuItem(
                                text = { Text(stringResource(R.string.skills_menu_action)) },
                                leadingIcon = { ProductIcon(Mark.Skill) },
                                enabled = state?.composer?.ready == true && !vm.sending,
                                onClick = {
                                    plus = false
                                    openSkillSheet()
                                },
                            )
                            if (hasAttachments) buildList {
                                val modalities = state?.composer?.models?.find { it.model == state.composer.model }?.modalities.orEmpty()
                                if ("image" in modalities) add(R.string.attach_image to "image/*")
                                add(R.string.attach_file to "*/*")
                                if ("audio" in modalities) add(R.string.attach_audio to "audio/*")
                            }.forEach { (label, type) ->
                                DropdownMenuItem(text = { Text(stringResource(label)) }, leadingIcon = { ProductIcon(when (label) { R.string.attach_image -> Mark.Image; R.string.attach_audio -> Mark.Audio; else -> Mark.File }) }, onClick = { plus = false; pickAttachments(arrayOf(type)) }, enabled = state?.composer?.ready == true && !vm.sending && !vm.copyingAttachments && state.composer.uploads.size < 5)
                            }
                        }
                    }
                    val modelSettingsLabel = stringResource(R.string.model_and_effort_settings)
                    if (providerInfo?.models == true) IconButton(onClick={modelSettings=true;vm.refreshUsage()},enabled=!initializingSession&&providerInfo?.models==true,modifier=Modifier.size(48.dp).semantics{contentDescription=modelSettingsLabel}){ProductIcon(Mark.Sliders,modifier=Modifier.size(19.dp))}
                    ChatDraftField(
                        value = draftFieldValue,
                        onValueChange = ::updateDraftField,
                        modifier = Modifier.weight(1f),
                        onFocus = { vm.hideTouchpad(); videoReference.value?.closeRemoteKeyboard(false); vm.releaseModifiers() },
                        enabled = editDraft,
                        selectedSkills = skillDraft?.selected.orEmpty(),
                        skillsEnabled = skillsInteractive,
                        onRemoveSkill = { skill -> agent?.id?.let { vm.selectSkill(it, skill.path, false) } },
                        onPreviewKey = { event ->
                            handleComposerSkillHardwareKey(
                                event = event,
                                fieldValue = draftFieldValue,
                                canUseSkills = canUseSkills,
                                selectedSkills = skillDraft?.selected.orEmpty(),
                                skillsEnabled = skillsInteractive,
                                onOpenSheet = ::openSkillSheet,
                                onRemoveSkill = { skill -> agent?.id?.let { vm.selectSkill(it, skill.path, false) } },
                            )
                        },
                        focusRequester = draftFocusRequester,
                    )
                    ComposerActionButton(
                        working = vm.sessionStartup == SessionStartupPhase.READY && if (providerInfo?.managedChat == true) state?.responsePhase in listOf(ResponsePhase.SENDING, ResponsePhase.THINKING, ResponsePhase.TOOL, ResponsePhase.RESPONDING, ResponsePhase.WAITING) else agent?.status in listOf("working", "blocked"),
                        hasInput = !vm.creatingAgent && (vm.draft.isNotBlank() || !state?.composer?.uploads.isNullOrEmpty() || !state?.composer?.skills?.selected.isNullOrEmpty()),
                        canSend = !vm.submissionLocked && agent != null && !vm.sending && !vm.answeringQuestion && !vm.skillBusy && !vm.copyingAttachments && !vm.interrupting && state?.composer?.uploads?.all { it.ready } != false && composeReason == null,
                        canInterrupt = !vm.submissionLocked && agent != null && state?.agentPause == AgentPauseStatus.RUNNING && (providerInfo?.managedChat == true || providerInfo?.terminal == true),
                        sending = vm.sending,
                        interrupting = vm.interrupting,
                        onSend = {
                            skillSheetState = reduceSkillPickerSheet(skillSheetState, SkillPickerAction.Dismiss)
                            agent?.id?.let(vm::sendPrompt)
                        },
                        onInterrupt = { agent?.id?.let(vm::interruptAgent) },
                    )
                }
                }
                }
                },
                secondaryContent = { paneModifier ->
                    if (destination == ChatPanel.Tasks && tasks != null) {
                        key(state?.selectedHost, currentSession.id) {
                            AssociatedTaskPanel(
                                tasks, currentSession.provider, orchestrationSplitMode,
                                onClose = { setPanelOpen(false) },
                                inspect = ::inspectTask,
                                modifier = paneModifier,
                                workflowSummary = currentSession.workflowSummary,
                            )
                        }
                    } else if (codexSwarm != null && currentSession != null) {
                        key(state?.selectedHost, currentSession.id) {
                            CodexSwarmPanel(
                                swarm = codexSwarm,
                                title = sessionTitle(currentSession),
                                splitMode = orchestrationSplitMode,
                                onClose = { setPanelOpen(false) },
                                onInspect = ::inspectTask,
                                modifier = paneModifier,
                            )
                        }
                    } else if (isAntigravitySession) AntigravitySwarmPanel(
                        snapshot = vm.swarmSnapshot,
                        connected = state?.connection == ConnectionStatus.CONNECTED,
                        loading = vm.swarmLoading,
                        loadingEarlier = vm.swarmLoadingEarlier,
                        error = vm.swarmError,
                        splitMode = orchestrationSplitMode,
                        onClose = { setPanelOpen(false) },
                        onRefresh = {
                            val hostId = state?.selectedHost
                            val sessionId = currentSession?.id
                            if (hostId != null && sessionId != null) {
                                scope.launch { vm.pollSwarm(hostId, sessionId, forceFull = true) }
                            }
                        },
                        onLoadEarlier = {
                            val hostId = state?.selectedHost
                            val sessionId = currentSession?.id
                            if (hostId != null && sessionId != null) {
                                vm.loadEarlierSwarmMessages(hostId, sessionId)
                            }
                        },
                        onInspectMember = { member -> inspectedSwarmMember = member },
                        modifier = paneModifier,
                    )
                },
            )
            if (state != null && desktopSurfaceVisible(vm.showDesktop, state.connection)) {
                val floatingWidth = (availableWidth * .59f).coerceIn(160.dp, 250.dp)
                val floatingHeight = floatingWidth / aspect + 38.dp
                val fx = (availableWidth - floatingWidth - 12.dp).coerceAtLeast(0.dp) * vm.floatingX
                val fy = safeTop + 64.dp + (availableHeight - floatingHeight - safeTop - 154.dp).coerceAtLeast(0.dp) * vm.floatingY
                // Preserve the video surface while keeping it out of the orchestration panel.
                val docked = vm.layout == DesktopLayout.Docked || vm.settingsVisible || panelCoversDesktop
                val frameX: Dp
                val frameY: Dp
                val frameW: Dp
                val frameH: Dp
                when {
                    vm.inPip -> { frameX = 0.dp; frameY = 0.dp; frameW = availableWidth; frameH = availableHeight }
                    // A short IME viewport may not fit the preview. Keep the same input route
                    // and Surface alive so the remote keyboard can finish its current edit.
                    docked || (split && splitHeight == 0.dp) -> { frameX = (-2).dp; frameY = (-2).dp; frameW = 1.dp; frameH = 1.dp }
                    vm.layout == DesktopLayout.Fullscreen -> { frameX = 0.dp; frameY = 0.dp; frameW = desktopWidth; frameH = (availableHeight-with(density){WindowInsets.ime.getBottom(this).toDp()}).coerceAtLeast(80.dp) }
                    split -> {
                        frameX = 0.dp
                        frameY = safeTop + if (geometry.showHeader) 48.dp else 0.dp
                        frameW = availableWidth
                        frameH = splitHeight
                    }
                    else -> { frameX = fx; frameY = fy + 12.dp; frameW = floatingWidth; frameH = floatingHeight - 38.dp }
                }
                if (vm.layout == DesktopLayout.Floating && !vm.inPip && !docked) {
                    Box(Modifier.absoluteOffset(fx, fy).width(floatingWidth).height(floatingHeight).background(Paper, RoundedCornerShape(14.dp)).border(1.dp, KiteColors.Line, RoundedCornerShape(14.dp)))
                }
                SideEffect{
                    videoArea=if(docked||hideChrome)androidx.compose.ui.geometry.Rect.Zero else with(density){androidx.compose.ui.geometry.Rect(frameX.toPx(),frameY.toPx(),(frameX+frameW).toPx(),(frameY+frameH).toPx())}
                    if(vm.layout==DesktopLayout.Fullscreen){
                        chromeBounds["rail"]=with(density){androidx.compose.ui.geometry.Rect(desktopWidth.toPx(),0f,availableWidth.toPx(),availableHeight.toPx())}
                        if(!imeVisible)chromeBounds.remove("toolbar")
                    }else{chromeBounds.remove("top");chromeBounds.remove("rail");chromeBounds.remove("toolbar")}
                }
                Box(Modifier.absoluteOffset(frameX, frameY).size(frameW, frameH).clipToBounds().background(Paper)) {
                    AndroidView(factory = { VideoSurface(it, vm::videoReady, vm::videoGone).also { surface ->
                        videoReference.value=surface
                        val weak=WeakReference(surface)
                        vm.flushRemoteText={weak.get()?.flushRemoteText()}
                    } }, onRelease = { surface ->
                        // SurfaceHolder may recreate its renderer while this same view
                        // stays composed. Toolbar actions belong to the view's lifetime.
                        surface.closeRemoteKeyboard(hide = surface.remoteKeyboardActive)
                        if (videoReference.value === surface) {
                            videoReference.value = null
                            vm.flushRemoteText = null
                        }
                    }, update = { surface ->
                        surface.takeover = takeover && !docked
                        surface.audioEnabled=vm.engine.desktopAudioEnabled
                        surface.fullscreenInput = vm.layout == DesktopLayout.Fullscreen
                        surface.trackpad = false
                        surface.externalMouseButtons = vm.heldMouseButtons
                        surface.onPaste = if(vm.engine.clipboardSyncEnabled) vm::pasteSynchronized else null
                        surface.onTextFailure={warning=sendTextFailure}
                        surface.editorModifiers=(if(vm.ctrlHeld)2 else 0) or (if(vm.metaHeld)8 else 0)
                        surface.panMode = vm.panMode
                        surface.gesturesEnabled = !hideChrome && !docked && !drawerActive
                        surface.pip = hideChrome
                        surface.setSourceSize(state.desktop.sourceWidth.toInt(), state.desktop.sourceHeight.toInt())
                        surface.onZoomChanged = { vm.zoom = it }
                        surface.zoom = vm.zoom
                    }, modifier = Modifier.fillMaxSize().onGloballyPositioned { p ->
                        val b = p.boundsInWindow(); vm.videoBounds = Rect(b.left.roundToInt(), b.top.roundToInt(), b.right.roundToInt(), b.bottom.roundToInt())
                    })
                    val overlay = desktopRecoveryOverlay(state.connection, state.desktop.status, docked)
                    if (overlay != DesktopRecoveryOverlay.NONE) {
                        Column(
                            Modifier.align(Alignment.Center).padding(horizontal = 20.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            when (overlay) {
                                DesktopRecoveryOverlay.RECONNECTING -> {
                                    CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp, color = KiteColors.Running)
                                    Text(stringResource(R.string.desktop_reconnecting), color = Muted, fontSize = 13.sp)
                                }
                                DesktopRecoveryOverlay.CONNECTING, DesktopRecoveryOverlay.STOPPING -> {
                                    Text(stringResource(desktopStatusLabel(state.desktop.status)), color = Muted, fontSize = 13.sp)
                                    CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp, color = KiteColors.Running)
                                }
                                DesktopRecoveryOverlay.FAILED, DesktopRecoveryOverlay.DISCONNECTED -> {
                                    Text(stringResource(desktopStatusLabel(state.desktop.status)), color = Muted, fontSize = 13.sp)
                                    TextButton(onClick = { if (state.connection == ConnectionStatus.CONNECTED) vm.retryDesktop() else vm.openMachineSettings() }) {
                                        Text(stringResource(if (state.connection == ConnectionStatus.CONNECTED) R.string.retry else R.string.open_host_settings))
                                    }
                                }
                                DesktopRecoveryOverlay.NONE -> Unit
                            }
                        }
                    }
                }
                if (!hideChrome && !vm.settingsVisible && !panelCoversDesktop) when (vm.layout) {
                    DesktopLayout.Floating -> {
                        Row(Modifier.absoluteOffset(fx, fy).width(floatingWidth).height(24.dp).background(KiteColors.Raised, RoundedCornerShape(topStart = 14.dp, topEnd = 14.dp)).pointerInput(availableWidth, availableHeight) {
                            detectDragGestures(onDragEnd = updatePip) { change, amount ->
                                change.consume()
                                val rangeX = with(density) { (availableWidth - floatingWidth - 12.dp).toPx() }.coerceAtLeast(1f)
                                val rangeY = with(density) { (availableHeight - floatingHeight - 154.dp).toPx() }.coerceAtLeast(1f)
                                vm.floatingX = (vm.floatingX + amount.x / rangeX).coerceIn(0f, 1f)
                                vm.floatingY = (vm.floatingY + amount.y / rangeY).coerceIn(0f, 1f)
                            }
                        }, verticalAlignment = Alignment.CenterVertically) {
                            Text(
                                stringResource(
                                    when {
                                        state.connection == ConnectionStatus.RECONNECTING -> R.string.connection_reconnecting
                                        state.desktop.status == DesktopStatus.STREAMING -> R.string.desktop_live
                                        else -> R.string.desktop_connecting
                                    },
                                ),
                                color = KiteColors.Accent,
                                fontSize = 11.sp,
                                modifier = Modifier.padding(start = 10.dp).weight(1f),
                            )
                            ProductIcon(Mark.Eye, Color.White, Modifier.size(16.dp).padding(end = 2.dp))
                        }
                        Row(Modifier.absoluteOffset(fx, fy + floatingHeight - 26.dp).width(floatingWidth).height(26.dp), horizontalArrangement = Arrangement.End) {
                            MiniAction(
                                if (vm.engine.desktopAudioEnabled) Mark.Audio else Mark.AudioMute,
                                if (vm.engine.desktopAudioEnabled) R.string.desktop_audio_mute else R.string.desktop_audio_enable,
                            ) { vm.engine.setDesktopAudio(!vm.engine.desktopAudioEnabled) }
                            MiniAction(Mark.Dock, R.string.mode_docked) { vm.changeLayout(DesktopLayout.Docked) }
                            MiniAction(Mark.Split, R.string.mode_split) { vm.changeLayout(DesktopLayout.Split) }
                            MiniAction(Mark.Expand, R.string.mode_fullscreen) { vm.changeLayout(DesktopLayout.Fullscreen) }
                            MiniAction(Mark.Close, R.string.close_desktop) { vm.closeDesktop() }
                        }
                    }
                    DesktopLayout.Docked -> Box(Modifier.align(Alignment.CenterEnd).size(48.dp).clickable { vm.changeLayout(DesktopLayout.Floating) }.semantics { contentDescription = restoreDesktop }, contentAlignment = Alignment.Center) { Box(Modifier.size(32.dp).background(Paper,RoundedCornerShape(16.dp)),contentAlignment=Alignment.Center){ProductIcon(Mark.Monitor,modifier=Modifier.size(18.dp))} }
                    DesktopLayout.Split -> Unit
                    DesktopLayout.Fullscreen -> {
                        val liveSummary = state.activeTool?.takeIf { !it.hidden }?.let { formatToolLiveTitle(it) }?.takeIf { it.isNotBlank() }
                            ?: state.turnIntent?.trim()?.takeIf { it.isNotEmpty() }
                        val capsuleState = capsuleAgentState(
                            agentStatus = agent?.status,
                            responsePhase = presentationPhase,
                            agentPause = state.agentPause,
                            hasApproval = state.approval != null,
                            hasQuestion = state.question != null,
                        )
                        AgentContextCapsule(
                            agentTitle = currentSession?.let { sessionTitle(it) } ?: agent?.let { agentTitle(it) } ?: stringResource(R.string.desktop_title),
                            activitySummary = liveSummary,
                            capsuleState = capsuleState,
                            canPause = agent?.canPause == true,
                            paused = state.agentPause == AgentPauseStatus.PAUSED,
                            canHandoff = state.connection == ConnectionStatus.CONNECTED && (agent != null || currentSession != null),
                            handoffBusy = vm.handoffInProgress,
                            onReturnToChat = vm::returnToChat,
                            onTogglePause = { agent?.id?.let(vm::pauseAgent) },
                            onHandoffToAgent = {
                                videoReference.value?.closeRemoteKeyboard()
                                softwareKeyboard?.hide()
                                focusManager.clearFocus()
                                vm.handoffDesktopToAgent()
                            },
                            modifier = Modifier
                                .align(Alignment.TopStart)
                                .padding(start = 10.dp, top = safeTop + 8.dp, end = 10.dp)
                                .widthIn(max = (desktopWidth - 20.dp).coerceAtLeast(160.dp))
                                .onGloballyPositioned { chromeBounds["top"] = it.boundsInWindow() },
                        )
                        FullscreenRail(vm,(availableHeight-safeTop-safeBottom).coerceAtLeast(48.dp),::toggleRemoteKeyboard,vm::returnToChat,{vm.rotateDesktop(landscape)},{gestureHelp=true},enterPip,Modifier.align(Alignment.TopEnd).padding(top=safeTop))
                    }
                    else -> Unit
                }
                if(takeover&&!hideChrome&&!vm.settingsVisible&&vm.layout==DesktopLayout.Fullscreen&&imeVisible){
                    RemoteKeyStrip(vm,Modifier.align(Alignment.BottomStart).imePadding().onGloballyPositioned{chromeBounds["toolbar"]=it.boundsInWindow()})
                }
                if(vm.layout==DesktopLayout.Fullscreen&&takeover&&!hideChrome&&!docked&&!drawerActive)VirtualMouse(vm,videoReference.value,desktopWidth,availableHeight,safeTop,safeBottom,bridgeActive){mouseBounds=it}

            }
            if (vm.settingsVisible && !hideChrome) Surface(Modifier.fillMaxSize(), color = KiteColors.Surface) {
                HostSetupScreen(vm) { vm.settingsVisible = false }
            }
        }
    }
    BackHandler(enabled = drawerActive) { scope.launch { drawer.close() } }
    if (!hideChrome && !vm.settingsVisible && skillSheetState.open && agent != null && skillDraft != null) {
        SkillPickerSheet(
            draft = skillDraft,
            state = skillSheetState,
            enabled = skillsInteractive,
            onQueryChange = { q -> skillSheetState = reduceSkillPickerSheet(skillSheetState, SkillPickerAction.QueryChanged(q)) },
            onClearQuery = { skillSheetState = reduceSkillPickerSheet(skillSheetState, SkillPickerAction.ClearQuery) },
            onSearchFocusChange = { focused -> skillSheetState = reduceSkillPickerSheet(skillSheetState, SkillPickerAction.SearchFocusChanged(focused)) },
            onToggleSkill = ::toggleSkillFromSheet,
            onRefresh = { vm.refreshSkills(agent.id) },
            onDismiss = { skillSheetState = reduceSkillPickerSheet(skillSheetState, SkillPickerAction.Dismiss) },
        )
    }
    if (!hideChrome && !vm.settingsVisible) {
        ChatTurnSheet(
            controller = findController,
            onJump = { key ->
                findController.noteManualNavigation()
                jumpToRow(key)
            },
            currentTurnKey = currentTurnKey,
        )
    }
    if (!hideChrome && !vm.settingsVisible) state?.pendingHostKey?.let { p -> AlertDialog(onDismissRequest = vm::disconnect,
        title = { Text(stringResource(R.string.host_key_title)) }, text = { Column { Text(p.address); Text(p.fingerprint, fontFamily = FontFamily.Monospace); Text(stringResource(R.string.host_key_hint)) } },
        confirmButton = { TextButton(onClick = { vm.trust(p.hostId, p.fingerprint) }) { Text(stringResource(R.string.host_key_trust)) } }, dismissButton = { TextButton(onClick = vm::disconnect) { Text(stringResource(R.string.cancel)) } }) }
    state?.desktop?.takeIf { it.status == DesktopStatus.PAIRING && !hideChrome }?.let { d -> AlertDialog(onDismissRequest = vm::closeDesktop,
        title = { Text(stringResource(R.string.pairing_title)) }, text = { Column { Text(d.pairingName.orEmpty()); Text(d.pin.orEmpty(), fontSize = 36.sp, fontFamily = FontFamily.Monospace); Text(stringResource(R.string.pairing_hint)) } },
        confirmButton = { TextButton(onClick = { d.pin?.let(vm::approve) }) { Text(stringResource(R.string.auto_confirm_pairing)) } }, dismissButton = { TextButton(onClick = vm::closeDesktop) { Text(stringResource(R.string.cancel)) } }) }
    if (newSession && !hideChrome && !vm.settingsVisible) {
        NewSessionDialog(
            vm = vm,
            state = state,
            selectedHost = newSessionHost,
            onSelectHost = { newSessionHost = it },
            provider = provider,
            onSelectProvider = { provider = it },
            project = project,
            onProjectChange = { project = it },
            onConfirm = {
                vm.createSession(provider, project, "", newSessionHost)
                newSession = false
            },
            onDismiss = { newSession = false },
        )
    }
    handoffTarget?.takeIf { !hideChrome && !vm.settingsVisible }?.let { target ->
        SessionHandoffDialog(
            vm = vm,
            state = state,
            source = target,
            onCompleted = { handoffTarget = null },
            onDismiss = { handoffTarget = null },
        )
    }
    if (gestureHelp && !hideChrome) AlertDialog(onDismissRequest = { gestureHelp = false }, title = { Text(stringResource(R.string.gesture_help)) }, text = { Text(stringResource(R.string.gesture_help_text)) }, confirmButton = { TextButton(onClick = { gestureHelp = false }) { Text(stringResource(R.string.dismiss)) } })
    state?.question?.takeIf { it.id == answerRequest && !hideChrome }?.let { question ->
        ModalBottomSheet(onDismissRequest = { answerRequest = null }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
            Column(Modifier.fillMaxWidth().heightIn(max = (LocalConfiguration.current.screenHeightDp * .8f).dp).verticalScroll(rememberScrollState()).padding(horizontal = 12.dp).navigationBarsPadding().imePadding()) {
                ModelQuestionCard(vm, question, state.connection == ConnectionStatus.CONNECTED && state.agentPause == AgentPauseStatus.RUNNING, onDismiss = { answerRequest = null })
                Spacer(Modifier.height(12.dp))
            }
        }
    }
    if (noticeCenter && !hideChrome) {
        val inbox by vm.engine.notificationInbox.collectAsState()
        AgentNotificationCenter(
            vm = vm,
            state = state,
            inbox = inbox,
            onOpen = { id -> noticeCenter = false; vm.openAgentNotification(id) },
            onClose = { noticeCenter = false },
        )
    }
    if (modelSettings && state != null && providerInfo?.models == true && !hideChrome) {
        ModelSettingsDialog(onClose = { modelSettings = false }) {
            ComposerSettings(vm, agent, state.composer)
            if (providerInfo.usage) {
                AccountUsageAccess(state.composer.usage, state.composer.model) {
                    modelSettings = false
                    usageDialog = true
                    vm.refreshUsage()
                }
            }
        }
    }
    if(usageDialog&&providerInfo?.usage==true&&!hideChrome)AccountUsageDialog(state?.composer?.usage,currentSession?.provider?:state?.agents?.find{it.id==state.selectedAgent}?.agent,state?.connection==ConnectionStatus.CONNECTED&&state.composer.ready,vm::refreshUsage){usageDialog=false}
    if (controlRoomOpen && !hideChrome) {
        ControlRoomSheet(
            summary = state?.controlRoom,
            refreshing = vm.refreshingControlRoom,
            onRefresh = vm::refreshControlRoom,
            onOpenHost = { hostId ->
                controlRoomOpen = false
                vm.openMachineSettings(hostId)
            },
            onConnectHost = { hostId ->
                vm.connectHostById(hostId)
            },
            onClose = { controlRoomOpen = false },
        )
    }
    val terminalHost = state?.selectedHost
    val terminalAgent = state?.selectedAgent
    if (terminal && !hideChrome && state?.connection == ConnectionStatus.CONNECTED &&
        terminalHost != null && terminalAgent != null
    ) {
        val lifecycle = LocalLifecycleOwner.current.lifecycle
        LaunchedEffect(lifecycle, terminalHost, terminalAgent) {
            lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
                try {
                    val subscription = vm.engine.core.subscribeTerminalOutput(terminalHost, terminalAgent)
                    try {
                        kotlinx.coroutines.awaitCancellation()
                    } finally {
                        subscription.cancelSubscription()
                        subscription.close()
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    // Preserve the last screen until a new subscription is available.
                }
            }
        }
    }
    if ((terminal || diagnostics) && !hideChrome) AlertDialog(onDismissRequest = { terminal = false; diagnostics = false }, title = { Text(stringResource(if (terminal) R.string.terminal_output else R.string.connection_diagnostics)) }, text = {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (terminal && state?.selectedAgent != null) {
            Text(stringResource(R.string.terminal_keys_hint), fontSize = 12.sp, color = Muted)
            Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                listOf("↑" to "Up", "↓" to "Down", "Enter" to "Enter", "Esc" to "Escape", "Tab" to "Tab").forEach { (label, key) ->
                    KeyButton(text = label) { state.selectedAgent?.let { vm.terminalKey(it, key) } }
                }
            }
        }
        if (!terminal && diagnostics) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(stringResource(R.string.chat_perf_toggle), fontSize = 13.sp, color = KiteColors.Text)
                Switch(
                    checked = perfHudEnabled,
                    onCheckedChange = { enabled ->
                        if (enabled) perfStats.reset()
                        perfHudEnabled = enabled
                    },
                )
            }
            HorizontalDivider(color = KiteColors.Line)
        }
        SelectionContainer { Text(if (terminal) state?.agentOutput.orEmpty() else buildString {
            append(state?.let(::connectionDiagnostics).orEmpty()); append("\n${state?.desktop?.sourceWidth}×${state?.desktop?.sourceHeight} → ${state?.desktop?.width}×${state?.desktop?.height} @${state?.desktop?.fps}\n")
            append(frameCounts); state?.failure?.let { append("\n${it.details}") }; state?.composer?.details?.takeIf { it.isNotBlank() }?.let { append("\n$it") }
            state?.history?.details?.takeIf{it.isNotBlank()}?.let{append("\n$it")}
            videoReference.value?.performance?.let{append("\n\n");append(it.diagnostics())}
            videoReference.value?.audioPerformance?.let{append("\n\n");append(it.diagnostics())}
        }, fontFamily = FontFamily.Monospace, fontSize = 12.sp, modifier = Modifier.heightIn(max = 420.dp).verticalScroll(rememberScrollState())) }
        }
    }, confirmButton = { TextButton(onClick = { terminal = false; diagnostics = false }) { Text(stringResource(R.string.dismiss)) } })
    inspectedTask?.takeIf { !hideChrome }?.let { target ->
        val workspace = state?.hostConnections?.find { it.hostId == target.host }
        val child = workspace?.sessions?.find { it.id == target.parent }?.subagents?.find { it.id == target.task.id } ?: target.task
        key(target.host, target.parent, target.task.id) {
            AssociatedTaskInspector(child, child.connected ?: (workspace?.connection == ConnectionStatus.CONNECTED),
                load = { vm.engine.core.inspectSubagent(target.host, target.parent, target.task.id) },
                dismiss = { inspectedTask = null },
                provider = child.provider ?: currentSession?.provider,
                takeOver = child.hostId?.let { host -> child.sessionId?.let { id -> {
                    inspectedTask = null
                    vm.openSession(id, host)
                } } })
        }
    }
    inspectedSwarmMember?.takeIf { !hideChrome }?.let { member ->
        val hostId = state?.selectedHost
        val sessionId = currentSession?.id
        if (hostId != null && sessionId != null) {
            key(hostId, sessionId, member.name) {
                SwarmMemberInspector(
                    member = member,
                    connected = state.connection == ConnectionStatus.CONNECTED,
                    load = { vm.engine.core.inspectSwarmMember(hostId, sessionId, member.name) },
                    dismiss = { inspectedSwarmMember = null },
                )
            }
        }
    }
    val platformError by vm.engine.platformError.collectAsState()
    val error = warning ?: vm.localError.takeIf { !vm.settingsVisible } ?: platformError
    val deletion = vm.sessionDeletion
    if (deletion != null && !hideChrome) {
        val connected = state?.hostConnections?.any {
            it.hostId == deletion.hostId && it.connection == ConnectionStatus.CONNECTED
        } == true
        DeleteSessionDialog(
            title = sessionTitle(deletion.session),
            hostName = deletion.hostName,
            enabled = connected && !vm.sessionBusy,
            deleting = deletion.inProgress,
            failure = deletion.failure,
            onDelete = vm::deleteSession,
            onDismiss = vm::dismissSessionDeletion,
        )
    } else if (error != null && !hideChrome) {
        AlertDialog(onDismissRequest = { warning = null; vm.clearLocalError() }, title = { Text(stringResource(R.string.error_action)) }, text = { Text(error) }, confirmButton = { TextButton(onClick = { warning = null; vm.clearLocalError() }) { Text(stringResource(R.string.dismiss)) } })
    }
}

private class WorkspaceTranscriptHolder {
    var lastFindVersion: TimelineVersion? = null
    var lastPrependVersion: TimelineVersion? = null
    var userScrollGeneration: Long = 0L
    var programmaticScroll: Boolean = false
    var leadingRows: Int = 0
    var rowCount: Int = 0
    var jumpJob: Job? = null
    var olderJob: Job? = null
    var activeOlderRequestId: Long = 0L
    var nextOlderRequestId: Long = 0L
    var activeContinuePage: FindPage? = null
    var anchorBaseVersion: TimelineVersion? = null
    var anchorCapturedLeadingRows: Int = 0
    var anchorUserScrollGen: Long = 0L
    var requestedOlderInGesture: Boolean = false
    var detachedAnchors: List<ChatAnchor> = emptyList()
    var detachedAnchorContext: String = ""
    var seededInitialMessages: Boolean = false
    val seenMessageIds: MutableSet<String> = HashSet()
    var activeStreamingEntryKey: String? = null
    var activeStreamingBlocks: List<BlockInfo> = emptyList()
    var activeStreamingCoordinator: StreamingMessageRevealCoordinator? = null
    val carriedOverCoordinators: MutableMap<String, StreamingMessageRevealCoordinator> = HashMap()
}

@Composable
private fun InteriorGapRetryDivider(
    loading: Boolean,
    enabled: Boolean,
    onRetry: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Row(
        modifier = modifier.fillMaxWidth().padding(vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        HorizontalDivider(Modifier.weight(1f), color = KiteColors.Line)
        Surface(
            onClick = onRetry,
            enabled = enabled && !loading,
            color = KiteColors.WarningSurface,
            shape = RoundedCornerShape(10.dp),
            border = BorderStroke(1.dp, KiteColors.Warning.copy(alpha = 0.45f)),
        ) {
            Row(
                modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                if (loading) {
                    CircularProgressIndicator(Modifier.size(12.dp), strokeWidth = 1.5.dp, color = KiteColors.Running)
                }
                Text(
                    text = stringResource(R.string.history_interior_gap_retry),
                    fontSize = 12.sp,
                    fontWeight = FontWeight.Medium,
                    color = KiteColors.Warning,
                )
            }
        }
        HorizontalDivider(Modifier.weight(1f), color = KiteColors.Line)
    }
}

private data class PrewarmWindow(
    val scrolling: Boolean,
    val firstVisibleIndex: Int?,
    val lastVisibleIndex: Int?,
    val leadingRows: Int,
    val rowCount: Int,
    val firstRowKey: String?,
    val lastRowKey: String?,
)

private data class OlderWatchTick(
    val timelineContext: String,
    val timelineVersion: TimelineVersion,
    val timelineAppliedContext: String,
    val timelineRevision: ULong,
    val snapshotContext: String?,
    val snapshotRevision: ULong?,
    val connected: Boolean,
    val hasOlder: Boolean,
    val loading: Boolean,
    val failed: Boolean,
)

internal fun countLeadingChatRows(
    hasAgentStartFailure: Boolean,
    showEmptyWorkspaceWelcome: Boolean,
    hasOlderHistory: Boolean,
): Int = (if (hasAgentStartFailure) 1 else 0) +
    (if (showEmptyWorkspaceWelcome) 1 else 0) +
    (if (hasOlderHistory) 1 else 0)

internal fun collectNearbyNonStreamingItems(
    rows: List<ChatEntry>,
    firstVisibleListIndex: Int,
    lastVisibleListIndex: Int,
    leadingRows: Int,
    streamingMessageId: String?,
    marginRows: Int = PREWARM_MARGIN_ROWS,
): List<ItemInfo> {
    if (rows.isEmpty()) return emptyList()
    val visStart = (firstVisibleListIndex - leadingRows).coerceIn(0, rows.lastIndex)
    val visEnd = (lastVisibleListIndex - leadingRows).coerceIn(visStart, rows.lastIndex)
    val items = ArrayList<ItemInfo>((visEnd - visStart + 1) + marginRows * 2)

    fun maybeAdd(rowIndex: Int) {
        if (rowIndex !in rows.indices) return
        val message = (rows[rowIndex] as? ChatEntry.Message)?.message ?: return
        if (message.id == streamingMessageId || message.tool != null || message.role == ItemRole.ERROR) return
        items.add(message)
    }

    for (i in visStart..visEnd) {
        maybeAdd(i)
    }
    for (distance in 1..marginRows) {
        maybeAdd(visStart - distance)
        maybeAdd(visEnd + distance)
    }
    return items
}

private const val PREWARM_MARGIN_ROWS: Int = 8
private const val OLDER_POLL_INTERVAL_MS: Long = 100L
private const val OLDER_SETTLE_GRACE_MS: Long = 250L
private const val OLDER_NOOP_GRACE_MS: Long = 1_500L
private const val OLDER_REQUEST_TIMEOUT_MS: Long = 30_000L

private fun Modifier.borderTop() = border(0.5.dp, Line)
@Composable private fun agentTitle(a: AgentInfo): String {
    val id = a.agent ?: a.name ?: "agent"
    val provider = providerLabel(id)
    val project = a.name?.takeIf { it != id && it != provider && !it.matches(Regex("kite-(codex|claude)-[0-9a-f]{8}")) } ?: a.cwd?.trimEnd('/')?.substringAfterLast('/') ?: a.title
    return if (project.isNullOrBlank() || project == provider) provider else "$provider · $project"
}
@Composable private fun statusLabel(status: String, pause: AgentPauseStatus, launching: Boolean = false): String = stringResource(when {
    launching -> R.string.agent_starting_short
    pause == AgentPauseStatus.PAUSED -> R.string.agent_paused
    pause == AgentPauseStatus.UNKNOWN -> R.string.agent_checking
    status == "blocked" -> R.string.agent_blocked
    status == "working" -> R.string.agent_working
    status == "done" -> R.string.agent_done
    status == "idle" -> R.string.agent_idle
    else -> R.string.agent_unknown
})
@Composable private fun MiniAction(mark: Mark, label: Int, action: () -> Unit) { val description = stringResource(label); IconButton(onClick = action, modifier = Modifier.size(28.dp).semantics { contentDescription = description }) { ProductIcon(mark, modifier = Modifier.size(16.dp)) } }
@Composable private fun KeyButton(text: String? = null, icon: Mark? = null, label: Int = R.string.keyboard, active: Boolean = false, action: () -> Unit) {
    val translated = stringResource(label)
    val description = if (label == R.string.zoom_in || label == R.string.zoom_out) translated else text ?: translated
    Surface(onClick = action, color = if (active) KiteColors.AccentSurface else KiteColors.Raised, shape = RoundedCornerShape(10.dp), modifier = Modifier.height(40.dp).widthIn(min = 40.dp).semantics { contentDescription = description }) {
        Row(Modifier.padding(horizontal = 9.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.Center) { if (icon != null) ProductIcon(icon, if (active) Blue else KiteColors.Muted, Modifier.size(20.dp)); if (text != null) { if (icon != null) Spacer(Modifier.width(5.dp)); Text(text, fontSize = 14.sp, color = if (active) Blue else Muted) } }
    }
}
