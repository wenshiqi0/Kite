package io.github.wenshiqi0.kite.data

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import io.github.wenshiqi0.kite.core.AgentNoticeInfo
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.security.MessageDigest
import java.util.Locale
import java.util.UUID

/** Standard UnifiedPush Android v2/v3 protocol actions and extras (dependency-free). */
object UnifiedPushProtocol {
    const val ACTION_NEW_ENDPOINT = "org.unifiedpush.android.connector.NEW_ENDPOINT"
    const val ACTION_UNREGISTERED = "org.unifiedpush.android.connector.UNREGISTERED"
    const val ACTION_MESSAGE = "org.unifiedpush.android.connector.MESSAGE"
    const val ACTION_REGISTRATION_FAILED = "org.unifiedpush.android.connector.REGISTRATION_FAILED"
    const val ACTION_REGISTRATION_REFUSED = "org.unifiedpush.android.connector.REGISTRATION_REFUSED"

    const val ACTION_REGISTER = "org.unifiedpush.android.distributor.REGISTER"
    const val ACTION_UNREGISTER = "org.unifiedpush.android.distributor.UNREGISTER"

    const val EXTRA_TOKEN = "token"
    const val EXTRA_APPLICATION = "application"
    const val EXTRA_PI = "pi"
    const val EXTRA_FEATURES = "features"
    const val EXTRA_MESSAGE_FOR_DISTRIBUTOR = "message"
    const val EXTRA_ENDPOINT = "endpoint"
    const val EXTRA_MESSAGE = "message"
    const val EXTRA_BYTES_MESSAGE = "bytesMessage"
    const val EXTRA_REASON = "reason"

    const val FEATURE_BYTES_MESSAGE = "org.unifiedpush.android.distributor.feature.BYTES_MESSAGE"
    const val ACTION_IDENTITY = "io.github.wenshiqi0.kite.UNIFIED_PUSH_IDENTITY"

    const val MAX_PAYLOAD_BYTES = 64 * 1024
}

data class UnifiedPushDistributor(
    val packageName: String,
    val label: String,
)

class RawUnifiedPushIntent(
    val action: String?,
    val token: String?,
    val endpoint: String? = null,
    val bytesMessage: ByteArray? = null,
    val message: String? = null,
    val reason: String? = null,
)

sealed class UnifiedPushEvent {
    data class NewEndpoint(val endpoint: String) : UnifiedPushEvent()
    data object Unregistered : UnifiedPushEvent()
    data class Message(val payloadJson: String) : UnifiedPushEvent()
    data class RegistrationFailed(val refused: Boolean, val reason: String?) : UnifiedPushEvent()
}

internal fun isValidUnifiedPushToken(expectedToken: String?, receivedToken: String?): Boolean {
    if (expectedToken.isNullOrBlank() || receivedToken.isNullOrBlank()) return false
    return MessageDigest.isEqual(
        expectedToken.toByteArray(Charsets.UTF_8),
        receivedToken.toByteArray(Charsets.UTF_8),
    )
}

internal fun decodeUnifiedPushPayload(bytesMessage: ByteArray?, stringMessage: String?): String? {
    if (bytesMessage != null && bytesMessage.isNotEmpty()) {
        if (bytesMessage.size > UnifiedPushProtocol.MAX_PAYLOAD_BYTES) return null
        val decoded = runCatching {
            Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytesMessage))
                .toString()
        }.getOrNull() ?: return null
        return decoded.trim().takeIf { it.isNotEmpty() }
    }
    if (stringMessage == null) return null
    val utf8Bytes = stringMessage.toByteArray(Charsets.UTF_8)
    if (utf8Bytes.size > UnifiedPushProtocol.MAX_PAYLOAD_BYTES) return null
    return stringMessage.trim().takeIf { it.isNotEmpty() }
}

internal fun parseUnifiedPushEvent(raw: RawUnifiedPushIntent, expectedToken: String?): UnifiedPushEvent? {
    if (!isValidUnifiedPushToken(expectedToken, raw.token)) return null
    return when (raw.action) {
        UnifiedPushProtocol.ACTION_NEW_ENDPOINT ->
            raw.endpoint?.trim()?.takeIf { it.isNotEmpty() }?.let { UnifiedPushEvent.NewEndpoint(it) }
        UnifiedPushProtocol.ACTION_UNREGISTERED -> UnifiedPushEvent.Unregistered
        UnifiedPushProtocol.ACTION_MESSAGE ->
            decodeUnifiedPushPayload(raw.bytesMessage, raw.message)?.let { UnifiedPushEvent.Message(it) }
        UnifiedPushProtocol.ACTION_REGISTRATION_FAILED ->
            UnifiedPushEvent.RegistrationFailed(refused = false, reason = raw.reason)
        UnifiedPushProtocol.ACTION_REGISTRATION_REFUSED ->
            UnifiedPushEvent.RegistrationFailed(refused = true, reason = raw.reason)
        else -> null
    }
}

internal fun normalizeUnifiedPushDistributors(
    candidates: List<UnifiedPushDistributor>,
    selfPackage: String,
): List<UnifiedPushDistributor> {
    val byPackage = linkedMapOf<String, UnifiedPushDistributor>()
    for (candidate in candidates) {
        val pkg = candidate.packageName.trim()
        if (pkg.isEmpty() || pkg == selfPackage) continue
        val label = candidate.label.trim().ifEmpty { pkg }
        val existing = byPackage[pkg]
        if (existing == null || (existing.label == pkg && label != pkg)) {
            byPackage[pkg] = UnifiedPushDistributor(packageName = pkg, label = label)
        }
    }
    return byPackage.values.sortedWith(
        compareBy<UnifiedPushDistributor> { it.label.lowercase(Locale.ROOT) }.thenBy { it.packageName },
    )
}

internal suspend fun dispatchUnifiedPushMessage(
    payloadJson: String,
    notificationsEnabled: () -> Boolean,
    awaitInitialized: suspend () -> Unit,
    receivePushPayload: suspend (String) -> AgentNoticeInfo,
    presentNotice: suspend (AgentNoticeInfo) -> Unit,
): Boolean {
    if (!notificationsEnabled()) return false
    awaitInitialized()
    val notice = receivePushPayload(payloadJson)
    presentNotice(notice)
    return true
}

/** Manages local UnifiedPush distributor discovery, registration token, and broadcast handshakes. */
class UnifiedPushConnector(private val context: Context) {
    private val preferences = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun savedTokenOrNull(): String? = preferences.getString(KEY_TOKEN, null)?.takeIf { it.isNotBlank() }

    fun token(): String = savedTokenOrNull() ?: UUID.randomUUID().toString().also { generated ->
        preferences.edit().putString(KEY_TOKEN, generated).apply()
    }

    fun selectedDistributor(): String? =
        preferences.getString(KEY_DISTRIBUTOR, null)?.takeIf { it.isNotBlank() }

    fun savedEndpoint(): String? =
        preferences.getString(KEY_ENDPOINT, null)?.takeIf { it.isNotBlank() }

    fun recordEndpoint(endpoint: String) {
        preferences.edit().putString(KEY_ENDPOINT, endpoint.trim()).apply()
    }

    fun clearLocalRegistration() {
        preferences.edit()
            .remove(KEY_DISTRIBUTOR)
            .remove(KEY_ENDPOINT)
            .apply()
    }

    fun discoverDistributors(): List<UnifiedPushDistributor> {
        val pm = context.packageManager
        val query = Intent(UnifiedPushProtocol.ACTION_REGISTER)
        val resolved = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.queryBroadcastReceivers(query, PackageManager.ResolveInfoFlags.of(0L))
        } else {
            @Suppress("DEPRECATION")
            pm.queryBroadcastReceivers(query, 0)
        }
        val candidates = resolved.mapNotNull { info ->
            val pkg = info.activityInfo?.packageName ?: return@mapNotNull null
            val label = runCatching { info.loadLabel(pm).toString() }.getOrDefault(pkg)
            UnifiedPushDistributor(packageName = pkg, label = label)
        }
        return normalizeUnifiedPushDistributors(candidates, context.packageName)
    }

    fun register(distributorPackage: String, messageForDistributor: String) {
        val pkg = distributorPackage.trim()
        if (pkg.isEmpty()) return
        val registrationToken = token()
        preferences.edit()
            .putString(KEY_DISTRIBUTOR, pkg)
            .remove(KEY_ENDPOINT)
            .apply()
        val intent = Intent(UnifiedPushProtocol.ACTION_REGISTER).apply {
            setPackage(pkg)
            putExtra(UnifiedPushProtocol.EXTRA_TOKEN, registrationToken)
            putExtra(UnifiedPushProtocol.EXTRA_APPLICATION, context.packageName)
            putExtra(UnifiedPushProtocol.EXTRA_PI, identityPendingIntent())
            putStringArrayListExtra(
                UnifiedPushProtocol.EXTRA_FEATURES,
                arrayListOf(UnifiedPushProtocol.FEATURE_BYTES_MESSAGE),
            )
            putExtra(UnifiedPushProtocol.EXTRA_MESSAGE_FOR_DISTRIBUTOR, messageForDistributor)
        }
        context.sendBroadcast(intent)
    }

    fun unregister(distributorPackage: String? = selectedDistributor()) {
        val existingToken = savedTokenOrNull()
        val pkg = distributorPackage?.trim().orEmpty()
        clearLocalRegistration()
        if (pkg.isEmpty() || existingToken.isNullOrBlank()) return
        val intent = Intent(UnifiedPushProtocol.ACTION_UNREGISTER).apply {
            setPackage(pkg)
            putExtra(UnifiedPushProtocol.EXTRA_TOKEN, existingToken)
            putExtra(UnifiedPushProtocol.EXTRA_PI, identityPendingIntent())
        }
        context.sendBroadcast(intent)
    }

    private fun identityPendingIntent(): PendingIntent = PendingIntent.getBroadcast(
        context,
        0,
        Intent(UnifiedPushProtocol.ACTION_IDENTITY).setPackage(context.packageName),
        PendingIntent.FLAG_IMMUTABLE,
    )

    companion object {
        private const val PREFS_NAME = "unified-push"
        private const val KEY_TOKEN = "token"
        private const val KEY_DISTRIBUTOR = "distributor"
        private const val KEY_ENDPOINT = "endpoint"
    }
}
