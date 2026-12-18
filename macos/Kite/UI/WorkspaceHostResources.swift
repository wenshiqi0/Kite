import SwiftUI

struct WorkspaceHostTarget: Identifiable {
    let id: String
    let name: String

    func connection(in state: CoreSnapshot?) -> HostConnectionInfo? {
        state?.hostConnections.first { $0.hostId == id }
    }

    func isConnected(in state: CoreSnapshot?) -> Bool {
        connection(in: state)?.connection == .connected
    }

    func canReleaseArchived(in state: CoreSnapshot?) -> Bool {
        guard let info = connection(in: state), info.connection == .connected else { return false }
        return info.providers.contains { $0.release }
    }

    @MainActor
    func updateResources(
        limit: UInt64? = nil, model: ClientModel, operation: WorkspaceManagementOperation,
        onUpdated: @escaping () -> Void
    ) {
        operation.run(model: model, allowed: { isConnected(in: model.snapshot) }) { core in
            guard isConnected(in: try core.snapshot()) else { throw WorkspaceManagementFailure("resource_connect_hint") }
            if let limit {
                try await core.setAgentMemoryLimit(hostId: id, bytes: limit)
            } else {
                try await core.refreshHostResources(hostId: id)
            }
            onUpdated()
            if let state = try? core.snapshot() { model.accept(state) }
        }
    }

    @MainActor
    func releaseArchived(
        model: ClientModel, operation: WorkspaceManagementOperation, onReleased: @escaping (SessionCleanupInfo) -> Void
    ) {
        operation.run(model: model, allowed: { !model.busy && canReleaseArchived(in: model.snapshot) }) { core in
            guard canReleaseArchived(in: try core.snapshot()) else { throw WorkspaceManagementFailure("archived_release_unavailable") }
            onReleased(try await core.releaseArchivedSessions(hostId: id))
            if let state = try? core.snapshot() { model.accept(state) }
        }
    }
}

enum WorkspaceHostResources {
    static let gib: Double = 1_073_741_824

    struct Warning: Equatable {
        let title: String
        let detail: String?
        let critical: Bool
    }

    static func canStart(_ profile: HostResourcesInfo?) -> Bool {
        guard let profile else { return false }
        return profile.available && profile.limitEnforced && profile.canStartAgents
    }

    static func warning(_ profile: HostResourcesInfo?) -> Warning? {
        guard let profile, profile.memoryPressure != .normal || !canStart(profile) else { return nil }
        let title: String
        if !profile.available {
            title = "resource_unavailable"
        } else if !profile.limitEnforced {
            title = "resource_protection_unavailable"
        } else {
            title = switch profile.reason {
            case .hostMemory: "resource_host_memory_warning"
            case .agentBudget: "resource_agent_memory_warning"
            case .memoryStall: "resource_memory_stall"
            case .recentOom: "resource_oom_warning"
            case .startupReservation: "resource_start_paused"
            case .enforcementUnavailable: "resource_protection_unavailable"
            case .none: "resource_memory_recovering"
            }
        }
        let detail: String?
        if !profile.available { detail = nil }
        else if profile.reason == .recentOom { detail = "resource_oom_hint" }
        else { detail = canStart(profile) ? "resource_existing_tasks_continue" : "resource_new_sessions_paused" }
        return Warning(title: title, detail: detail, critical: profile.memoryPressure == .critical || !profile.limitEnforced)
    }

    static func budgetBytes(_ input: String) -> UInt64? {
        guard let amount = Double(input.trimmingCharacters(in: .whitespacesAndNewlines)),
              amount.isFinite, (0.25...1024).contains(amount) else { return nil }
        return UInt64(amount * gib)
    }

    static func bytes(_ bytes: Double) -> String {
        if bytes >= gib { return String(format: "%.1f GiB", bytes / gib) }
        return String(format: "%.0f MiB", bytes / 1_048_576)
    }

    static func bytes(_ bytes: UInt64) -> String { Self.bytes(Double(bytes)) }

    static func budgetInput(_ bytes: UInt64) -> String {
        (Double(bytes) / gib).formatted(.number.locale(Locale(identifier: "en_US_POSIX"))
            .grouping(.never).precision(.fractionLength(0...2)))
    }
}

struct WorkspaceResourceWarning: View {
    let warning: WorkspaceHostResources.Warning
    var onDetails: (() -> Void)? = nil

    var body: some View {
        let tint: Color = warning.critical ? .red : SessionIslandStyle.pending
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(tr(warning.title)).font(.callout.weight(.semibold))
                if let detail = warning.detail {
                    Text(tr(detail)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let onDetails {
                Button(tr("details"), action: onDetails).controlSize(.small)
                    .accessibilityIdentifier("workspace-resource-details")
            }
        }
        .padding(10)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }
}

struct WorkspaceHostResourcesPage: View {
    let model: ClientModel
    let host: WorkspaceHostTarget
    let onBack: () -> Void
    @State private var operation = WorkspaceManagementOperation()
    @State private var editingLimit = false
    @State private var limit = ""
    @State private var showAllProcesses = false

    private var connection: HostConnectionInfo? { host.connection(in: model.snapshot) }
    private var connected: Bool { connection?.connection == .connected }
    private var working: Bool { operation.working }

    var body: some View {
        WorkspaceDetailPage(title: tr("host_resources"), subtitle: host.name, backEnabled: !working, onBack: back) {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        resourceContent
                        if let failure = operation.failure {
                            Text(failure).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
                Divider().overlay(SessionIslandStyle.border)
                HStack {
                    if working { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(tr("refresh")) { perform() }
                        .disabled(!connected || working)
                        .accessibilityIdentifier("host-resource-refresh")
                }
                .padding(12)
            }
        }
        .accessibilityIdentifier("workspace-host-resource-page")
    }

    @ViewBuilder
    private var resourceContent: some View {
        if !connected {
            Text(tr("resource_connect_hint")).foregroundStyle(.secondary)
        } else if let profile = connection?.resources {
            if let warning = WorkspaceHostResources.warning(profile) {
                WorkspaceResourceWarning(warning: warning)
            }
            if profile.available {
                memory(profile)
                agentBudget(profile)
                Divider()
                cpu(profile)
                telemetry(profile)
                if !profile.processes.isEmpty { processes(profile.processes) }
            } else if let problem = profile.problem, !problem.isEmpty {
                Text(problem).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        } else {
            ProgressView(tr("resource_sampling")).controlSize(.small)
        }
    }

    private func back() {
        if editingLimit { editingLimit = false }
        else { onBack() }
    }

    private func memory(_ profile: HostResourcesInfo) -> some View {
        let total = profile.memoryTotalBytes
        let used = total - min(total, profile.memoryAvailableBytes)
        let detail = String(format: tr("resource_available_swap"), WorkspaceHostResources.bytes(profile.memoryAvailableBytes),
                            WorkspaceHostResources.bytes(profile.swapUsedBytes), WorkspaceHostResources.bytes(profile.swapTotalBytes))
        return meter(tr("resource_host_memory"), value: memoryRatio(used, total),
                     fraction: total > 0 ? Double(used) / Double(total) : nil, detail: detail)
    }

    private func agentBudget(_ profile: HostResourcesInfo) -> some View {
        let limitBytes = profile.agentMemoryLimitBytes
        let committed = Double(profile.agentMemoryUsedBytes) + Double(profile.agentStartupReservedBytes)
        let detail = String(format: tr("resource_agent_count"), Int(profile.agentProcessCount), percent(profile.agentCpuPercent))
        return VStack(alignment: .leading, spacing: 8) {
            meter(tr("resource_agent_budget"), value: memoryRatio(profile.agentMemoryUsedBytes, limitBytes),
                  fraction: limitBytes > 0 ? committed / Double(limitBytes) : nil, detail: detail)
            Text(tr(profile.limitEnforced ? "resource_limit_enforced" : "resource_limit_not_enforced"))
                .font(.caption)
                .foregroundStyle(profile.limitEnforced ? Color.secondary : .orange)
            if profile.agentReclaimableBytes > 0 {
                Text(String(format: tr("resource_reclaimable"), WorkspaceHostResources.bytes(profile.agentReclaimableBytes)))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if profile.agentMigrationReservedBytes > 0 {
                Text(String(format: tr("resource_migration_reserve"), WorkspaceHostResources.bytes(profile.agentMigrationReservedBytes)))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if profile.agentStartupReservedBytes > 0 {
                Text(String(format: tr("resource_startup_reserve"), WorkspaceHostResources.bytes(profile.agentStartupReservedBytes)))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if editingLimit {
                let parsed = WorkspaceHostResources.budgetBytes(limit)
                TextField(tr("resource_limit_gib"), text: $limit)
                    .textFieldStyle(.roundedBorder)
                    .disabled(working)
                    .accessibilityIdentifier("host-resource-limit-value")
                Text(String(format: tr("resource_limit_hint"), WorkspaceHostResources.bytes(committed)))
                    .font(.caption).foregroundStyle(.secondary)
                Text(tr("resource_limit_effect")).font(.caption).foregroundStyle(.secondary)
                if parsed == nil {
                    Text(tr("resource_limit_range")).font(.caption).foregroundStyle(.orange)
                }
                HStack {
                    Button(tr("cancel")) { editingLimit = false }.disabled(working)
                    Button(tr("resource_save_limit")) {
                        if let parsed { perform(limit: parsed) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(parsed == nil || working)
                    .accessibilityIdentifier("host-resource-limit-save")
                }
            } else {
                Button(tr("resource_edit_limit")) {
                    limit = WorkspaceHostResources.budgetInput(limitBytes)
                    editingLimit = true
                }
                .disabled(working)
                .accessibilityIdentifier("host-resource-limit-edit")
            }
        }
    }

    private func cpu(_ profile: HostResourcesInfo) -> some View {
        let threads = profile.cpuThreads
        let topology = threads > profile.cpuCores
            ? String(format: tr("resource_cpu_cores_threads"), Int(profile.cpuCores), Int(threads))
            : String(format: tr("resource_cpu_cores"), Int(profile.cpuCores))
        let frequency = profile.cpuFreqMhz.map { String(format: "%.2f GHz", Double($0) / 1_000) }
        let value = [percent(profile.cpuPercent), topology, frequency].compactMap { $0 }.joined(separator: " · ")
        let load = String(format: "%.2f / %.2f / %.2f", profile.loadOne, profile.loadFive, profile.loadFifteen)
        return meter("CPU", value: value, fraction: profile.cpuPercent.map { $0 / 100 },
                     detail: String(format: tr("resource_load"), load))
    }

    @ViewBuilder
    private func telemetry(_ profile: HostResourcesInfo) -> some View {
        if let power = profile.powerProfile {
            let summary = [power.platformProfile, power.epp ?? power.governor, power.driver].compactMap { $0 }
                .joined(separator: " / ")
            if !summary.isEmpty {
                Text(String(format: tr("resource_profile"), summary)).font(.caption).foregroundStyle(.secondary)
            }
        }
        let thermal = [
            profile.cpuTempC.map { String(format: "CPU %.1f°C", $0) },
            profile.storageTempC.map { String(format: "SSD %.1f°C", $0) },
            profile.wifiTempC.map { String(format: "Wi-Fi %.1f°C", $0) },
            profile.packagePowerWatts.map { String(format: "%.1f W", $0) }
        ].compactMap { $0 }
        if !thermal.isEmpty {
            meter(tr("resource_thermal"), value: thermal.joined(separator: " · "))
        }
        if let gpu = profile.gpu {
            let usage = gpu.utilizationPercent.map { percent($0) }
            let readings = [
                usage,
                gpu.temperatureC.map { String(format: "%.1f°C", $0) },
                gpu.clockMhz.map { "\($0) MHz" }
            ].compactMap { $0 }.joined(separator: " · ")
            let vram = if let used = gpu.vramUsedBytes, let total = gpu.vramTotalBytes, total > 0 {
                " · " + String(format: tr("resource_vram"), memoryRatio(used, total))
            } else { "" }
            meter("GPU", value: readings.isEmpty ? gpu.driver : readings,
                  fraction: gpu.utilizationPercent.map { $0 / 100 }, detail: gpu.name + vram)
        }
        if !profile.history.isEmpty {
            let temperatures = profile.history.compactMap(\.cpuTempC)
            let range = if let low = temperatures.min(), let high = temperatures.max() {
                String(format: "%.1f–%.1f°C", low, high)
            } else { "—" }
            let peak = percent(profile.history.compactMap(\.cpuPercent).max())
            Text(String(format: tr("resource_history_summary"), profile.history.count, range, peak))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func processes(_ processes: [ResourceProcessInfo]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text(tr("resource_top_processes")).font(.callout.weight(.semibold))
            ForEach(processes.prefix(showAllProcesses ? 8 : 3), id: \.pid) { process in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(process.name).lineLimit(1)
                        Text("PID \(process.pid) · \(tr(process.managed ? "resource_agent_process" : "resource_other_process"))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(WorkspaceHostResources.bytes(process.memoryBytes)).monospacedDigit()
                }
                .font(.callout)
            }
            if processes.count > 3 {
                Button(tr(showAllProcesses ? "resource_collapse_processes" : "resource_all_processes")) {
                    showAllProcesses.toggle()
                }
            }
        }
    }

    private func meter(_ title: String, value: String, fraction: Double? = nil, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).fontWeight(.semibold)
                Spacer()
                Text(value).monospacedDigit().multilineTextAlignment(.trailing)
            }
            .font(.callout)
            if let fraction, fraction.isFinite {
                ProgressView(value: min(1, max(0, fraction))).accessibilityHidden(true)
            }
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }

    private func memoryRatio(_ used: UInt64, _ total: UInt64) -> String {
        "\(WorkspaceHostResources.bytes(used)) / \(WorkspaceHostResources.bytes(total))"
    }

    private func percent(_ percent: Double?) -> String {
        percent.map { String(format: "%.1f%%", $0) } ?? "—"
    }

    private func perform(limit: UInt64? = nil) {
        host.updateResources(limit: limit, model: model, operation: operation) {
            if limit != nil { editingLimit = false }
        }
    }
}

struct WorkspaceReleaseArchivedPage: View {
    let model: ClientModel
    let host: WorkspaceHostTarget
    let onBack: () -> Void
    @State private var operation = WorkspaceManagementOperation()
    @State private var result: SessionCleanupInfo?

    private var working: Bool { operation.working }
    private var canRelease: Bool { !working && !model.busy && host.canReleaseArchived(in: model.snapshot) }

    var body: some View {
        WorkspaceDetailPage(title: tr("release_archived_processes"), subtitle: host.name, backEnabled: !working, onBack: onBack) {
            VStack(alignment: .leading, spacing: 12) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if let result {
                            Text(String(format: tr("archived_release_result"), Int(result.reclaimed), Int(result.retained), Int(result.failed)))
                                .accessibilityIdentifier("host-release-archived-result")
                        } else {
                            Text(tr("archived_release_confirmation"))
                        }
                        if let failure = operation.failure {
                            Text(failure).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    if working { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(tr(result == nil ? "cancel" : "workspace_done"), action: onBack).disabled(working)
                    if result == nil {
                        Button(tr("release_archived_confirm"), action: release)
                            .disabled(!canRelease)
                            .accessibilityIdentifier("host-release-archived-confirm")
                    }
                }
            }
            .padding(16)
        }
        .accessibilityIdentifier("workspace-release-archived-page")
    }

    private func release() {
        host.releaseArchived(model: model, operation: operation) { result = $0 }
    }
}
