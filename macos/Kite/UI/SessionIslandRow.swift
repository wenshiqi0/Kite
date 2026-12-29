import SwiftUI

struct PanelCardSurface: ViewModifier {
    var selected = false
    let keyboardFocused: Bool
    var bordered = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let fill: Color = if selected {
            KitePalette.selected
        } else if hovering {
            KitePalette.surfaceHover
        } else {
            bordered ? KitePalette.surface : .clear
        }

        content
            .background(fill, in: shape)
            .overlay {
                if bordered && !selected {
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

struct HarnessIconWithStatusDot: View {
    let provider: String
    let size: CGFloat
    let status: SessionVisualStatus
    var decorative = true

    var body: some View {
        HarnessIcon(provider: provider, size: size, decorative: decorative)
            .opacity(status.iconOpacity)
            .overlay(alignment: .bottomTrailing) {
                if let dotColor = status.dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 8, height: 8)
                        .overlay {
                            Circle()
                                .stroke(KitePalette.surface, lineWidth: 2)
                        }
                        .offset(x: 2, y: 2)
                        .accessibilityLabel(status == .running ? tr("session_status_running") : "")
                        .accessibilityHidden(status != .running)
                }
            }
    }
}

/// Pure, unit-testable presentation model for a session list row enforcing `docs/spec/client-interaction.md` §1.4 & §2.
struct SessionRowPresentation: Equatable {
    let title: String
    let status: SessionVisualStatus
    let statusLabel: String?
    let preview: String
    let hasUnread: Bool
    let tooltip: String
    let accessibilityLabel: String

    init(row: SessionIslandSession, hostDisplayName: String) {
        let session = row.session
        let resolvedTitle = session.title.isEmpty ? tr("untitled_session") : session.title
        let resolvedStatus = row.visualStatus
        let resolvedPreview = session.preview.trimmingCharacters(in: .whitespacesAndNewlines)

        title = resolvedTitle
        status = resolvedStatus
        statusLabel = resolvedStatus.textLabel
        preview = resolvedPreview
        hasUnread = row.hasUnread

        let providerName = HarnessIcon.name(for: session.provider)
        var tooltipParts = [resolvedTitle]
        let hostAndProvider = [hostDisplayName, providerName].filter { !$0.isEmpty }.joined(separator: " · ")
        if !hostAndProvider.isEmpty {
            tooltipParts.append(hostAndProvider)
        }
        if let ws = session.gitWorkspace {
            var project = "\(ws.repoName)@\(ws.branch)"
            if ws.linked { project += " · \(tr("session_info_linked"))" }
            if ws.writeLocked { project += " · \(tr("session_info_write_locked"))" }
            tooltipParts.append(project)
        }
        tooltip = tooltipParts.joined(separator: "\n")

        var a11yParts = [resolvedTitle]
        if let statusA11y = resolvedStatus.accessibilityLabel {
            a11yParts.append(statusA11y)
        }
        if !hostDisplayName.isEmpty {
            a11yParts.append(hostDisplayName)
        }
        if !providerName.isEmpty {
            a11yParts.append(providerName)
        }
        if !resolvedPreview.isEmpty {
            a11yParts.append(resolvedPreview)
        }
        accessibilityLabel = a11yParts.joined(separator: "，")
    }

    /// Every visible text string rendered directly on the session row (used by invariant tests).
    var visibleTextFragments: [String] {
        [title, statusLabel, preview.isEmpty ? nil : preview].compactMap { $0 }
    }
}

struct PanelSessionMetadata: View {
    let host: String
    var preview: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if !host.isEmpty {
                Text(host)
                    .foregroundStyle(KitePalette.muted)
                    .truncationMode(.middle)
                    .layoutPriority(1)
            }
            if let preview, !preview.isEmpty {
                if !host.isEmpty { separator }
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
    /// Minimum row height at default font scale (§2.1); rows grow with system text size without clipping,
    /// while single-line clamping prevents growth from content length.
    static let minimumHeight: CGFloat = 52
    static let fixedHeight: CGFloat = minimumHeight
    static let iconSize: CGFloat = 28

    let model: ClientModel
    let row: SessionIslandSession
    let selected: Bool
    let canHandoff: Bool
    let open: () -> Void
    let handoff: () -> Void
    let archive: () -> Void
    let delete: () -> Void
    var keyboardFocused = false
    var managesRowFocus = false
    @FocusState private var rowFocused: Bool

    private var session: SessionInfo { row.session }
    private var connected: Bool { row.connection == .connected }

    var body: some View {
        let presentation = SessionRowPresentation(row: row, hostDisplayName: model.displayName(for: row.host))
        rowButton(presentation: presentation)
            .disabled(model.busy)
            .help(presentation.tooltip)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(presentation.accessibilityLabel)
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("workspace-session-\(row.id.hostId)-\(row.id.sessionId)")
            .contextMenu {
                Button(tr("session_handoff_to"), action: handoff)
                    .disabled(!connected || !canHandoff || session.archived)
                Divider()
                Button(tr(session.archived ? "restore_action" : "archive_action"), action: archive)
                    .disabled(!connected || model.busy)
                Button(tr("delete_session_ellipsis"), role: .destructive, action: delete)
                    .disabled(!connected || model.busy)
            }
            .modifier(PanelCardSurface(
                selected: selected,
                keyboardFocused: keyboardFocused || (!managesRowFocus && rowFocused),
                bordered: false
            ))
    }

    @ViewBuilder
    private func rowButton(presentation: SessionRowPresentation) -> some View {
        let button = Button(action: open) {
            face(presentation: presentation)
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

    private func face(presentation: SessionRowPresentation) -> some View {
        HStack(spacing: 12) {
            HarnessIconWithStatusDot(
                provider: session.provider,
                size: Self.iconSize,
                status: presentation.status,
                decorative: true
            )
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(presentation.title)
                        .font(.system(size: 14, weight: selected ? .semibold : .medium))
                        .foregroundStyle(KitePalette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    PanelRelativeTime(timestamp: session.updatedMs)
                }
                HStack(alignment: .center, spacing: 8) {
                    line2Text(presentation: presentation)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if presentation.hasUnread {
                        Circle()
                            .fill(KitePalette.link)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: Self.minimumHeight, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func line2Text(presentation: SessionRowPresentation) -> some View {
        let hasStatus = presentation.statusLabel != nil
        let hasPreview = !presentation.preview.isEmpty
        if hasStatus || hasPreview {
            Text(attributedLine2(statusLabel: presentation.statusLabel, statusColor: presentation.status.textColor, preview: presentation.preview))
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.tail)
        } else {
            // Preserve exact 2-line height when preview and status label are both absent (§2.1).
            Text(" ")
                .font(.system(size: 12))
                .lineLimit(1)
                .accessibilityHidden(true)
        }
    }

    private func attributedLine2(statusLabel: String?, statusColor: Color, preview: String) -> AttributedString {
        var result = AttributedString()
        if let statusLabel {
            var statusAttr = AttributedString(statusLabel)
            statusAttr.foregroundColor = statusColor
            statusAttr.font = .system(size: 12, weight: .medium)
            result += statusAttr
            if !preview.isEmpty {
                var sep = AttributedString(" · ")
                sep.foregroundColor = KitePalette.muted
                result += sep
            }
        }
        if !preview.isEmpty {
            var previewAttr = AttributedString(preview)
            previewAttr.foregroundColor = KitePalette.muted
            result += previewAttr
        }
        return result
    }
}
