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

enum ControlRoomTab: Hashable {
    case usage
    case hosts
}

struct ControlRoomView: View {
    @Bindable var model: ClientModel
    let onBack: () -> Void
    let openHostResources: (WorkspaceHostTarget) -> Void
    @State private var tab: ControlRoomTab
    @State private var refreshed: ControlRoomSummaryInfo?
    @State private var loading = false
    @State private var failed = false
    @State private var refreshRequest = 0
    @Environment(\.workspacePageActive) private var active

    init(model: ClientModel, onBack: @escaping () -> Void, openHostResources: @escaping (WorkspaceHostTarget) -> Void,
         initialTab: ControlRoomTab = .usage) {
        self.model = model
        self.onBack = onBack
        self.openHostResources = openHostResources
        _tab = State(initialValue: initialTab)
    }

    private var summary: ControlRoomSummaryInfo {
        model.controlRoom ?? refreshed ?? ControlRoomSummaryInfo(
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
        WorkspaceDetailPage(title: tr("control_room_title"), onBack: onBack) {
            VStack(alignment: .leading, spacing: 12) {
                fleetSummaryStrip(current)

                HStack(spacing: 8) {
                    Picker(controlRoomText("tabs"), selection: $tab) {
                        Text(controlRoomText("tab_usage")).tag(ControlRoomTab.usage)
                        Text(controlRoomText("tab_hosts")).tag(ControlRoomTab.hosts)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 264)
                    .accessibilityIdentifier("control-room-tabs")

                    Spacer(minLength: 0)
                    refreshButton
                }

                if failed {
                    Text(controlRoomText("refresh_failed")).font(.caption).foregroundStyle(SessionIslandStyle.pending)
                }

                if current.hosts.isEmpty {
                    Text(tr("control_room_empty"))
                        .font(.callout)
                        .foregroundStyle(SessionIslandStyle.secondaryText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    tabContents(current)
                }
            }
            .padding(14)
            .foregroundStyle(SessionIslandStyle.text)
            .disabled(!active)
            .onChange(of: active, initial: true) { _, active in
                if active && refreshRequest == 0 { refreshRequest = 1 }
            }
            .task(id: refreshRequest) {
                if refreshRequest > 0 { await refresh() }
            }
        }
    }

    private var refreshButton: some View {
        Button {
            refreshRequest += 1
        } label: {
            HStack(spacing: 6) {
                Group {
                    if loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .frame(width: 13, height: 13)
                .accessibilityHidden(true)
                Text(controlRoomText("refresh"))
            }
        }
        .controlSize(.small)
        .fixedSize()
        .help(tr("control_room_refresh"))
        .accessibilityLabel(tr("control_room_refresh"))
        .accessibilityValue(loading ? controlRoomText("refreshing") : "")
        .accessibilityIdentifier("control-room-refresh")
        .keyboardShortcut(active ? KeyboardShortcut("r", modifiers: .command) : nil)
        .disabled(loading)
    }

    private func tabContents(_ current: ControlRoomSummaryInfo) -> some View {
        ZStack(alignment: .topLeading) {
            ControlRoomUsageView(hosts: current.hosts) { source in
                model.displayHostLabel(for: source.id, fallback: source.name)
            }
            .opacity(tab == .usage ? 1 : 0)
            .allowsHitTesting(tab == .usage)
            .disabled(tab != .usage)
            .accessibilityHidden(tab != .usage)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(current.hosts, id: \.hostId) { host in
                        hostCard(host, recommended: current.recommendedHostId == host.hostId)
                    }
                }
            }
            .opacity(tab == .hosts ? 1 : 0)
            .allowsHitTesting(tab == .hosts)
            .disabled(tab != .hosts)
            .accessibilityHidden(tab != .hosts)
            .accessibilityIdentifier("control-room-hosts")
        }
    }

    private func fleetSummaryStrip(_ current: ControlRoomSummaryInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                statPill(
                    title: tr("control_room_online_hosts"),
                    value: "\(current.connectedHosts)/\(current.totalHosts)",
                    accent: current.connectedHosts > 0 ? SessionIslandStyle.running : SessionIslandStyle.secondaryText
                )
                statPill(
                    title: tr("control_room_working_sessions"),
                    value: "\(current.workingSessions)",
                    accent: current.workingSessions > 0 ? .accentColor : SessionIslandStyle.secondaryText
                )
                statPill(
                    title: tr("control_room_pending_actions"),
                    value: "\(max(current.pendingActionCount, current.blockedSessions))",
                    accent: (current.pendingActionCount > 0 || current.blockedSessions > 0)
                        ? SessionIslandStyle.pending : SessionIslandStyle.secondaryText
                )
                statPill(
                    title: tr("control_room_unread_notices"),
                    value: "\(current.unreadCount)",
                    accent: current.unreadCount > 0 ? .accentColor : SessionIslandStyle.secondaryText
                )
            }
            if let recommendedId = current.recommendedHostId, !recommendedId.isEmpty {
                let fallback = current.hosts.first(where: { $0.hostId == recommendedId })?.hostLabel ?? recommendedId
                let display = model.displayHostLabel(for: recommendedId, fallback: fallback)
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                    Text(String(format: tr("control_room_recommended_host"), display))
                        .font(.caption.weight(.medium))
                }
                .padding(.horizontal, 2)
                .accessibilityIdentifier("control-room-recommended-host")
            }
        }
    }

    private func statPill(title: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(SessionIslandStyle.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(value).font(.callout.weight(.semibold).monospacedDigit()).foregroundStyle(accent)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SessionIslandStyle.card, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    private func hostCard(_ host: ControlRoomHostSummaryInfo, recommended: Bool) -> some View {
        let display = model.displayHostLabel(for: host.hostId, fallback: ControlRoomUsage.Source(host).name)
        let backendColor = terminalBackendColor(host.terminalBackend)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                Circle()
                    .fill(host.connection == .connected ? SessionIslandStyle.running
                          : host.connection == .failed ? .red : SessionIslandStyle.mutedText)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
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

            HStack(spacing: 8) {
                Spacer()
                if host.connection == .disconnected || host.connection == .failed {
                    Button(tr("connect")) { model.connect(host.hostId) }
                        .disabled(model.busy)
                        .accessibilityLabel(controlRoomFormat("connect_host", display))
                        .accessibilityIdentifier("control-room-connect-\(host.hostId)")
                }
                Button(tr("host_resources")) {
                    openHostResources(WorkspaceHostTarget(id: host.hostId, name: display))
                }
                .accessibilityLabel(controlRoomFormat("host_resources", display))
                .accessibilityIdentifier("control-room-resources-\(host.hostId)")
            }
            .controlSize(.small)

            usageSection(for: host)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SessionIslandStyle.card, in: RoundedRectangle(cornerRadius: 9))
        .accessibilityIdentifier("control-room-host-\(host.hostId)")
    }

    @ViewBuilder
    private func usageSection(for host: ControlRoomHostSummaryInfo) -> some View {
        if host.providersUsage.isEmpty || host.accountUsageStatus == .unavailable {
            Text(ControlRoomUsage.Source(host).statusLabel).font(.caption).foregroundStyle(.secondary)
        }

        ForEach(ControlRoomUsage.services([host])) { service in
            ForEach(service.observations) { observation in
                ControlRoomQuotaRow(provider: service.id, accountLabel: observation.accountLabel, usage: observation.usage)
            }
        }
    }

    private func refresh() async {
        guard active, !loading else { return }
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
