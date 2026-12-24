import SwiftUI

private enum InboxRowID: Hashable {
    case pending(WorkspaceSessionKey, InboxPendingActionKind)
    case notice(String)
}

enum InboxFilter: String, CaseIterable, Identifiable {
    case pending
    case unread
    case all

    var id: String { rawValue }

    var labelKey: String {
        switch self {
        case .pending: "inbox_filter_pending"
        case .unread: "inbox_filter_unread"
        case .all: "inbox_filter_all"
        }
    }

    var emptyKey: String {
        switch self {
        case .pending: "inbox_empty_pending"
        case .unread: "inbox_empty_unread"
        case .all: "inbox_empty_all"
        }
    }
}

struct InboxFilterProjection {
    enum Rows: Equatable {
        case pending([InboxPendingActionInfo])
        case notices([AgentNoticeInfo])

        var count: Int {
            switch self {
            case .pending(let actions): actions.count
            case .notices(let notices): notices.count
            }
        }

        fileprivate var identifiers: [InboxRowID] {
            switch self {
            case .pending(let actions): actions.map(\.inboxRowKey)
            case .notices(let notices): notices.map { .notice($0.id) }
            }
        }
    }

    private let pendingActions: [InboxPendingActionInfo]
    private let notices: [AgentNoticeInfo]
    private let unreadNotices: [AgentNoticeInfo]

    init(pendingActions: [InboxPendingActionInfo], notices: [AgentNoticeInfo]) {
        self.pendingActions = pendingActions
        self.notices = notices
        unreadNotices = notices.filter { !$0.read }
    }

    func rows(for filter: InboxFilter) -> Rows {
        switch filter {
        case .pending: .pending(pendingActions)
        case .unread: .notices(unreadNotices)
        case .all: .notices(notices)
        }
    }

    static func provider(for notice: AgentNoticeInfo, snapshot: CoreSnapshot?) -> String? {
        guard let snapshot else { return nil }
        let workspace = snapshot.hostConnections.first { $0.hostId == notice.hostId }
        let sessions = workspace?.sessions ?? (snapshot.selectedHost == notice.hostId ? snapshot.sessions : [])
        return sessions.first { $0.id == notice.sessionId }?.provider
    }

    static func noticeStatus(_ kind: AgentNoticeKind) -> String {
        switch kind {
        case .attention: tr("inbox_notice_attention_history")
        case .question: tr("inbox_notice_question_history")
        case .completed, .failed: noticeKindLabel(kind)
        }
    }
}

struct InboxView: View {
    @Bindable var model: ClientModel
    let keyboardActive: Bool
    let onBack: (() -> Void)?
    let onFilterChange: (InboxFilter) -> Void
    let onOpenSession: (WorkspaceSessionKey, String?) -> Void
    @State private var filter: InboxFilter
    @State private var cursor = PanelRowCursor<InboxRowID>()
    @State private var markAllReadHovering = false
    @FocusState private var resultsFocused: Bool
    @FocusState private var markAllReadFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        model: ClientModel,
        initialFilter: InboxFilter = .pending,
        keyboardActive: Bool = true,
        onBack: (() -> Void)? = nil,
        onFilterChange: @escaping (InboxFilter) -> Void = { _ in },
        onOpenSession: @escaping (WorkspaceSessionKey, String?) -> Void
    ) {
        self.model = model
        self.keyboardActive = keyboardActive
        self.onBack = onBack
        self.onFilterChange = onFilterChange
        self.onOpenSession = onOpenSession
        _filter = State(initialValue: initialFilter)
    }

    var body: some View {
        // Counts and rows use the same Core data. The notification list refreshes asynchronously after a snapshot.
        let projection = InboxFilterProjection(pendingActions: model.pendingActions, notices: model.notifications)
        let rows = projection.rows(for: filter)

        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                toolbar(projection)
                if let problem = model.snapshot?.notificationProblem, !problem.isEmpty {
                    let bannerShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                    Label(tr("inbox_problem_banner"), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(KitePalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 12)
                        .padding(.trailing, 10)
                        .padding(.vertical, 9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(KitePalette.surface, in: bannerShape)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(KitePalette.warning)
                                .frame(width: 3)
                                .allowsHitTesting(false)
                        }
                        .clipShape(bannerShape)
                        .overlay {
                            bannerShape.strokeBorder(KitePalette.warningBorder, lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                        .help(problem)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            .measuredForSessionIsland(.inboxControls)

            PanelResultList(
                rows: rows.identifiers,
                cursor: $cursor,
                focus: $resultsFocused,
                allowsKeyboardFocus: keyboardActive,
                canOpen: !model.busy,
                label: tr("inbox_title"),
                open: { open($0, in: rows) },
                escape: onBack
            ) { focusedRow in
                LazyVStack(alignment: .leading, spacing: 6) {
                    if rows.count == 0 {
                        emptyState
                    } else {
                        switch rows {
                        case .pending(let actions):
                            ForEach(actions, id: \.inboxRowKey) { action in
                                pendingActionRow(action, focused: focusedRow == action.inboxRowKey)
                                    .id(action.inboxRowKey)
                            }
                        case .notices(let notices):
                            ForEach(notices, id: \.id) { notice in
                                noticeRow(notice, focused: focusedRow == .notice(notice.id))
                                    .id(InboxRowID.notice(notice.id))
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .measuredForSessionIsland(.inboxRows)
            }

        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            model.refreshNotifications()
        }
        .onChange(of: filter, initial: true) { _, value in onFilterChange(value) }
    }

    private func toolbar(_ projection: InboxFilterProjection) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                InboxFilterStrip(projection: projection, selection: filter, compact: false, keyboardActive: keyboardActive) { filter = $0 }
                Spacer(minLength: 2)
                markAllReadButton
            }
            VStack(alignment: .leading, spacing: 5) {
                InboxFilterStrip(projection: projection, selection: filter, compact: true, keyboardActive: keyboardActive) { filter = $0 }
                markAllReadButton.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var markAllReadButton: some View {
        let enabled = model.unreadCount > 0
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return Button {
            model.markAllNotificationsRead()
        } label: {
            Label(tr("inbox_mark_all_read"), systemImage: "checkmark.circle")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(enabled ? KitePalette.link : KitePalette.muted)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 6)
                .frame(minHeight: 28)
                .background(enabled && markAllReadHovering ? KitePalette.filterHover : .clear, in: shape)
                .kiteFocusRing(active: markAllReadFocused && enabled, cornerRadius: 6, lineWidth: 1.5)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(keyboardActive, interactions: .edit)
        .focused($markAllReadFocused)
        .focusEffectDisabled()
        .disabled(!enabled)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: markAllReadHovering)
        .onHover { markAllReadHovering = enabled && $0 }
        .accessibilityIdentifier("inbox-mark-all-read")
    }

    private var emptyState: some View {
        Text(tr(filter.emptyKey))
            .font(.callout)
            .foregroundStyle(KitePalette.muted)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 21)
            .accessibilityIdentifier("inbox-empty-\(filter.id)")
    }

    private func open(_ id: InboxRowID, in rows: InboxFilterProjection.Rows) {
        switch (id, rows) {
        case (.pending(let key, _), .pending):
            onOpenSession(key, nil)
        case (.notice(let id), .notices(let notices)):
            if let notice = notices.first(where: { $0.id == id }) {
                onOpenSession(WorkspaceSessionKey(hostId: notice.hostId, sessionId: notice.sessionId), notice.id)
            }
        default:
            break
        }
    }

    private func pendingActionRow(_ action: InboxPendingActionInfo, focused: Bool) -> some View {
        Button {
            onOpenSession(WorkspaceSessionKey(hostId: action.hostId, sessionId: action.sessionId), nil)
        } label: {
            InboxCard(
                title: action.sessionTitle.isEmpty ? tr("untitled_session") : action.sessionTitle,
                provider: action.provider,
                host: model.displayHostLabel(for: action.hostId, fallback: action.hostLabel),
                status: pendingActionKindLabel(action.kind),
                symbol: pendingActionKindSymbol(action.kind),
                tone: .warning,
                timestamp: action.updatedMs,
                emphasized: true,
                unread: false
            ) {
                detail(action.summary)
            }
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .disabled(model.busy)
        .accessibilityIdentifier("inbox-pending-\(action.hostId)-\(action.sessionId)-\(action.kind)")
        .modifier(PanelCardSurface(keyboardFocused: focused))
    }

    private func noticeRow(_ notice: AgentNoticeInfo, focused: Bool) -> some View {
        Button {
            onOpenSession(WorkspaceSessionKey(hostId: notice.hostId, sessionId: notice.sessionId), notice.id)
        } label: {
            InboxCard(
                title: notice.title.isEmpty ? tr("notice_title") : notice.title,
                provider: InboxFilterProjection.provider(for: notice, snapshot: model.snapshot) ?? "",
                host: model.displayHostLabel(for: notice.hostId, fallback: notice.hostLabel),
                status: InboxFilterProjection.noticeStatus(notice.kind),
                symbol: noticeKindSymbol(notice.kind),
                tone: noticeTone(notice.kind),
                timestamp: notice.createdMs,
                emphasized: !notice.read,
                unread: !notice.read
            ) {
                detail(notice.question)
                detail(notice.command, monospace: true)
                detail(notice.cwd, monospace: true)
            }
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .disabled(model.busy)
        .accessibilityValue(Text(notice.read ? "" : tr("inbox_filter_unread")))
        .accessibilityIdentifier("inbox-notice-\(notice.id)")
        .modifier(PanelCardSurface(keyboardFocused: focused))
    }

    @ViewBuilder
    private func detail(_ text: String?, monospace: Bool = false) -> some View {
        if let text, !text.isEmpty {
            Text(text)
                .font(.system(size: 12, design: monospace ? .monospaced : .default))
                .foregroundStyle(KitePalette.muted)
                .lineLimit(monospace ? 1 : 2)
                .truncationMode(monospace ? .middle : .tail)
        }
    }

    private func noticeTone(_ kind: AgentNoticeKind) -> KiteStatusTone {
        switch kind {
        case .completed: .success
        case .failed: .error
        case .attention, .question: .warning
        }
    }
}

struct InboxFilterStrip: View {
    let projection: InboxFilterProjection
    let selection: InboxFilter
    let compact: Bool
    var keyboardActive = true
    let select: (InboxFilter) -> Void

    var body: some View {
        let options = InboxFilter.allCases.map { choice in
            PanelFilterOption(
                id: choice,
                label: tr(choice.labelKey),
                count: projection.rows(for: choice).count,
                identifier: "inbox-filter-\(choice.id)"
            )
        }
        PanelFilterStrip(
            options: options, selection: selection, compact: compact, allowsKeyboardFocus: keyboardActive,
            select: select
        )
    }
}

private struct InboxCard<Details: View>: View {
    let title: String
    let provider: String
    let host: String
    let status: String
    let symbol: String
    let tone: KiteStatusTone
    let timestamp: Int64
    let emphasized: Bool
    let unread: Bool
    @ViewBuilder let details: Details

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            HarnessIcon(provider: provider, size: 30, decorative: false)
                .help(HarnessIcon.name(for: provider))
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top, spacing: 6) {
                    if unread {
                        Circle()
                            .fill(KitePalette.link)
                            .frame(width: 6, height: 6)
                            .padding(.top, 5.5)
                            .accessibilityHidden(true)
                    }
                    Text(title)
                        .font(.system(size: 14, weight: emphasized ? .semibold : .medium))
                        .foregroundStyle(KitePalette.text)
                        .lineLimit(2)
                }
                PanelSessionMetadata(host: host)

                details

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        statusLabel
                        Spacer(minLength: 0)
                        PanelRelativeTime(timestamp: timestamp)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        statusLabel
                        PanelRelativeTime(timestamp: timestamp)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var statusLabel: some View {
        Label(status, systemImage: symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tone.foreground)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tone.capsule, in: Capsule())
            .fixedSize()
    }
}

private extension InboxPendingActionInfo {
    var inboxRowKey: InboxRowID { .pending(WorkspaceSessionKey(hostId: hostId, sessionId: sessionId), kind) }
}
