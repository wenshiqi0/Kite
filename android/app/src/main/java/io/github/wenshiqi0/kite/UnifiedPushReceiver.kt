package io.github.wenshiqi0.kite

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import io.github.wenshiqi0.kite.data.RawUnifiedPushIntent
import io.github.wenshiqi0.kite.data.UnifiedPushEvent
import io.github.wenshiqi0.kite.data.UnifiedPushProtocol
import io.github.wenshiqi0.kite.data.dispatchUnifiedPushMessage
import io.github.wenshiqi0.kite.data.parseUnifiedPushEvent
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout

/**
 * Native UnifiedPush BroadcastReceiver for zero-GMS lockscreen push delivery.
 * Validates local registration token, wakes Core safely with goAsync(), persists the
 * notice via Core receivePushPayload, and posts a navigation-only notification.
 */
class UnifiedPushReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent == null) return
        val app = context.applicationContext as? KiteApplication ?: return
        val engine = app.engine
        val raw = RawUnifiedPushIntent(
            action = intent.action,
            token = intent.getStringExtra(UnifiedPushProtocol.EXTRA_TOKEN),
            endpoint = intent.getStringExtra(UnifiedPushProtocol.EXTRA_ENDPOINT),
            bytesMessage = intent.getByteArrayExtra(UnifiedPushProtocol.EXTRA_BYTES_MESSAGE),
            message = intent.getStringExtra(UnifiedPushProtocol.EXTRA_MESSAGE),
            reason = intent.getStringExtra(UnifiedPushProtocol.EXTRA_REASON),
        )
        val event = parseUnifiedPushEvent(raw, engine.systemPush.unifiedPush.savedTokenOrNull()) ?: return
        when (event) {
            is UnifiedPushEvent.NewEndpoint -> {
                engine.systemPush.onUnifiedPushEndpoint(event.endpoint)
            }
            UnifiedPushEvent.Unregistered -> {
                engine.systemPush.onUnifiedPushUnregistered()
            }
            is UnifiedPushEvent.RegistrationFailed -> {
                engine.systemPush.onUnifiedPushRegistrationFailed(event.refused)
            }
            is UnifiedPushEvent.Message -> {
                if (!engine.agentNotifications.enabled) return
                val pendingResult = goAsync()
                engine.scope.launch(Dispatchers.IO) {
                    try {
                        withTimeout(MESSAGE_BUDGET_MS) {
                            dispatchUnifiedPushMessage(
                                payloadJson = event.payloadJson,
                                notificationsEnabled = { engine.agentNotifications.enabled },
                                awaitInitialized = { engine.state.filterNotNull().first { it.initialized } },
                                receivePushPayload = { payload -> engine.core.receivePushPayload(payload) },
                                presentNotice = { notice -> engine.presentNotice(notice) },
                            )
                        }
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        // Ignore malformed/unknown-host payloads or timeouts without crashing receiver.
                    } finally {
                        pendingResult.finish()
                    }
                }
            }
        }
    }

    companion object {
        private const val MESSAGE_BUDGET_MS = 8_000L
    }
}
