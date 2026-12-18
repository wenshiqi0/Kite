import SwiftUI

enum SessionHandoffFormLogic {
    static func connectedHosts(in snapshot: CoreSnapshot?) -> [HostRecord] {
        guard let snapshot else { return [] }
        let connected = Set(snapshot.hostConnections.filter { $0.connection == .connected }.map(\.hostId))
        return snapshot.hosts.filter { connected.contains($0.id) }
    }

    static func defaultTargetHost(sourceHostId: String, snapshot: CoreSnapshot?) -> String {
        let hosts = connectedHosts(in: snapshot)
        if let recommended = snapshot?.controlRoom.recommendedHostId,
           !recommended.isEmpty,
           hosts.contains(where: { $0.id == recommended }) {
            return recommended
        }
        if hosts.contains(where: { $0.id == sourceHostId }) {
            return sourceHostId
        }
        return hosts.first?.id ?? ""
    }

    static func providers(for hostId: String, in snapshot: CoreSnapshot?) -> [ProviderInfo] {
        snapshot?.hostConnections.first(where: { $0.hostId == hostId })?.providers ?? []
    }

    static func preferredProvider(for hostId: String, sourceProvider: String, in snapshot: CoreSnapshot?) -> String {
        let available = providers(for: hostId, in: snapshot)
        if available.contains(where: { $0.id == sourceProvider }) {
            return sourceProvider
        }
        return available.first?.id ?? ""
    }
}

struct SessionHandoffPage: View {
    @Bindable var model: ClientModel
    let source: WorkspaceSessionKey
    let onBack: () -> Void
    let onCompleted: () -> Void
    @Environment(\.workspacePageActive) private var active

    @State private var activeSource: WorkspaceSessionKey
    @State private var loadGeneration: UInt64 = 0
    @State private var brief: SessionHandoffBriefInfo?
    @State private var loading = false
    @State private var loadFailed = false
    @State private var targetHost = ""
    @State private var targetProvider = ""
    @State private var targetTitle = ""
    @State private var targetCwd = ""
    @State private var prompt = ""
    @State private var submitting = false
    @State private var submitFailed = false
    @State private var confirmSendNow = false

    init(model: ClientModel, source: WorkspaceSessionKey, onBack: @escaping () -> Void, onCompleted: @escaping () -> Void) {
        self.model = model
        self.source = source
        self.onBack = onBack
        self.onCompleted = onCompleted
        _activeSource = State(initialValue: source)
    }

    private var connectedHosts: [HostRecord] {
        SessionHandoffFormLogic.connectedHosts(in: model.snapshot)
    }

    private var recommendedHostId: String? {
        model.controlRoom?.recommendedHostId
    }

    private var availableProviders: [ProviderInfo] {
        SessionHandoffFormLogic.providers(for: targetHost, in: model.snapshot)
    }

    private var canSubmit: Bool {
        active
            && !loading
            && !submitting
            && !model.busy
            && brief != nil
            && !targetHost.isEmpty
            && !targetProvider.isEmpty
            && availableProviders.contains { $0.id == targetProvider }
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        WorkspaceDetailPage(title: tr("session_handoff_title"),
                            backLabel: tr(confirmSendNow ? "cancel" : "workspace_back"),
                            backEnabled: !submitting, onBack: close) {
            VStack(alignment: .leading, spacing: 0) {
                Group {
                    if loading && brief == nil {
                        ProgressView(tr("session_handoff_loading"))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if loadFailed && brief == nil {
                        VStack(spacing: 12) {
                            Text(tr("session_handoff_load_failed"))
                                .font(.callout)
                                .foregroundStyle(Color.orange)
                                .multilineTextAlignment(.center)
                            Button(tr("retry")) { Task { await loadBrief() } }
                                .buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let brief {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                sourceSummaryCard(brief)
                                targetConfigurationSection
                            }
                            .padding(16)
                        }
                        .disabled(confirmSendNow)
                    }
                }
                .frame(maxHeight: .infinity)
                Divider().overlay(SessionIslandStyle.border)
                VStack(alignment: .leading, spacing: 8) {
                    if submitFailed {
                        Text(tr("session_handoff_failed")).font(.caption).foregroundStyle(Color.orange)
                    }
                    if confirmSendNow { sendConfirmation }
                    else { actions }
                }
                .padding(12)
            }
        }
        .accessibilityIdentifier("workspace-session-handoff-page")
        .onChange(of: source, initial: true) { old, next in
            activeSource = next
            if old != next {
                loadGeneration &+= 1
                brief = nil
                loadFailed = false
                submitFailed = false
            }
        }
        .task(id: active ? source : nil) {
            guard active, brief == nil else { return }
            activeSource = source
            await loadBrief()
        }
        .onChange(of: targetHost) { old, next in
            if old != next {
                if next == brief?.sourceHostId {
                    targetCwd = brief?.cwd ?? ""
                } else {
                    targetCwd = ""
                }
                syncProviderSelection()
            }
        }
        .onChange(of: availableProviders.map(\.id)) { _, _ in
            syncProviderSelection()
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button(tr("cancel"), action: close).disabled(submitting)
            Spacer()
            if submitting { ProgressView().controlSize(.small) }
            Button(tr("session_handoff_send_now")) { confirmSendNow = true }
                .disabled(!canSubmit)
                .accessibilityIdentifier("session-handoff-send-now")
            Button(tr("session_handoff_create_draft")) {
                Task { await execute(sendImmediately: false) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canSubmit)
            .accessibilityIdentifier("session-handoff-create-draft")
        }
    }

    private var sendConfirmation: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("session_handoff_send_confirm_title")).font(.callout.weight(.semibold))
            Text(tr("session_handoff_send_confirm_message"))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(tr("cancel"), action: close).disabled(submitting)
                if submitting { ProgressView().controlSize(.small) }
                Button(tr("session_handoff_send_now")) {
                    Task { await execute(sendImmediately: true) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
                .accessibilityIdentifier("session-handoff-send-confirm")
            }
        }
        .padding(10)
        .background(SessionIslandStyle.card, in: RoundedRectangle(cornerRadius: 8))
    }

    private func close() {
        guard !submitting else { return }
        if confirmSendNow { confirmSendNow = false }
        else { onBack() }
    }

    private func sourceSummaryCard(_ brief: SessionHandoffBriefInfo) -> some View {
        let hostName = model.displayHostLabel(for: brief.sourceHostId, fallback: brief.sourceHostLabel)
        let gitStatus = brief.gitStatusSummary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let gitDiff = brief.gitDiffStat?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return VStack(alignment: .leading, spacing: 6) {
            Text(tr("session_handoff_source_section"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(brief.title.isEmpty ? tr("untitled_session") : brief.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(hostName) · \(providerLabel(brief.sourceProvider))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let ws = brief.gitWorkspace {
                HStack(spacing: 5) {
                    Image(systemName: ws.linked ? "arrow.triangle.branch" : "folder")
                        .font(.caption2)
                        .foregroundStyle(ws.linked ? Color.accentColor : Color.secondary)
                    Text("\(ws.repoName)@\(ws.branch)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if ws.writeLocked {
                        Label(tr("worktree_write_locked_badge"), systemImage: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(Color.orange)
                    }
                }
            }
            if !gitStatus.isEmpty || !gitDiff.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("session_handoff_git_changes"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text([gitStatus, gitDiff].filter { !$0.isEmpty }.joined(separator: "\n"))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(6)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(8)
                .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private var targetConfigurationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("session_handoff_target_section"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if connectedHosts.isEmpty {
                Text(tr("session_handoff_no_target_hosts"))
                    .font(.caption)
                    .foregroundStyle(Color.orange)
            } else {
                Form {
                    Picker(tr("session_handoff_target_host"), selection: $targetHost) {
                        ForEach(connectedHosts, id: \.id) { host in
                            let suffix = host.id == recommendedHostId ? " · \(tr("control_room_recommended_badge"))" : ""
                            Text("\(model.displayName(for: host))\(suffix)").tag(host.id)
                        }
                    }
                    Picker(tr("session_handoff_target_provider"), selection: $targetProvider) {
                        ForEach(availableProviders, id: \.id) { provider in
                            Text(providerLabel(provider.id)).tag(provider.id)
                        }
                    }
                    TextField(tr("session_handoff_target_title"), text: $targetTitle)
                    TextField(tr("session_handoff_target_cwd"), text: $targetCwd)
                }
                .textFieldStyle(.roundedBorder)
                .disabled(submitting)

                if !targetHost.isEmpty {
                    WorktreePickerSection(model: model, hostId: targetHost, selectedCwd: $targetCwd, collapsible: true)
                        .id(targetHost)
                        .disabled(submitting)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(tr("session_handoff_prompt_label"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextEditor(text: $prompt)
                    .font(.callout)
                    .frame(minHeight: 110, maxHeight: 170)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25), lineWidth: 1))
                    .disabled(submitting)
                    .accessibilityIdentifier("session-handoff-prompt")
            }
        }
    }

    private func syncProviderSelection() {
        let sourceProvider = brief?.sourceProvider ?? ""
        if !availableProviders.contains(where: { $0.id == targetProvider }) {
            targetProvider = SessionHandoffFormLogic.preferredProvider(
                for: targetHost,
                sourceProvider: sourceProvider,
                in: model.snapshot
            )
        }
    }

    private func loadBrief() async {
        let requestSource = source
        guard active, activeSource == requestSource else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        loading = true
        loadFailed = false
        submitFailed = false
        defer {
            if activeSource == requestSource && loadGeneration == generation {
                loading = false
            }
        }
        do {
            let loaded = try await model.prepareSessionHandoff(hostId: requestSource.hostId, sessionId: requestSource.sessionId)
            guard !Task.isCancelled, activeSource == requestSource, loadGeneration == generation else { return }
            brief = loaded
            targetTitle = loaded.title
            prompt = loaded.suggestedPrompt
            targetHost = SessionHandoffFormLogic.defaultTargetHost(sourceHostId: requestSource.hostId, snapshot: model.snapshot)
            targetProvider = SessionHandoffFormLogic.preferredProvider(
                for: targetHost,
                sourceProvider: loaded.sourceProvider,
                in: model.snapshot
            )
            targetCwd = targetHost == loaded.sourceHostId ? (loaded.cwd ?? "") : ""
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, activeSource == requestSource, loadGeneration == generation else { return }
            loadFailed = true
        }
    }

    private func execute(sendImmediately: Bool) async {
        let requestSource = source
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = targetTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCwd = targetCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard activeSource == requestSource, canSubmit,
              !sendImmediately || confirmSendNow,
              !targetHost.isEmpty,
              !targetProvider.isEmpty,
              !trimmedPrompt.isEmpty else { return }
        submitting = true
        submitFailed = false
        defer { submitting = false }
        let request = ExecuteSessionHandoffRequestInfo(
            sourceHostId: requestSource.hostId,
            sourceSessionId: requestSource.sessionId,
            targetHostId: targetHost,
            targetProvider: targetProvider,
            targetCwd: trimmedCwd.isEmpty ? nil : trimmedCwd,
            title: trimmedTitle.isEmpty ? nil : trimmedTitle,
            prompt: trimmedPrompt,
            sendImmediately: sendImmediately
        )
        do {
            _ = try await model.executeSessionHandoff(request: request)
            onCompleted()
        } catch is CancellationError {
            return
        } catch {
            if activeSource == requestSource { submitFailed = true }
        }
    }
}
