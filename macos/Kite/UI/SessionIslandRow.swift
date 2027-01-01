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

struct SessionUnreadCountBadge: View {
    static let height: CGFloat = 16
    static let minWidth: CGFloat = 16
    static let horizontalPadding: CGFloat = 5
    static let ringWidth: CGFloat = 2
    static let topOutset: CGFloat = 4
    static let trailingOutset: CGFloat = 4
    static let minimumTitleGap: CGFloat = 6

    let count: Int
    let ringColor: Color

    var text: String {
        SessionIslandController.badgeText(count: count)
    }

    /// Computes the pill frame inside a session row (`docs/spec/client-interaction.md` §2.1):
    /// top = avatar.minY - 4, right = avatar.maxX + 4, widening strictly leftward.
    static func badgeFrame(forAvatarFrame avatar: CGRect, badgeWidth: CGFloat) -> CGRect {
        let clampedWidth = max(minWidth, badgeWidth)
        let maxX = avatar.maxX + trailingOutset
        let minY = avatar.minY - topOutset
        return CGRect(x: maxX - clampedWidth, y: minY, width: clampedWidth, height: height)
    }

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold).monospacedDigit())
            .foregroundStyle(KitePalette.background)
            .lineLimit(1)
            .padding(.horizontal, count < 10 ? 0 : Self.horizontalPadding)
            .frame(minWidth: Self.minWidth, minHeight: Self.height, maxHeight: Self.height)
            .background(KitePalette.link, in: Capsule())
            .overlay {
                Capsule()
                    .inset(by: -Self.ringWidth / 2)
                    .stroke(ringColor, lineWidth: Self.ringWidth)
                    .allowsHitTesting(false)
            }
            .accessibilityHidden(true)
    }
}

struct HarnessIconWithStatusDot: View {
    let provider: String
    let size: CGFloat
    let status: SessionVisualStatus
    var unreadCount = 0
    var ringColor: Color = KitePalette.background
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
                                .stroke(ringColor, lineWidth: 2)
                        }
                        .offset(x: 2, y: 2)
                        .accessibilityLabel(status == .running ? tr("session_status_running") : "")
                        .accessibilityHidden(status != .running)
                }
            }
            .overlay(alignment: .topTrailing) {
                if unreadCount > 0 {
                    SessionUnreadCountBadge(count: unreadCount, ringColor: ringColor)
                        .fixedSize()
                        .offset(x: SessionUnreadCountBadge.trailingOutset, y: -SessionUnreadCountBadge.topOutset)
                }
            }
    }
}

/// Pure, unit-testable presentation model for a session list row enforcing `docs/spec/client-interaction.md` §1.4 & §2.
struct SessionRowPresentation: Equatable {
    static let maxHostLabelCap: CGFloat = 96
    static let maxHostLabelColumnFraction: CGFloat = 0.3

    let title: String
    let status: SessionVisualStatus
    let statusLabel: String?
    let preview: String
    let unreadCount: Int
    var hasUnread: Bool { unreadCount > 0 }
    var unreadBadgeText: String? { unreadCount > 0 ? SessionIslandController.badgeText(count: unreadCount) : nil }
    let hostLabel: String?
    let tooltip: String
    let accessibilityLabel: String

    static func textColumnWidth(forRowWidth rowWidth: CGFloat) -> CGFloat {
        // Row horizontal padding (12 * 2) + leading harness icon (28) + icon-to-text gap (12) = 64pt.
        max(0, rowWidth - (SessionIslandRow.horizontalPadding * 2 + SessionIslandRow.iconSize + SessionIslandRow.iconTextSpacing))
    }

    static func maxHostLabelWidth(forTextColumnWidth textColumnWidth: CGFloat) -> CGFloat {
        max(0, min(maxHostLabelCap, textColumnWidth * maxHostLabelColumnFraction))
    }

    static func middleTruncatedHostLabel(
        _ label: String,
        maxWidth: CGFloat,
        font: NSFont = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    ) -> String {
        guard !label.isEmpty, maxWidth > 0 else { return "" }
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        func measuredWidth(_ s: String) -> CGFloat {
            ceil((s as NSString).size(withAttributes: attrs).width)
        }
        if measuredWidth(label) <= maxWidth {
            return label
        }
        let chars = Array(label)
        guard chars.count > 2 else { return label }
        let ellipsis = "…"
        var lo = 0
        var hi = chars.count - 1
        var best = ellipsis
        while lo <= hi {
            let mid = (lo + hi) / 2
            let prefixCount = mid / 2
            let suffixCount = mid - prefixCount
            let candidate = String(chars.prefix(prefixCount)) + ellipsis + String(chars.suffix(suffixCount))
            if measuredWidth(candidate) <= maxWidth {
                best = candidate
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return best
    }

    init(
        row: SessionIslandSession,
        hostDisplayName: String,
        hostAlias: String? = nil,
        selected: Bool = false,
        viewing: Bool = false,
        showsHost: Bool? = nil,
        hostLabelOverride: String? = nil
    ) {
        let session = row.session
        let resolvedTitle = session.title.isEmpty ? tr("untitled_session") : session.title
        let resolvedStatus = row.visualStatus
        let resolvedPreview = session.preview.trimmingCharacters(in: .whitespacesAndNewlines)

        title = resolvedTitle
        status = resolvedStatus
        statusLabel = resolvedStatus.textLabel
        preview = resolvedPreview
        // U4: Suppress row badge ONLY while the conversation is actively visible, not merely selected in the list.
        unreadCount = viewing ? 0 : max(0, row.unreadCount)

        let effectiveShowsHost = showsHost ?? row.showsHost
        if effectiveShowsHost {
            if let hostLabelOverride {
                hostLabel = hostLabelOverride.isEmpty
                    ? nil
                    : SessionHostLabelFormatter.format(alias: hostLabelOverride, host: row.host.host)
            } else if let precomputed = row.hostLabel {
                hostLabel = precomputed
            } else {
                let inferredAlias = hostAlias ?? (hostDisplayName != row.host.host && !hostDisplayName.isEmpty ? hostDisplayName : nil)
                hostLabel = SessionHostLabelFormatter.format(alias: inferredAlias, host: row.host.host)
            }
        } else {
            hostLabel = nil
        }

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
        if unreadCount > 0 {
            a11yParts.append(String(format: tr("session_unread_count_a11y"), unreadCount))
        }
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

    /// Every visible text string rendered directly in L1/L2 of the session row (used by invariant tests).
    var visibleTextFragments: [String] {
        [title, statusLabel, preview.isEmpty ? nil : preview, hostLabel].compactMap { $0 }
    }
}

/// Caps a trailing single-line label to `maxWidth` without expanding short text to fill `maxWidth`,
/// while forwarding vertical baseline guides so `HStack(alignment: .firstTextBaseline)` stays exact.
struct MaxWidthCapLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let cap = max(0, min(maxWidth, proposal.width ?? maxWidth))
        let measured = child.sizeThatFits(ProposedViewSize(width: cap, height: proposal.height))
        return CGSize(width: min(cap, measured.width), height: measured.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(
            at: CGPoint(x: bounds.maxX, y: bounds.midY),
            anchor: .trailing,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }

    func explicitAlignment(
        of guide: VerticalAlignment,
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGFloat? {
        guard let child = subviews.first else { return nil }
        let dims = child.dimensions(in: ProposedViewSize(width: bounds.width, height: bounds.height))
        return bounds.minY + dims[guide]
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
                Text(preview).foregroundStyle(KitePalette.muted)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(KitePalette.muted)
        .lineLimit(1)
    }

    private var separator: some View {
        Text("·")
            .foregroundStyle(KitePalette.muted)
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

/// Pure, unit-testable builder for session row context-menu ordering (`docs/spec/client-interaction.md` §2.3):
/// `标为已读` (only when unread > 0) / `重命名…` / `交接到…` | `归档`/`恢复` / `删除…`.
enum SessionRowContextMenuAction: Equatable, Sendable {
    case markRead
    case rename
    case handoff
    case separator
    case toggleArchive(archived: Bool)
    case delete

    static func build(unreadCount: Int, archived: Bool) -> [SessionRowContextMenuAction] {
        var items: [SessionRowContextMenuAction] = []
        if unreadCount > 0 {
            items.append(.markRead)
        }
        items.append(.rename)
        items.append(.handoff)
        items.append(.separator)
        items.append(.toggleArchive(archived: archived))
        items.append(.delete)
        return items
    }
}

struct SessionIslandRow: View {
    /// Minimum row height at default font scale (§2.1); rows grow with system text size without clipping,
    /// while single-line clamping prevents growth from content length.
    static let minimumHeight: CGFloat = 52
    static let fixedHeight: CGFloat = minimumHeight
    static let iconSize: CGFloat = 28
    static let horizontalPadding: CGFloat = 12
    static let iconTextSpacing: CGFloat = 12

    let model: ClientModel
    let row: SessionIslandSession
    let selected: Bool
    var viewing = false
    var archiving = false
    let canHandoff: Bool
    let open: () -> Void
    var markRead: (() -> Void)? = nil
    var rename: (() -> Void)? = nil
    let handoff: () -> Void
    let archive: () -> Void
    let delete: () -> Void
    var keyboardFocused = false
    var managesRowFocus = false
    var showsHost: Bool? = nil
    var hostLabel: String? = nil
    var availableRowWidth: CGFloat? = nil
    @FocusState private var rowFocused: Bool
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var session: SessionInfo { row.session }
    private var connected: Bool { row.connection == .connected }

    private var badgeRingColor: Color {
        if selected { return KitePalette.selected }
        if hovering { return KitePalette.surfaceHover }
        return KitePalette.background
    }

    private var hostLabelMaxWidth: CGFloat {
        guard let availableRowWidth, availableRowWidth > 0 else {
            return SessionRowPresentation.maxHostLabelCap
        }
        return SessionRowPresentation.maxHostLabelWidth(
            forTextColumnWidth: SessionRowPresentation.textColumnWidth(forRowWidth: availableRowWidth)
        )
    }

    var body: some View {
        let presentation = SessionRowPresentation(
            row: row,
            hostDisplayName: model.displayName(for: row.host),
            hostAlias: model.hostAlias(for: row.host.id),
            selected: selected,
            viewing: viewing,
            showsHost: showsHost,
            hostLabelOverride: hostLabel
        )
        let menuItems = SessionRowContextMenuAction.build(
            unreadCount: presentation.unreadCount,
            archived: row.effectiveArchived
        )
        rowButton(presentation: presentation)
            .disabled(model.busy || archiving)
            .help(presentation.tooltip)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(presentation.accessibilityLabel)
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("workspace-session-\(row.id.hostId)-\(row.id.sessionId)")
            .contextMenu {
                ForEach(Array(menuItems.enumerated()), id: \.offset) { _, action in
                    switch action {
                    case .markRead:
                        if let markRead {
                            Button(tr("mark_session_read"), action: markRead)
                                .disabled(model.busy)
                        }
                    case .rename:
                        if let rename {
                            Button(tr("rename_session_ellipsis"), action: rename)
                                .disabled(!connected || model.busy || archiving)
                        }
                    case .handoff:
                        Button(tr("session_handoff_to"), action: handoff)
                            .disabled(!connected || !canHandoff || row.effectiveArchived || archiving)
                    case .separator:
                        Divider()
                    case .toggleArchive(let archived):
                        Button(tr(archived ? "restore_action" : "archive_action"), action: archive)
                            .disabled(!connected || model.busy || archiving)
                    case .delete:
                        Button(tr("delete_session_ellipsis"), role: .destructive, action: delete)
                            .disabled(!connected || model.busy || archiving)
                    }
                }
            }
            .modifier(PanelCardSurface(
                selected: selected,
                keyboardFocused: keyboardFocused || (!managesRowFocus && rowFocused),
                bordered: false
            ))
            .onHover { hovering = $0 }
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
        HStack(spacing: Self.iconTextSpacing) {
            HarnessIconWithStatusDot(
                provider: session.provider,
                size: Self.iconSize,
                status: presentation.status,
                unreadCount: presentation.unreadCount,
                ringColor: badgeRingColor,
                decorative: true
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: selected)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(presentation.title)
                        .font(.system(size: 14, weight: selected ? .semibold : .medium))
                        .foregroundStyle(KitePalette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .contentTransition(.opacity)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: presentation.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    PanelRelativeTime(timestamp: session.updatedMs)
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    line2Text(presentation: presentation)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let resolvedHostLabel = presentation.hostLabel {
                        let fittedHostLabel = SessionRowPresentation.middleTruncatedHostLabel(
                            resolvedHostLabel,
                            maxWidth: hostLabelMaxWidth
                        )
                        MaxWidthCapLayout(maxWidth: hostLabelMaxWidth) {
                            Text(fittedHostLabel)
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(KitePalette.muted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .accessibilityIdentifier("workspace-session-host-\(row.id.hostId)-\(row.id.sessionId)")
                        }
                        .layoutPriority(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Self.horizontalPadding)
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
