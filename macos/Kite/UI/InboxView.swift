import SwiftUI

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
    let onOpenSession: (WorkspaceSessionKey, String?) -> Void
    @State private var filter: InboxFilter

    init(
        model: ClientModel,
        initialFilter: InboxFilter = .pending,
        onOpenSession: @escaping (WorkspaceSessionKey, String?) -> Void
    ) {
        self.model = model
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
                    Label(tr("inbox_problem_banner"), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(SessionIslandStyle.pending)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(SessionIslandStyle.pending.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                        .help(problem)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            .measuredForSessionIsland(.inboxControls)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    if rows.count == 0 {
                        emptyState
                    } else {
                        switch rows {
                        case .pending(let actions):
                            ForEach(actions, id: \.inboxRowKey, content: pendingActionRow)
                        case .notices(let notices):
                            ForEach(notices, id: \.id, content: noticeRow)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .measuredForSessionIsland(.inboxRows)
            }

            VStack(spacing: 0) {
                Rectangle()
                    .fill(SessionIslandStyle.border)
                    .frame(height: 1)
                Text(tr("inbox_open_session_hint"))
                    .font(.caption2)
                    .foregroundStyle(SessionIslandStyle.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
            }
            .measuredForSessionIsland(.inboxHint)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            model.refreshNotifications()
        }
    }

    private func toolbar(_ projection: InboxFilterProjection) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                InboxFilterStrip(projection: projection, selection: filter, compact: false) { filter = $0 }
                Spacer(minLength: 2)
                markAllReadButton
            }
            VStack(alignment: .leading, spacing: 5) {
                InboxFilterStrip(projection: projection, selection: filter, compact: true) { filter = $0 }
                markAllReadButton.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var markAllReadButton: some View {
        Button {
            model.markAllNotificationsRead()
        } label: {
            Label(tr("inbox_mark_all_read"), systemImage: "checkmark.circle")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(model.unreadCount > 0 ? SessionIslandStyle.running : SessionIslandStyle.mutedText)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 5)
                .frame(minHeight: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.unreadCount == 0)
        .accessibilityIdentifier("inbox-mark-all-read")
    }

    private var emptyState: some View {
        VStack(spacing: 7) {
            Image(systemName: filter == .all ? "tray" : "checkmark.circle")
                .font(.system(size: 17))
                .foregroundStyle(SessionIslandStyle.mutedText)
                .accessibilityHidden(true)
            Text(tr(filter.emptyKey))
                .font(.callout)
                .foregroundStyle(SessionIslandStyle.secondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 21)
        .accessibilityIdentifier("inbox-empty-\(filter.id)")
    }

    private func pendingActionRow(_ action: InboxPendingActionInfo) -> some View {
        Button {
            onOpenSession(WorkspaceSessionKey(hostId: action.hostId, sessionId: action.sessionId), nil)
        } label: {
            InboxCard(
                title: action.sessionTitle.isEmpty ? tr("untitled_session") : action.sessionTitle,
                provider: action.provider,
                host: model.displayHostLabel(for: action.hostId, fallback: action.hostLabel),
                status: pendingActionKindLabel(action.kind),
                symbol: pendingActionKindSymbol(action.kind),
                tone: SessionIslandStyle.pending,
                timestamp: action.updatedMs,
                emphasized: true,
                unread: false
            ) {
                detail(action.summary)
            }
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
        .accessibilityIdentifier("inbox-pending-\(action.hostId)-\(action.sessionId)-\(action.kind)")
    }

    private func noticeRow(_ notice: AgentNoticeInfo) -> some View {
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
        .disabled(model.busy)
        .accessibilityValue(Text(notice.read ? "" : tr("inbox_filter_unread")))
        .accessibilityIdentifier("inbox-notice-\(notice.id)")
    }

    @ViewBuilder
    private func detail(_ text: String?, monospace: Bool = false) -> some View {
        if let text, !text.isEmpty {
            Text(text)
                .font(.system(size: 11, design: monospace ? .monospaced : .default))
                .foregroundStyle(SessionIslandStyle.secondaryText)
                .lineLimit(monospace ? 1 : 2)
                .truncationMode(monospace ? .middle : .tail)
        }
    }

    private func noticeTone(_ kind: AgentNoticeKind) -> Color {
        switch kind {
        case .completed: SessionIslandStyle.running
        case .failed: Color(red: 1, green: 0.56, blue: 0.53)
        case .attention, .question: SessionIslandStyle.secondaryText
        }
    }
}

struct InboxFilterStrip: View {
    let projection: InboxFilterProjection
    let selection: InboxFilter
    let compact: Bool
    let select: (InboxFilter) -> Void

    var body: some View {
        HStack(spacing: compact ? 6 : 3) {
            ForEach(InboxFilter.allCases) { choice in
                let count = Text(verbatim: String(projection.rows(for: choice).count))
                let selected = selection == choice
                let layout = compact ? AnyLayout(VStackLayout(spacing: 3)) : AnyLayout(HStackLayout(spacing: 4))

                Button { select(choice) } label: {
                    layout {
                        Text(tr(choice.labelKey))
                            .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                            .lineLimit(compact ? 2 : 1)
                            .minimumScaleFactor(0.7)
                            .multilineTextAlignment(.center)
                        count
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .fixedSize()
                    }
                    .foregroundStyle(selected ? SessionIslandStyle.text : SessionIslandStyle.secondaryText)
                    .padding(.horizontal, compact ? 5 : 9)
                    .padding(.vertical, 5)
                    .frame(minWidth: compact ? 0 : nil, maxWidth: compact ? .infinity : nil, minHeight: compact ? 44 : 29)
                    .overlay(alignment: .bottom) {
                        if selected {
                            Capsule().fill(SessionIslandStyle.running)
                                .frame(width: 24, height: 2)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(tr(choice.labelKey)))
                .accessibilityValue(count)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("inbox-filter-\(choice.id)")
            }
        }
        .fixedSize(horizontal: !compact, vertical: false)
    }
}

private struct InboxCard<Details: View>: View {
    let title: String
    let provider: String
    let host: String
    let status: String
    let symbol: String
    let tone: Color
    let timestamp: Int64
    let emphasized: Bool
    let unread: Bool
    @ViewBuilder let details: Details
    @State private var hovering = false
    @Environment(\.locale) private var locale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        HStack(alignment: .top, spacing: 10) {
            HarnessIcon(provider: provider, size: 32)
                .overlay(alignment: .bottomTrailing) {
                    if unread {
                        Circle()
                            .fill(SessionIslandStyle.running)
                            .frame(width: 7, height: 7)
                            .padding(2)
                            .background(SessionIslandStyle.card, in: Circle())
                            .offset(x: 3, y: 3)
                            .accessibilityHidden(true)
                    }
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13.5, weight: emphasized ? .semibold : .medium))
                    .foregroundStyle(SessionIslandStyle.text)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    if !provider.isEmpty {
                        Text(HarnessIcon.name(for: provider))
                            .fontWeight(.semibold)
                            .foregroundStyle(HarnessIcon.tint(for: provider))
                        Text("·").accessibilityHidden(true)
                    }
                    Text(host).truncationMode(.middle)
                }
                .font(.system(size: 11.5))
                .foregroundStyle(SessionIslandStyle.mutedText)
                .lineLimit(1)

                details

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        statusLabel
                        Spacer(minLength: 0)
                        relativeTime
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        statusLabel
                        relativeTime
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovering ? SessionIslandStyle.highlightedCard : SessionIslandStyle.card, in: shape)
        .overlay { shape.strokeBorder(SessionIslandStyle.border).allowsHitTesting(false) }
        .contentShape(shape)
        .onHover { hovering = $0 }
    }

    private var statusLabel: some View {
        Label(status, systemImage: symbol)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(tone)
            .fixedSize()
    }

    @ViewBuilder
    private var relativeTime: some View {
        if timestamp > 0 {
            let date = Date(timeIntervalSince1970: Double(timestamp) / 1000)
            TimelineView(.periodic(from: .now, by: 30)) { tick in
                if abs(tick.date.timeIntervalSince(date)) < 45 {
                    Text(tr("session_island_just_now"))
                } else {
                    Text(date, format: Date.RelativeFormatStyle(presentation: .numeric, unitsStyle: .abbreviated, locale: locale))
                }
            }
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(SessionIslandStyle.mutedText)
            .fixedSize()
        }
    }
}

private extension InboxPendingActionInfo {
    var inboxRowKey: String { "\(hostId)/\(sessionId)/\(kind)" }
}
