package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import java.util.Locale

internal enum class ControlRoomTab { FLEET, USAGE }

// Let each list scroll first. A drag past either edge belongs to the list, while
// direct drags on the header and handle still reach the sheet.
private object ControlRoomScrollBoundary : NestedScrollConnection {
    override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset =
        if (source == NestedScrollSource.UserInput) Offset(0f, available.y) else Offset.Zero

    // Passing leftover velocity to Material would start another sheet spring at the anchor.
    override suspend fun onPostFling(consumed: Velocity, available: Velocity) =
        Velocity(0f, available.y)
}

/**
 * First-class multi-host Control Room (总控台) combining fleet health, runtime backends,
 * telemetry/placement scores, active/blocked session counts, and Codex/Antigravity/Claude usage.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ControlRoomSheet(
    summary: ControlRoomSummaryInfo?,
    refreshing: Boolean,
    onRefresh: () -> Unit,
    initialTab: ControlRoomTab = ControlRoomTab.FLEET,
    onOpenHost: (String) -> Unit,
    onConnectHost: (String) -> Unit,
    onClose: () -> Unit,
) {
    var selectedTab by rememberSaveable(initialTab) { mutableStateOf(initialTab) }
    val refreshLabel = stringResource(if (refreshing) R.string.control_room_refreshing else R.string.control_room_refresh)
    val closeLabel = stringResource(R.string.dismiss)

    ModalBottomSheet(
        onDismissRequest = onClose,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        // Offset-dependent top padding would resize the sheet while it settles.
        contentWindowInsets = { WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom) },
        containerColor = KiteColors.Surface,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.88f)
                .padding(horizontal = 16.dp)
                .nestedScroll(ControlRoomScrollBoundary),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                ProductIcon(Mark.Dashboard, KiteColors.Accent, Modifier.size(20.dp))
                Spacer(Modifier.width(8.dp))
                Text(
                    text = stringResource(R.string.control_room_title),
                    fontSize = 18.sp,
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.weight(1f),
                )
                IconButton(
                    onClick = onRefresh,
                    enabled = !refreshing,
                    modifier = Modifier.semantics { contentDescription = refreshLabel },
                ) {
                    if (refreshing) {
                        CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 1.5.dp, color = KiteColors.Accent)
                    } else {
                        ProductIcon(Mark.Refresh, KiteColors.Text, Modifier.size(18.dp))
                    }
                }
                IconButton(
                    onClick = onClose,
                    modifier = Modifier.semantics { contentDescription = closeLabel },
                ) {
                    ProductIcon(Mark.Close, modifier = Modifier.size(19.dp))
                }
            }

            if (summary != null) {
                FleetSummaryStrip(summary)
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                listOf(
                    ControlRoomTab.FLEET to R.string.control_room_tab_fleet,
                    ControlRoomTab.USAGE to R.string.control_room_tab_usage,
                ).forEach { (tab, labelRes) ->
                    val active = selectedTab == tab
                    Surface(
                        onClick = { selectedTab = tab },
                        color = if (active) KiteColors.AccentSurface else KiteColors.Raised,
                        shape = RoundedCornerShape(16.dp),
                        border = BorderStroke(1.dp, if (active) KiteColors.Accent else KiteColors.Line),
                    ) {
                        Text(
                            text = stringResource(labelRes),
                            fontSize = 12.sp,
                            fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal,
                            color = if (active) KiteColors.Accent else KiteColors.Text,
                            modifier = Modifier.padding(horizontal = 14.dp, vertical = 6.dp),
                        )
                    }
                }
            }

            if (summary == null || summary.hosts.isEmpty()) {
                Box(
                    modifier = Modifier.fillMaxWidth().padding(vertical = 32.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(stringResource(R.string.hosts_empty), color = KiteColors.Muted, fontSize = 13.sp)
                }
            } else {
                when (selectedTab) {
                    ControlRoomTab.FLEET -> {
                        LazyColumn(
                            modifier = Modifier.fillMaxWidth().weight(1f),
                            contentPadding = PaddingValues(bottom = 16.dp),
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            items(summary.hosts, key = { it.hostId }) { host ->
                                ControlRoomHostCard(
                                    host = host,
                                    recommended = host.hostId == summary.recommendedHostId,
                                    onOpenHost = { onOpenHost(host.hostId) },
                                    onConnectHost = { onConnectHost(host.hostId) },
                                )
                            }
                        }
                    }
                    ControlRoomTab.USAGE -> {
                        ControlRoomUsageList(summary, Modifier.fillMaxWidth().weight(1f))
                    }
                }
            }
        }
    }
}

@Composable
private fun FleetSummaryStrip(summary: ControlRoomSummaryInfo) {
    val pending = controlRoomFleetPendingCount(summary)
    val recommended = recommendedControlRoomHost(summary)
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            FleetMetricCard(
                label = stringResource(R.string.control_room_fleet_online),
                value = stringResource(
                    R.string.control_room_fleet_ratio,
                    summary.connectedHosts.toInt(),
                    summary.totalHosts.toInt(),
                ),
                accent = if (summary.connectedHosts > 0u) KiteColors.Success else KiteColors.Muted,
                modifier = Modifier.weight(1f),
            )
            FleetMetricCard(
                label = stringResource(R.string.control_room_fleet_working),
                value = summary.workingSessions.toInt().toString(),
                accent = if (summary.workingSessions > 0u) KiteColors.Accent else KiteColors.Muted,
                modifier = Modifier.weight(1f),
            )
            FleetMetricCard(
                label = stringResource(R.string.control_room_fleet_pending),
                value = pending.toString(),
                accent = if (pending > 0) KiteColors.Warning else KiteColors.Muted,
                modifier = Modifier.weight(1f),
            )
        }
        if (recommended != null) {
            Surface(
                color = KiteColors.AccentSurface,
                shape = RoundedCornerShape(10.dp),
                border = BorderStroke(1.dp, KiteColors.Accent.copy(alpha = 0.4f)),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    ProductIcon(Mark.Check, KiteColors.Accent, Modifier.size(14.dp))
                    Text(
                        text = stringResource(
                            R.string.control_room_recommended_host,
                            recommended.hostLabel.ifBlank { recommended.address },
                        ),
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Medium,
                        color = KiteColors.Accent,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }
    }
}

@Composable
private fun FleetMetricCard(
    label: String,
    value: String,
    accent: androidx.compose.ui.graphics.Color,
    modifier: Modifier = Modifier,
) {
    Surface(
        color = KiteColors.Raised,
        shape = RoundedCornerShape(12.dp),
        border = BorderStroke(1.dp, KiteColors.Line),
        modifier = modifier,
    ) {
        Column(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(label, fontSize = 10.sp, color = KiteColors.Muted, maxLines = 1)
            Text(value, fontSize = 16.sp, fontWeight = FontWeight.SemiBold, color = accent, maxLines = 1)
        }
    }
}

@Composable
internal fun TerminalBackendBadge(
    backend: TerminalBackendKind,
    modifier: Modifier = Modifier,
) {
    val bg = when (backend) {
        TerminalBackendKind.NONE -> KiteColors.AccentSurface
        TerminalBackendKind.HERDR_CORE -> KiteColors.Hover
        TerminalBackendKind.HERDR_TUI -> KiteColors.Surface
    }
    val fg = when (backend) {
        TerminalBackendKind.NONE -> KiteColors.Accent
        TerminalBackendKind.HERDR_CORE -> KiteColors.Success
        TerminalBackendKind.HERDR_TUI -> KiteColors.Muted
    }
    Surface(
        color = bg,
        shape = RoundedCornerShape(7.dp),
        border = BorderStroke(1.dp, KiteColors.Line),
        modifier = modifier,
    ) {
        Text(
            text = stringResource(terminalBackendLabel(backend)),
            fontSize = 10.sp,
            fontWeight = FontWeight.Medium,
            color = fg,
            maxLines = 1,
            modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
        )
    }
}

@Composable
private fun ControlRoomHostCard(
    host: ControlRoomHostSummaryInfo,
    recommended: Boolean,
    onOpenHost: () -> Unit,
    onConnectHost: () -> Unit,
) {
    val connected = host.connection == ConnectionStatus.CONNECTED
    val statusColor = when (host.connection) {
        ConnectionStatus.CONNECTED -> KiteColors.Success
        ConnectionStatus.FAILED -> MaterialTheme.colorScheme.error
        ConnectionStatus.CONNECTING, ConnectionStatus.RECONNECTING, ConnectionStatus.AWAITING_TRUST -> KiteColors.Warning
        ConnectionStatus.DISCONNECTED -> KiteColors.Muted
    }
    val statusText = stringResource(
        when (host.connection) {
            ConnectionStatus.CONNECTED -> R.string.host_online
            ConnectionStatus.CONNECTING -> R.string.host_connecting
            ConnectionStatus.RECONNECTING -> R.string.connection_reconnecting
            ConnectionStatus.AWAITING_TRUST -> R.string.host_confirm
            ConnectionStatus.FAILED -> R.string.host_failed
            ConnectionStatus.DISCONNECTED -> R.string.host_not_connected
        },
    )
    val hostName = host.hostLabel.ifBlank { host.address }
    val pending = controlRoomHostPendingCount(host)
    val orderedProviders = remember(host.providersUsage) { controlRoomProvidersOrdered(host.providersUsage) }

    Surface(
        color = KiteColors.Raised,
        shape = RoundedCornerShape(14.dp),
        border = BorderStroke(
            1.dp,
            if (recommended) KiteColors.Accent.copy(alpha = 0.55f) else KiteColors.Line,
        ),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Box(Modifier.size(8.dp).background(statusColor, CircleShape))
                Text(
                    text = hostName,
                    fontSize = 15.sp,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                if (recommended) {
                    Surface(color = KiteColors.AccentSurface, shape = RoundedCornerShape(7.dp)) {
                        Text(
                            text = stringResource(R.string.control_room_recommended_badge),
                            fontSize = 10.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = KiteColors.Accent,
                            modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                        )
                    }
                }
                if (connected) {
                    TerminalBackendBadge(host.terminalBackend)
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(statusText, fontSize = 11.sp, color = statusColor)
                Text(
                    text = stringResource(
                        R.string.control_room_host_sessions,
                        host.activeSessions.toInt(),
                        host.workingSessions.toInt(),
                        pending,
                    ),
                    fontSize = 11.sp,
                    color = KiteColors.Muted,
                    modifier = Modifier.weight(1f),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                host.placementScore?.let { score ->
                    Text(
                        text = stringResource(R.string.control_room_placement_score, score.toInt()),
                        fontSize = 10.sp,
                        color = KiteColors.Accent,
                    )
                }
            }

            host.telemetry?.takeIf { it.available }?.let { telemetry ->
                ControlRoomTelemetryBlock(telemetry)
            }

            if (orderedProviders.isNotEmpty()) {
                HorizontalDivider(color = KiteColors.Line)
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    orderedProviders.forEach { entry ->
                        ControlRoomProviderUsageRow(entry)
                    }
                }
            } else if (connected) {
                Text(
                    text = stringResource(R.string.control_room_no_usage),
                    fontSize = 11.sp,
                    color = KiteColors.Muted,
                )
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.End,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (!connected && host.connection != ConnectionStatus.CONNECTING && host.connection != ConnectionStatus.RECONNECTING) {
                    TextButton(onClick = onConnectHost, contentPadding = PaddingValues(horizontal = 10.dp, vertical = 0.dp)) {
                        Text(stringResource(R.string.control_room_connect_host), fontSize = 12.sp)
                    }
                }
                TextButton(onClick = onOpenHost, contentPadding = PaddingValues(horizontal = 10.dp, vertical = 0.dp)) {
                    Text(stringResource(R.string.control_room_open_host), fontSize = 12.sp)
                }
            }
        }
    }
}

@Composable
private fun ControlRoomTelemetryBlock(telemetry: ControlRoomTelemetryInfo) {
    val memoryFraction = hostTelemetryMemoryFraction(telemetry)
    val budgetFraction = hostTelemetryBudgetFraction(telemetry)
    val cpuText = telemetry.cpuPercent?.let {
        stringResource(R.string.control_room_cpu_value, String.format(Locale.ROOT, "%.0f%%", it))
    }
    val tempText = telemetry.cpuTempC?.let {
        stringResource(R.string.control_room_temp_value, String.format(Locale.ROOT, "%.0f°C", it))
    }
    val gpuPercent = telemetry.gpuPercent
    val gpuTempC = telemetry.gpuTempC
    val gpuText = when {
        gpuPercent != null && gpuTempC != null ->
            stringResource(
                R.string.control_room_gpu_value,
                String.format(Locale.ROOT, "%.0f%% · %.0f°C", gpuPercent, gpuTempC),
            )
        gpuPercent != null ->
            stringResource(R.string.control_room_gpu_value, String.format(Locale.ROOT, "%.0f%%", gpuPercent))
        gpuTempC != null ->
            stringResource(R.string.control_room_gpu_value, String.format(Locale.ROOT, "%.0f°C", gpuTempC))
        else -> null
    }
    val statsLine = listOfNotNull(cpuText, tempText, gpuText).joinToString(" · ")
    Column(verticalArrangement = Arrangement.spacedBy(5.dp)) {
        if (statsLine.isNotEmpty()) {
            Text(statsLine, fontSize = 11.sp, color = KiteColors.Text, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        if (memoryFraction != null) {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                Text(
                    stringResource(
                        R.string.control_room_ram_value,
                        resourceBytes(telemetry.memoryUsedBytes),
                        resourceBytes(telemetry.memoryTotalBytes),
                    ),
                    fontSize = 11.sp,
                    color = KiteColors.Muted,
                )
            }
            LinearProgressIndicator(
                progress = { memoryFraction },
                modifier = Modifier.fillMaxWidth().height(3.dp),
                color = when (telemetry.memoryPressure) {
                    HostMemoryPressure.CRITICAL -> MaterialTheme.colorScheme.error
                    HostMemoryPressure.WARNING -> KiteColors.Warning
                    else -> KiteColors.Accent
                },
                trackColor = KiteColors.Line,
            )
        }
        if (budgetFraction != null) {
            Text(
                stringResource(
                    R.string.control_room_budget_value,
                    resourceBytes(telemetry.agentMemoryUsedBytes),
                    resourceBytes(telemetry.agentMemoryLimitBytes),
                ),
                fontSize = 11.sp,
                color = KiteColors.Muted,
            )
            LinearProgressIndicator(
                progress = { budgetFraction },
                modifier = Modifier.fillMaxWidth().height(3.dp),
                color = if (telemetry.canStartAgents) KiteColors.Success else KiteColors.Warning,
                trackColor = KiteColors.Line,
            )
        }
    }
}

@Composable
private fun ControlRoomProviderUsageRow(entry: ProviderAccountUsageInfo) {
    val provider = entry.provider
    val usage = entry.usage
    val plan = usage.plan?.takeIf { it.isNotBlank() }?.replaceFirstChar(Char::uppercaseChar)
    val label = entry.accountLabel?.trim()?.takeIf { it.isNotEmpty() }
    Surface(
        color = KiteColors.Surface,
        shape = RoundedCornerShape(10.dp),
        border = BorderStroke(1.dp, KiteColors.Line),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Text(
                    text = providerLabel(provider),
                    fontSize = 12.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = KiteColors.Text,
                )
                label?.let { AccountLabelChip(it) }
                Spacer(Modifier.weight(1f))
                plan?.let {
                    Text(it, fontSize = 11.sp, color = KiteColors.Accent, fontWeight = FontWeight.Medium)
                }
            }
            if (isClaudePlanOnlyUsage(provider, usage)) {
                Text(
                    text = stringResource(R.string.usage_claude_plan_no_quota),
                    fontSize = 11.sp,
                    color = KiteColors.Muted,
                )
            } else if (usage.buckets.isNotEmpty()) {
                usage.buckets.take(2).forEach { bucket ->
                    val primary = bucket.primary ?: bucket.secondary
                    if (primary != null) {
                        val remaining = primary.remainingPercent.toInt().coerceIn(0, 100)
                        val used = 100 - remaining
                        val bucketTitle = if (isAntigravitySharedPool(provider, bucket.id)) {
                            stringResource(R.string.usage_antigravity_shared_pool)
                        } else {
                            bucket.name?.takeIf { it.isNotBlank() }
                        }
                        val detail = stringResource(
                            if (usage.stale) R.string.usage_previous_remaining else R.string.usage_remaining,
                            windowLabel(primary.durationMins),
                            remaining,
                            used,
                        )
                        Text(
                            text = if (bucketTitle != null) "$bucketTitle · $detail" else detail,
                            fontSize = 11.sp,
                            color = if (usage.stale) KiteColors.Warning else KiteColors.Muted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        LinearProgressIndicator(
                            progress = { remaining / 100f },
                            modifier = Modifier.fillMaxWidth().height(3.dp),
                            color = if (usage.stale) KiteColors.Muted else KiteColors.Accent,
                            trackColor = KiteColors.Line,
                        )
                    }
                }
            } else if (usage.status == UsageStatus.UNAVAILABLE) {
                Text(
                    text = accountUsageUnavailableText(provider, usage.unavailable),
                    fontSize = 11.sp,
                    color = if (usage.stale) KiteColors.Warning else KiteColors.Muted,
                )
            } else {
                Text(
                    text = accountUsageSummary(usage),
                    fontSize = 11.sp,
                    color = if (usage.stale) KiteColors.Warning else KiteColors.Muted,
                )
            }
        }
    }
}

@Composable
private fun ControlRoomUsageList(
    summary: ControlRoomSummaryInfo,
    modifier: Modifier = Modifier,
) {
    val hostRows = remember(summary) { controlRoomHostUsageRows(summary) }
    val services = remember(hostRows) { workspaceUsageServices(hostRows) }
    val unavailable = remember(hostRows) {
        hostRows.filter { it.status != HostAccountUsageStatus.READY || it.providers.isEmpty() }
    }
    LazyColumn(
        modifier = modifier,
        contentPadding = PaddingValues(bottom = 16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        if (services.isEmpty()) {
            item {
                Text(stringResource(R.string.usage_no_readings), color = KiteColors.Muted, fontSize = 13.sp)
            }
        }
        for (service in services) {
            item(key = "cr-service/${service.provider}") {
                Text(providerLabel(service.provider), style = MaterialTheme.typography.titleMedium)
            }
            items(service.observations, key = { "cr/${service.provider}/${it.key.joinToString("\u001f")}" }) { observation ->
                Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Row(
                        Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            stringResource(
                                if (observation.sources.size > 1) R.string.usage_same_reading_sources else R.string.usage_sources,
                                observation.sources.joinToString("、") { it.host },
                            ),
                            modifier = Modifier.weight(1f),
                            color = KiteColors.Muted,
                            fontSize = 11.sp,
                        )
                        observation.accountLabel?.let { AccountLabelChip(it) }
                        observation.usage.plan?.takeIf { it.isNotBlank() }?.let {
                            Text(it.replaceFirstChar(Char::uppercaseChar), color = KiteColors.Muted, fontSize = 12.sp)
                        }
                    }
                    AccountUsageDetails(observation.usage, service.provider, showHeading = false)
                }
            }
        }
        if (unavailable.isNotEmpty()) {
            item(key = "cr-source-status") {
                var expanded by remember { mutableStateOf(false) }
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    TextButton(onClick = { expanded = !expanded }, contentPadding = PaddingValues(0.dp)) {
                        Text(stringResource(R.string.usage_source_status, unavailable.size), fontSize = 12.sp)
                    }
                    if (expanded) {
                        for (host in unavailable) {
                            val message = when (host.status) {
                                HostAccountUsageStatus.OFFLINE -> R.string.usage_host_offline
                                HostAccountUsageStatus.UNAVAILABLE -> R.string.usage_host_unavailable
                                HostAccountUsageStatus.READY -> R.string.usage_host_no_providers
                            }
                            Text(
                                stringResource(R.string.usage_source_status_detail, host.host, stringResource(message)),
                                color = KiteColors.Muted,
                                fontSize = 11.sp,
                            )
                        }
                    }
                }
            }
        }
    }
}
