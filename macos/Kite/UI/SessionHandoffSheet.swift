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
    @FocusState private var promptFocused: Bool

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
                            backEnabled: !submitting, fitsContent: true, onBack: close) {
            Group {
                if loading && brief == nil {
                    ProgressView(tr("session_handoff_loading"))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                        .padding(.horizontal, 16)
                } else if loadFailed && brief == nil {
                    VStack(spacing: 12) {
                        Text(tr("session_handoff_load_failed"))
                            .font(.callout)
                            .foregroundStyle(KitePalette.error)
                            .multilineTextAlignment(.center)
                        Button(tr("retry")) { Task { await loadBrief() } }
                            .buttonStyle(KitePrimaryButtonStyle())
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                    .padding(.horizontal, 16)
                } else if let brief {
                    VStack(alignment: .leading, spacing: 14) {
                        sourceSummaryCard(brief)
                        targetConfigurationSection
                    }
                    .padding(16)
                    .disabled(confirmSendNow)
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if submitFailed {
                    Text(tr("session_handoff_failed")).font(.caption).foregroundStyle(KitePalette.error)
                }
                if confirmSendNow { sendConfirmation }
                else { actions }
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
            Button(tr("cancel"), action: close)
                .buttonStyle(KiteSecondaryButtonStyle())
                .disabled(submitting)
            Spacer()
            if submitting { ProgressView().controlSize(.small) }
            Button {
                confirmSendNow = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(canSubmit ? KitePalette.warning : KitePalette.muted)
                        .accessibilityHidden(true)
                    Text(tr("session_handoff_send_now"))
                }
            }
            .buttonStyle(KiteSecondaryButtonStyle())
            .disabled(!canSubmit)
            .accessibilityIdentifier("session-handoff-send-now")
            Button(tr("session_handoff_create_draft")) {
                Task { await execute(sendImmediately: false) }
            }
            .buttonStyle(KitePrimaryButtonStyle())
            .disabled(!canSubmit)
            .accessibilityIdentifier("session-handoff-create-draft")
        }
    }

    private var sendConfirmation: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(KitePalette.warning)
                    .accessibilityHidden(true)
                Text(tr("session_handoff_send_confirm_title"))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(KitePalette.text)
            }
            Text(tr("session_handoff_send_confirm_message"))
                .font(.caption)
                .foregroundStyle(KitePalette.muted)
            HStack(spacing: 8) {
                Spacer()
                Button(tr("cancel"), action: close)
                    .buttonStyle(KiteSecondaryButtonStyle())
                    .disabled(submitting)
                if submitting { ProgressView().controlSize(.small) }
                Button(tr("session_handoff_send_now")) {
                    Task { await execute(sendImmediately: true) }
                }
                .buttonStyle(KiteDestructiveButtonStyle())
                .disabled(!canSubmit)
                .accessibilityIdentifier("session-handoff-send-confirm")
            }
        }
        .padding(.leading, 13)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .background(KitePalette.surface, in: shape)
        .overlay(alignment: .leading) {
            KitePalette.warning.frame(width: 3).allowsHitTesting(false)
        }
        .clipShape(shape)
        .overlay { shape.strokeBorder(KitePalette.warningBorder, lineWidth: 1).allowsHitTesting(false) }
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
        let cardShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let gitShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            Text(tr("session_handoff_source_section"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(KitePalette.muted)
            HStack(spacing: 6) {
                Text(brief.title.isEmpty ? tr("untitled_session") : brief.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(KitePalette.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(hostName) · \(providerLabel(brief.sourceProvider))")
                    .font(.caption)
                    .foregroundStyle(KitePalette.muted)
                    .lineLimit(1)
            }
            if let ws = brief.gitWorkspace {
                HStack(spacing: 5) {
                    Image(systemName: ws.linked ? "arrow.triangle.branch" : "folder")
                        .font(.caption2)
                        .foregroundStyle(ws.linked ? KitePalette.link : KitePalette.muted)
                    Text("\(ws.repoName)@\(ws.branch)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(KitePalette.muted)
                        .lineLimit(1)
                    if ws.writeLocked {
                        Label(tr("worktree_write_locked_badge"), systemImage: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(KitePalette.warning)
                    }
                }
            }
            if !gitStatus.isEmpty || !gitDiff.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("session_handoff_git_changes"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(KitePalette.muted)
                    Text([gitStatus, gitDiff].filter { !$0.isEmpty }.joined(separator: "\n"))
                        .font(.caption2.monospaced())
                        .foregroundStyle(KitePalette.muted)
                        .lineLimit(6)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(8)
                .background(KitePalette.toolSurface, in: gitShape)
                .overlay { gitShape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(KitePalette.surface, in: cardShape)
        .overlay { cardShape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
    }

    private var targetConfigurationSection: some View {
        let formShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let promptShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(alignment: .leading, spacing: 10) {
            Text(tr("session_handoff_target_section"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(KitePalette.muted)

            if connectedHosts.isEmpty {
                Text(tr("session_handoff_no_target_hosts"))
                    .font(.caption)
                    .foregroundStyle(KitePalette.warning)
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
                    LabeledContent(tr("session_handoff_target_title")) {
                        TextField("", text: $targetTitle)
                            .labelsHidden()
                            .accessibilityLabel(tr("session_handoff_target_title"))
                    }
                    LabeledContent(tr("session_handoff_target_cwd")) {
                        TextField("", text: $targetCwd)
                            .labelsHidden()
                            .accessibilityLabel(tr("session_handoff_target_cwd"))
                    }
                }
                .scrollContentBackground(.hidden)
                .textFieldStyle(KiteTextFieldStyle())
                .tint(KitePalette.link)
                .padding(12)
                .background(KitePalette.surface, in: formShape)
                .overlay { formShape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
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
                    .foregroundStyle(KitePalette.muted)
                TextEditor(text: $prompt)
                    .font(.callout)
                    .foregroundStyle(KitePalette.text)
                    .scrollContentBackground(.hidden)
                    .focused($promptFocused)
                    .focusEffectDisabled()
                    .frame(minHeight: 110, maxHeight: 170)
                    .padding(6)
                    .background(KitePalette.field, in: promptShape)
                    .overlay {
                        promptShape.strokeBorder(
                            promptFocused ? KitePalette.focus : KitePalette.outline,
                            lineWidth: promptFocused ? 1.5 : 1
                        )
                        .allowsHitTesting(false)
                    }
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
