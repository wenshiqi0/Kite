import SwiftUI

func tr(_ key: String) -> String { NSLocalizedString(key, comment: "") }

func connectionLabel(_ connection: ConnectionStatus) -> String {
    switch connection {
    case .connected: tr("connected")
    case .connecting: tr("connecting")
    case .reconnecting: tr("reconnecting")
    case .awaitingTrust: tr("awaiting_trust")
    case .failed: tr("connection_failed")
    case .disconnected: tr("disconnected")
    }
}

func sessionStatusLabel(_ status: String, connection: ConnectionStatus) -> String {
    guard connection == .connected else { return connectionLabel(connection) }
    let key = switch status {
    case "working": "session_running"
    case "question": "session_question"
    case "blocked": "session_attention"
    case "starting": "session_starting"
    case "paused": "session_paused"
    case "done", "completed": "session_completed"
    case "idle": "session_idle"
    case "failed", "error": "session_failed"
    case "saved": "session_saved"
    case "stopped": "session_stopped"
    case "released": "session_released"
    default: "session_unknown"
    }
    return tr(key)
}

func sessionStatusColor(_ status: String, connection: ConnectionStatus) -> Color {
    guard connection == .connected else {
        return connection == .failed ? KitePalette.error : connection == .disconnected ? KitePalette.muted : KitePalette.warning
    }
    switch status {
    case "working", "starting": return KitePalette.running
    case "question", "blocked", "paused": return KitePalette.warning
    case "done", "completed": return KitePalette.success
    case "failed", "error": return KitePalette.error
    default: return KitePalette.muted
    }
}

func noticeKindLabel(_ kind: AgentNoticeKind) -> String {
    switch kind {
    case .completed: tr("notice_completed")
    case .attention: tr("notice_attention")
    case .question: tr("notice_question")
    case .failed: tr("notice_failed")
    }
}

func noticeKindSymbol(_ kind: AgentNoticeKind) -> String {
    switch kind {
    case .completed: "checkmark.circle.fill"
    case .attention: "hand.raised.fill"
    case .question: "questionmark.bubble.fill"
    case .failed: "exclamationmark.triangle.fill"
    }
}

func noticeKindColor(_ kind: AgentNoticeKind) -> Color {
    switch kind {
    case .completed: KitePalette.success
    case .attention, .question: KitePalette.warning
    case .failed: KitePalette.error
    }
}

func pendingActionKindLabel(_ kind: InboxPendingActionKind) -> String {
    switch kind {
    case .approval: tr("inbox_pending_approval")
    case .question: tr("inbox_pending_question")
    }
}

func pendingActionKindSymbol(_ kind: InboxPendingActionKind) -> String {
    switch kind {
    case .approval: "hand.raised.fill"
    case .question: "questionmark.bubble.fill"
    }
}

extension ResponsePhase {
    /// Whether this response phase represents an actively running in-progress reply (`docs/spec/client-interaction.md` §1.4).
    var isInProgress: Bool {
        switch self {
        case .sending, .thinking, .tool, .responding: true
        case .idle, .waiting, .failed: false
        }
    }
}

func desktopAgentStatusLabel(
    sessionStatus: String?,
    connection: ConnectionStatus,
    hasApproval: Bool,
    hasQuestion: Bool,
    responsePhase: ResponsePhase
) -> String {
    guard connection == .connected else { return connectionLabel(connection) }
    if hasApproval || sessionStatus == "blocked" { return tr("desktop_agent_status_approval") }
    if hasQuestion || sessionStatus == "question" { return tr("desktop_agent_status_question") }
    if sessionStatus == "working" || sessionStatus == "starting" || responsePhase.isInProgress {
        return tr("desktop_agent_status_working")
    }
    if sessionStatus == "done" || sessionStatus == "completed" { return tr("desktop_agent_status_completed") }
    if let sessionStatus, !sessionStatus.isEmpty {
        return sessionStatusLabel(sessionStatus, connection: connection)
    }
    return tr("session_idle")
}

func desktopAgentStatusColor(
    sessionStatus: String?,
    connection: ConnectionStatus,
    hasApproval: Bool,
    hasQuestion: Bool,
    responsePhase: ResponsePhase
) -> Color {
    guard connection == .connected else {
        return connection == .failed ? KitePalette.error : connection == .disconnected ? KitePalette.muted : KitePalette.warning
    }
    if hasApproval || hasQuestion || sessionStatus == "blocked" || sessionStatus == "question" { return KitePalette.warning }
    if sessionStatus == "working" || sessionStatus == "starting" || responsePhase.isInProgress { return KitePalette.running }
    if sessionStatus == "done" || sessionStatus == "completed" { return KitePalette.success }
    if sessionStatus == "failed" || sessionStatus == "error" { return KitePalette.error }
    return KitePalette.muted
}

func formatDesktopHandoffDraft(
    existingDraft: String,
    activeWindowTitle: String?,
    display: String?,
    width: UInt32?,
    height: UInt32?,
    screenshotAttached: Bool
) -> String {
    var lines: [String] = [tr("desktop_handoff_draft_header")]
    if let window = activeWindowTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !window.isEmpty {
        lines.append(String(format: tr("desktop_handoff_draft_window"), window))
    }
    if let display = display?.trimmingCharacters(in: .whitespacesAndNewlines), !display.isEmpty {
        lines.append(String(format: tr("desktop_handoff_draft_display"), display))
    }
    if let width, let height, width > 0, height > 0 {
        lines.append(String(format: tr("desktop_handoff_draft_resolution"), Int(width), Int(height)))
    }
    lines.append(tr(screenshotAttached ? "desktop_handoff_draft_screenshot_attached" : "desktop_handoff_draft_no_screenshot"))
    let block = lines.joined(separator: "\n")
    let trimmed = existingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return block }
    return existingDraft + "\n\n" + block
}

func terminalBackendLabel(_ backend: TerminalBackendKind) -> String {
    switch backend {
    case .herdrCore: tr("terminal_backend_herdr_core")
    case .none: tr("terminal_backend_none")
    }
}

func terminalBackendColor(_ backend: TerminalBackendKind) -> Color {
    switch backend {
    case .herdrCore: KitePalette.success
    case .none: KitePalette.muted
    }
}

func memoryPressureLabel(_ pressure: HostMemoryPressure) -> String {
    switch pressure {
    case .normal: tr("control_room_pressure_normal")
    case .warning: tr("control_room_pressure_warning")
    case .critical: tr("control_room_pressure_critical")
    case .unknown: tr("control_room_pressure_unknown")
    }
}

func memoryPressureColor(_ pressure: HostMemoryPressure) -> Color {
    switch pressure {
    case .normal: KitePalette.success
    case .warning: KitePalette.warning
    case .critical: KitePalette.error
    case .unknown: KitePalette.muted
    }
}

func accountUsageProviderName(_ id: String) -> String {
    switch id.lowercased() {
    case "codex": "Codex"
    case "claude": "Claude"
    case "antigravity": "Antigravity"
    case "pi": "Pi"
    default: providerLabel(id)
    }
}

func delegationPolicyLabel(_ policy: String?, inheritedFromParent: Bool) -> String? {
    guard let raw = policy?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
        return nil
    }
    switch raw {
    case "auto":
        return tr(inheritedFromParent ? "delegation_policy_inherited_turbo" : "delegation_policy_auto")
    case "isolated_auto":
        return tr("delegation_policy_isolated_auto")
    case "human_in_the_loop":
        return tr("delegation_policy_hitl")
    case "strict":
        return tr("delegation_policy_strict")
    default:
        return nil
    }
}

func delegationPolicyColor(_ policy: String?, inheritedFromParent: Bool) -> Color {
    guard let raw = policy?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
        return KitePalette.muted
    }
    switch raw {
    case "auto":
        return KitePalette.warning
    case "isolated_auto":
        return KitePalette.running
    case "human_in_the_loop":
        return KitePalette.link
    case "strict":
        return KitePalette.muted
    default:
        return KitePalette.muted
    }
}

func formatHandoffOriginBadge(machine: String?, provider: String) -> String {
    let source = [
        machine?.trimmingCharacters(in: .whitespacesAndNewlines),
        provider.isEmpty ? nil : providerLabel(provider)
    ]
    .compactMap { $0 }
    .filter { !$0.isEmpty }
    .joined(separator: " · ")
    return String(format: tr("session_handoff_origin_badge"), source.isEmpty ? tr("untitled_session") : source)
}

/// Unified session status visual semantics per `docs/spec/client-interaction.md` §1.4.
/// Normal terminal/idle states (`done`, `completed`, `idle`, `saved`, `released`, `stopped`, `unknown`)
/// carry neither a dot nor a text label. Running carries only a `Running` dot with an accessibility label.
enum SessionVisualStatus: Equatable, Sendable {
    case running
    case question
    case approval
    case paused
    case failed
    case offline
    case none

    static func resolve(
        status: String,
        connection: ConnectionStatus,
        pendingKind: InboxPendingActionKind? = nil,
        archived: Bool = false,
        responding: Bool = false
    ) -> Self {
        guard connection == .connected else { return .offline }
        guard !archived else { return .none }
        if let pendingKind {
            switch pendingKind {
            case .question: return .question
            case .approval: return .approval
            }
        }
        switch status {
        case "question": return .question
        case "blocked": return .approval
        case "paused": return .paused
        case "failed", "error": return .failed
        case "working", "starting": return .running
        default:
            return responding ? .running : .none
        }
    }

    var dotColor: Color? {
        switch self {
        case .running: KitePalette.running
        case .question, .approval, .paused: KitePalette.warning
        case .failed: KitePalette.error
        case .offline, .none: nil
        }
    }

    /// Text label shown at the start of line 2 in session rows (strictly `nil` for `.running` and `.none`).
    var textLabel: String? {
        switch self {
        case .question: tr("session_status_question")
        case .approval: tr("session_status_approval")
        case .paused: tr("session_status_paused")
        case .failed: tr("session_status_failed")
        case .offline: tr("session_status_offline")
        case .running, .none: nil
        }
    }

    var textColor: Color {
        switch self {
        case .question, .approval, .paused: KitePalette.warning
        case .failed: KitePalette.error
        case .offline: KitePalette.muted
        case .running: KitePalette.running
        case .none: KitePalette.muted
        }
    }

    var iconOpacity: Double {
        self == .offline ? 0.40 : 1.0
    }

    var accessibilityLabel: String? {
        switch self {
        case .running: tr("session_status_running")
        default: textLabel
        }
    }
}

/// Single source of truth for resolving a session's §1.4 status keyed by `(hostId, sessionId)`
/// across session list rows, `运行中`/`待处理` filters & counts, main chat header, and Session Info popover.
enum SessionStatusResolver {
    /// Highest-priority pending action kind for `(hostId, sessionId)` (`approval` takes priority over `question`).
    static func pendingKind(
        hostId: String,
        sessionId: String,
        in snapshot: CoreSnapshot?
    ) -> InboxPendingActionKind? {
        guard let snapshot else { return nil }
        var best: InboxPendingActionKind?
        for action in snapshot.pendingActions where action.hostId == hostId && action.sessionId == sessionId {
            if best == nil || action.kind == .approval {
                best = action.kind
            }
        }
        if snapshot.selectedHost == hostId && snapshot.selectedSession == sessionId {
            if snapshot.approval != nil {
                return .approval
            }
            if best == nil && snapshot.question != nil {
                return .question
            }
        }
        return best
    }

    /// Returns whether `(hostId, sessionId)` has an active in-progress reply in `snapshot` (§1.4).
    /// Keyed strictly to the selected `(selectedHost, selectedSession)` because `snapshot.responsePhase`
    /// and `snapshot.agents` belong to the currently selected host/session.
    static func isResponding(
        hostId: String,
        sessionId: String,
        session: SessionInfo,
        connection: ConnectionStatus,
        in snapshot: CoreSnapshot?
    ) -> Bool {
        guard connection == .connected, !session.archived, let snapshot else { return false }
        guard snapshot.selectedHost == hostId, snapshot.selectedSession == sessionId else { return false }
        if snapshot.responsePhase.isInProgress {
            return true
        }
        if let agentId = session.agentId ?? snapshot.selectedAgent,
           !agentId.isEmpty,
           snapshot.agents.first(where: { $0.id == agentId })?.status == "working" {
            return true
        }
        return false
    }

    static func visualStatus(
        hostId: String,
        sessionId: String,
        session: SessionInfo,
        connection: ConnectionStatus,
        pendingKind: InboxPendingActionKind?,
        in snapshot: CoreSnapshot?
    ) -> SessionVisualStatus {
        let responding = isResponding(
            hostId: hostId,
            sessionId: sessionId,
            session: session,
            connection: connection,
            in: snapshot
        )
        return SessionVisualStatus.resolve(
            status: session.status,
            connection: connection,
            pendingKind: pendingKind,
            archived: session.archived,
            responding: responding
        )
    }
}
