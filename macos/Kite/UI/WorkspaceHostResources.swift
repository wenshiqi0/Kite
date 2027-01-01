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
        return profile.available && (!profile.budgetSupported || profile.limitEnforced) && profile.canStartAgents
    }

    static func warning(_ profile: HostResourcesInfo?) -> Warning? {
        guard let profile, profile.memoryPressure != .normal || !canStart(profile) else { return nil }
        let missingEnforcement = profile.budgetSupported && !profile.limitEnforced
        let title: String
        if !profile.available {
            title = "resource_unavailable"
        } else if missingEnforcement {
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
        return Warning(title: title, detail: detail, critical: profile.memoryPressure == .critical || missingEnforcement)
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

struct ChatResourceWarning: View {
    let warning: WorkspaceHostResources.Warning
    let onDetails: () -> Void

    var body: some View {
        let tone: KiteStatusTone = warning.critical ? .error : .warning
        Button(action: onDetails) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .accessibilityHidden(true)
                Text(tr(warning.title))
                Text(tr("details"))
                    .foregroundStyle(KitePalette.link)
                    .fixedSize()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(tone.foreground)
            .lineLimit(1)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tr(warning.detail ?? warning.title))
        .accessibilityIdentifier("workspace-resource-details")
    }
}

struct WorkspaceResourceWarning: View {
    let warning: WorkspaceHostResources.Warning
    var onDetails: (() -> Void)? = nil

    var body: some View {
        let tone: KiteStatusTone = warning.critical ? .error : .warning
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let borderColor = warning.critical ? KitePalette.error : KitePalette.warningBorder
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(tone.foreground)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(tr(warning.title))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(KitePalette.text)
                if let detail = warning.detail {
                    Text(tr(detail))
                        .font(.caption)
                        .foregroundStyle(KitePalette.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let onDetails {
                Button(tr("details"), action: onDetails)
                    .buttonStyle(KiteSecondaryButtonStyle(minHeight: 24, horizontalPadding: 10))
                    .accessibilityIdentifier("workspace-resource-details")
            }
        }
        .padding(10)
        .background(tone.capsule, in: shape)
        .overlay { shape.strokeBorder(borderColor, lineWidth: 1).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
    }
}

struct WorkspaceHostResourcesPage: View {
    let model: ClientModel
    let host: WorkspaceHostTarget
    let onBack: () -> Void
    @Environment(\.workspacePageActive) private var active
    @State private var operation = WorkspaceManagementOperation()
    @State private var editingLimit = false
    @State private var limit = ""
    @State private var showAllProcesses = false
    @State private var subscription: WorkspaceFeed?

    private var connection: HostConnectionInfo? { host.connection(in: model.snapshot) }
    private var connected: Bool { connection?.connection == .connected }
    private var observing: Bool { active && connected }
    private var working: Bool { operation.working }

    var body: some View {
        WorkspaceDetailPage(title: tr("host_resources"), subtitle: host.name,
                            backEnabled: !working, fitsContent: true, onBack: back) {
            VStack(alignment: .leading, spacing: 12) {
                resourceContent
                if let failure = operation.failure {
                    Text(failure).font(.callout).foregroundStyle(KitePalette.error).textSelection(.enabled)
                }
            }
            .padding(16)
        } footer: {
            resourceFooter
        }
        .onChange(of: observing, initial: true) { _, enabled in
            subscription?.cancelSubscription()
            subscription = nil
            if enabled { subscription = try? model.subscribeHostResources(hostId: host.id) }
        }
        .onDisappear {
            subscription?.cancelSubscription()
            subscription = nil
        }
        .accessibilityIdentifier("workspace-host-resource-page")
    }

    @ViewBuilder
    private var resourceFooter: some View {
        if editingLimit, connected, let profile = connection?.resources, profile.available, profile.budgetSupported {
            let committed = Double(profile.agentMemoryUsedBytes) + Double(profile.agentStartupReservedBytes)
            let parsed = WorkspaceHostResources.budgetBytes(limit)
            VStack(alignment: .leading, spacing: 8) {
                TextField("", text: $limit, prompt: Text(tr("resource_limit_gib")))
                    .labelsHidden()
                    .textFieldStyle(KiteTextFieldStyle())
                    .disabled(working)
                    .accessibilityLabel(tr("resource_limit_gib"))
                    .accessibilityIdentifier("host-resource-limit-value")
                Text(String(format: tr("resource_limit_hint"), WorkspaceHostResources.bytes(committed)))
                    .font(.caption).foregroundStyle(KitePalette.muted)
                Text(tr("resource_limit_effect")).font(.caption).foregroundStyle(KitePalette.muted)
                if parsed == nil {
                    Text(tr("resource_limit_range")).font(.caption).foregroundStyle(KitePalette.warning)
                }
                HStack(spacing: 8) {
                    if working { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(tr("cancel")) { editingLimit = false }
                        .buttonStyle(KiteSecondaryButtonStyle())
                        .disabled(working)
                    Button(tr("resource_save_limit")) {
                        if let parsed { perform(limit: parsed) }
                    }
                    .buttonStyle(KitePrimaryButtonStyle())
                    .disabled(parsed == nil || working)
                    .accessibilityIdentifier("host-resource-limit-save")
                }
            }
        } else {
            HStack(spacing: 8) {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button(tr("refresh")) { perform() }
                    .buttonStyle(KiteSecondaryButtonStyle())
                    .disabled(!connected || working)
                    .accessibilityIdentifier("host-resource-refresh")
            }
        }
    }

    @ViewBuilder
    private var resourceContent: some View {
        if !connected {
            Text(tr("resource_connect_hint")).foregroundStyle(KitePalette.muted)
        } else if let profile = connection?.resources {
            if let warning = WorkspaceHostResources.warning(profile) {
                WorkspaceResourceWarning(warning: warning)
            }
            if profile.available {
                resourceCard {
                    memory(profile)
                    Divider().overlay(KitePalette.line)
                    agentBudget(profile)
                }
                resourceCard {
                    cpu(profile)
                    telemetry(profile)
                }
                if !profile.processes.isEmpty {
                    resourceCard {
                        processes(profile.processes)
                    }
                }
            } else if let problem = profile.problem, !problem.isEmpty {
                Text(problem).font(.caption).foregroundStyle(KitePalette.muted).textSelection(.enabled)
            }
        } else {
            ProgressView(tr("resource_sampling")).controlSize(.small)
        }
    }

    private func resourceCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(KitePalette.surface, in: shape)
        .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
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
            if profile.budgetSupported {
                meter(tr("resource_agent_budget"), value: memoryRatio(profile.agentMemoryUsedBytes, limitBytes),
                      fraction: limitBytes > 0 ? committed / Double(limitBytes) : nil, detail: detail)
                Text(tr(profile.limitEnforced ? "resource_limit_enforced" : "resource_limit_not_enforced"))
                    .font(.caption)
                    .foregroundStyle(profile.limitEnforced ? KitePalette.muted : KitePalette.warning)
                if profile.agentReclaimableBytes > 0 {
                    Text(String(format: tr("resource_reclaimable"), WorkspaceHostResources.bytes(profile.agentReclaimableBytes)))
                        .font(.caption).foregroundStyle(KitePalette.muted)
                }
                if profile.agentMigrationReservedBytes > 0 {
                    Text(String(format: tr("resource_migration_reserve"), WorkspaceHostResources.bytes(profile.agentMigrationReservedBytes)))
                        .font(.caption).foregroundStyle(KitePalette.muted)
                }
                if profile.agentStartupReservedBytes > 0 {
                    Text(String(format: tr("resource_startup_reserve"), WorkspaceHostResources.bytes(profile.agentStartupReservedBytes)))
                        .font(.caption).foregroundStyle(KitePalette.muted)
                }
                if !editingLimit {
                    Button(tr("resource_edit_limit")) {
                        limit = WorkspaceHostResources.budgetInput(limitBytes)
                        editingLimit = true
                    }
                    .buttonStyle(KiteSecondaryButtonStyle())
                    .disabled(working)
                    .accessibilityIdentifier("host-resource-limit-edit")
                }
            } else {
                meter(tr("resource_agent_usage"), value: WorkspaceHostResources.bytes(profile.agentMemoryUsedBytes),
                      detail: detail)
                Text(tr("resource_budget_unsupported_platform"))
                    .font(.caption)
                    .foregroundStyle(KitePalette.muted)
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
                Text(String(format: tr("resource_profile"), summary)).font(.caption).foregroundStyle(KitePalette.muted)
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
                .font(.caption).foregroundStyle(KitePalette.muted)
        }
    }

    private func processes(_ processes: [ResourceProcessInfo]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("resource_top_processes"))
                .font(.callout.weight(.semibold))
                .foregroundStyle(KitePalette.text)
            ForEach(processes.prefix(showAllProcesses ? 8 : 3), id: \.pid) { process in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(process.name).foregroundStyle(KitePalette.text).lineLimit(1)
                        Text("PID \(process.pid) · \(tr(process.managed ? "resource_agent_process" : "resource_other_process"))")
                            .font(.caption).foregroundStyle(KitePalette.muted)
                    }
                    Spacer()
                    Text(WorkspaceHostResources.bytes(process.memoryBytes))
                        .foregroundStyle(KitePalette.text)
                        .monospacedDigit()
                }
                .font(.callout)
            }
            if processes.count > 3 {
                Button(tr(showAllProcesses ? "resource_collapse_processes" : "resource_all_processes")) {
                    showAllProcesses.toggle()
                }
                .buttonStyle(KiteSecondaryButtonStyle(minHeight: 24, horizontalPadding: 10))
            }
        }
    }

    private func meter(_ title: String, value: String, fraction: Double? = nil, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).fontWeight(.semibold).foregroundStyle(KitePalette.text)
                Spacer()
                Text(value).foregroundStyle(KitePalette.text).monospacedDigit().multilineTextAlignment(.trailing)
            }
            .font(.callout)
            if let fraction, fraction.isFinite {
                ProgressView(value: min(1, max(0, fraction)))
                    .tint(KitePalette.link)
                    .accessibilityHidden(true)
            }
            if let detail { Text(detail).font(.caption).foregroundStyle(KitePalette.muted) }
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
    @Environment(\.workspacePageActive) private var active

    private var working: Bool { operation.working }
    private var canRelease: Bool { !working && !model.busy && host.canReleaseArchived(in: model.snapshot) }

    var body: some View {
        WorkspaceDetailPage(title: tr("release_archived_processes"), subtitle: host.name,
                            backEnabled: !working, fitsContent: true, onBack: onBack) {
            VStack(alignment: .leading, spacing: 8) {
                if let result {
                    Text(String(format: tr("archived_release_result"), Int(result.reclaimed), Int(result.retained), Int(result.failed)))
                        .font(.callout)
                        .foregroundStyle(KitePalette.text)
                        .accessibilityIdentifier("host-release-archived-result")
                } else {
                    Text(tr("archived_release_confirmation"))
                        .font(.callout)
                        .foregroundStyle(KitePalette.text)
                }
                if let failure = operation.failure {
                    Text(failure)
                        .font(.callout)
                        .foregroundStyle(KitePalette.error)
                        .textSelection(.enabled)
                }
            }
            .padding(16)
        } footer: {
            HStack(spacing: 8) {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                if result == nil {
                    Button(tr("cancel"), action: onBack)
                        .buttonStyle(KiteSecondaryButtonStyle())
                        .keyboardShortcut(active ? .cancelAction : nil)
                        .disabled(working)
                    Button(tr("release_archived_confirm"), action: release)
                        .buttonStyle(KitePrimaryButtonStyle())
                        .disabled(!canRelease)
                        .accessibilityIdentifier("host-release-archived-confirm")
                } else {
                    Button(tr("workspace_done"), action: onBack)
                        .buttonStyle(KitePrimaryButtonStyle())
                        .keyboardShortcut(active ? .defaultAction : nil)
                        .disabled(working)
                }
            }
        }
        .accessibilityIdentifier("workspace-release-archived-page")
    }

    private func release() {
        host.releaseArchived(model: model, operation: operation) { result = $0 }
    }
}
