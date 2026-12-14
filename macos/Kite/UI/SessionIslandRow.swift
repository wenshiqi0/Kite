import SwiftUI

enum SessionIslandStyle {
    static let background = Color(red: 22 / 255, green: 22 / 255, blue: 24 / 255)
    static let card = Color(red: 35 / 255, green: 36 / 255, blue: 40 / 255)
    static let highlightedCard = Color(red: 42 / 255, green: 43 / 255, blue: 47 / 255)
    static let border = Color.white.opacity(0.09)
    static let text = Color(red: 242 / 255, green: 243 / 255, blue: 245 / 255)
    static let secondaryText = Color(red: 176 / 255, green: 177 / 255, blue: 184 / 255)
    static let mutedText = Color(red: 143 / 255, green: 146 / 255, blue: 154 / 255)
    static let running = Color(red: 127 / 255, green: 221 / 255, blue: 173 / 255)
    static let pending = Color(red: 241 / 255, green: 187 / 255, blue: 104 / 255)
}

struct SessionIslandRow: View {
    let model: ClientModel
    let row: SessionIslandSession
    let selected: Bool
    let searching: Bool
    let canHandoff: Bool
    let open: () -> Void
    let handoff: () -> Void
    let inspect: (String?) -> Void
    @State private var hovering = false
    @Environment(\.locale) private var locale

    private var session: SessionInfo { row.session }
    private var connected: Bool { row.connection == .connected }
    private var title: String { session.title.isEmpty ? tr("untitled_session") : session.title }
    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: 13, style: .continuous) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: open) { face }
                .buttonStyle(.plain)
                .disabled(model.busy)
                .accessibilityIdentifier("workspace-session-\(row.id.hostId)-\(row.id.sessionId)")
                .contextMenu {
                    if !session.subagents.isEmpty || session.subagentsError {
                        Button(tr("associated_tasks_title")) { inspect(nil) }
                    }
                    Button(tr("session_handoff_action"), action: handoff)
                        .disabled(!connected || !canHandoff)
                    Button(tr(session.archived ? "restore_session" : "archive_session")) {
                        model.command(scoped: false) {
                            try await $0.archiveSession(hostId: row.id.hostId, sessionId: row.id.sessionId, archived: !session.archived)
                        }
                    }
                    .disabled(!connected)
                }
            details
            SubagentTree(
                model: model,
                agents: session.subagents,
                failed: session.subagentsError,
                connected: connected,
                workflowSummary: session.workflowSummary,
                searching: searching,
                inspect: { inspect($0) }
            )
            .padding(.leading, 58)
            .padding(.trailing, 12)
        }
        .background(hovering ? SessionIslandStyle.highlightedCard : SessionIslandStyle.card, in: cardShape)
        .overlay {
            cardShape.strokeBorder(selected ? SessionIslandStyle.running.opacity(0.48) : SessionIslandStyle.border)
                .allowsHitTesting(false)
        }
        .onHover { hovering = $0 }
    }

    private var face: some View {
        HStack(spacing: 11) {
            HarnessIcon(provider: session.provider, size: 34)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SessionIslandStyle.text)
                    .lineLimit(1)
                let provider = HarnessIcon.name(for: session.provider)
                let preview = session.preview.isEmpty ? tr("session_no_preview") : session.preview
                HStack(spacing: 4) {
                    Text(provider)
                        .fontWeight(.semibold)
                        .foregroundStyle(HarnessIcon.tint(for: session.provider))
                        .fixedSize(horizontal: true, vertical: false)
                    Text("· \(model.displayName(for: row.host)) · \(preview)")
                        .foregroundStyle(SessionIslandStyle.secondaryText)
                        .lineLimit(1)
                }
                .font(.system(size: 11.5))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 4) {
                Text(statusLabel)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(statusColor)
                    .lineLimit(1)
                if session.updatedMs > 0 { relativeTime }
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
            .padding(.leading, 57)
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

    private var relativeTime: some View {
        let date = Date(timeIntervalSince1970: Double(session.updatedMs) / 1000)
        return TimelineView(.periodic(from: .now, by: 30)) { tick in
            Group {
                if abs(tick.date.timeIntervalSince(date)) < 45 {
                    Text(tr("session_island_just_now"))
                } else {
                    Text(date, format: Date.RelativeFormatStyle(presentation: .named, unitsStyle: .abbreviated, locale: locale))
                }
            }
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(SessionIslandStyle.mutedText)
            .lineLimit(1)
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
