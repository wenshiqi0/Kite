package io.github.wenshiqi0.kite.ui

import androidx.annotation.StringRes
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*

/** Pure snapshot-to-UI presentation helpers for the Control Room and Herdr-free host states. */
@StringRes
internal fun terminalBackendLabel(backend: TerminalBackendKind): Int = when (backend) {
    TerminalBackendKind.HERDR_TUI -> R.string.backend_herdr_tui
    TerminalBackendKind.HERDR_CORE -> R.string.backend_herdr_core
    TerminalBackendKind.NONE -> R.string.backend_harness_only
}

@StringRes
internal fun terminalBackendDetailLabel(backend: TerminalBackendKind): Int = when (backend) {
    TerminalBackendKind.HERDR_TUI -> R.string.host_backend_herdr_tui_detail
    TerminalBackendKind.HERDR_CORE -> R.string.host_backend_herdr_core_detail
    TerminalBackendKind.NONE -> R.string.host_backend_harness_only_detail
}

/** A connected Herdr-free host operates in standalone harness mode without Herdr error styling. */
internal fun shouldSuppressHerdrFailure(
    connected: Boolean,
    backend: TerminalBackendKind,
    failureKind: FailureKind?,
): Boolean = connected && backend == TerminalBackendKind.NONE && failureKind in listOf(
    FailureKind.HERDR_MISSING,
    FailureKind.HERDR_UNSUPPORTED,
    FailureKind.HERDR_API,
)

internal fun recommendedControlRoomHost(summary: ControlRoomSummaryInfo): ControlRoomHostSummaryInfo? =
    summary.recommendedHostId?.let { id -> summary.hosts.find { it.hostId == id } }

internal fun controlRoomFleetPendingCount(summary: ControlRoomSummaryInfo): Int =
    maxOf(summary.pendingActionCount.toInt(), summary.blockedSessions.toInt())

internal fun controlRoomHostPendingCount(host: ControlRoomHostSummaryInfo): Int =
    maxOf(host.pendingActionCount.toInt(), host.blockedSessions.toInt())

internal fun controlRoomProviderRank(provider: String): Int = when (provider) {
    "codex" -> 0
    "antigravity" -> 1
    "claude" -> 2
    else -> 3
}

internal fun controlRoomProvidersOrdered(providers: List<ProviderAccountUsageInfo>): List<ProviderAccountUsageInfo> =
    providers.sortedWith(compareBy<ProviderAccountUsageInfo> { controlRoomProviderRank(it.provider) }.thenBy { it.provider })

/**
 * Claude OAuth/subscription probes report plan without numeric quota percentages.
 * Never fabricate or estimate a percentage bar when buckets are empty.
 */
internal fun isClaudePlanOnlyUsage(provider: String?, usage: AccountUsageInfo?): Boolean =
    provider == "claude" &&
        usage != null &&
        usage.buckets.isEmpty() &&
        !usage.plan.isNullOrBlank() &&
        usage.unavailable == UsageUnavailable.NO_DATA

internal fun hostTelemetryMemoryFraction(telemetry: ControlRoomTelemetryInfo): Float? =
    if (telemetry.available && telemetry.memoryTotalBytes > 0uL) {
        (telemetry.memoryUsedBytes.toDouble() / telemetry.memoryTotalBytes.toDouble()).toFloat().coerceIn(0f, 1f)
    } else {
        null
    }

internal fun hostTelemetryBudgetFraction(telemetry: ControlRoomTelemetryInfo): Float? =
    if (telemetry.available && telemetry.agentMemoryLimitBytes > 0uL) {
        (telemetry.agentMemoryUsedBytes.toDouble() / telemetry.agentMemoryLimitBytes.toDouble()).toFloat().coerceIn(0f, 1f)
    } else {
        null
    }

internal fun controlRoomHostUsageRows(summary: ControlRoomSummaryInfo): List<HostAccountUsageInfo> =
    summary.hosts.map { host ->
        HostAccountUsageInfo(
            hostId = host.hostId,
            host = host.hostLabel.ifBlank { host.address },
            status = host.accountUsageStatus,
            providers = host.providersUsage,
        )
    }
