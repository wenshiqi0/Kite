import SwiftUI

enum SessionIslandStyle {
    static let background = Color(red: 22 / 255, green: 22 / 255, blue: 24 / 255)
    static let card = Color(red: 35 / 255, green: 36 / 255, blue: 40 / 255)
    static let highlightedCard = Color(red: 47 / 255, green: 49 / 255, blue: 54 / 255)
    static let border = Color.white.opacity(0.09)
    static let text = Color(red: 242 / 255, green: 243 / 255, blue: 245 / 255)
    static let secondaryText = Color(red: 176 / 255, green: 177 / 255, blue: 184 / 255)
    static let mutedText = Color(red: 143 / 255, green: 146 / 255, blue: 154 / 255)
    static let running = Color(red: 127 / 255, green: 221 / 255, blue: 173 / 255)
    static let pending = Color(red: 241 / 255, green: 187 / 255, blue: 104 / 255)
    static let focus = Color(nsColor: .keyboardFocusIndicatorColor)
}

struct PanelCardSurface: ViewModifier {
    var selected = false
    let keyboardFocused: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let border = selected ? SessionIslandStyle.running.opacity(0.62) : Color.white.opacity(hovering ? 0.19 : 0.09)
        content
            .background(hovering ? SessionIslandStyle.highlightedCard : SessionIslandStyle.card, in: shape)
            .overlay {
                shape.strokeBorder(border).allowsHitTesting(false)
                if keyboardFocused {
                    shape.strokeBorder(SessionIslandStyle.focus, lineWidth: 2)
                        .padding(2)
                        .allowsHitTesting(false)
                }
            }
            .onHover { hovering = $0 }
    }
}

struct PanelSessionMetadata: View {
    let provider: String
    let host: String
    var preview: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if !provider.isEmpty {
                Text(HarnessIcon.name(for: provider))
                    .fontWeight(.semibold)
                    .foregroundStyle(HarnessIcon.tint(for: provider))
                    .lineLimit(1)
                    .layoutPriority(1)
                if !host.isEmpty { separator }
            }
            if !host.isEmpty {
                Text(host)
                    .truncationMode(.middle)
                    .layoutPriority(1)
            }
            if let preview, !preview.isEmpty {
                if !provider.isEmpty || !host.isEmpty { separator }
                Text(preview).foregroundStyle(SessionIslandStyle.mutedText)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(SessionIslandStyle.secondaryText)
        .lineLimit(1)
    }

    private var separator: some View {
        Text("·")
            .foregroundStyle(SessionIslandStyle.mutedText)
            .accessibilityHidden(true)
    }
}

struct PanelRelativeTime: View {
    let timestamp: Int64
    @Environment(\.locale) private var locale

    var body: some View {
        if timestamp > 0 {
            let date = Date(timeIntervalSince1970: Double(timestamp) / 1000)
            TimelineView(.periodic(from: .now, by: 30)) { tick in
                if abs(tick.date.timeIntervalSince(date)) < 45 {
                    Text(tr("session_island_just_now"))
                } else {
                    Text(date, format: Date.RelativeFormatStyle(presentation: .numeric, unitsStyle: .abbreviated, locale: locale))
                }
            }
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(SessionIslandStyle.mutedText)
            .lineLimit(1)
            .fixedSize()
        }
    }
}

struct SessionIslandRow: View {
    let model: ClientModel
    let row: SessionIslandSession
    let selected: Bool
    let searching: Bool
    let canHandoff: Bool
    let open: () -> Void
    let handoff: () -> Void
    let archive: () -> Void
    let delete: () -> Void
    let inspect: (String?) -> Void
    var keyboardFocused = false
    var managesRowFocus = false

    private var session: SessionInfo { row.session }
    private var connected: Bool { row.connection == .connected }
    private var title: String { session.title.isEmpty ? tr("untitled_session") : session.title }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 0) {
                    face
                    details
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(!managesRowFocus)
            .disabled(model.busy)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("workspace-session-\(row.id.hostId)-\(row.id.sessionId)")
            .contextMenu {
                if !session.subagents.isEmpty || session.subagentsError {
                    Button(tr("associated_tasks_title")) { inspect(nil) }
                }
                Button(tr("session_handoff_action"), action: handoff)
                    .disabled(!connected || !canHandoff || session.archived)
                Divider()
                Button(tr(session.archived ? "restore_session" : "archive_session"), action: archive)
                    .disabled(!connected || model.busy)
                Button(tr("delete_session"), role: .destructive, action: delete)
                    .disabled(!connected || model.busy)
            }
            SubagentTree(
                model: model,
                agents: session.subagents,
                failed: session.subagentsError,
                connected: connected,
                workflowSummary: session.workflowSummary,
                searching: searching,
                inspect: { inspect($0) }
            )
            .padding(.leading, 56)
            .padding(.trailing, 12)
        }
        .modifier(PanelCardSurface(selected: selected, keyboardFocused: keyboardFocused))
    }

    private var face: some View {
        HStack(spacing: 10) {
            HarnessIcon(provider: session.provider, size: 34)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SessionIslandStyle.text)
                    .lineLimit(1)
                PanelSessionMetadata(provider: session.provider, host: model.displayName(for: row.host), preview: session.preview)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 4) {
                Text(statusLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(statusColor)
                    .lineLimit(1)
                PanelRelativeTime(timestamp: session.updatedMs)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 59, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var details: some View {
        if session.gitWorkspace != nil || session.handoffOrigin != nil {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    worktreeDetails
                    if let origin = session.handoffOrigin {
                        SessionIslandHandoffOriginChip(model: model, origin: origin)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    worktreeDetails
                    if let origin = session.handoffOrigin {
                        SessionIslandHandoffOriginChip(model: model, origin: origin)
                    }
                }
            }
            .padding(.leading, 56)
            .padding(.trailing, 12)
            .padding(.bottom, 8)
        }
    }

    @ViewBuilder
    private var worktreeDetails: some View {
        if let workspace = session.gitWorkspace {
            HStack(spacing: 5) {
                Label("\(workspace.repoName)@\(workspace.branch)", systemImage: workspace.linked ? "arrow.triangle.branch" : "folder")
                    .foregroundStyle(workspace.linked ? Color.accentColor : SessionIslandStyle.mutedText)
                    .truncationMode(.middle)
                if workspace.writeLocked {
                    Label(tr("worktree_write_locked_badge"), systemImage: "lock.fill")
                        .foregroundStyle(SessionIslandStyle.pending)
                }
            }
            .font(.caption2)
            .lineLimit(1)
        }
    }

    private var statusLabel: String {
        switch row.activity {
        case .running: tr("session_island_running")
        case .pending: tr("session_island_pending")
        case .other:
            if session.archived { tr("session_island_archived") }
            else { sessionStatusLabel(session.status, connection: row.connection) }
        }
    }

    private var statusColor: Color {
        switch row.activity {
        case .running: SessionIslandStyle.running
        case .pending: SessionIslandStyle.pending
        case .other:
            if !connected || session.archived { SessionIslandStyle.mutedText }
            else if session.status == "done" || session.status == "completed" { SessionIslandStyle.running }
            else if session.status == "failed" || session.status == "error" { .red }
            else { SessionIslandStyle.mutedText }
        }
    }
}

struct SessionIslandHandoffOriginChip: View {
    let model: ClientModel
    let origin: SessionHandoffOriginInfo

    var body: some View {
        let machine = origin.fromHostId.map { model.displayHostLabel(for: $0, fallback: origin.fromMachine ?? "") } ?? origin.fromMachine
        Label(formatHandoffOriginBadge(machine: machine, provider: origin.fromProvider), systemImage: "arrow.right.arrow.left")
            .font(.caption2)
            .lineLimit(1)
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.accentColor.opacity(0.12), in: Capsule())
    }
}
