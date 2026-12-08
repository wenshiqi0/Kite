package io.github.wenshiqi0.kite.data

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import com.google.firebase.FirebaseApp
import com.google.firebase.FirebaseOptions
import com.google.firebase.messaging.FirebaseMessaging
import io.github.wenshiqi0.kite.core.ConnectionStatus
import io.github.wenshiqi0.kite.core.KiteException
import io.github.wenshiqi0.kite.core.PushChannelKind
import io.github.wenshiqi0.kite.core.PushPrivacyMode
import io.github.wenshiqi0.kite.core.PushRegistrationRequestInfo
import io.github.wenshiqi0.kite.ui.PushChannelOption
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import java.util.UUID

/** Native SDK lifecycle and self-hosted endpoint preferences; registration/validation go through Core. */
class SystemPush(private val context: Context, private val engine: CoreController) {
    private val preferences = context.getSharedPreferences("system-push", Context.MODE_PRIVATE)
    private val deviceId = preferences.getString("device", null)
        ?: UUID.randomUUID().toString().also { preferences.edit().putString("device", it).apply() }
    private var token = preferences.getString("token", null)
    private var registered: String? = null
    private var busy = false
    private var requesting = false
    private var sdkRegistered = false
    private var retryAt = 0L

    var status by mutableStateOf(Status.UNCONFIGURED)
        private set
    var channel by mutableStateOf(PushChannelOption.fromWireId(preferences.getString("channel", null)))
        private set
    var endpoint by mutableStateOf(preferences.getString("endpoint", "").orEmpty())
        private set
    var lastError by mutableStateOf<String?>(null)
        private set

    enum class Status {
        UNCONFIGURED,
        NO_PLAY_SERVICES,
        PERMISSION,
        REGISTERING,
        HOST_UNCONFIGURED,
        READY,
        RETRY,
        DISABLED,
        INVALID_ENDPOINT,
    }

    private fun PushChannelOption.toCoreKind(): PushChannelKind = when (this) {
        PushChannelOption.FCM -> PushChannelKind.FCM
        PushChannelOption.NTFY -> PushChannelKind.NTFY
        PushChannelOption.UNIFIED_PUSH -> PushChannelKind.UNIFIED_PUSH
    }

    private fun connectedHosts(): List<String> = engine.state.value?.hostConnections
        ?.filter { it.connection == ConnectionStatus.CONNECTED }
        ?.map { it.hostId }
        ?.sorted()
        .orEmpty()

    private fun messaging(): FirebaseMessaging? {
        val options = FirebaseOptions.fromResource(context) ?: return null
        if (FirebaseApp.getApps(context).isEmpty()) FirebaseApp.initializeApp(context, options)
        return FirebaseMessaging.getInstance()
    }

    fun selectChannel(option: PushChannelOption) {
        if (channel == option) return
        val previous = channel
        channel = option
        preferences.edit().putString("channel", option.wireId).apply()
        registered = null
        lastError = null
        retryAt = 0L
        if (previous.selfHosted && !option.selfHosted && connectedHosts().isNotEmpty()) {
            engine.scope.launch {
                runCatching {
                    engine.core.registerPushChannel(
                        PushRegistrationRequestInfo(
                            deviceId = deviceId,
                            channel = previous.toCoreKind(),
                            token = null,
                            projectId = "",
                            endpoint = null,
                            privacyMode = PushPrivacyMode.GENERIC,
                        ),
                    )
                }
            }
        }
        refresh()
    }

    fun saveSelfHostedEndpoint(option: PushChannelOption, rawEndpoint: String) {
        require(option.selfHosted)
        val trimmed = rawEndpoint.trim()
        channel = option
        endpoint = trimmed
        preferences.edit()
            .putString("channel", option.wireId)
            .putString("endpoint", trimmed)
            .apply()
        registered = null
        lastError = null
        retryAt = 0L
        if (trimmed.isEmpty()) {
            revokeSelfHosted(option)
            status = if (engine.agentNotifications.enabled) Status.UNCONFIGURED else Status.DISABLED
            return
        }
        status = Status.UNCONFIGURED
        refresh()
    }

    fun clearSelfHostedEndpoint() {
        val current = channel
        endpoint = ""
        preferences.edit().remove("endpoint").apply()
        registered = null
        lastError = null
        retryAt = 0L
        if (current.selfHosted) revokeSelfHosted(current)
        refresh()
    }

    private fun revokeSelfHosted(option: PushChannelOption) {
        if (connectedHosts().isEmpty()) return
        engine.scope.launch {
            runCatching {
                engine.core.registerPushChannel(
                    PushRegistrationRequestInfo(
                        deviceId = deviceId,
                        channel = option.toCoreKind(),
                        token = null,
                        projectId = "",
                        endpoint = null,
                        privacyMode = PushPrivacyMode.GENERIC,
                    ),
                )
            }
        }
    }

    fun tokenChanged(value: String) {
        token = value
        preferences.edit().putString("token", value).apply()
        if (!channel.selfHosted) {
            registered = null
            refresh()
        }
    }

    fun refresh() {
        if (!engine.agentNotifications.enabled) {
            status = Status.DISABLED
            return
        }
        if (!engine.agentNotifications.permissionGranted()) {
            status = Status.PERMISSION
            return
        }
        if (channel.selfHosted) {
            refreshSelfHosted()
        } else {
            refreshFcm()
        }
    }

    private fun refreshSelfHosted() {
        val activeChannel = channel
        val url = endpoint.trim()
        if (url.isEmpty()) {
            status = Status.UNCONFIGURED
            lastError = null
            return
        }
        if (System.currentTimeMillis() < retryAt) return
        val hosts = connectedHosts()
        if (hosts.isEmpty()) {
            registered = null
            return
        }
        val key = "${activeChannel.wireId}/$hosts/$url"
        if (registered == key || busy) return
        busy = true
        status = Status.REGISTERING
        lastError = null
        engine.scope.launch {
            try {
                val result = engine.core.registerPushChannel(
                    PushRegistrationRequestInfo(
                        deviceId = deviceId,
                        channel = activeChannel.toCoreKind(),
                        token = null,
                        projectId = "",
                        endpoint = url,
                        privacyMode = PushPrivacyMode.GENERIC,
                    ),
                )
                if (connectedHosts() == hosts && channel == activeChannel && endpoint.trim() == url) {
                    val ready = result.configured && result.registered
                    registered = if (ready) key else null
                    status = if (ready) Status.READY else Status.HOST_UNCONFIGURED
                    if (!ready) retryAt = System.currentTimeMillis() + 30_000
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: KiteException.InvalidState) {
                if (channel == activeChannel && endpoint.trim() == url) {
                    registered = null
                    lastError = e.details
                    status = if (e.details.contains("push", ignoreCase = true) ||
                        e.details.contains("endpoint", ignoreCase = true) ||
                        e.details.contains("https", ignoreCase = true) ||
                        e.details.contains("ntfy", ignoreCase = true)
                    ) {
                        retryAt = System.currentTimeMillis() + 300_000
                        Status.INVALID_ENDPOINT
                    } else {
                        retryAt = System.currentTimeMillis() + 30_000
                        Status.RETRY
                    }
                }
            } catch (_: Exception) {
                if (channel == activeChannel && endpoint.trim() == url) {
                    status = Status.RETRY
                    retryAt = System.currentTimeMillis() + 30_000
                }
            } finally {
                busy = false
            }
        }
    }

    private fun refreshFcm() {
        if (FirebaseOptions.fromResource(context) == null) {
            status = Status.UNCONFIGURED
            return
        }
        if (GoogleApiAvailability.getInstance().isGooglePlayServicesAvailable(context) != ConnectionResult.SUCCESS) {
            status = Status.NO_PLAY_SERVICES
            return
        }
        if (System.currentTimeMillis() < retryAt) return
        val service = messaging() ?: return
        service.isAutoInitEnabled = true
        if (!sdkRegistered) {
            if (requesting) return
            requesting = true
            status = Status.REGISTERING
            service.register().addOnCompleteListener { task ->
                requesting = false
                if (task.isSuccessful) {
                    sdkRegistered = true
                    refresh()
                } else {
                    status = Status.RETRY
                    retryAt = System.currentTimeMillis() + 30_000
                }
            }
            return
        }
        if (token == null) {
            status = Status.REGISTERING
            return
        }
        val hosts = connectedHosts()
        if (hosts.isEmpty()) {
            registered = null
            return
        }
        val key = "fcm/$hosts/$token"
        if (registered == key || busy) return
        busy = true
        status = Status.REGISTERING
        val sending = token!!
        engine.scope.launch {
            try {
                val configured = engine.core.registerPush(
                    deviceId,
                    sending,
                    FirebaseOptions.fromResource(context)!!.projectId.orEmpty(),
                )
                if (connectedHosts() == hosts && !channel.selfHosted && token == sending) {
                    registered = if (configured) key else null
                    status = if (configured) Status.READY else Status.HOST_UNCONFIGURED
                    if (!configured) retryAt = System.currentTimeMillis() + 30_000
                }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                status = Status.RETRY
                retryAt = System.currentTimeMillis() + 30_000
            } finally {
                busy = false
            }
        }
    }

    fun enabledChanged(enabled: Boolean) {
        registered = null
        lastError = null
        if (!enabled) {
            status = Status.DISABLED
            val activeChannel = channel
            token = null
            sdkRegistered = false
            preferences.edit().remove("token").apply()
            messaging()?.let {
                it.isAutoInitEnabled = false
                it.unregister()
            }
            if (connectedHosts().isNotEmpty()) {
                engine.scope.launch {
                    if (activeChannel.selfHosted) {
                        runCatching {
                            engine.core.registerPushChannel(
                                PushRegistrationRequestInfo(
                                    deviceId = deviceId,
                                    channel = activeChannel.toCoreKind(),
                                    token = null,
                                    projectId = "",
                                    endpoint = null,
                                    privacyMode = PushPrivacyMode.GENERIC,
                                ),
                            )
                        }
                    } else {
                        runCatching { engine.core.registerPush(deviceId, null, "") }
                    }
                }
            }
        } else {
            retryAt = 0L
            refresh()
        }
    }
}
