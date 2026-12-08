import SwiftUI

enum ControlRoomFormatting {
    private static let bytesPerGiB: Double = 1_073_741_824

    static func gib(_ bytes: UInt64) -> Double {
        Double(bytes) / bytesPerGiB
    }

    static func telemetryChips(_ telemetry: ControlRoomTelemetryInfo) -> [String] {
        var chips: [String] = []
        if let cpu = telemetry.cpuPercent {
            chips.append(String(format: tr("control_room_telemetry_cpu"), cpu))
        }
        if telemetry.memoryTotalBytes > 0 {
            chips.append(String(
                format: tr("control_room_telemetry_mem"),
                gib(telemetry.memoryUsedBytes),
                gib(telemetry.memoryTotalBytes)
            ))
        }
        if telemetry.agentMemoryLimitBytes > 0 {
            chips.append(String(
                format: tr("control_room_telemetry_agent_budget"),
                gib(telemetry.agentMemoryUsedBytes),
                gib(telemetry.agentMemoryLimitBytes)
            ))
        }
        if let gpu = telemetry.gpuPercent {
            chips.append(String(format: tr("control_room_telemetry_gpu"), gpu))
        }
        if let cpuTemp = telemetry.cpuTempC {
            chips.append("CPU " + String(format: tr("control_room_telemetry_temp"), cpuTemp))
        }
        if let gpuTemp = telemetry.gpuTempC {
            chips.append("GPU " + String(format: tr("control_room_telemetry_temp"), gpuTemp))
        }
        return chips
    }
}

struct ControlRoomView: View {
    @Bindable var model: ClientModel
    var showsCloseButton = true
    @State private var refreshed: ControlRoomSummaryInfo?
    @State private var loading = false
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    private var summary: ControlRoomSummaryInfo {
        if let live = model.controlRoom, !live.hosts.isEmpty || refreshed == nil {
            return live
        }
        return refreshed ?? ControlRoomSummaryInfo(
            connectedHosts: 0,
            totalHosts: 0,
            workingSessions: 0,
            blockedSessions: 0,
            pendingActionCount: 0,
            unreadCount: 0,
            recommendedHostId: nil,
            hosts: []
        )
    }

    var body: some View {
        let current = summary
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Label(tr("control_room_title"), systemImage: "gauge.with.dots.needle.67percent")
                    .font(.headline)
                Spacer()
                if loading {
                    ProgressView().controlSize(.small).accessibilityLabel(tr("usage_loading"))
                }
                Button(tr("control_room_refresh")) { Task { await refresh() } }
                    .disabled(loading)
                    .accessibilityIdentifier("control-room-refresh")
                if showsCloseButton {
                    Button(tr("usage_close")) { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }

            fleetSummaryStrip(current)

            if failed {
                Text(tr("usage_failed")).font(.caption).foregroundStyle(Color.orange)
            }

            if current.hosts.isEmpty {
                Text(tr("control_room_empty"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(current.hosts, id: \.hostId) { host in
                            hostCard(host, recommended: current.recommendedHostId == host.hostId)
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(
            minWidth: showsCloseButton ? WorkspaceView.sheetWidth : 640,
            minHeight: showsCloseButton ? 520 : 540
        )
        .task { await refresh() }
    }

    private func fleetSummaryStrip(_ current: ControlRoomSummaryInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                statPill(
                    title: tr("control_room_online_hosts"),
                    value: "\(current.connectedHosts)/\(current.totalHosts)",
                    accent: current.connectedHosts > 0 ? Color.green : Color.secondary
                )
                statPill(
                    title: tr("control_room_working_sessions"),
                    value: "\(current.workingSessions)",
                    accent: current.workingSessions > 0 ? Color.cyan : Color.secondary
                )
                statPill(
                    title: tr("control_room_pending_actions"),
                    value: "\(max(current.pendingActionCount, current.blockedSessions))",
                    accent: (current.pendingActionCount > 0 || current.blockedSessions > 0) ? Color.orange : Color.secondary
                )
                statPill(
                    title: tr("control_room_unread_notices"),
                    value: "\(current.unreadCount)",
                    accent: current.unreadCount > 0 ? Color.accentColor : Color.secondary
                )
            }
            if let recommendedId = current.recommendedHostId, !recommendedId.isEmpty {
                let fallback = current.hosts.first(where: { $0.hostId == recommendedId })?.hostLabel ?? recommendedId
                let display = model.displayHostLabel(for: recommendedId, fallback: fallback)
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").foregroundStyle(Color.accentColor)
                    Text(String(format: tr("control_room_recommended_host"), display))
                        .font(.caption.weight(.medium))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                .accessibilityIdentifier("control-room-recommended-host")
            }
        }
    }

    private func statPill(title: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            Text(value).font(.callout.weight(.semibold).monospacedDigit()).foregroundStyle(accent)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    private func hostCard(_ host: ControlRoomHostSummaryInfo, recommended: Bool) -> some View {
        let display = model.displayHostLabel(for: host.hostId, fallback: host.hostLabel.isEmpty ? host.address : host.hostLabel)
        let backendColor = terminalBackendColor(host.terminalBackend)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 6) {
                Circle()
                    .fill(host.connection == .connected ? Color.green : host.connection == .failed ? Color.red : Color.secondary)
                    .frame(width: 7, height: 7)
                Text(display).font(.headline).lineLimit(1)
                if recommended {
                    Text(tr("control_room_recommended_badge"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor, in: Capsule())
                }
                Spacer(minLength: 4)
                Text(terminalBackendLabel(host.terminalBackend))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(backendColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(backendColor.opacity(0.14), in: Capsule())
                    .accessibilityIdentifier("control-room-backend-\(host.hostId)")
            }

            HStack(spacing: 8) {
                Text(connectionLabel(host.connection))
                    .font(.caption)
                    .foregroundStyle(host.connection == .connected ? Color.secondary : Color.orange)
                Text("·").foregroundStyle(.tertiary)
                Text(String(
                    format: tr("control_room_sessions_summary"),
                    Int(host.activeSessions),
                    Int(host.workingSessions),
                    Int(max(host.blockedSessions, host.pendingActionCount))
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let score = host.placementScore {
                    Text(String(format: tr("control_room_placement_score"), Int(score)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary.opacity(0.45), in: Capsule())
                }
            }

            if host.connection == .connected && host.terminalBackend == .none {
                Text(tr("terminal_backend_none_hint"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let telemetry = host.telemetry, telemetry.available {
                let chips = ControlRoomFormatting.telemetryChips(telemetry)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(memoryPressureLabel(telemetry.memoryPressure))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(memoryPressureColor(telemetry.memoryPressure))
                        if let profile = telemetry.profileLabel, !profile.isEmpty {
                            Text("·").foregroundStyle(.tertiary)
                            Text(profile).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if let watts = telemetry.packagePowerWatts {
                            Text("·").foregroundStyle(.tertiary)
                            Text(String(format: "%.1f W", watts)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    if !chips.isEmpty {
                        Text(chips.joined(separator: " · "))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 7))
            }

            usageSection(for: host)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("control-room-host-\(host.hostId)")
    }

    @ViewBuilder
    private func usageSection(for host: ControlRoomHostSummaryInfo) -> some View {
        switch host.accountUsageStatus {
        case .offline:
            if host.providersUsage.isEmpty {
                Text(tr("usage_host_offline")).font(.caption).foregroundStyle(.secondary)
            } else {
                providerUsageRows(host.providersUsage)
            }
        case .unavailable:
            Text(tr("usage_host_unavailable")).font(.caption).foregroundStyle(.secondary)
            if !host.providersUsage.isEmpty {
                providerUsageRows(host.providersUsage)
            }
        case .ready:
            if host.providersUsage.isEmpty {
                Text(tr("usage_host_no_providers")).font(.caption).foregroundStyle(.secondary)
            } else {
                providerUsageRows(host.providersUsage)
            }
        }
    }

    private func providerUsageRows(_ rows: [ProviderAccountUsageInfo]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, profile in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(accountUsageProviderName(profile.provider))
                            .font(.subheadline.weight(.medium))
                        if let label = profile.accountLabel, !label.isEmpty {
                            Text(label)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                        if let plan = profile.usage.plan, !plan.isEmpty {
                            Text(plan.capitalized)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    AccountUsageDetails(usage: profile.usage, provider: profile.provider)
                }
            }
        }
    }

    private func refresh() async {
        guard !loading else { return }
        loading = true
        failed = false
        defer { loading = false }
        do {
            refreshed = try await model.refreshControlRoom()
        } catch is CancellationError {
            return
        } catch {
            failed = true
        }
    }
}
