import SwiftUI

struct PanelCardSurface: ViewModifier {
    var selected = false
    let keyboardFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let fill: Color = if selected {
            KitePalette.selected
        } else if hovering {
            KitePalette.surfaceHover
        } else {
            KitePalette.surface
        }

        content
            .background(fill, in: shape)
            .overlay {
                if !selected {
                    shape.strokeBorder(hovering ? KitePalette.outline : KitePalette.line, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .kiteFocusRing(active: keyboardFocused, cornerRadius: 9, lineWidth: 2, inset: 2)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: selected)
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
                    .fontWeight(.medium)
                    .foregroundStyle(KitePalette.muted)
                    .lineLimit(1)
                    .layoutPriority(1)
                if !host.isEmpty { separator }
            }
            if !host.isEmpty {
                Text(host)
                    .foregroundStyle(KitePalette.muted)
                    .truncationMode(.middle)
                    .layoutPriority(1)
            }
            if let preview, !preview.isEmpty {
                if !provider.isEmpty || !host.isEmpty { separator }
                Text(preview).foregroundStyle(KitePalette.mutedPreview)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(KitePalette.muted)
        .lineLimit(1)
    }

    private var separator: some View {
        Text("·")
            .foregroundStyle(KitePalette.mutedPreview)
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
            .foregroundStyle(KitePalette.muted)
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
    @FocusState private var rowFocused: Bool

    private var session: SessionInfo { row.session }
    private var connected: Bool { row.connection == .connected }
    private var title: String { session.title.isEmpty ? tr("untitled_session") : session.title }
    private var hasDetails: Bool { session.gitWorkspace != nil || session.handoffOrigin != nil }
    private var hasSubagents: Bool { !session.subagents.isEmpty || session.subagentsError }
    private var hasSecondaryContent: Bool { hasDetails || hasSubagents }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            rowButton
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
            if hasSubagents {
                SubagentTree(
                    model: model,
                    agents: session.subagents,
                    failed: session.subagentsError,
                    connected: connected,
                    workflowSummary: session.workflowSummary,
                    searching: searching,
                    inspect: { inspect($0) }
                )
                .padding(.leading, 52)
                .padding(.trailing, 12)
                .padding(.bottom, 4)
            }
        }
        .modifier(PanelCardSurface(
            selected: selected,
            keyboardFocused: keyboardFocused || (!managesRowFocus && rowFocused)
        ))
    }

    @ViewBuilder
    private var rowButton: some View {
        let button = Button(action: open) {
            VStack(alignment: .leading, spacing: 0) {
                face
                details
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(!managesRowFocus)
        .focusEffectDisabled()

        if managesRowFocus {
            button
        } else {
            button.focused($rowFocused)
        }
    }

    private var face: some View {
        HStack(spacing: 10) {
            HarnessIcon(provider: session.provider, size: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title)
                        .font(.system(size: 14, weight: selected ? .semibold : .medium))
                        .foregroundStyle(KitePalette.text)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(statusLabel)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(statusTone.foreground)
                        .lineLimit(1)
                        .padding(.leading, 10)
                        .overlay(alignment: .leading) {
                            Circle()
                                .fill(statusTone.foreground)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    PanelSessionMetadata(provider: session.provider, host: model.displayName(for: row.host), preview: session.preview)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    PanelRelativeTime(timestamp: session.updatedMs)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.top, hasSecondaryContent ? 9 : 8)
        .padding(.bottom, hasDetails ? 4 : (hasSubagents ? 2 : 8))
        .frame(maxWidth: .infinity, minHeight: hasSecondaryContent ? 46 : 59, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var details: some View {
        if hasDetails {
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
            .padding(.leading, 52)
            .padding(.trailing, 12)
            .padding(.bottom, hasSubagents ? 2 : 8)
        }
    }

    @ViewBuilder
    private var worktreeDetails: some View {
        if let workspace = session.gitWorkspace {
            HStack(spacing: 5) {
                Label("\(workspace.repoName)@\(workspace.branch)", systemImage: workspace.linked ? "arrow.triangle.branch" : "folder")
                    .foregroundStyle(workspace.linked ? KitePalette.link : KitePalette.muted)
                    .truncationMode(.middle)
                if workspace.writeLocked {
                    Label(tr("worktree_write_locked_badge"), systemImage: "lock.fill")
                        .foregroundStyle(KitePalette.warning)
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

    private var statusTone: KiteStatusTone {
        switch row.activity {
        case .running:
            return .running
        case .pending:
            return .warning
        case .other:
            if !connected || session.archived {
                return .idle
            }
            switch session.status {
            case "working", "starting":
                return .running
            case "question", "blocked", "paused":
                return .warning
            case "done", "completed":
                return .success
            case "failed", "error":
                return .error
            default:
                return .idle
            }
        }
    }
}

struct SessionIslandHandoffOriginChip: View {
    let model: ClientModel
    let origin: SessionHandoffOriginInfo

    var body: some View {
        let machine = origin.fromHostId.map { model.displayHostLabel(for: $0, fallback: origin.fromMachine ?? "") } ?? origin.fromMachine
        Label(formatHandoffOriginBadge(machine: machine, provider: origin.fromProvider), systemImage: "arrow.right.arrow.left")
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .foregroundStyle(KitePalette.link)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(KitePalette.selected, in: Capsule())
    }
}
