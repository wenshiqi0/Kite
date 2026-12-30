package io.github.wenshiqi0.kite.data

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.core.content.ContextCompat
import io.github.wenshiqi0.kite.ConnectionService
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.core.ConnectionStatus
import io.github.wenshiqi0.kite.core.CoreObserver
import io.github.wenshiqi0.kite.core.CoreSnapshot
import io.github.wenshiqi0.kite.core.DesktopStatus
import io.github.wenshiqi0.kite.core.KiteCore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.withContext
import kotlinx.coroutines.channels.Channel
import io.github.wenshiqi0.kite.ui.AutoAckSuppression
import io.github.wenshiqi0.kite.ui.ChatTimelineState
import io.github.wenshiqi0.kite.ui.applyOptimisticNoticeUpdateWithRollback
import io.github.wenshiqi0.kite.ui.canAutoAcknowledgeSessionNotice
import io.github.wenshiqi0.kite.core.AgentNoticeInfo
import java.io.File
import java.util.concurrent.CopyOnWriteArraySet

/** One process-wide Core and observer; no Activity-owned domain state. */
class CoreController(private val context: Context) {
    private val resourceNotifications = ResourceNotifications(context)
    val agentNotifications=AgentNotifications(context)
    val systemPush=SystemPush(context,this)
    val notificationInbox=MutableStateFlow<List<AgentNoticeInfo>>(emptyList())
    var notificationNavigationActive by androidx.compose.runtime.mutableStateOf(false)
    var stagedNoticeId:String?=null
    @Volatile private var visible=false
    @Volatile private var latestObserved: CoreSnapshot? = null
    private val autoAckSuppressions = CopyOnWriteArraySet<AutoAckSuppression>()
    private var noticeRevision:ULong?=null
    private var refreshingNotices=false
    private var refreshNoticesAgain=false
    fun visible(value:Boolean){visible=value;if(value){networkMonitor.refresh();refreshAgentNotifications();systemPush.refresh()}}
    fun latestSelection(): Pair<String?, String?> =
        (latestObserved ?: current.value)?.let { it.selectedHost to it.selectedSession } ?: (null to null)
    fun suppressAutoAckSession(hostId: String, sessionId: String) {
        if (hostId.isNotEmpty() && sessionId.isNotEmpty()) {
            autoAckSuppressions.add(AutoAckSuppression.Session(hostId, sessionId))
        }
    }
    fun suppressAutoAckNotice(hostId: String, noticeId: String) {
        if (hostId.isNotEmpty() && noticeId.isNotEmpty()) {
            autoAckSuppressions.add(AutoAckSuppression.Notice(hostId, noticeId))
        }
    }
    fun clearAutoAckSuppression(hostId: String, sessionId: String? = null, noticeId: String? = null) {
        autoAckSuppressions.removeIf { suppressed ->
            if (suppressed.hostId != hostId) return@removeIf false
            when (suppressed) {
                is AutoAckSuppression.Session -> sessionId.isNullOrEmpty() || suppressed.sessionId == sessionId
                is AutoAckSuppression.Notice -> !noticeId.isNullOrEmpty() && suppressed.noticeId == noticeId
            }
        }
    }
    fun stageNotification(id:String){stagedNoticeId=id;notificationNavigationActive=true}
    fun enableAgentNotifications(value:Boolean){agentNotifications.enable(value);systemPush.enabledChanged(value);refreshAgentNotifications()}
    fun markAllNotificationsRead() {
        command {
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
        val sessionNoticeIds = notificationInbox.value
            .filter { it.hostId == hostId && it.sessionId == sessionId }
            .mapTo(HashSet()) { it.id }
        sessionNoticeIds.forEach { id ->
            clearAutoAckSuppression(hostId, sessionId, noticeId = id)
            agentNotifications.cancel(id)
        }
        refreshAgentNotifications()
    }
    fun markSessionNotificationsRead(hostId: String, sessionId: String) {
        command { markSessionNotificationsReadNow(hostId, sessionId) }
    }
    fun refreshAgentNotifications(){
        if(current.value?.initialized!=true)return
        if(refreshingNotices){refreshNoticesAgain=true;return}
        refreshingNotices=true
        command{
          try {
            val notices = withContext(Dispatchers.Default) { core.notifications() }
            notificationInbox.value = notices
            val latest = notices.distinctBy { it.hostId to it.sessionId }.map { it.id }.toSet()
            val read = mutableListOf<String>()
            val alerted = mutableListOf<String>()
            val now = System.currentTimeMillis()
            for (notice in notices) {
                val state = latestObserved ?: current.value ?: break
                val selectedConn = state.hostConnections.firstOrNull { it.hostId == state.selectedHost }?.connection ?: state.connection
                val reading = canAutoAcknowledgeSessionNotice(
                    visible = visible,
                    navigationActive = notificationNavigationActive,
                    suppressions = autoAckSuppressions,
                    selectedHostId = state.selectedHost,
                    selectedSessionId = state.selectedSession,
                    selectedHostConnection = selectedConn,
                    noticeHostId = notice.hostId,
                    noticeSessionId = notice.sessionId,
                    noticeId = notice.id,
                )
                if (reading && !notice.read) {
                    read.add(notice.id)
                    agentNotifications.cancel(notice.id)
                } else if (!notice.alerted && (notice.read || notice.id !in latest ||
                        now - notice.createdMs > 3_600_000 || agentNotifications.deliver(notice))) {
                    alerted.add(notice.id)
                }
            }
            if (read.isNotEmpty() || alerted.isNotEmpty()) {
                core.acknowledgeNotifications(read, alerted)
                if (read.isNotEmpty()) {
                    val readIds = read.toHashSet()
                    notificationInbox.value = notificationInbox.value.map {
                        if (it.id in readIds && !it.read) it.copy(read = true) else it
                    }
                }
            }
          } finally { refreshingNotices=false;if(refreshNoticesAgain){refreshNoticesAgain=false;refreshAgentNotifications()} }
        }
    }
    suspend fun presentNotice(notice:AgentNoticeInfo) {
        val state=latestObserved?:current.value
        val selectedConn = state?.hostConnections?.firstOrNull { it.hostId == state.selectedHost }?.connection ?: state?.connection
        val reading = canAutoAcknowledgeSessionNotice(
            visible = visible,
            navigationActive = notificationNavigationActive,
            suppressions = autoAckSuppressions,
            selectedHostId = state?.selectedHost,
            selectedSessionId = state?.selectedSession,
            selectedHostConnection = selectedConn,
            noticeHostId = notice.hostId,
            noticeSessionId = notice.sessionId,
            noticeId = notice.id,
        )
        if(reading||notice.read){core.acknowledgeNotification(notice.id,true,true);agentNotifications.cancel(notice.id)}
        else if(!notice.alerted){
            if(System.currentTimeMillis()-notice.createdMs>3_600_000||agentNotifications.deliver(notice))core.acknowledgeNotification(notice.id,false,true)
        }
    }
    private val audioPreferences=context.getSharedPreferences("desktop-audio",Context.MODE_PRIVATE)
    var desktopAudioEnabled by androidx.compose.runtime.mutableStateOf(audioPreferences.getBoolean("enabled",true))
        private set
    fun setDesktopAudio(enabled:Boolean){desktopAudioEnabled=enabled;audioPreferences.edit().putBoolean("enabled",enabled).apply()}
    private val clipboardPreferences = context.getSharedPreferences("clipboard-bridge", Context.MODE_PRIVATE)
    var clipboardSyncEnabled by androidx.compose.runtime.mutableStateOf(clipboardPreferences.getBoolean("enabled",false))
        private set
    var clipboardProblem by androidx.compose.runtime.mutableStateOf<String?>(null)
    fun setClipboardSync(enabled: Boolean) {clipboardSyncEnabled=enabled;clipboardPreferences.edit().putBoolean("enabled",enabled).apply();clipboardProblem=null}
    private val main = Handler(Looper.getMainLooper())
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val current = MutableStateFlow<CoreSnapshot?>(null)
    val state = current.asStateFlow()
    val platformError = MutableStateFlow<String?>(null)
    val timeline=ChatTimelineState()
    private val conversationRequests=Channel<Unit>(Channel.CONFLATED)
    private var requestedConversation:Pair<String,ULong>?=null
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
                    val previous=current.value
                    current.value = snapshot
                    resourceNotifications.observe(snapshot, visible)
                    if (snapshot.initialized && (previous?.initialized != true ||
                            previous.hostConnections.size != snapshot.hostConnections.size ||
                            previous.hostConnections.indices.any { i ->
                                val before = previous.hostConnections[i]
                                val after = snapshot.hostConnections[i]
                                before.hostId != after.hostId || before.connection != after.connection
                            })) {
                        systemPush.refresh()
                    }
                    val selectedHost = snapshot.selectedHost
                    val selectedSession = snapshot.selectedSession
                    val selectionChanged = previous?.selectedHost != selectedHost || previous?.selectedSession != selectedSession
                    if (selectionChanged && !notificationNavigationActive && selectedHost != null && selectedSession != null) {
                        // Prune suppressions for previously failed targets that are no longer selected,
                        // while preserving any suppression whose target remains selected.
                        autoAckSuppressions.removeIf { suppressed ->
                            !suppressed.matches(selectedHost, selectedSession)
                        }
                    }
                    if(snapshot.initialized&&(noticeRevision!=snapshot.notificationRevision||selectionChanged)){noticeRevision=snapshot.notificationRevision;refreshAgentNotifications()}
                    val requested=snapshot.conversationContext to snapshot.conversationRevision
                    if(requestedConversation!=requested){requestedConversation=requested;conversationRequests.trySend(Unit)}
                    refreshForeground(snapshot)
                }
            }
        }
    })

    private val networkMonitor = ConnectionNetworkMonitor(context, main) { available -> core.networkChanged(available) }

    init {
        scope.launch{while(true){kotlinx.coroutines.delay(30_000);systemPush.refresh()}}
        scope.launch {
            for(signal in conversationRequests) {
                try {
                    timeline.synchronize { context, revision ->
                        withContext(Dispatchers.Default) { core.conversationSince(context, revision) }
                    }
                }catch(e:CancellationException){throw e}
                catch(e:Exception){platformError.value=context.getString(R.string.error_action)+"\n"+(e.message?:e.javaClass.simpleName)}
            }
        }
    }

    fun initialize() = command {
        try {
            core.initialize(File(context.filesDir, "core").absolutePath, "kite@${Build.MODEL}", HostStore(context).legacyData())
            core.restoreConnection()
        } finally { main.post { initializing = false; current.value?.let(::refreshForeground) } }
    }

    fun command(action: suspend () -> Unit) {
        scope.launch {
            try { action() } catch(e:CancellationException){throw e} catch (e: Exception) {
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
