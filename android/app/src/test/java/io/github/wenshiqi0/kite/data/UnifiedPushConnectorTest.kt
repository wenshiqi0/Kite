package io.github.wenshiqi0.kite.data

import io.github.wenshiqi0.kite.core.AgentNoticeInfo
import io.github.wenshiqi0.kite.core.AgentNoticeKind
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class UnifiedPushConnectorTest {
    private val validToken = "11111111-2222-3333-4444-555555555555"

    @Test
    fun tokenValidationRejectsMissingBlankOrMismatchedTokens() {
        assertTrue(isValidUnifiedPushToken(validToken, validToken))
        assertFalse(isValidUnifiedPushToken(null, validToken))
        assertFalse(isValidUnifiedPushToken("", validToken))
        assertFalse(isValidUnifiedPushToken(validToken, null))
        assertFalse(isValidUnifiedPushToken(validToken, ""))
        assertFalse(isValidUnifiedPushToken(validToken, "00000000-2222-3333-4444-555555555555"))
    }

    @Test
    fun payloadDecodingPrefersBytesMessageFallsBackToStringAndEnforcesBounds() {
        val json = """{"version":1,"kite_notice_id":"h1/n1","host_id":"h1","session_id":"s1","kind":"attention","created_ms":1000}"""
        assertEquals(
            json,
            decodeUnifiedPushPayload(json.toByteArray(Charsets.UTF_8), "fallback"),
        )
        assertEquals(
            json,
            decodeUnifiedPushPayload(ByteArray(0), json),
        )
        assertEquals(
            json,
            decodeUnifiedPushPayload(null, "  $json  "),
        )
        assertNull(decodeUnifiedPushPayload(null, "   "))
        assertNull(decodeUnifiedPushPayload(byteArrayOf(0xFF.toByte(), 0xFE.toByte()), null))

        val oversizedBytes = ByteArray(UnifiedPushProtocol.MAX_PAYLOAD_BYTES + 1) { 'a'.code.toByte() }
        assertNull(decodeUnifiedPushPayload(oversizedBytes, json))
        val oversizedString = "a".repeat(UnifiedPushProtocol.MAX_PAYLOAD_BYTES + 1)
        assertNull(decodeUnifiedPushPayload(null, oversizedString))
    }

    @Test
    fun parseUnifiedPushEventValidatesTokenAndMapsAllFiveActions() {
        val sampleJson = """{"version":1,"kite_notice_id":"h1/n1"}"""

        assertNull(
            parseUnifiedPushEvent(
                RawUnifiedPushIntent(UnifiedPushProtocol.ACTION_NEW_ENDPOINT, "wrong-token", endpoint = "https://ntfy.example/up"),
                validToken,
            ),
        )

        assertEquals(
            UnifiedPushEvent.NewEndpoint("https://ntfy.example/up"),
            parseUnifiedPushEvent(
                RawUnifiedPushIntent(UnifiedPushProtocol.ACTION_NEW_ENDPOINT, validToken, endpoint = "  https://ntfy.example/up "),
                validToken,
            ),
        )
        assertNull(
            parseUnifiedPushEvent(
                RawUnifiedPushIntent(UnifiedPushProtocol.ACTION_NEW_ENDPOINT, validToken, endpoint = "   "),
                validToken,
            ),
        )

        assertEquals(
            UnifiedPushEvent.Unregistered,
            parseUnifiedPushEvent(
                RawUnifiedPushIntent(UnifiedPushProtocol.ACTION_UNREGISTERED, validToken),
                validToken,
            ),
        )

        assertEquals(
            UnifiedPushEvent.Message(sampleJson),
            parseUnifiedPushEvent(
                RawUnifiedPushIntent(
                    UnifiedPushProtocol.ACTION_MESSAGE,
                    validToken,
                    bytesMessage = sampleJson.toByteArray(Charsets.UTF_8),
                ),
                validToken,
            ),
        )
        assertEquals(
            UnifiedPushEvent.Message(sampleJson),
            parseUnifiedPushEvent(
                RawUnifiedPushIntent(
                    UnifiedPushProtocol.ACTION_MESSAGE,
                    validToken,
                    message = sampleJson,
                ),
                validToken,
            ),
        )

        assertEquals(
            UnifiedPushEvent.RegistrationFailed(refused = false, reason = "NETWORK"),
            parseUnifiedPushEvent(
                RawUnifiedPushIntent(UnifiedPushProtocol.ACTION_REGISTRATION_FAILED, validToken, reason = "NETWORK"),
                validToken,
            ),
        )
        assertEquals(
            UnifiedPushEvent.RegistrationFailed(refused = true, reason = "DENIED"),
            parseUnifiedPushEvent(
                RawUnifiedPushIntent(UnifiedPushProtocol.ACTION_REGISTRATION_REFUSED, validToken, reason = "DENIED"),
                validToken,
            ),
        )
        assertNull(
            parseUnifiedPushEvent(
                RawUnifiedPushIntent("org.unifiedpush.android.connector.UNKNOWN", validToken),
                validToken,
            ),
        )
    }

    @Test
    fun distributorNormalizationExcludesSelfDeduplicatesAndSortsByLabel() {
        val list = normalizeUnifiedPushDistributors(
            candidates = listOf(
                UnifiedPushDistributor("io.github.wenshiqi0.kite", "Kite"),
                UnifiedPushDistributor("org.unifiedpush.distributor.sunup", "Sunup"),
                UnifiedPushDistributor("io.heckel.ntfy", "io.heckel.ntfy"),
                UnifiedPushDistributor("io.heckel.ntfy", "ntfy"),
                UnifiedPushDistributor(" ", "Blank"),
                UnifiedPushDistributor("org.nextpush.up", "NextPush"),
            ),
            selfPackage = "io.github.wenshiqi0.kite",
        )
        assertEquals(
            listOf(
                UnifiedPushDistributor("org.nextpush.up", "NextPush"),
                UnifiedPushDistributor("io.heckel.ntfy", "ntfy"),
                UnifiedPushDistributor("org.unifiedpush.distributor.sunup", "Sunup"),
            ),
            list,
        )
    }

    @Test
    fun messageDispatchWaitsForColdCoreInitCallsReceivePushPayloadAndPresentsNotice() = runBlocking {
        val sampleJson = """{"version":1,"kite_notice_id":"h1/42","host_id":"h1","session_id":"s1","kind":"question","created_ms":2000}"""
        val expectedNotice = AgentNoticeInfo(
            id = "h1/42",
            hostId = "h1",
            sessionId = "s1",
            title = "Kite",
            kind = AgentNoticeKind.QUESTION,
            createdMs = 2000L,
            read = false,
            alerted = false,
            hostLabel = "wen-h255",
        )
        val steps = mutableListOf<String>()
        var presented: AgentNoticeInfo? = null

        val handled = dispatchUnifiedPushMessage(
            payloadJson = sampleJson,
            notificationsEnabled = { true },
            awaitInitialized = { steps.add("init") },
            receivePushPayload = { payload ->
                steps.add("receive:$payload")
                expectedNotice
            },
            presentNotice = { notice ->
                steps.add("present:${notice.id}")
                presented = notice
            },
        )
        assertTrue(handled)
        assertEquals(listOf("init", "receive:$sampleJson", "present:h1/42"), steps)
        assertEquals(expectedNotice, presented)

        val skippedSteps = mutableListOf<String>()
        val skipped = dispatchUnifiedPushMessage(
            payloadJson = sampleJson,
            notificationsEnabled = { false },
            awaitInitialized = { skippedSteps.add("init") },
            receivePushPayload = {
                skippedSteps.add("receive")
                expectedNotice
            },
            presentNotice = { skippedSteps.add("present") },
        )
        assertFalse(skipped)
        assertTrue(skippedSteps.isEmpty())
    }
}
