package io.github.wenshiqi0.kite.data

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.ContextCompat
import io.github.wenshiqi0.kite.ConnectionService
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AgentNoticeInfo
import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.core.ConnectionStatus
import io.github.wenshiqi0.kite.core.CoreObserver
import io.github.wenshiqi0.kite.core.CoreSnapshot
import io.github.wenshiqi0.kite.core.DesktopStatus
import io.github.wenshiqi0.kite.core.KiteCore
import io.github.wenshiqi0.kite.ui.ChatTimelineState
import io.github.wenshiqi0.kite.ui.applyOptimisticNoticeUpdateWithRollback
import io.github.wenshiqi0.kite.ui.synchronizeTimelineUntilApplied
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File

/** One process-wide Core and observer; no Activity-owned domain state. */
class CoreController(private val context: Context) {
    private val resourceNotifications = ResourceNotifications(context)
    val agentNotifications = AgentNotifications(context)
    val systemPush = SystemPush(context, this)
    val notificationInbox = MutableStateFlow<List<AgentNoticeInfo>>(emptyList())
    var notificationNavigationActive by mutableStateOf(false)
    var stagedNoticeId: String? = null
    @Volatile private var visible = false
    var appVisible by mutableStateOf(false)
        private set
    @Volatile private var latestObserved: CoreSnapshot? = null
    private var noticeRevision: ULong? = null
    private var refreshingNotices = false
    private var refreshNoticesAgain = false
    private var inboxMutationGeneration = 0L
    private var desiredViewingTarget: Pair<String, String>? = null
    private var dispatchedViewingTarget: Pair<String, String>? = null
    private var activeSyncErrorMessage: String? = null

    fun visible(value: Boolean) {
        visible = value
        appVisible = value
        if (value) {
            networkMonitor.refresh()
            refreshAgentNotifications()
            systemPush.refresh()
        } else {
            updateViewingConversation(null, null, visible = false)
        }
    }

    fun latestSelection(): Pair<String?, String?> =
        (latestObserved ?: current.value)?.let { it.selectedHost to it.selectedSession } ?: (null to null)

    /**
     * Reports whether the user is actively viewing `(hostId, sessionId)` so Rust Core
     * owns auto-acknowledge for the visible conversation (U4).
     */
    fun updateViewingConversation(hostId: String?, sessionId: String?, visible: Boolean) {
        val target = if (visible && !hostId.isNullOrEmpty() && !sessionId.isNullOrEmpty()) {
            hostId to sessionId
        } else {
            null
        }
        desiredViewingTarget = target
        viewingRequests.trySend(Unit)
    }

    fun stageNotification(id: String) {
        stagedNoticeId = id
        notificationNavigationActive = true
    }

    fun enableAgentNotifications(value: Boolean) {
        agentNotifications.enable(value)
        systemPush.enabledChanged(value)
        refreshAgentNotifications()
    }

    fun markAllNotificationsRead() {
        command {
            inboxMutationGeneration += 1L
            applyOptimisticNoticeUpdateWithRollback(
                readCurrent = { notificationInbox.value },
                writeCurrent = { notificationInbox.value = it },
                optimisticTransform = { list -> list.map { if (!it.read) it.copy(read = true) else it } },
                commitToCore = { core.markAllNotificationsRead() },
                resyncFromCore = { withContext(Dispatchers.Default) { core.notifications() } },
            )
            notificationInbox.value.forEach { agentNotifications.cancel(it.id) }
            refreshAgentNotifications()
        }
    }

    suspend fun markSessionNotificationsReadNow(hostId: String, sessionId: String) {
        if (hostId.isEmpty() || sessionId.isEmpty()) return
        inboxMutationGeneration += 1L
        applyOptimisticNoticeUpdateWithRollback(
            readCurrent = { notificationInbox.value },
            writeCurrent = { notificationInbox.value = it },
            optimisticTransform = { list ->
                list.map {
                    if (it.hostId == hostId && it.sessionId == sessionId && !it.read) it.copy(read = true) else it
                }
            },
            commitToCore = { core.markSessionNotificationsRead(hostId, sessionId) },
            resyncFromCore = { withContext(Dispatchers.Default) { core.notifications() } },
        )
        notificationInbox.value
            .filter { it.hostId == hostId && it.sessionId == sessionId }
            .forEach { agentNotifications.cancel(it.id) }
        refreshAgentNotifications()
    }

    suspend fun acknowledgeNotificationNow(id: String, read: Boolean = true, alerted: Boolean = true) {
        if (id.isEmpty()) return
        inboxMutationGeneration += 1L
        if (read) {
            applyOptimisticNoticeUpdateWithRollback(
                readCurrent = { notificationInbox.value },
                writeCurrent = { notificationInbox.value = it },
                optimisticTransform = { list ->
                    list.map { if (it.id == id && !it.read) it.copy(read = true, alerted = alerted || it.alerted) else it }
                },
                commitToCore = { core.acknowledgeNotification(id, true, alerted) },
                resyncFromCore = { withContext(Dispatchers.Default) { core.notifications() } },
            )
            agentNotifications.cancel(id)
        } else {
            core.acknowledgeNotification(id, false, alerted)
        }
        refreshAgentNotifications()
    }

    fun markSessionNotificationsRead(hostId: String, sessionId: String) {
        command { markSessionNotificationsReadNow(hostId, sessionId) }
    }

    fun refreshAgentNotifications() {
        if (current.value?.initialized != true) return
        if (refreshingNotices) {
            refreshNoticesAgain = true
            return
        }
        refreshingNotices = true
        command {
            try {
                val readGen = inboxMutationGeneration
                val notices = withContext(Dispatchers.Default) { core.notifications() }
                // Guard against stale in-flight responses racing with newer optimistic mark-read mutations.
                if (inboxMutationGeneration != readGen) {
                    refreshNoticesAgain = true
                    return@command
                }
                notificationInbox.value = notices
                val latest = notices.distinctBy { it.hostId to it.sessionId }.map { it.id }.toSet()
                val alerted = mutableListOf<String>()
                val now = System.currentTimeMillis()
                for (notice in notices) {
                    if (notice.read) {
                        agentNotifications.cancel(notice.id)
                        if (!notice.alerted) alerted.add(notice.id)
                    } else if (!notice.alerted && (
                            notice.id !in latest ||
                                now - notice.createdMs > 3_600_000 ||
                                agentNotifications.deliver(notice)
                            )
                    ) {
                        alerted.add(notice.id)
                    }
                }
                if (alerted.isNotEmpty()) {
                    core.acknowledgeNotifications(emptyList(), alerted)
                }
            } finally {
                refreshingNotices = false
                if (refreshNoticesAgain) {
                    refreshNoticesAgain = false
                    refreshAgentNotifications()
                }
            }
        }
    }

    suspend fun presentNotice(notice: AgentNoticeInfo) {
        if (notice.read) {
            agentNotifications.cancel(notice.id)
            if (!notice.alerted) core.acknowledgeNotification(notice.id, true, true)
        } else if (!notice.alerted) {
            if (System.currentTimeMillis() - notice.createdMs > 3_600_000 || agentNotifications.deliver(notice)) {
                core.acknowledgeNotification(notice.id, false, true)
            }
        }
    }

    private val audioPreferences = context.getSharedPreferences("desktop-audio", Context.MODE_PRIVATE)
    var desktopAudioEnabled by mutableStateOf(audioPreferences.getBoolean("enabled", true))
        private set
    fun setDesktopAudio(enabled: Boolean) {
        desktopAudioEnabled = enabled
        audioPreferences.edit().putBoolean("enabled", enabled).apply()
    }

    private val clipboardPreferences = context.getSharedPreferences("clipboard-bridge", Context.MODE_PRIVATE)
    var clipboardSyncEnabled by mutableStateOf(clipboardPreferences.getBoolean("enabled", false))
        private set
    var clipboardProblem by mutableStateOf<String?>(null)
    fun setClipboardSync(enabled: Boolean) {
        clipboardSyncEnabled = enabled
        clipboardPreferences.edit().putBoolean("enabled", enabled).apply()
        clipboardProblem = null
    }

    private val main = Handler(Looper.getMainLooper())
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val current = MutableStateFlow<CoreSnapshot?>(null)
    val state = current.asStateFlow()
    val platformError = MutableStateFlow<String?>(null)
    val timeline = ChatTimelineState()
    private val conversationRequests = Channel<Unit>(Channel.CONFLATED)
    private val viewingRequests = Channel<Unit>(Channel.CONFLATED)
    private var lastRevision: ULong? = null
    private var foregroundWanted = false
    private var foregroundRequested = false
    private var service: ConnectionService? = null
    private var initializing = true

    private val attachments = MessageAttachmentCache(context.filesDir, context.cacheDir)

    internal suspend fun messageCover(conversation: String, attachment: AttachmentInfo) =
        attachments.cover(conversation, attachment) { core.chatThumbnail(conversation, attachment.id) }

    suspend fun generatedImage(conversation: String, id: String): File =
        attachments.original(conversation, id, 0uL, generated = true) { core.chatImage(conversation, id) }

    suspend fun messageAttachment(conversation: String, attachment: AttachmentInfo): File =
        if (attachment.generatedImage) generatedImage(conversation, attachment.id)
        else cachedAttachment(conversation, attachment.id, attachment.size)

    suspend fun toolText(conversation: String, id: String): String = withContext(Dispatchers.IO) {
        cachedAttachment(conversation, id, 0uL).readText()
    }

    private suspend fun cachedAttachment(conversation: String, id: String, expectedSize: ULong): File =
        attachments.original(conversation, id, expectedSize, generated = false) { core.chatAttachment(conversation, id) }

    val core = KiteCore(DeviceKeyStore(context), object : CoreObserver {
        private val lock = Any()
        private var pending: CoreSnapshot? = null

        override fun stateChanged(snapshot: CoreSnapshot) {
            // FFI callbacks can arrive concurrently. Keep the newest complete
            // snapshot and post at most one delivery to the main looper.
            synchronized(lock) {
                val latest = latestObserved
                if (latest == null || snapshot.revision > latest.revision) latestObserved = snapshot
                val queued = pending
                if (queued == null || snapshot.revision > queued.revision) pending = snapshot
                if (queued != null) return
            }
            main.post {
                val snapshot = synchronized(lock) { pending.also { pending = null } } ?: return@post
                if (lastRevision == null || snapshot.revision > lastRevision!!) {
                    lastRevision = snapshot.revision
                    timeline.prepareContext(snapshot.conversationContext)
                    val previous = current.value
                    current.value = snapshot
                    resourceNotifications.observe(snapshot, visible)
                    val hostConnectivityChanged = previous?.initialized != true ||
                        previous.hostConnections.size != snapshot.hostConnections.size ||
                        previous.hostConnections.indices.any { i ->
                            val before = previous.hostConnections[i]
                            val after = snapshot.hostConnections[i]
                            before.hostId != after.hostId || before.connection != after.connection
                        }
                    if (snapshot.initialized && hostConnectivityChanged) {
                        systemPush.refresh()
                    }
                    val selectionChanged = previous?.selectedHost != snapshot.selectedHost ||
                        previous?.selectedSession != snapshot.selectedSession
                    val hostConnectedTransition = snapshot.hostConnections.any { after ->
                        after.connection == ConnectionStatus.CONNECTED &&
                            previous?.hostConnections?.firstOrNull { it.hostId == after.hostId }?.connection != ConnectionStatus.CONNECTED
                    }
                    if (snapshot.initialized && (noticeRevision != snapshot.notificationRevision || selectionChanged || hostConnectedTransition)) {
                        noticeRevision = snapshot.notificationRevision
                        refreshAgentNotifications()
                    }
                    if (snapshot.initialized && previous?.initialized != true) {
                        viewingRequests.trySend(Unit)
                    }
                    // Applied-state sync (M1 / A-C1): compare desired snapshot revision against timeline's actual applied state.
                    if (timeline.needsSync(snapshot.conversationContext, snapshot.conversationRevision)) {
                        conversationRequests.trySend(Unit)
                    }
                    refreshForeground(snapshot)
                }
            }
        }
    })

    private val networkMonitor = ConnectionNetworkMonitor(context, main) { available -> core.networkChanged(available) }

    init {
        scope.launch {
            while (true) {
                kotlinx.coroutines.delay(30_000)
                systemPush.refresh()
            }
        }
        scope.launch {
            for (signal in viewingRequests) {
                if (current.value?.initialized != true) continue
                val target = desiredViewingTarget
                val previous = dispatchedViewingTarget
                if (target == previous) continue
                try {
                    if (target != null) {
                        core.setViewing(target.first, target.second, true)
                    } else if (previous != null) {
                        core.setViewing(previous.first, previous.second, false)
                    } else {
                        core.setViewing("", "", false)
                    }
                    dispatchedViewingTarget = target
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                    // Visibility reporting is best-effort; next lifecycle or selection tick reconciles.
                }
            }
        }
        scope.launch {
            for (signal in conversationRequests) {
                synchronizeTimelineUntilApplied(
                    timeline = timeline,
                    readDesired = {
                        current.value?.let { it.conversationContext to it.conversationRevision }
                    },
                    readDelta = { context, revision ->
                        withContext(Dispatchers.Default) { core.conversationSince(context, revision) }
                    },
                    waitBackoff = { delayMs ->
                        withTimeoutOrNull(delayMs) { conversationRequests.receive() }
                    },
                    onError = { error, consecutiveErrors ->
                        if (consecutiveErrors >= 3) {
                            val message = context.getString(R.string.error_action) + "\n" +
                                (error.message ?: error.javaClass.simpleName)
                            activeSyncErrorMessage = message
                            platformError.value = message
                        }
                    },
                    onRecovered = {
                        val shown = activeSyncErrorMessage
                        if (shown != null && platformError.value == shown) {
                            platformError.value = null
                        }
                        activeSyncErrorMessage = null
                    },
                )
            }
        }
    }

    fun initialize() = command {
        try {
            core.initialize(File(context.filesDir, "core").absolutePath, "kite@${Build.MODEL}", HostStore(context).legacyData())
            core.restoreConnection()
        } finally {
            main.post {
                initializing = false
                current.value?.let(::refreshForeground)
            }
        }
    }

    fun command(action: suspend () -> Unit) {
        scope.launch {
            try {
                action()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                platformError.value = context.getString(R.string.error_action) + "\n" + (e.message ?: e.javaClass.simpleName)
                current.value?.let(::refreshForeground)
            }
        }
    }

    fun ensureForeground() {
        foregroundWanted = true
        if (!foregroundRequested) {
            foregroundRequested = true
            try {
                ContextCompat.startForegroundService(context, Intent(context, ConnectionService::class.java))
            } catch (e: Exception) {
                foregroundRequested = false
                platformError.value = e.javaClass.simpleName
            }
        }
    }

    fun foregroundReady(instance: ConnectionService) {
        service = instance
        foregroundRequested = true
        if (!foregroundWanted && !initializing) instance.stopSelf()
        else instance.setVideoActive(current.value?.desktop?.status == DesktopStatus.STREAMING)
    }

    fun foregroundStopped(instance: ConnectionService) {
        if (service === instance) {
            service = null
            foregroundRequested = false
            if (foregroundWanted) ensureForeground()
        }
    }

    fun foregroundTimedOut() {
        foregroundWanted = false
        command { core.disconnectAll() }
    }

    private fun refreshForeground(snapshot: CoreSnapshot) {
        service?.setReconnecting(snapshot.hostConnections.any { it.connection == ConnectionStatus.RECONNECTING })
        service?.setVideoActive(snapshot.desktop.status == DesktopStatus.STREAMING || snapshot.desktop.status == DesktopStatus.STARTING)
        if (snapshot.hostConnections.any { it.connection in listOf(ConnectionStatus.CONNECTING, ConnectionStatus.RECONNECTING, ConnectionStatus.CONNECTED) }) {
            ensureForeground()
        } else if (!initializing) {
            foregroundWanted = false
            // Do not cancel a pending startForegroundService before onCreate promotes it.
            service?.stopSelf()
        }
    }
}
