package io.github.wenshiqi0.kite.ui

import android.app.Application
import android.graphics.Rect
import android.net.Uri
import android.content.pm.ActivityInfo
import android.widget.Toast
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import io.github.wenshiqi0.kite.KiteApplication
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.FailureKind
import io.github.wenshiqi0.kite.core.HostRecord
import io.github.wenshiqi0.kite.core.ConnectionStatus
import io.github.wenshiqi0.kite.core.DesktopStatus
import io.github.wenshiqi0.kite.core.AgentPauseStatus
import io.github.wenshiqi0.kite.data.HostForm
import io.github.wenshiqi0.kite.data.toForm
import io.github.wenshiqi0.kite.data.cacheAttachment
import io.github.wenshiqi0.kite.data.cacheAttachmentBytes
import io.github.wenshiqi0.kite.core.UploadInfo
import io.github.wenshiqi0.kite.core.QuestionInfo
import io.github.wenshiqi0.kite.core.SessionInfo
import io.github.wenshiqi0.kite.core.QuestionAnswerInfo
import io.github.wenshiqi0.kite.core.CreateWorktreeRequestInfo
import io.github.wenshiqi0.kite.core.ExecuteSessionHandoffRequestInfo
import io.github.wenshiqi0.kite.core.SessionHandoffBriefInfo
import io.github.wenshiqi0.kite.core.SessionHandoffResultInfo
import io.github.wenshiqi0.kite.core.WorktreeInfo
import io.github.wenshiqi0.kite.core.WorktreeInventoryInfo
import io.github.wenshiqi0.kite.core.SwarmSnapshotInfo
import io.github.wenshiqi0.kite.core.SwarmStatusInfo
import io.github.wenshiqi0.kite.core.ToolPhase
import io.github.wenshiqi0.kite.core.WorkspaceSessionKey
import io.github.wenshiqi0.kite.media.DesktopInput
import io.github.wenshiqi0.kite.media.PointerMotion
import io.github.wenshiqi0.kite.core.ClipboardPlatformInfo
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.Job
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeout

enum class DesktopLayout { Closed, Floating, Docked, Split, Fullscreen }

internal data class SessionDeletion(
    val hostId: String,
    val hostName: String,
    val session: SessionInfo,
    val inProgress: Boolean = false,
    val failure: String? = null,
)

class HostCheckViewModel(application: Application) : AndroidViewModel(application) {
    val engine = (application as KiteApplication).engine
    var form by mutableStateOf(HostForm())
        private set
    var layout by mutableStateOf(DesktopLayout.Closed)
        private set
    internal var desktopOpenSequence by mutableIntStateOf(0)
        private set
    val showDesktop: Boolean get() = layout != DesktopLayout.Closed
    var settingsVisible by mutableStateOf(false)
    var hostEditorVisible by mutableStateOf(false)
    var savingHost by mutableStateOf(false)
        private set
    var updatingMemoryLimit by mutableStateOf(false)
        private set
    var refreshingControlRoom by mutableStateOf(false)
        private set
    var externalActivity by mutableStateOf(false)
    var inPip by mutableStateOf(false)
        private set
    var pipTransition by mutableStateOf(false)
        private set
    var draft by mutableStateOf("")
    var copyingAttachments by mutableStateOf(false)
        private set
    var handoffInProgress by mutableStateOf(false)
        private set
    val sending: Boolean get() = engine.state.value?.selectedAgent?.let { "${engine.state.value?.selectedHost}/$it" in sendingAgents } ?: false
    val interrupting: Boolean get() = engine.state.value?.selectedAgent?.let { "${engine.state.value?.selectedHost}/$it" in interruptingAgents } ?: false
    val sessionStartup: SessionStartupPhase get() {
        val state = engine.state.value
        val agent = state?.agents?.find { it.id == state.selectedAgent }
        val failed = state?.failure?.kind == FailureKind.AGENT_START || state?.composer?.let { !it.ready && !it.loading && it.details.isNotBlank() } == true
        return sessionStartupPhase(creatingAgent, state?.connection == ConnectionStatus.CONNECTED, agent, state?.composer?.ready == true, failed, state?.providers?.any { it.id == agent?.agent && it.managedChat } == true)
    }
    val submissionLocked: Boolean get() {
        val state = engine.state.value
        val agent = state?.agents?.find { it.id == state.selectedAgent }
        val currentArchiving = isSessionArchiving(state?.selectedHost, state?.selectedSession)
        return sessionBusy || currentArchiving || selectionCleared || !sessionStartup.canSubmit ||
            state?.providers?.none { it.id == agent?.agent } != false
    }
    var splitAdjustment by mutableFloatStateOf(0f)
    var touchpadVisible by mutableStateOf(false)
        private set
    var floatingX by mutableStateOf(.90f)
    var floatingY by mutableStateOf(.28f)
    var zoom by mutableStateOf(1f)
    var heldMouseButtons by mutableIntStateOf(0)
        private set
    var clipboardBusy by mutableStateOf(false)
        private set
    private val pointerMotion = PointerMotion()
    var flushRemoteText:(()->Unit)?=null
    var panMode by mutableStateOf(false)
    var orientationRequest by mutableIntStateOf(ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED)
        private set
    var sessionBusy by mutableStateOf(false)
        private set
    var archivingKeys by mutableStateOf<Set<WorkspaceSessionKey>>(emptySet())
        private set
    var pendingArchiveOverrides by mutableStateOf<Map<WorkspaceSessionKey, Boolean>>(emptyMap())
        private set
    var openingSessionKey by mutableStateOf<WorkspaceSessionKey?>(null)
        private set
    var selectionCleared by mutableStateOf(false)
        private set
    internal var sessionDeletion by mutableStateOf<SessionDeletion?>(null)
        private set
    var releasingArchived by mutableStateOf(false)
        private set
    var archiveReleaseStatus by mutableStateOf<String?>(null)
        private set
    var archiveReleaseHost by mutableStateOf<String?>(null)
        private set
    var answeringQuestion by mutableStateOf(false)
        private set
    private var submissionSequence = 0L
    private var nextNavigationGeneration = 1L
    internal var currentChatNavigationGeneration: Long = 1L
        private set
    internal var lastHandledSubmissionSequence: Long = 0L
    internal var lastConfirmedSubmission by mutableStateOf<ConfirmedSubmissionEvent?>(null)
        private set

    /** Globally monotonic navigation generation surviving A -> B -> A conversation switches (§5.8 Blocker 6). */
    internal fun bumpChatNavigationGeneration(): Long {
        nextNavigationGeneration += 1L
        currentChatNavigationGeneration = nextNavigationGeneration
        return currentChatNavigationGeneration
    }
    private val questionDrafts = androidx.compose.runtime.mutableStateMapOf<String, androidx.compose.runtime.snapshots.SnapshotStateMap<String, String>>()
    private var newSessionTarget by mutableStateOf<NewSessionTarget?>(null)
    val creatingAgent get() = newSessionTarget != null

    fun canEditStartingDraft(host: String?, id: String?, provider: String?): Boolean {
        val target = newSessionTarget
        return if (target != null) target.ownsDraft(host, id, provider, draftAgent)
        else host != null && id != null && draftAgent == "$host/$id"
    }

    private var pendingConnectHost: String? = null
    private var lastConnection: ConnectionStatus? = null
    private var lastHost: String? = null
    var ctrlHeld by mutableStateOf(false)
        private set
    var metaHeld by mutableStateOf(false)
        private set
    var videoBounds = Rect()
    private var restoreLayout = DesktopLayout.Floating
    private var beforeFullscreen = DesktopLayout.Split
    private var videoSuspended = false
    private var videoHost: String? = null
    private var autoDocked = false
    private var lastStatus: String? = null
    private var autoDesktop = true
    private var pendingTakeoverOnStream = false
    private val seenComputerCalls = mutableSetOf<String>()
    var target by mutableLongStateOf(0L)
        private set
    private var draftAgent by mutableStateOf<String?>(null)
    private val agentDrafts = mutableMapOf<String, String>()
    private val sendingAgents = androidx.compose.runtime.mutableStateListOf<String>()
    private val interruptingAgents = androidx.compose.runtime.mutableStateListOf<String>()
    private var loaded = false
    private var sessionOpenJob: Job? = null
    private val openNav = SessionOpenCoordinator()
    private val archiveCoordinator = SessionArchiveCoordinator()
    private val clearedSelectionLock = ClearedSelectionLock()
    private var sessionListCriteria = SessionListFilterCriteria()
    private var foreground = true

    internal fun updateSessionListCriteria(criteria: SessionListFilterCriteria) {
        sessionListCriteria = criteria
    }

    fun isSessionArchiving(hostId: String?, sessionId: String?): Boolean {
        if (hostId.isNullOrEmpty() || sessionId.isNullOrEmpty()) return false
        return WorkspaceSessionKey(hostId, sessionId) in archivingKeys
    }

    fun isOpeningSession(hostId: String?, sessionId: String?): Boolean {
        if (hostId.isNullOrEmpty() || sessionId.isNullOrEmpty()) return false
        return openingSessionKey == WorkspaceSessionKey(hostId, sessionId)
    }

    fun effectiveSessionArchived(hostId: String?, session: SessionInfo): Boolean {
        if (hostId.isNullOrEmpty()) return session.archived
        return pendingArchiveOverrides[WorkspaceSessionKey(hostId, session.id)] ?: session.archived
    }

    private fun releaseSelectionCleared() {
        if (clearedSelectionLock.releaseOnNavigation()) {
            selectionCleared = false
        }
    }

    private fun publishArchiveState() {
        archivingKeys = archiveCoordinator.archivingKeys
        pendingArchiveOverrides = archiveCoordinator.pendingArchiveOverrides
    }
    var localError by mutableStateOf<String?>(null)
        private set
    var swarmSnapshot by mutableStateOf<SwarmSnapshotInfo?>(null)
        private set
    var swarmLoading by mutableStateOf(false)
        private set
    var swarmLoadingEarlier by mutableStateOf(false)
        private set
    var swarmError by mutableStateOf<String?>(null)
        private set
    private var swarmContextKey: String? = null
    private var swarmEtag: String? = null
    private var swarmPollInFlightCount = 0
    private var swarmPollGen = 0L
    private var swarmAppliedGen = 0L

    init {
        viewModelScope.launch {
            engine.state.collect { state ->
                if (state?.initialized == true && !loaded) {
                    loaded = true
                    val saved = state.hosts.find { it.id == state.selectedHost } ?: state.hosts.firstOrNull()
                    if (saved != null) {
                        form = saved.toForm()
                        if (state.connection == ConnectionStatus.DISCONNECTED && !engine.notificationNavigationActive) engine.command { engine.core.restoreConnection() }
                    }
                }
                if (state != null) {
                    if (archiveCoordinator.reconcileWithSnapshot(state)) {
                        publishArchiveState()
                    }
                    if (clearedSelectionLock.reconcileWithSnapshot(state.selectedHost, state.selectedSession)) {
                        selectionCleared = false
                    }
                    if (lastHost != null && state.selectedHost != lastHost) {
                        layout = DesktopLayout.Closed;orientationRequest = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
                        videoSuspended = false;pendingTakeoverOnStream = false;fitVideo();hideTouchpad()
                    }
                    lastHost = state.selectedHost
                    if (lastConnection == ConnectionStatus.CONNECTED && state.connection == ConnectionStatus.RECONNECTING) {
                        pendingTakeoverOnStream = false
                        releaseMouseButtons()
                        releaseModifiers()
                        hideTouchpad()
                        videoSuspended = showDesktop
                    }
                    if (lastConnection == ConnectionStatus.CONNECTED && state.connection != ConnectionStatus.CONNECTED && state.connection != ConnectionStatus.RECONNECTING) {
                        pendingTakeoverOnStream = false
                        if (showDesktop) closeDesktop()
                    }
                    if (lastConnection == ConnectionStatus.RECONNECTING && state.connection != ConnectionStatus.RECONNECTING && state.connection != ConnectionStatus.CONNECTED) {
                        pendingTakeoverOnStream = false
                        videoSuspended = false
                        if (showDesktop) closeDesktop()
                    }
                    if (lastConnection == ConnectionStatus.RECONNECTING && state.connection == ConnectionStatus.CONNECTED) {
                        pendingTakeoverOnStream = false
                        val fallbackRetry = shouldFallbackRetryDesktopOnReconnect(
                            previousConnection = lastConnection,
                            currentConnection = state.connection,
                            videoSuspended = videoSuspended,
                            foreground = foreground,
                            target = target,
                            showDesktop = showDesktop,
                            desktopStatus = state.desktop.status,
                        )
                        videoSuspended = false
                        if (fallbackRetry) retryDesktop()
                    }

                    lastConnection = state.connection
                    if (pendingConnectHost == state.selectedHost && state.connection == ConnectionStatus.CONNECTED) {
                        settingsVisible=false;hostEditorVisible=false;pendingConnectHost=null
                    }
                    if (pendingConnectHost == state.selectedHost && state.connection == ConnectionStatus.FAILED) pendingConnectHost=null
                    val draftContext = state.selectedSession?.let { "${state.selectedHost}/$it" } ?: state.selectedAgent?.let { "${state.selectedHost}/$it" }
                    if (draftContext != draftAgent) {
                        draftAgent?.let { agentDrafts[it] = draft }
                        val old = draftAgent
                        draftAgent = draftContext
                        draft = draftAgent?.let { agentDrafts[it] } ?: if (old == null) draft else ""
                        if (agentDrafts.size > 32) agentDrafts.remove(agentDrafts.keys.first())
                    }
                    if (!state.desktop.takeover) { ctrlHeld = false; metaHeld = false; hideTouchpad();releaseMouseButtons() }
                    if (shouldArmPendingTakeover(pendingTakeoverOnStream, state.connection, state.desktop.status, layout, foreground)) {
                        pendingTakeoverOnStream = false
                        takeOver(true)
                    }
                    val status = state.agents.find { it.id == state.selectedAgent }?.status
                    if ((status == "blocked" && lastStatus != "blocked" || state.question != null) && layout == DesktopLayout.Floating) {
                        layout = DesktopLayout.Docked; autoDocked = true
                    } else if (status != "blocked" && autoDocked) {
                        layout = DesktopLayout.Floating; autoDocked = false
                    }
                    lastStatus = status
                    val latest = engine.timeline.messages.lastOrNull()
                    if (autoDesktop && latest?.tool?.computer == true && latest.tool!!.phase == ToolPhase.RUNNING && seenComputerCalls.add("$draftContext/${latest.id}") && layout == DesktopLayout.Closed) {
                        layout = DesktopLayout.Floating
                    }
                }
            }
        }
    }

    private fun showSessionMissingToast() {
        Toast.makeText(
            getApplication(),
            R.string.session_missing_marked_read,
            Toast.LENGTH_SHORT,
        ).show()
    }

    fun updateForm(value: HostForm) { form = value }
    fun openAgentNotification(id: String) {
        if (engine.stagedNoticeId == id && sessionOpenJob?.isActive == true) return
        sessionOpenJob?.cancel()
        val token = openNav.beginNavigation()
        engine.stageNotification(id)
        openingSessionKey = null
        sessionOpenJob = viewModelScope.launch {
            try {
                withTimeout(180_000) {
                    val initial = engine.state.filterNotNull().first { it.initialized }
                    // Always ack the tapped notice (and cached session if known) BEFORE opening
                    // so orphan / deleted-session / removed-host records never stay stuck unread (§2.3).
                    val cachedNotice = engine.notificationInbox.value.firstOrNull { it.id == id }
                    runCatching { engine.acknowledgeNotificationNow(id, read = true, alerted = true) }
                    engine.agentNotifications.cancel(id)
                    if (cachedNotice != null && cachedNotice.sessionId.isNotEmpty()) {
                        runCatching { engine.markSessionNotificationsReadNow(cachedNotice.hostId, cachedNotice.sessionId) }
                    }
                    if (!openNav.isCurrent(token)) return@withTimeout

                    val host = try {
                        engine.core.notificationHost(id)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        if (openNav.isCurrent(token)) showSessionMissingToast()
                        return@withTimeout
                    }
                    if (!openNav.isCurrent(token)) return@withTimeout
                    val hostRecord = initial.hosts.firstOrNull { it.id == host }
                    if (hostRecord == null) {
                        if (openNav.isCurrent(token)) showSessionMissingToast()
                        return@withTimeout
                    }
                    form = hostRecord.toForm()
                    if (showDesktop) closeDesktop()
                    autoDesktop = false
                    val hostConnected = initial.hostConnections.any {
                        it.hostId == host && it.connection == ConnectionStatus.CONNECTED
                    } || (initial.selectedHost == host && initial.connection == ConnectionStatus.CONNECTED)
                    if (!hostConnected) {
                        engine.ensureForeground()
                        engine.core.connect(host)
                        val connected = engine.state.filterNotNull().first { snap ->
                            snap.hostConnections.any { hc ->
                                hc.hostId == host && hc.connection in listOf(
                                    ConnectionStatus.CONNECTED,
                                    ConnectionStatus.FAILED,
                                    ConnectionStatus.AWAITING_TRUST,
                                )
                            } || (snap.selectedHost == host && snap.connection in listOf(
                                ConnectionStatus.CONNECTED,
                                ConnectionStatus.FAILED,
                                ConnectionStatus.AWAITING_TRUST,
                            ))
                        }
                        val hostState = connected.hostConnections.firstOrNull { it.hostId == host }?.connection
                            ?: connected.connection
                        check(hostState == ConnectionStatus.CONNECTED) {
                            getApplication<Application>().getString(R.string.notice_connect_failed)
                        }
                    }
                    if (!openNav.isCurrent(token)) return@withTimeout
                    val notice = try {
                        engine.core.loadNotification(id)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        if (openNav.isCurrent(token)) showSessionMissingToast()
                        return@withTimeout
                    }
                    if (!openNav.isCurrent(token)) return@withTimeout
                    if (notice.sessionId.isNotEmpty()) {
                        openingSessionKey = WorkspaceSessionKey(host, notice.sessionId)
                    }
                    val result = openNav.openLatestWithTimeout(
                        token = token,
                        targetHostId = host,
                        targetSessionId = notice.sessionId,
                        timeoutMs = SESSION_OPEN_TIMEOUT_MS,
                        markReadAction = { h, s -> engine.markSessionNotificationsReadNow(h, s) },
                        openAction = {
                            if (notice.sessionId.isNotEmpty()) {
                                engine.core.openWorkspaceSession(host, notice.sessionId)
                            } else {
                                engine.core.openSession(host, notice.sessionId)
                            }
                        },
                    )
                    when (result.outcome) {
                        SessionOpenOutcome.OPENED -> {
                            releaseSelectionCleared()
                            settingsVisible = false
                            hostEditorVisible = false
                        }
                        SessionOpenOutcome.TIMED_OUT -> {
                            localError = getApplication<Application>().getString(R.string.session_open_timeout)
                        }
                        SessionOpenOutcome.FAILED -> {
                            showSessionMissingToast()
                        }
                        SessionOpenOutcome.SUPERSEDED -> Unit
                    }
                }
            } catch (_: TimeoutCancellationException) {
                if (openNav.isCurrent(token)) {
                    localError = getApplication<Application>().getString(R.string.notice_open_failed)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (openNav.isCurrent(token)) {
                    localError = getApplication<Application>().getString(R.string.notice_open_failed) + "\n" + (e.message ?: e.javaClass.simpleName)
                }
            } finally {
                if (openNav.isCurrent(token)) {
                    openingSessionKey = null
                    engine.stagedNoticeId = null
                    engine.notificationNavigationActive = false
                    engine.refreshAgentNotifications()
                }
            }
        }
    }
    fun markAllNotificationsRead() { engine.markAllNotificationsRead() }
    fun openInboxTarget(hostId: String, sessionId: String) {
        sessionOpenJob?.cancel()
        val token = openNav.beginNavigation()
        engine.stagedNoticeId = null
        engine.notificationNavigationActive = true
        openingSessionKey = if (hostId.isNotEmpty() && sessionId.isNotEmpty()) {
            WorkspaceSessionKey(hostId, sessionId)
        } else {
            null
        }
        sessionOpenJob = viewModelScope.launch {
            try {
                withTimeout(180_000) {
                    val initial = engine.state.filterNotNull().first { it.initialized }
                    // Mark read BEFORE and independently of opening succeeding (§2.3).
                    if (hostId.isNotEmpty() && sessionId.isNotEmpty()) {
                        runCatching { engine.markSessionNotificationsReadNow(hostId, sessionId) }
                    }
                    if (!openNav.isCurrent(token)) return@withTimeout
                    val hostRecord = initial.hosts.find { it.id == hostId }
                    if (hostRecord == null) {
                        if (openNav.isCurrent(token)) showSessionMissingToast()
                        return@withTimeout
                    }
                    form = hostRecord.toForm()
                    if (showDesktop && initial.selectedHost != hostId) closeDesktop()
                    else if (layout == DesktopLayout.Fullscreen) returnToChat()
                    autoDesktop = false
                    val hostConnected = initial.hostConnections.any {
                        it.hostId == hostId && it.connection == ConnectionStatus.CONNECTED
                    }
                    if (!hostConnected) {
                        engine.ensureForeground()
                        engine.core.connect(hostId)
                        val connected = engine.state.filterNotNull().first {
                            it.hostConnections.any { hc ->
                                hc.hostId == hostId && hc.connection in listOf(
                                    ConnectionStatus.CONNECTED,
                                    ConnectionStatus.FAILED,
                                    ConnectionStatus.AWAITING_TRUST,
                                )
                            }
                        }
                        val hostState = connected.hostConnections.firstOrNull { it.hostId == hostId }?.connection
                        if (hostState == ConnectionStatus.AWAITING_TRUST) {
                            if (openNav.isCurrent(token)) {
                                releaseSelectionCleared()
                                engine.core.selectHost(hostId)
                                settingsVisible = false
                                hostEditorVisible = false
                            }
                            return@withTimeout
                        }
                        check(hostState == ConnectionStatus.CONNECTED) {
                            getApplication<Application>().getString(R.string.notice_connect_failed)
                        }
                    }
                    if (!openNav.isCurrent(token)) return@withTimeout
                    val result = openNav.openLatestWithTimeout(
                        token = token,
                        targetHostId = hostId,
                        targetSessionId = sessionId,
                        timeoutMs = SESSION_OPEN_TIMEOUT_MS,
                        markReadAction = { h, s -> engine.markSessionNotificationsReadNow(h, s) },
                        openAction = { engine.core.openWorkspaceSession(hostId, sessionId) },
                    )
                    when (result.outcome) {
                        SessionOpenOutcome.OPENED -> {
                            releaseSelectionCleared()
                            settingsVisible = false
                            hostEditorVisible = false
                        }
                        SessionOpenOutcome.TIMED_OUT -> {
                            localError = getApplication<Application>().getString(R.string.session_open_timeout)
                        }
                        SessionOpenOutcome.FAILED -> {
                            showSessionMissingToast()
                        }
                        SessionOpenOutcome.SUPERSEDED -> Unit
                    }
                }
            } catch (_: TimeoutCancellationException) {
                if (openNav.isCurrent(token)) {
                    localError = getApplication<Application>().getString(R.string.notice_open_failed)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (openNav.isCurrent(token)) {
                    localError = getApplication<Application>().getString(R.string.notice_open_failed) + "\n" + (e.message ?: e.javaClass.simpleName)
                }
            } finally {
                if (openNav.isCurrent(token)) {
                    openingSessionKey = null
                    engine.notificationNavigationActive = false
                    engine.refreshAgentNotifications()
                }
            }
        }
    }
    fun openHostManager() {
        hostEditorVisible = false
        settingsVisible = true
    }
    fun openMachineSettings(hostId: String? = engine.state.value?.selectedHost) {
        engine.state.value?.hosts?.find { it.id == hostId }?.let { form=it.toForm() }
        clearLocalError();hostEditorVisible=true;settingsVisible=true
    }
    fun chooseHost(host: HostRecord) { form = host.toForm();clearLocalError();hostEditorVisible=true }
    fun openResourceDetails(hostId: String) {
        viewModelScope.launch {
            val state = engine.state.filterNotNull().first { it.initialized }
            state.hosts.find { it.id == hostId }?.let { chooseHost(it); settingsVisible = true }
        }
    }
    fun newHost() {
        clearLocalError();form=HostForm();hostEditorVisible=true;settingsVisible=true
    }
    fun clearLocalError() { localError = null; engine.platformError.value = null }
    private fun validatedHost():HostRecord? {
        val f = form
        val app = getApplication<Application>()
        val port = f.port.trim().toUShortOrNull()
        val sunshinePort = f.sunshinePort.trim().toUShortOrNull()
        when {
            f.host.isBlank() -> { localError = app.getString(R.string.error_host_required); return null }
            f.username.isBlank() -> { localError = app.getString(R.string.error_username_required); return null }
            port == null || port == 0.toUShort() -> { localError = app.getString(R.string.error_port_invalid); return null }
            sunshinePort == null || sunshinePort.toInt() !in 6..65514 -> { localError = app.getString(R.string.error_sunshine_port); return null }
        }
        localError = null
        return HostRecord(f.id,f.host,port,f.username,f.terminalPath.ifBlank{null},f.streamHost.ifBlank{null},sunshinePort)
    }
    fun saveHostProfile(){
        val host=validatedHost()?:return
        if(savingHost)return
        savingHost=true
        engine.command {try{val id=engine.core.saveHost(host);if(form.id==host.id){form=host.toForm().copy(id=id);hostEditorVisible=false}}finally{savingHost=false}}
    }
    fun connectSaved(host:HostRecord){
        flushRemoteText?.invoke();hideTouchpad();fitVideo()
        form=host.toForm();pendingConnectHost=host.id
        engine.command {
            engine.ensureForeground()
            engine.core.connect(host.id)
            if(engine.state.value?.selectedHost==host.id&&engine.state.value?.connection==ConnectionStatus.CONNECTED){settingsVisible=false;hostEditorVisible=false;pendingConnectHost=null}
        }
    }
    fun connectHostById(hostId: String) {
        engine.state.value?.hosts?.find { it.id == hostId }?.let(::connectSaved)
    }
    fun refreshControlRoom() {
        if (refreshingControlRoom) return
        refreshingControlRoom = true
        engine.command {
            try { engine.core.refreshControlRoom() }
            finally { refreshingControlRoom = false }
        }
    }
    suspend fun listWorktrees(hostId: String): WorktreeInventoryInfo =
        engine.core.listWorktrees(hostId)
    suspend fun createWorktree(hostId: String, request: CreateWorktreeRequestInfo): WorktreeInfo =
        engine.core.createWorktree(hostId, request)
    suspend fun removeWorktree(hostId: String, path: String, force: Boolean) {
        engine.core.removeWorktree(hostId, path, force)
    }
    suspend fun prepareSessionHandoff(hostId: String, sessionId: String): SessionHandoffBriefInfo =
        engine.core.prepareSessionHandoff(hostId, sessionId)
    suspend fun executeSessionHandoff(request: ExecuteSessionHandoffRequestInfo): SessionHandoffResultInfo {
        val result = engine.core.executeSessionHandoff(request)
        releaseSelectionCleared()
        if (!result.sent && result.initialDraft.isNotBlank()) {
            val targetKey = "${result.hostId}/${result.sessionId}"
            agentDrafts[targetKey] = result.initialDraft
            if (draftAgent == targetKey) {
                draft = result.initialDraft
            }
        }
        return result
    }
    fun openHostDesktop(host: String) = engine.command {
        engine.core.selectHost(host)
        withTimeout(5_000) { engine.state.filterNotNull().first { it.selectedHost == host } }
        openDesktop()
    }
    fun connect() {
        val host=validatedHost()?:return
        settingsVisible = true
        fitVideo()
        engine.command {
            val id = engine.core.saveHost(host)
            form = host.toForm().copy(id = id)
            pendingConnectHost=id
            engine.ensureForeground()
            engine.core.connect(id)
        }
    }
    fun disconnect() {val host=engine.state.value?.selectedHost?:return;disconnectHost(host)}
    fun disconnectHost(host: String) {flushRemoteText?.invoke();hideTouchpad();engine.command { engine.core.disconnectHost(host) }}
    fun setSessionSort(order: io.github.wenshiqi0.kite.core.SessionSortOrder) {
        engine.command { engine.core.setWorkspaceSort(order) }
    }
    fun trust(hostId: String, fingerprint: String) = engine.command { engine.core.trustHost(hostId, fingerprint) }
    fun forget(hostId: String) = engine.command { engine.core.forgetHost(hostId) }
    fun prepareAgent() { val host=engine.state.value?.selectedHost?:return; engine.command { engine.core.ensureAgent(host) } }
    fun createSession(provider: String, cwd: String, title: String, hostId: String? = engine.state.value?.selectedHost) {
        val host=hostId?:return
        if (creatingAgent || sessionBusy) return
        val workspace = engine.state.value?.hostConnections?.find { it.hostId == host } ?: return
        if (!canStartResourceAgent(workspace.resources)) {
            localError = getApplication<Application>().getString(R.string.resource_new_sessions_paused)
            return
        }
        sessionOpenJob?.cancel()
        openingSessionKey = null
        openNav.beginNavigation()
        newSessionTarget = NewSessionTarget(host, provider, workspace.sessions.mapTo(mutableSetOf()) { it.id })
        sessionBusy = true
        engine.command {
            try {
                engine.core.createSession(host, provider, cwd, title)
                releaseSelectionCleared()
            } finally {
                newSessionTarget = null
                sessionBusy = false
            }
        }
    }
    fun openSession(id: String, hostId: String? = engine.state.value?.selectedHost) {
        val host = hostId ?: return
        if (host.isBlank() || id.isBlank()) return
        sessionOpenJob?.cancel()
        engine.stagedNoticeId = null
        engine.notificationNavigationActive = false
        val token = openNav.beginNavigation()
        openingSessionKey = WorkspaceSessionKey(host, id)
        sessionOpenJob = viewModelScope.launch {
            try {
                val result = openNav.openLatestWithTimeout(
                    token = token,
                    targetHostId = host,
                    targetSessionId = id,
                    timeoutMs = SESSION_OPEN_TIMEOUT_MS,
                    markReadAction = { h, s -> engine.markSessionNotificationsReadNow(h, s) },
                    openAction = { engine.core.openWorkspaceSession(host, id) },
                )
                when (result.outcome) {
                    SessionOpenOutcome.OPENED -> {
                        releaseSelectionCleared()
                    }
                    SessionOpenOutcome.TIMED_OUT -> {
                        localError = getApplication<Application>().getString(R.string.session_open_timeout)
                    }
                    SessionOpenOutcome.FAILED -> {
                        showSessionMissingToast()
                    }
                    SessionOpenOutcome.SUPERSEDED -> Unit
                }
            } finally {
                if (openNav.isCurrent(token)) {
                    openingSessionKey = null
                }
            }
        }
    }
    fun resumeSession(id: String, hostId: String? = engine.state.value?.selectedHost) {
        val host = hostId ?: return
        if (host.isBlank() || id.isBlank()) return
        sessionOpenJob?.cancel()
        engine.stagedNoticeId = null
        engine.notificationNavigationActive = false
        val token = openNav.beginNavigation()
        openingSessionKey = WorkspaceSessionKey(host, id)
        sessionOpenJob = viewModelScope.launch {
            try {
                val result = openNav.openLatestWithTimeout(
                    token = token,
                    targetHostId = host,
                    targetSessionId = id,
                    timeoutMs = SESSION_OPEN_TIMEOUT_MS,
                    markReadAction = { h, s -> engine.markSessionNotificationsReadNow(h, s) },
                    openAction = { engine.core.resumeSession(host, id) },
                )
                when (result.outcome) {
                    SessionOpenOutcome.OPENED -> {
                        releaseSelectionCleared()
                    }
                    SessionOpenOutcome.TIMED_OUT -> {
                        localError = getApplication<Application>().getString(R.string.session_open_timeout)
                    }
                    SessionOpenOutcome.FAILED -> {
                        showSessionMissingToast()
                    }
                    SessionOpenOutcome.SUPERSEDED -> Unit
                }
            } finally {
                if (openNav.isCurrent(token)) {
                    openingSessionKey = null
                }
            }
        }
    }
    suspend fun renameSession(hostId: String, sessionId: String, title: String): Result<Unit> {
        val clean = validateSessionRenameTitle(title)
            ?: return Result.failure(
                IllegalArgumentException(getApplication<Application>().getString(R.string.session_rename_empty_error)),
            )
        return try {
            engine.core.renameSession(hostId, sessionId, clean)
            Result.success(Unit)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Result.failure(e)
        }
    }
    fun archiveSession(
        id: String,
        archived: Boolean,
        hostId: String? = engine.state.value?.selectedHost,
        visibleOrder: List<WorkspaceSessionKey>? = null,
    ) {
        val host = hostId ?: return
        val targetKey = WorkspaceSessionKey(host, id)
        if (archiveCoordinator.isArchiving(targetKey)) return

        val stateBefore = engine.state.value
        val isCurrentSelection = !selectionCleared &&
            stateBefore?.selectedHost == host &&
            stateBefore.selectedSession == id
        val nextCandidate = if (archived && isCurrentSelection) {
            resolveNextSessionCandidateForArchive(
                state = stateBefore,
                targetKey = targetKey,
                targetArchived = true,
                criteria = sessionListCriteria,
                archiveOverrides = pendingArchiveOverrides,
                sending = sending,
                explicitVisibleOrder = visibleOrder,
                selectionCleared = selectionCleared,
            )
        } else {
            null
        }

        viewModelScope.launch {
            val result = archiveCoordinator.archiveWithOptimisticUpdate(
                targetKey = targetKey,
                targetArchived = archived,
                isCurrentlySelected = isCurrentSelection,
                nextCandidate = nextCandidate,
                openCoordinator = openNav,
                timeoutMs = SESSION_ARCHIVE_TIMEOUT_MS,
                onStateChanged = ::publishArchiveState,
                onSwitchToNext = { next -> openSession(next.sessionId, next.hostId) },
                onClearSelection = { _, token ->
                    sessionOpenJob?.cancel()
                    openingSessionKey = null
                    engine.stagedNoticeId = null
                    engine.notificationNavigationActive = false
                    clearedSelectionLock.enter(token)
                    selectionCleared = clearedSelectionLock.isActive
                },
                onRestoreClearedSelection = { _, token ->
                    if (clearedSelectionLock.restoreOnArchiveFailure(token, openNav::isCurrent)) {
                        selectionCleared = false
                    }
                },
                commitArchive = { h, s, flag -> engine.core.archiveSession(h, s, flag) },
                snapshotMatchesTarget = {
                    val session = engine.state.value
                        ?.hostConnections
                        ?.firstOrNull { it.hostId == host }
                        ?.sessions
                        ?.firstOrNull { it.id == id }
                    session == null || session.archived == archived
                },
            )
            when (result.outcome) {
                SessionArchiveOutcome.SUCCEEDED -> {
                    if (!result.snapshotAlreadyMatched) {
                        val gen = result.generation
                        viewModelScope.launch {
                            delay(2_000L)
                            if (archiveCoordinator.clearSettledIfGeneration(targetKey, gen)) {
                                publishArchiveState()
                            }
                        }
                    }
                }
                SessionArchiveOutcome.TIMED_OUT -> {
                    localError = getApplication<Application>().getString(
                        if (archived) R.string.session_archive_timeout else R.string.session_restore_timeout,
                    )
                }
                SessionArchiveOutcome.FAILED -> {
                    val err = result.error
                    val details = err?.message?.takeIf { it.isNotBlank() } ?: err?.javaClass?.simpleName.orEmpty()
                    localError = getApplication<Application>().getString(
                        if (archived) R.string.session_archive_failed else R.string.session_restore_failed,
                        details,
                    )
                }
                SessionArchiveOutcome.DUPLICATE_IGNORED -> Unit
            }
        }
    }
    fun requestSessionDeletion(session: SessionInfo, hostId: String) {
        if (sessionBusy || sessionDeletion != null || isSessionArchiving(hostId, session.id)) return
        val hostName = engine.state.value?.hosts?.find { it.id == hostId }?.host ?: hostId
        sessionDeletion = SessionDeletion(hostId, hostName, session)
    }
    fun dismissSessionDeletion() {
        if (sessionDeletion?.inProgress == false) sessionDeletion = null
    }
    fun deleteSession() {
        val deletion = sessionDeletion ?: return
        if (sessionBusy) return
        sessionBusy = true
        sessionDeletion = deletion.copy(inProgress = true, failure = null)
        engine.command {
            try {
                engine.core.deleteSession(deletion.hostId, deletion.session.id)
                sessionDeletion = null
            } catch (cancelled: CancellationException) {
                sessionDeletion = deletion
                throw cancelled
            } catch (error: Exception) {
                val details = error.message?.takeIf { it.isNotBlank() } ?: error.javaClass.simpleName
                sessionDeletion = deletion.copy(failure = details)
            } finally {
                sessionBusy = false
            }
        }
    }
    fun releaseArchivedSessions(hostId: String? = engine.state.value?.selectedHost) {
        if (sessionBusy) return
        if (releasingArchived) return
        val host = hostId ?: return
        releasingArchived = true
        archiveReleaseStatus = null
        archiveReleaseHost = host
        engine.command {
            try {
                val result = engine.core.releaseArchivedSessions(host)
                archiveReleaseStatus = getApplication<Application>().getString(
                    R.string.archived_release_result, result.reclaimed.toInt(), result.retained.toInt(), result.failed.toInt())
            } finally { releasingArchived = false }
        }
    }
    fun updateAgentMemoryLimit(bytes: ULong) {
        if (updatingMemoryLimit) return
        val hostId = form.id
        updatingMemoryLimit = true
        engine.command {
            try { engine.core.setAgentMemoryLimit(hostId, bytes) }
            finally { updatingMemoryLimit = false }
        }
    }
    private fun questionDraftKey(request: String) = "${engine.state.value?.selectedHost}/${engine.state.value?.selectedSession}/$request"
    fun questionValues(request: String): Map<String,String> = questionDrafts[questionDraftKey(request)] ?: emptyMap()
    fun setQuestionValue(request: String, field: String, value: String) {
        val key = questionDraftKey(request)
        val values = questionDrafts.getOrPut(key) { androidx.compose.runtime.mutableStateMapOf() }
        values[field] = value
        if (questionDrafts.size > 16) questionDrafts.keys.firstOrNull { it != key }?.let(questionDrafts::remove)
    }
    fun answerQuestion(question: QuestionInfo) {
        val host=engine.state.value?.selectedHost?:return
        val id = engine.state.value?.selectedAgent ?: return
        if (answeringQuestion || sending || interrupting || engine.state.value?.question?.id != question.id) return
        val targetContext = engine.state.value?.conversationContext.orEmpty()
        val startNavGen = currentChatNavigationGeneration
        val key = questionDraftKey(question.id)
        val answers = question.fields.map { QuestionAnswerInfo(it.id, questionDrafts[key]?.get(it.id).orEmpty()) }
        answeringQuestion = true
        engine.command {
            try {
                val confirmed = executeConfirmedSubmission(
                    conversationContext = targetContext,
                    navigationGeneration = startNavGen,
                    nextSequence = { ++submissionSequence },
                ) {
                    engine.core.answerQuestion(host, id, question.id, answers)
                    questionDrafts.remove(key)
                    true
                }
                if (confirmed != null) lastConfirmedSubmission = confirmed
            } finally {
                answeringQuestion = false
            }
        }
    }
    fun selectAgent(id: String) { val host=engine.state.value?.selectedHost?:return; engine.command { engine.core.selectAgent(host,id) } }
    fun sendPrompt(id: String) {
        val host=engine.state.value?.selectedHost?:return
        if (submissionLocked || answeringQuestion || interrupting || engine.state.value?.selectedAgent != id) return
        val value = draft.trim()
        val context = draftAgent
        val targetContext = engine.state.value?.conversationContext.orEmpty()
        val startNavGen = currentChatNavigationGeneration
        if ((value.isEmpty() && engine.state.value?.composer?.uploads.isNullOrEmpty() && engine.state.value?.composer?.skills?.selected.isNullOrEmpty()) || sending || copyingAttachments || skillBusy) return
        val sentFiles = engine.state.value?.composer?.uploads.orEmpty().map { it.localPath }.filter { it.isNotBlank() }.distinct()
        sendingAgents.add("$host/$id")
        engine.command {
            try {
                if (submissionLocked || engine.state.value?.selectedAgent != id) return@command
                val confirmed = executeConfirmedSubmission(
                    conversationContext = targetContext,
                    navigationGeneration = startNavGen,
                    nextSequence = { ++submissionSequence },
                ) {
                    engine.core.promptAgent(host, id, value)
                    sentFiles.forEach { java.io.File(it).delete() }
                    if (draftAgent == context && draft.trim() == value) draft = "" else if (context != null && agentDrafts[context]?.trim() == value) agentDrafts.remove(context)
                    true
                }
                if (confirmed != null) lastConfirmedSubmission = confirmed
            }
            finally { sendingAgents.remove("$host/$id") }
        }
    }
    fun interruptAgent(id: String) {
        val host=engine.state.value?.selectedHost?:return
        val state = engine.state.value ?: return
        if (submissionLocked || interrupting || state.selectedAgent != id || state.agentPause != AgentPauseStatus.RUNNING) return
        interruptingAgents.add("$host/$id")
        engine.command {
            try { engine.core.interruptAgent(host,id) }
            finally { interruptingAgents.remove("$host/$id") }
        }
    }
    fun selectModel(id: String, model: String, effort: String) { val host=engine.state.value?.selectedHost?:return; engine.command { engine.core.setChatModel(host,id, model, effort) } }
    fun selectChatSetting(id: String, setting: String, value: String) { val host=engine.state.value?.selectedHost?:return; engine.command { engine.core.setChatSetting(host,id, setting, value) } }
    fun reloadComposer() = engine.command { engine.core.reloadComposer() }
    fun refreshUsage() { if (engine.state.value?.composer?.ready == true) engine.command { engine.core.refreshAccountUsage() } }
    var skillBusy by mutableStateOf(false)
        private set
    fun refreshSkills(id: String) = engine.command { engine.core.refreshSkills(id) }
    fun selectSkill(id: String, path: String, selected: Boolean) {
        val host=engine.state.value?.selectedHost?:return
        if (sending || skillBusy || engine.state.value?.selectedAgent != id) return
        skillBusy = true
        engine.command { try { engine.core.selectSkill(host,id, path, selected) } finally { skillBusy = false } }
    }
    fun attachFiles(uris: List<Uri>) {
        val host=engine.state.value?.selectedHost?:return
        val id = engine.state.value?.selectedAgent ?: return
        if (copyingAttachments || sending || uris.isEmpty()) return
        copyingAttachments = true
        engine.command {
            try {
                for (uri in uris.take(5)) {
                    val file = cacheAttachment(getApplication(), uri)
                    engine.core.uploadAttachment(host,id, file.path, file.name, file.mime, null)
                }
            } finally { copyingAttachments = false }
        }
    }
    fun retryAttachment(file: UploadInfo) {
        val host=engine.state.value?.selectedHost?:return
        val id = engine.state.value?.selectedAgent ?: return
        engine.command { engine.core.uploadAttachment(host,id, file.localPath, file.file.name, file.file.mime, file.file.id) }
    }
    fun removeAttachment(file: UploadInfo) {
        val host=engine.state.value?.selectedHost?:return
        val id = engine.state.value?.selectedAgent ?: return
        engine.command { engine.core.removeAttachment(host,id, file.file.id); java.io.File(file.localPath).delete() }
    }
    fun terminalKey(id: String, key: String) {
        val host=engine.state.value?.selectedHost?:return
        if (engine.state.value?.selectedAgent == id) engine.command { engine.core.sendAgentKey(host,id, key) }
    }
    fun respond(id: String, request: String, choice: Int) {
        val host=engine.state.value?.selectedHost?:return
        if (engine.state.value?.selectedAgent != id) return
        engine.command { engine.core.respondApproval(host,id, request, choice.toUInt()) }
    }
    fun pauseAgent(id: String) {
        val host=engine.state.value?.selectedHost?:return
        val state = engine.state.value ?: return
        if (state.selectedAgent != id) return
        engine.command { engine.core.setAgentPaused(host,id, state.agentPause == AgentPauseStatus.RUNNING) }
    }
    fun promptAgent(id: String, text: String) {
        val host=engine.state.value?.selectedHost?:return
        if (submissionLocked || interrupting || engine.state.value?.selectedAgent != id) return
        engine.command { if (!submissionLocked && !interrupting && engine.state.value?.selectedAgent == id) engine.core.promptAgent(host,id, text) }
    }
    fun approve(pin: String) { val host=engine.state.value?.selectedHost?:return; engine.command { engine.core.approvePairing(host,pin) } }
    fun takeOver(enabled: Boolean) {
        val host=engine.state.value?.selectedHost?:return
        if(!enabled){pendingTakeoverOnStream = false;flushRemoteText?.invoke();hideTouchpad();releaseMouseButtons();releaseModifiers()}
        engine.command { engine.core.setTakeover(host,enabled) }
    }
    private fun showSplitDesktop() {
        // A new request can target an already open split hidden behind the task panel.
        desktopOpenSequence++
        autoDesktop = true
        settingsVisible = false
        hostEditorVisible = false
        changeLayout(DesktopLayout.Split)
    }
    fun openDesktop() {
        exitTakeover()
        showSplitDesktop()
    }
    fun takeOverDesktop() {
        val state = engine.state.value ?: return
        if (state.connection != ConnectionStatus.CONNECTED) return
        showSplitDesktop()
        if (state.desktop.status == DesktopStatus.STREAMING) {
            pendingTakeoverOnStream = false
            takeOver(true)
        } else {
            pendingTakeoverOnStream = true
        }
    }
    fun handoffDesktopToAgent() {
        if (handoffInProgress) return
        val state = engine.state.value ?: return
        val host = state.selectedHost ?: return
        val sessionId = state.selectedSession
        val agentId = state.selectedAgent
        val providerId = state.agents.find { it.id == agentId }?.agent
        val canAttachImage = agentId != null &&
            state.providers.any { it.id == providerId && it.attachments } &&
            state.composer.ready
        fun sameTarget(): Boolean {
            val current = engine.state.value ?: return false
            return current.selectedHost == host &&
                current.selectedSession == sessionId &&
                current.selectedAgent == agentId
        }
        pendingTakeoverOnStream = false
        exitTakeover()
        handoffInProgress = true
        viewModelScope.launch {
            try {
                val app = getApplication<Application>()
                val handoff = if (state.connection == ConnectionStatus.CONNECTED) {
                    try {
                        engine.core.captureDesktopHandoff(host)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        null
                    }
                } else {
                    null
                }
                if (!sameTarget()) return@launch
                var attachedScreenshot = false
                val png = handoff?.takeIf { it.available }?.screenshotPng?.takeIf { it.isNotEmpty() }
                if (png != null && agentId != null && canAttachImage) {
                    var cachedFile: java.io.File? = null
                    try {
                        val cached = cacheAttachmentBytes(
                            context = app,
                            bytes = png,
                            name = "desktop-handoff-${handoff.capturedMs}.png",
                            mime = "image/png",
                        )
                        cachedFile = java.io.File(cached.path)
                        if (!sameTarget()) {
                            cachedFile.delete()
                            return@launch
                        }
                        engine.core.uploadAttachment(host, agentId, cached.path, cached.name, cached.mime, null)
                        attachedScreenshot = true
                    } catch (e: CancellationException) {
                        cachedFile?.delete()
                        throw e
                    } catch (_: Exception) {
                        cachedFile?.delete()
                    }
                }
                if (!sameTarget()) return@launch
                if (handoff != null) {
                    val activeWindow = handoff.takeIf { it.available }?.activeWindowTitle
                    draft = buildHandoffDraft(
                        existingDraft = draft,
                        activeWindowTitle = activeWindow,
                        hintWithWindow = { title ->
                            app.getString(
                                if (attachedScreenshot) R.string.handoff_draft_with_window else R.string.handoff_draft_no_screenshot_with_window,
                                title,
                            )
                        },
                        genericHint = app.getString(
                            if (attachedScreenshot) R.string.handoff_draft_generic else R.string.handoff_draft_no_screenshot,
                        ),
                    )
                } else {
                    localError = app.getString(R.string.handoff_failed)
                }
                returnToChat()
            } catch (e: CancellationException) {
                throw e
            } finally {
                handoffInProgress = false
            }
        }
    }
    fun changeLayout(value: DesktopLayout) {
        if (value == DesktopLayout.Closed) { closeDesktop(); return }
        if (value == DesktopLayout.Floating || value == DesktopLayout.Docked) exitTakeover()
        if (layout != value) {
            if (value == DesktopLayout.Fullscreen) beforeFullscreen = if (layout == DesktopLayout.Closed) DesktopLayout.Split else layout
            releaseMouseButtons()
            releaseModifiers()
            if (target != 0L) DesktopInput.releaseInput(target)
            panMode = false
        }
        layout = value; autoDocked = false
        orientationRequest = if (value == DesktopLayout.Fullscreen) ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
            else ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
    }
    fun returnToChat() = changeLayout(beforeFullscreen)
    fun rotateDesktop(landscape: Boolean) { orientationRequest = if (landscape) ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT else ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE }
    fun closeDesktop() { val host=engine.state.value?.selectedHost?:return; orientationRequest = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED; autoDesktop = false; pendingTakeoverOnStream = false; exitTakeover(); layout = DesktopLayout.Closed; fitVideo(); engine.command { engine.core.stopDesktop(host) } }
    fun fitVideo() { zoom = 1f; panMode = false }
    fun exitTakeover() {
        pendingTakeoverOnStream = false
        flushRemoteText?.invoke()
        hideTouchpad()
        releaseMouseButtons()
        releaseModifiers()
        if (target != 0L) DesktopInput.releaseInput(target)
        if (engine.state.value?.desktop?.takeover == true) takeOver(false)
    }
    fun setPip(active: Boolean) {
        if (active && !inPip) { restoreLayout = layout; exitTakeover() }
        inPip = active
        pipTransition = false
        if (!active && layout == DesktopLayout.Closed) layout = restoreLayout
    }
    fun preparePip() { pipTransition = true; exitTakeover() }
    fun cancelPip() { pipTransition = false }
    fun videoReady(id: Long) { videoHost=engine.state.value?.selectedHost; target = id; if ((foreground || inPip) && showDesktop) retryDesktop() }
    fun videoGone(id: Long) { val host=videoHost?:return; if (target == id) { releaseMouseButtons(); target = 0; engine.command { engine.core.stopDesktop(host) } } }
    fun retryDesktop() {
        val host=engine.state.value?.selectedHost?:return
        val id = target
        if (id != 0L && engine.state.value?.connection == ConnectionStatus.CONNECTED) engine.command { engine.core.startDesktop(host,id.toULong()) }
    }
    fun onBackground(keepVideo: Boolean = false) { val host=engine.state.value?.selectedHost?:return; pendingTakeoverOnStream = false; releaseMouseButtons(); foreground = false; if (showDesktop && !keepVideo) { videoSuspended = true; exitTakeover(); engine.command { engine.core.stopDesktop(host) } } }
    fun onForeground() { foreground = true; if (engine.state.value?.connection == ConnectionStatus.CONNECTED && showDesktop && target != 0L && (videoSuspended || engine.state.value?.desktop?.status == DesktopStatus.IDLE)) { videoSuspended = false; retryDesktop() } }
    fun modifier(ctrl: Boolean) {
        flushRemoteText?.invoke()
        if (target == 0L) return
        if (ctrl) { ctrlHeld = !ctrlHeld; DesktopInput.key(target, 162, ctrlHeld, 0) }
        else { metaHeld = !metaHeld; DesktopInput.key(target, 91, metaHeld, 0) }
    }
    fun releaseModifiers() {
        if (target != 0L) {
            if (ctrlHeld) DesktopInput.key(target, 162, false, 0)
            if (metaHeld) DesktopInput.key(target, 91, false, 0)
        }
        ctrlHeld = false; metaHeld = false
    }
    fun sendText(text: String): Boolean = target != 0L && DesktopInput.text(target, text)
    fun pasteSynchronized(): Boolean {
        if (!engine.clipboardSyncEnabled || clipboardBusy || !foreground || target == 0L || engine.state.value?.desktop?.takeover != true) return false
        val clipboard=getApplication<Application>().getSystemService(android.content.Context.CLIPBOARD_SERVICE) as android.content.ClipboardManager
        val text=clipboard.primaryClip?.takeIf {it.itemCount>0}?.getItemAt(0)?.text?.toString() ?: return false
        if(text.toByteArray().size>256*1024)return false
        val host = engine.state.value?.selectedHost ?: return false
        val destination = target
        clipboardBusy = true
        engine.command { try {
            val platform = engine.core.writeClipboard(host, text)
            if (foreground && engine.clipboardSyncEnabled && target == destination && engine.state.value?.selectedHost == host && engine.state.value?.desktop?.takeover == true) {
                releaseModifiers()
                val modifier = if (platform == ClipboardPlatformInfo.MACOS) 91 else 162
                DesktopInput.key(destination, modifier, true, 0)
                DesktopInput.key(destination, 86, true, if (modifier == 91) 8 else 2)
                DesktopInput.key(destination, 86, false, if (modifier == 91) 8 else 2)
                DesktopInput.key(destination, modifier, false, 0)
            }
        } finally { clipboardBusy = false } }
        return true
    }
    fun hideTouchpad() { if(touchpadVisible){releaseMouseButtons();touchpadVisible=false} }
    fun toggleTouchpad() {
        if(touchpadVisible)hideTouchpad()
        else if(engine.state.value?.desktop?.takeover==true){releaseMouseButtons();touchpadVisible=true}
    }
    fun mouseButton(button: Int, down: Boolean) {
        if(down)flushRemoteText?.invoke()
        if (down && (!foreground || engine.state.value?.desktop?.takeover != true)) return
        val mask = 1 shl button
        if (target != 0L) DesktopInput.mouseButton(target, button, down)
        heldMouseButtons = if (down) heldMouseButtons or mask else heldMouseButtons and mask.inv()
    }
    fun releaseMouseButtons() { for (button in listOf(1, 2, 3)) if (heldMouseButtons and (1 shl button) != 0) mouseButton(button, false); pointerMotion.reset() }
    fun moveMouse(dx: Float, dy: Float, density: Float) {
        if (target == 0L || engine.state.value?.desktop?.takeover != true) return
        val d = pointerMotion.move(dx, dy, density)
        if (d.x != 0 || d.y != 0) DesktopInput.mouseMove(target, d.x, d.y)
    }
    fun wheelMouse(dy: Float, density: Float) {
        if (target == 0L || engine.state.value?.desktop?.takeover != true) return
        val amount = pointerMotion.scroll(dy, density)
        if (amount != 0) DesktopInput.scroll(target, 0, amount)
    }
    fun leftClick() { flushRemoteText?.invoke();if (target != 0L) { DesktopInput.mouseButton(target, 1, true); DesktopInput.mouseButton(target, 1, false) } }
    fun rightClick() { flushRemoteText?.invoke();if (target != 0L) { DesktopInput.mouseButton(target, 3, true); DesktopInput.mouseButton(target, 3, false) } }
    fun scroll(vertical: Int): Boolean {
        if (target == 0L || !foreground || engine.state.value?.desktop?.takeover != true) return false
        flushRemoteText?.invoke()
        return DesktopInput.scroll(target, 0, vertical)
    }
    fun desktopChord(modifierKey:Int,key:Int,mask:Int) {
        flushRemoteText?.invoke()
        if(target==0L||engine.state.value?.desktop?.takeover!=true)return
        DesktopInput.key(target,modifierKey,true,0)
        DesktopInput.key(target,key,true,mask);DesktopInput.key(target,key,false,mask)
        DesktopInput.key(target,modifierKey,false,0)
    }
    fun shortcut(key: Int, ctrl: Boolean = false) {
        flushRemoteText?.invoke()
        if (target == 0L) return
        if (ctrl || ctrlHeld) DesktopInput.key(target, 162, true, 0)
        if (metaHeld) DesktopInput.key(target, 91, true, 0)
        val modifiers = (if (ctrl || ctrlHeld) 2 else 0) or (if (metaHeld) 8 else 0)
        DesktopInput.key(target, key, true, modifiers)
        DesktopInput.key(target, key, false, modifiers)
        if (ctrl) DesktopInput.key(target, 162, false, 0)
        releaseModifiers()
    }

    fun resetSwarmContext(contextKey: String?) {
        if (swarmContextKey != contextKey) {
            swarmContextKey = contextKey
            swarmSnapshot = null
            swarmEtag = null
            swarmError = null
            swarmLoading = false
            swarmLoadingEarlier = false
            swarmPollInFlightCount = 0
            swarmAppliedGen = ++swarmPollGen
        }
    }

    suspend fun pollSwarm(hostId: String, sessionId: String, forceFull: Boolean = false) {
        val key = "$hostId/$sessionId"
        if (swarmContextKey != key) {
            resetSwarmContext(key)
        }
        if (swarmPollInFlightCount > 0 && !forceFull) return
        val gen = ++swarmPollGen
        swarmPollInFlightCount++
        if (forceFull) swarmError = null
        if ((swarmSnapshot == null && swarmError == null) || forceFull) swarmLoading = true
        try {
            val tag = if (forceFull || swarmSnapshot == null) null else swarmEtag
            val next = engine.core.antigravitySwarm(hostId, sessionId, tag, null)
            if (swarmContextKey != key || gen < swarmAppliedGen) return
            swarmAppliedGen = gen
            applyLatestSwarmSnapshot(next)
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            if (swarmContextKey == key && gen >= swarmAppliedGen) {
                swarmError = error.message ?: error.javaClass.simpleName
            }
        } finally {
            if (swarmContextKey == key) {
                swarmPollInFlightCount = (swarmPollInFlightCount - 1).coerceAtLeast(0)
                if (swarmPollInFlightCount == 0) swarmLoading = false
            }
        }
    }

    private fun applyLatestSwarmSnapshot(next: SwarmSnapshotInfo) {
        swarmError = null
        if (next.status == SwarmStatusInfo.UNCHANGED) {
            swarmEtag = next.etag.ifBlank { swarmEtag }
            return
        }
        swarmEtag = next.etag.ifBlank { null }
        val previous = swarmSnapshot
        swarmSnapshot = if (
            next.status == SwarmStatusInfo.READY &&
            previous != null &&
            previous.status == SwarmStatusInfo.READY &&
            previous.swarmId == next.swarmId &&
            previous.messagesOffset < next.messagesOffset
        ) {
            mergeEarlierSwarmMessages(next, previous)
        } else {
            next
        }
    }

    suspend fun observeSwarm(hostId: String, sessionId: String, expanded: Boolean) {
        val key = "$hostId/$sessionId"
        resetSwarmContext(key)
        try {
            val stream = engine.core.subscribeSwarm(hostId, sessionId, expanded)
            if (stream == null) {
                while (swarmContextKey == key) {
                    pollSwarm(hostId, sessionId)
                    kotlinx.coroutines.delay(if (expanded) 2_500L else 10_000L)
                }
                return
            }
            try {
                while (swarmContextKey == key) {
                    val update = stream.next() ?: break
                    if (swarmContextKey != key) break
                    swarmAppliedGen = ++swarmPollGen
                    applyLatestSwarmSnapshot(update)
                }
            } finally {
                stream.cancelSubscription()
                stream.close()
            }
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            if (swarmContextKey == key) swarmError = error.message ?: error.javaClass.simpleName
        }
    }

    fun loadEarlierSwarmMessages(hostId: String, sessionId: String) {
        val current = swarmSnapshot ?: return
        if (swarmLoadingEarlier || current.status != SwarmStatusInfo.READY || current.messagesOffset == 0u) return
        val key = "$hostId/$sessionId"
        swarmLoadingEarlier = true
        viewModelScope.launch {
            try {
                val older = engine.core.antigravitySwarm(hostId, sessionId, null, current.messagesOffset)
                if (swarmContextKey == key && older.status == SwarmStatusInfo.READY) {
                    val latest = swarmSnapshot
                    if (latest != null && latest.swarmId == older.swarmId) {
                        swarmSnapshot = mergeEarlierSwarmMessages(latest, older)
                    }
                }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                if (swarmContextKey == key) swarmError = error.message ?: error.javaClass.simpleName
            } finally {
                if (swarmContextKey == key) swarmLoadingEarlier = false
            }
        }
    }
}
