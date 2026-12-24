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

struct WorkspaceConversationTitle: View {
    let title: String
    var canInspect = true
    @State private var inspecting = false

    var body: some View {
        Group {
            if canInspect && inspecting {
                HStack(alignment: .top, spacing: 2) {
                    ViewThatFits(in: .vertical) {
                        fullTitle.fixedSize(horizontal: false, vertical: true)
                        ScrollView { fullTitle }
                    }
                    .frame(maxWidth: .infinity, maxHeight: 92, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    Button(action: copyTitle) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .buttonStyle(KiteIconButtonStyle())
                    .help(tr("session_copy_title"))
                    .accessibilityLabel(tr("session_copy_title"))
                    .accessibilityIdentifier("chat-copy-session-title")
                    Button {
                        inspecting = false
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(KiteIconButtonStyle())
                    .help(tr("session_collapse_title"))
                    .accessibilityLabel(tr("session_collapse_title"))
                }
            } else if canInspect {
                Button { inspecting = true } label: { heading }
                    .buttonStyle(.plain)
                    .help(tr("session_full_title"))
                    .accessibilityLabel(title)
                    .accessibilityHint(tr("session_full_title"))
                    .accessibilityIdentifier("chat-session-title")
                    .contextMenu {
                        Button(tr("session_copy_title"), systemImage: "doc.on.doc", action: copyTitle)
                    }
            } else {
                heading
            }
        }
        .accessibilityAddTraits(.isHeader)
    }

    private var fullTitle: some View {
        Text(title)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(KitePalette.text)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, minHeight: IconControl.hitSize, alignment: .leading)
    }

    private func copyTitle() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(title, forType: .string)
    }

    private var heading: some View {
        Text(title)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(KitePalette.text)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: IconControl.hitSize, alignment: .leading)
            .contentShape(Rectangle())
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

    var body: some View {
        let state = model.snapshot
        let matches = target.matches(state)
        let pollingActive = active && target.canSend(in: state)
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
        .task(id: pollingActive) {
            guard pollingActive, let agent = target.agent else { return }
            while !Task.isCancelled && active && target.canSend(in: model.snapshot) {
                let started = ContinuousClock.now
                do {
                    try await model.refreshTerminalOutput(hostId: target.session.hostId, agentId: agent)
                    failure = nil
                } catch is CancellationError {
                    return
                } catch {
                    failure = String(describing: error)
                }
                let remaining = Duration.seconds(2) - started.duration(to: .now)
                let delay = remaining > .milliseconds(500) ? remaining : .milliseconds(500)
                do { try await Task.sleep(for: delay) } catch { return }
            }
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
