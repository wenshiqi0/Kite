import SwiftUI

extension WorkspaceSessionKey {
    func isSelected(in state: CoreSnapshot?) -> Bool {
        state?.selectedHost == hostId && state?.selectedSession == sessionId
    }

    func connection(in state: CoreSnapshot?) -> HostConnectionInfo? {
        state?.hostConnections.first { $0.hostId == hostId }
    }

    func session(in state: CoreSnapshot?) -> SessionInfo? {
        connection(in: state)?.sessions.first { $0.id == sessionId }
    }

    func isAvailable(in state: CoreSnapshot?) -> Bool {
        connection(in: state)?.connection == .connected && session(in: state) != nil
    }
}

/// Session metadata details shown inside the Session Info popover (`docs/spec/client-interaction.md` §3.5).
struct SessionInfoDetails: Equatable {
    let title: String
    let providerID: String
    let providerName: String
    let hostID: String
    let hostName: String
    let connectionLabel: String
    let visualStatus: SessionVisualStatus
    let statusDisplay: String
    let projectDisplay: String?
    let policyDisplay: String?
    let handoffDisplay: String?
    let handoffSourceKey: WorkspaceSessionKey?
    let diagnosticsText: String

    @MainActor
    init(model: ClientModel, host: HostRecord, connection: HostConnectionInfo, session: SessionInfo) {
        let hostLabel = model.displayName(for: host)
        let providerTitle = HarnessIcon.name(for: session.provider)
        let pendingKind = SessionStatusResolver.pendingKind(
            hostId: host.id,
            sessionId: session.id,
            in: model.snapshot
        )
        let resolvedStatus = SessionStatusResolver.visualStatus(
            hostId: host.id,
            sessionId: session.id,
            session: session,
            connection: connection.connection,
            pendingKind: pendingKind,
            in: model.snapshot
        )

        title = session.title.isEmpty ? tr("untitled_session") : session.title
        providerID = session.provider
        providerName = providerTitle
        hostID = host.id
        hostName = hostLabel
        connectionLabel = Kite.connectionLabel(connection.connection)
        visualStatus = resolvedStatus
        statusDisplay = resolvedStatus.accessibilityLabel
            ?? sessionStatusLabel(session.status, connection: connection.connection)

        if let ws = session.gitWorkspace {
            var parts = ["\(ws.repoName)@\(ws.branch)"]
            if ws.linked { parts.append(tr("session_info_linked")) }
            if ws.writeLocked { parts.append(tr("session_info_write_locked")) }
            projectDisplay = parts.joined(separator: " · ")
        } else {
            projectDisplay = nil
        }

        policyDisplay = delegationPolicyLabel(session.delegationPolicy, inheritedFromParent: session.inheritedFromParent)

        if let origin = session.handoffOrigin {
            let machine = origin.fromHostId.map {
                model.displayHostLabel(for: $0, fallback: origin.fromMachine ?? "")
            } ?? origin.fromMachine
            handoffDisplay = formatHandoffOriginBadge(machine: machine, provider: origin.fromProvider)
            if let fromHost = origin.fromHostId, !fromHost.isEmpty, !origin.fromSessionId.isEmpty {
                let candidate = WorkspaceSessionKey(hostId: fromHost, sessionId: origin.fromSessionId)
                handoffSourceKey = candidate.session(in: model.snapshot) != nil ? candidate : nil
            } else {
                handoffSourceKey = nil
            }
        } else {
            handoffDisplay = nil
            handoffSourceKey = nil
        }

        var diagLines: [String] = [
            "session_id: \(session.id)",
            "host_id: \(host.id) (\(host.host))",
            "provider: \(session.provider)",
            "terminal_backend: \(terminalBackendLabel(connection.terminalBackend))"
        ]
        if let agentId = session.agentId, !agentId.isEmpty {
            diagLines.append("agent_id: \(agentId)")
        }
        if let context = model.snapshot?.conversationContext, !context.isEmpty {
            diagLines.append("conversation_context: \(context)")
        }
        if let cwd = session.cwd, !cwd.isEmpty {
            diagLines.append("cwd: \(cwd)")
        }
        diagnosticsText = diagLines.joined(separator: "\n")
    }
}

enum SessionTitleValidator {
    static func validate(_ raw: String) -> Result<String, SessionTitleValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .failure(.empty)
        }
        return .success(trimmed)
    }
}

enum SessionTitleValidationError: Error, Equatable {
    case empty

    var localizedMessage: String {
        switch self {
        case .empty: tr("rename_title_empty_error")
        }
    }
}

struct WorkspaceConversationTitle: View {
    let title: String
    var provider: String? = nil
    var status: SessionVisualStatus = .none
    var subtitle: String? = nil
    var infoDetails: SessionInfoDetails? = nil
    var canRename = false
    var onRename: ((String) async throws -> Void)? = nil
    var onOpenHandoffSource: ((WorkspaceSessionKey) -> Void)? = nil
    var onOpenHostSettings: ((String) -> Void)? = nil
    var canInspect = true

    @State private var showingInfo = false
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let interactive = canInspect && infoDetails != nil
        Group {
            if interactive, let details = infoDetails {
                Button {
                    showingInfo.toggle()
                } label: {
                    titleContent
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .onHover { hovering = $0 }
                .help(tr("session_info_title"))
                .accessibilityLabel(title)
                .accessibilityHint(tr("session_info_title"))
                .accessibilityIdentifier("chat-session-title")
                .contextMenu {
                    Button(tr("session_copy_title"), systemImage: "doc.on.doc") {
                        copyChatText(title)
                    }
                }
                .popover(isPresented: $showingInfo, arrowEdge: .bottom) {
                    SessionInfoPopover(
                        details: details,
                        canRename: canRename && onRename != nil,
                        onRename: onRename,
                        onOpenHandoffSource: { key in
                            showingInfo = false
                            onOpenHandoffSource?(key)
                        },
                        onOpenHostSettings: { hostID in
                            showingInfo = false
                            onOpenHostSettings?(hostID)
                        }
                    )
                }
            } else {
                titleContent
            }
        }
        .accessibilityAddTraits(.isHeader)
    }

    private var titleContent: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return HStack(spacing: 8) {
            if let provider {
                HarnessIconWithStatusDot(provider: provider, size: 16, status: status, decorative: false)
                    .help(HarnessIcon.name(for: provider))
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(KitePalette.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: title)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(KitePalette.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        .background(hovering ? KitePalette.iconHover : .clear, in: shape)
        .contentShape(Rectangle())
    }
}

private struct SessionInfoPopover: View {
    let details: SessionInfoDetails
    let canRename: Bool
    let onRename: ((String) async throws -> Void)?
    let onOpenHandoffSource: (WorkspaceSessionKey) -> Void
    let onOpenHostSettings: (String) -> Void
    @State private var copiedTitle = false
    @State private var copiedDiagnostics = false
    @State private var editingTitle = false
    @State private var draftTitle = ""
    @State private var savingTitle = false
    @State private var renameError: String?
    @FocusState private var titleFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Full selectable title + Copy & Rename buttons (§3.5)
            if editingTitle {
                VStack(alignment: .leading, spacing: 6) {
                    TextField(tr("rename_session_placeholder"), text: $draftTitle)
                        .focused($titleFieldFocused)
                        .textFieldStyle(KiteTextFieldStyle(focused: titleFieldFocused))
                        .disabled(savingTitle)
                        .onSubmit { submitRename() }
                        .accessibilityIdentifier("session-info-rename-input")
                    if let renameError {
                        Text(renameError)
                            .font(.caption)
                            .foregroundStyle(KitePalette.error)
                            .accessibilityIdentifier("session-info-rename-error")
                    }
                    HStack(spacing: 8) {
                        if savingTitle {
                            ProgressView().controlSize(.small)
                        }
                        Spacer()
                        Button(tr("cancel")) {
                            editingTitle = false
                            renameError = nil
                        }
                        .buttonStyle(KiteSecondaryButtonStyle(minHeight: 24, horizontalPadding: 10))
                        .disabled(savingTitle)
                        Button(tr("save")) { submitRename() }
                            .buttonStyle(KitePrimaryButtonStyle(minHeight: 24, horizontalPadding: 10))
                            .disabled(savingTitle)
                            .accessibilityIdentifier("session-info-rename-save")
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 4) {
                    Text(details.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(KitePalette.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        copyChatText(details.title)
                        copiedTitle = true
                    } label: {
                        Image(systemName: copiedTitle ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(copiedTitle ? KitePalette.success : KitePalette.muted)
                    }
                    .buttonStyle(KiteIconButtonStyle(hitSize: 28, visualSize: 24, cornerRadius: 6))
                    .help(tr(copiedTitle ? "session_info_copied" : "session_copy_title"))
                    .accessibilityLabel(tr("session_copy_title"))
                    .accessibilityIdentifier("chat-copy-session-title")
                    if canRename {
                        Button {
                            draftTitle = details.title == tr("untitled_session") ? "" : details.title
                            renameError = nil
                            editingTitle = true
                            titleFieldFocused = true
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(KiteIconButtonStyle(hitSize: 28, visualSize: 24, cornerRadius: 6))
                        .help(tr("session_info_rename"))
                        .accessibilityLabel(tr("session_info_rename"))
                        .accessibilityIdentifier("chat-rename-session-title")
                    }
                }
            }

            Divider().overlay(KitePalette.line)

            // Key-value metadata list (72pt label column, 12pt Muted / 13pt Text)
            VStack(alignment: .leading, spacing: 8) {
                kvRow(tr("session_info_provider")) {
                    HStack(spacing: 6) {
                        HarnessIcon(provider: details.providerID, size: 14, decorative: true)
                        Text(details.providerName)
                            .font(.system(size: 13))
                            .foregroundStyle(KitePalette.text)
                            .lineLimit(1)
                    }
                }
                kvRow(tr("session_info_host")) {
                    Text("\(details.hostName) · \(details.connectionLabel)")
                        .font(.system(size: 13))
                        .foregroundStyle(KitePalette.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                kvRow(tr("session_info_status")) {
                    HStack(spacing: 6) {
                        if let dotColor = details.visualStatus.dotColor {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                        Text(details.statusDisplay)
                            .font(.system(size: 13))
                            .foregroundStyle(KitePalette.text)
                            .lineLimit(1)
                    }
                }
                if let project = details.projectDisplay {
                    kvRow(tr("session_info_project")) {
                        Text(project)
                            .font(.system(size: 13))
                            .foregroundStyle(KitePalette.text)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                }
                if let policy = details.policyDisplay {
                    kvRow(tr("session_info_policy")) {
                        Text(policy)
                            .font(.system(size: 13))
                            .foregroundStyle(KitePalette.text)
                            .lineLimit(1)
                    }
                }
                if let handoff = details.handoffDisplay {
                    kvRow(tr("session_info_handoff")) {
                        if let sourceKey = details.handoffSourceKey {
                            Button {
                                onOpenHandoffSource(sourceKey)
                            } label: {
                                Text(handoff)
                                    .font(.system(size: 13))
                                    .foregroundStyle(KitePalette.link)
                                    .underline()
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            .buttonStyle(.plain)
                            .help(tr("session_info_open_source"))
                        } else {
                            Text(handoff)
                                .font(.system(size: 13))
                                .foregroundStyle(KitePalette.text)
                                .lineLimit(2)
                        }
                    }
                }
            }

            Divider().overlay(KitePalette.line)

            // Bottom links: Copy diagnostics & Host settings (zero destructive actions)
            HStack(spacing: 12) {
                Button {
                    copyChatText(details.diagnosticsText)
                    copiedDiagnostics = true
                } label: {
                    Label(
                        tr(copiedDiagnostics ? "session_info_copied" : "session_info_copy_diagnostics"),
                        systemImage: copiedDiagnostics ? "checkmark" : "doc.on.doc"
                    )
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(copiedDiagnostics ? KitePalette.success : KitePalette.link)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("session-info-copy-diagnostics")

                Spacer(minLength: 8)

                Button {
                    onOpenHostSettings(details.hostID)
                } label: {
                    Text(tr("session_info_host_settings"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KitePalette.link)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("session-info-host-settings")
            }
        }
        .padding(14)
        .frame(width: 320, alignment: .leading)
        .background(KitePalette.surface)
        .preferredColorScheme(.dark)
        .accessibilityIdentifier("chat-session-info-popover")
    }

    private func submitRename() {
        guard !savingTitle, let onRename else { return }
        switch SessionTitleValidator.validate(draftTitle) {
        case .failure(let error):
            renameError = error.localizedMessage
        case .success(let trimmed):
            savingTitle = true
            renameError = nil
            Task { @MainActor in
                defer { savingTitle = false }
                do {
                    try await onRename(trimmed)
                    editingTitle = false
                } catch {
                    renameError = error.localizedDescription
                }
            }
        }
    }

    private func kvRow<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(KitePalette.muted)
                .frame(width: 72, alignment: .leading)
            value()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct WorkspaceSessionRename: Identifiable, Equatable {
    let key: WorkspaceSessionKey
    let currentTitle: String
    let hostName: String
    var id: WorkspaceSessionKey { key }
}

struct WorkspaceSessionRenamePage: View {
    let model: ClientModel
    let target: WorkspaceSessionRename
    let onBack: () -> Void
    @State private var draftTitle: String
    @State private var working = false
    @State private var validationError: String?
    @FocusState private var fieldFocused: Bool
    @Environment(\.workspacePageActive) private var active

    init(model: ClientModel, target: WorkspaceSessionRename, onBack: @escaping () -> Void) {
        self.model = model
        self.target = target
        self.onBack = onBack
        _draftTitle = State(initialValue: target.currentTitle)
    }

    private var canSubmit: Bool {
        !working && !model.busy && target.key.isAvailable(in: model.snapshot)
    }

    var body: some View {
        WorkspaceDetailPage(title: tr("rename_session_title"), subtitle: target.hostName,
                            backEnabled: !working, fitsContent: true, onBack: onBack) {
            VStack(alignment: .leading, spacing: 8) {
                TextField(tr("rename_session_placeholder"), text: $draftTitle)
                    .focused($fieldFocused)
                    .textFieldStyle(KiteTextFieldStyle(focused: fieldFocused))
                    .disabled(working)
                    .onSubmit { submit() }
                    .accessibilityIdentifier("session-rename-input")
                if let validationError {
                    Text(validationError)
                        .font(.callout)
                        .foregroundStyle(KitePalette.error)
                        .accessibilityIdentifier("session-rename-error")
                }
            }
            .padding(16)
            .onAppear {
                if active { fieldFocused = true }
            }
        } footer: {
            HStack(spacing: 8) {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button(tr("cancel")) { onBack() }
                    .buttonStyle(KiteSecondaryButtonStyle())
                    .keyboardShortcut(active ? .cancelAction : nil)
                    .disabled(working)
                Button(tr("save")) { submit() }
                    .buttonStyle(KitePrimaryButtonStyle())
                    .disabled(!canSubmit)
                    .accessibilityIdentifier("session-rename-confirm")
            }
        }
        .accessibilityIdentifier("workspace-session-rename-page")
    }

    private func submit() {
        guard canSubmit else { return }
        switch SessionTitleValidator.validate(draftTitle) {
        case .failure(let error):
            validationError = error.localizedMessage
        case .success(let trimmed):
            working = true
            validationError = nil
            Task { @MainActor in
                defer { working = false }
                do {
                    try await model.renameSession(hostId: target.key.hostId, sessionId: target.key.sessionId, title: trimmed)
                    onBack()
                } catch {
                    validationError = error.localizedDescription
                }
            }
        }
    }
}

struct WorkspaceSessionDeletion: Identifiable {
    let key: WorkspaceSessionKey
    let title: String
    let hostName: String
    var id: WorkspaceSessionKey { key }

    enum Decision { case cancel, confirm }

    @MainActor
    func respond(
        _ decision: Decision, model: ClientModel, operation: WorkspaceManagementOperation,
        onDeletedSelection: @escaping () -> Void, onDismiss: @escaping () -> Void
    ) {
        guard !operation.working else { return }
        if decision == .cancel {
            onDismiss()
            return
        }
        operation.run(model: model, allowed: { !model.busy && key.isAvailable(in: model.snapshot) }) { core in
            let state = try core.snapshot()
            guard key.isAvailable(in: state) else { throw WorkspaceManagementFailure("session_action_unavailable") }
            let deletingSelection = key.isSelected(in: state)
            do {
                try await core.deleteSession(hostId: key.hostId, sessionId: key.sessionId)
            } catch {
                // Cascading release can fail after the session has already been removed.
                if let next = try? core.snapshot() {
                    model.accept(next)
                    if deletingSelection && key.session(in: next) == nil { onDeletedSelection() }
                }
                throw error
            }
            if let next = try? core.snapshot() { model.accept(next) }
            if deletingSelection { onDeletedSelection() }
            onDismiss()
        }
    }
}

struct WorkspaceManagementFailure: Error, CustomStringConvertible {
    let description: String
    init(_ key: String) { description = tr(key) }
}

@MainActor
@Observable
final class WorkspaceManagementOperation {
    private(set) var working = false
    private(set) var failure: String?

    func run(
        model: ClientModel, allowed: @escaping () -> Bool,
        action: @escaping (KiteCore) async throws -> Void
    ) {
        guard !working, allowed() else { return }
        model.command(scoped: false) { core in
            guard !self.working, allowed() else { return }
            self.working = true
            self.failure = nil
            defer { self.working = false }
            do {
                try await action(core)
            } catch {
                self.failure = String(describing: error)
            }
        }
    }
}

struct WorkspaceSessionDeletePage: View {
    let model: ClientModel
    let target: WorkspaceSessionDeletion
    let onDeletedSelection: () -> Void
    let onBack: () -> Void
    @State private var operation = WorkspaceManagementOperation()
    @Environment(\.workspacePageActive) private var active

    private var canDelete: Bool {
        !operation.working && !model.busy && target.key.isAvailable(in: model.snapshot)
    }

    var body: some View {
        WorkspaceDetailPage(title: tr("delete_session"), subtitle: target.hostName,
                            backEnabled: !operation.working, fitsContent: true,
                            onBack: { respond(.cancel) }) {
            VStack(alignment: .leading, spacing: 8) {
                Text(target.title)
                    .font(.headline)
                    .foregroundStyle(KitePalette.text)
                Text(tr("delete_session_confirmation"))
                    .font(.callout)
                    .foregroundStyle(KitePalette.muted)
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
                if operation.working { ProgressView().controlSize(.small) }
                Spacer()
                Button(tr("cancel")) { respond(.cancel) }
                    .buttonStyle(KiteSecondaryButtonStyle())
                    .keyboardShortcut(active ? .cancelAction : nil)
                    .disabled(operation.working)
                Button(tr("delete_session"), role: .destructive) { respond(.confirm) }
                    .buttonStyle(KiteDestructiveButtonStyle(prominent: true))
                    .disabled(!canDelete)
                    .accessibilityIdentifier("session-delete-confirm")
            }
        }
        .accessibilityIdentifier("workspace-session-delete-page")
    }

    private func respond(_ decision: WorkspaceSessionDeletion.Decision) {
        target.respond(decision, model: model, operation: operation, onDeletedSelection: onDeletedSelection, onDismiss: onBack)
    }
}

struct WorkspaceTerminalTarget: Identifiable, Equatable {
    let session: WorkspaceSessionKey
    let agent: String?
    private let context: String
    var id: WorkspaceSessionKey { session }

    init?(session: WorkspaceSessionKey, state: CoreSnapshot?) {
        guard let state, session.isSelected(in: state), let provider = session.session(in: state)?.provider,
              session.connection(in: state)?.providers.contains(where: { $0.id == provider && $0.terminal }) == true
        else { return nil }
        self.session = session
        agent = state.selectedAgent
        context = state.conversationContext
    }

    func matches(_ state: CoreSnapshot?) -> Bool {
        Self(session: session, state: state) == self
    }

    func canSend(in state: CoreSnapshot?) -> Bool {
        matches(state) && agent != nil && session.connection(in: state)?.connection == .connected
    }
}

enum WorkspaceTerminalKey: String, CaseIterable, Identifiable {
    case up = "Up"
    case down = "Down"
    case enter = "Enter"
    case escape = "Escape"
    case tab = "Tab"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .up: "↑"
        case .down: "↓"
        case .enter: "Enter"
        case .escape: "Esc"
        case .tab: "Tab"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .up: tr("terminal_key_up")
        case .down: tr("terminal_key_down")
        case .enter, .escape, .tab: rawValue
        }
    }
}

struct WorkspaceTerminalPage: View {
    let model: ClientModel
    let target: WorkspaceTerminalTarget
    let onBack: () -> Void
    @Environment(\.workspacePageActive) private var active
    @State private var sending = false
    @State private var failure: String?
    @State private var subscription: WorkspaceFeed?

    var body: some View {
        let state = model.snapshot
        let matches = target.matches(state)
        let observing = active && target.canSend(in: state)
        let output = matches && target.agent != nil ? state?.agentOutput ?? "" : ""
        let terminalShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        WorkspaceDetailPage(title: tr("terminal_output"), backEnabled: !sending, onBack: onBack) {
            VStack(alignment: .leading, spacing: 10) {
                if target.agent != nil && matches {
                    HStack(spacing: 6) {
                        ForEach(WorkspaceTerminalKey.allCases) { key in
                            Button(key.label) { send(key) }
                                .buttonStyle(KiteSecondaryButtonStyle(minHeight: 24, horizontalPadding: 10, cornerRadius: 7))
                                .accessibilityLabel(key.accessibilityLabel)
                                .accessibilityIdentifier("terminal-key-\(key.rawValue)")
                        }
                    }
                    .disabled(sending || !target.canSend(in: state))
                }
                ScrollView {
                    Text(output.isEmpty ? tr(matches ? "terminal_output_empty" : "session_action_unavailable") : output)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(output.isEmpty ? KitePalette.muted : KitePalette.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .background(KitePalette.toolSurface, in: terminalShape)
                .overlay { terminalShape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
                .accessibilityIdentifier("workspace-terminal-content")
                if let failure {
                    Text(failure).font(.callout).foregroundStyle(KitePalette.error).textSelection(.enabled)
                }
            }
            .padding(16)
        }
        .onChange(of: observing ? target.agent : nil, initial: true) { _, agent in
            subscription?.cancelSubscription()
            subscription = nil
            guard let agent else { return }
            do {
                subscription = try model.subscribeTerminalOutput(hostId: target.session.hostId, agentId: agent)
            } catch {
                failure = String(describing: error)
            }
        }
        .onDisappear {
            subscription?.cancelSubscription()
            subscription = nil
        }
    }

    private func send(_ key: WorkspaceTerminalKey) {
        guard !sending, let agent = target.agent, target.canSend(in: model.snapshot) else { return }
        model.command { core in
            guard !sending, target.canSend(in: model.snapshot) else { return }
            sending = true
            failure = nil
            defer { sending = false }
            do {
                guard target.canSend(in: try core.snapshot()) else { return }
                try await core.sendAgentKey(hostId: target.session.hostId, agentId: agent, key: key.rawValue)
            } catch {
                failure = String(describing: error)
            }
        }
    }
}
