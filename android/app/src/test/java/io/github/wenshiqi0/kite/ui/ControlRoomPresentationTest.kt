package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*
import org.junit.Assert.*
import org.junit.Test

class ControlRoomPresentationTest {
    private fun claudePlanUsage(plan: String? = "max", unavailable: UsageUnavailable = UsageUnavailable.NO_DATA) =
        AccountUsageInfo(
            status = UsageStatus.UNAVAILABLE,
            unavailable = unavailable,
            loading = false,
            stale = false,
            plan = plan,
            buckets = emptyList(),
            ordinaryUsageAllowed = null,
            resetCredits = null,
            updatedMs = 1000L,
        )

    private fun hostSummary(
        id: String,
        label: String = id,
        connection: ConnectionStatus = ConnectionStatus.CONNECTED,
        backend: TerminalBackendKind = TerminalBackendKind.HERDR_TUI,
        working: UInt = 0u,
        blocked: UInt = 0u,
        pending: UInt = 0u,
        providers: List<ProviderAccountUsageInfo> = emptyList(),
    ) = ControlRoomHostSummaryInfo(
        hostId = id,
        hostLabel = label,
        address = "$id.example",
        connection = connection,
        terminalBackend = backend,
        activeSessions = working + blocked,
        workingSessions = working,
        blockedSessions = blocked,
        pendingActionCount = pending,
        unreadCount = 0u,
        placementScore = 88u,
        telemetry = ControlRoomTelemetryInfo(
            available = true,
            sampledAtMs = 1000uL,
            cpuPercent = 24.5,
            memoryUsedBytes = 8uL * 1073741824uL,
            memoryTotalBytes = 32uL * 1073741824uL,
            agentMemoryUsedBytes = 2uL * 1073741824uL,
            agentMemoryLimitBytes = 8uL * 1073741824uL,
            memoryPressure = HostMemoryPressure.NORMAL,
            canStartAgents = true,
            cpuTempC = 56.0,
            gpuPercent = 18.0,
            gpuTempC = 48.0,
            packagePowerWatts = 22.5,
            profileLabel = "balanced",
        ),
        accountUsageStatus = HostAccountUsageStatus.READY,
        providersUsage = providers,
        usageUpdatedMs = 1000L,
    )

    @Test
    fun terminalBackendsMapToLocalizedLabelsAndSuppressHerdrErrorsOnlyOnConnectedHarnessHosts() {
        assertEquals(R.string.backend_herdr_tui, terminalBackendLabel(TerminalBackendKind.HERDR_TUI))
        assertEquals(R.string.backend_herdr_core, terminalBackendLabel(TerminalBackendKind.HERDR_CORE))
        assertEquals(R.string.backend_harness_only, terminalBackendLabel(TerminalBackendKind.NONE))

        assertTrue(shouldSuppressHerdrFailure(connected = true, TerminalBackendKind.NONE, FailureKind.HERDR_MISSING))
        assertTrue(shouldSuppressHerdrFailure(connected = true, TerminalBackendKind.NONE, FailureKind.HERDR_UNSUPPORTED))
        assertTrue(shouldSuppressHerdrFailure(connected = true, TerminalBackendKind.NONE, FailureKind.HERDR_API))
        assertFalse(shouldSuppressHerdrFailure(connected = true, TerminalBackendKind.NONE, FailureKind.AUTHENTICATION))
        assertFalse(shouldSuppressHerdrFailure(connected = false, TerminalBackendKind.NONE, FailureKind.HERDR_MISSING))
        assertFalse(shouldSuppressHerdrFailure(connected = true, TerminalBackendKind.HERDR_TUI, FailureKind.HERDR_MISSING))
    }

    @Test
    fun claudePlanOnlyDetectionNeverFabricatesQuotaAndOrderingKeepsCodexAntigravityClaude() {
        assertTrue(isClaudePlanOnlyUsage("claude", claudePlanUsage("max", UsageUnavailable.NO_DATA)))
        assertFalse(isClaudePlanOnlyUsage("claude", claudePlanUsage(null, UsageUnavailable.NO_ACCOUNT)))
        assertFalse(isClaudePlanOnlyUsage("claude", claudePlanUsage("anthropic_api", UsageUnavailable.UNSUPPORTED_AUTH)))
        assertFalse(isClaudePlanOnlyUsage("codex", claudePlanUsage("pro", UsageUnavailable.NO_DATA)))

        val unordered = listOf(
            ProviderAccountUsageInfo("claude", "personal", claudePlanUsage()),
            ProviderAccountUsageInfo("codex", "work", claudePlanUsage("pro")),
            ProviderAccountUsageInfo("antigravity", null, claudePlanUsage("pro")),
        )
        assertEquals(
            listOf("codex", "antigravity", "claude"),
            controlRoomProvidersOrdered(unordered).map { it.provider },
        )
    }

    @Test
    fun fleetSummaryResolvesRecommendedHostTelemetryFractionsAndUsageRows() {
        val h1 = hostSummary("h1", "wen-h255", backend = TerminalBackendKind.HERDR_CORE, working = 2u, blocked = 1u, pending = 2u)
        val h2 = hostSummary("h2", "wen-mini", backend = TerminalBackendKind.NONE, working = 1u)
        val summary = ControlRoomSummaryInfo(
            connectedHosts = 2u,
            totalHosts = 2u,
            workingSessions = 3u,
            blockedSessions = 1u,
            pendingActionCount = 2u,
            unreadCount = 4u,
            recommendedHostId = "h2",
            hosts = listOf(h1, h2),
        )

        assertEquals("h2", recommendedControlRoomHost(summary)?.hostId)
        assertEquals(2, controlRoomFleetPendingCount(summary))
        assertEquals(2, controlRoomHostPendingCount(h1))
        assertEquals(0.25f, hostTelemetryMemoryFraction(h1.telemetry!!)!!, 0.001f)
        assertEquals(0.25f, hostTelemetryBudgetFraction(h1.telemetry!!)!!, 0.001f)

        val usageRows = controlRoomHostUsageRows(summary)
        assertEquals(listOf("wen-h255", "wen-mini"), usageRows.map { it.host })
    }
}
