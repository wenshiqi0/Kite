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

enum InboxFilterProjection {
    static func defaultFilter(pendingActionCount: Int, unreadCount: Int) -> InboxFilter {
        if pendingActionCount > 0 { return .pending }
        if unreadCount > 0 { return .unread }
        return .all
    }

    static func filteredNotices(_ notices: [AgentNoticeInfo], filter: InboxFilter) -> [AgentNoticeInfo] {
        switch filter {
        case .pending:
            notices.filter { $0.kind == .attention || $0.kind == .question || ($0.kind == .failed && !$0.read) }
        case .unread:
            notices.filter { !$0.read }
        case .all:
            notices
        }
    }
}

struct InboxView: View {
    @Bindable var model: ClientModel
    let onOpenSession: (WorkspaceSessionKey, String?) -> Void
    @State private var filter: InboxFilter
    @State private var initializedFilter = false

    init(
        model: ClientModel,
        initialFilter: InboxFilter? = nil,
        onOpenSession: @escaping (WorkspaceSessionKey, String?) -> Void
    ) {
        self.model = model
        self.onOpenSession = onOpenSession
        let chosen = initialFilter ?? InboxFilterProjection.defaultFilter(
            pendingActionCount: model.pendingActionCount,
            unreadCount: model.unreadCount
        )
        _filter = State(initialValue: chosen)
        _initializedFilter = State(initialValue: initialFilter != nil)
    }

    var body: some View {
        let actions = model.pendingActions
        let notices = InboxFilterProjection.filteredNotices(model.notifications, filter: filter)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Label(tr("inbox_title"), systemImage: "tray.full.fill")
                    .font(.headline)
                if model.pendingActionCount > 0 {
                    badgePill(count: model.pendingActionCount, urgent: true)
                } else if model.unreadCount > 0 {
                    badgePill(count: model.unreadCount, urgent: false)
                }
                Spacer(minLength: 8)
                Button(tr("inbox_mark_all_read")) {
                    model.markAllNotificationsRead()
                }
                .buttonStyle(.link)
                .font(.callout)
                .disabled(model.unreadCount == 0)
                .accessibilityIdentifier("inbox-mark-all-read")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            if let problem = model.snapshot?.notificationProblem, !problem.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(tr("inbox_problem_banner"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                .help(problem)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.08))
                Divider()
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if !actions.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(tr("inbox_pending_actions"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.orange)
                                Spacer()
                                Text("\(actions.count)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(actions, id: \.inboxRowKey) { action in
                                pendingActionRow(action)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(tr("inbox_notifications"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker(tr("inbox_notifications"), selection: $filter) {
                                ForEach(InboxFilter.allCases) { choice in
                                    Text(tr(choice.labelKey)).tag(choice)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 184)
                        }

                        if notices.isEmpty {
                            if filter != .pending || actions.isEmpty {
                                Text(tr(filter.emptyKey))
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 28)
                            }
                        } else {
                            ForEach(notices, id: \.id) { notice in
                                noticeRow(notice)
                            }
                        }
                    }
                }
                .padding(14)
            }

            Divider()
            Text(tr("inbox_open_session_hint"))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .frame(width: 380, height: 480)
        .onAppear {
            if !initializedFilter {
                initializedFilter = true
                filter = InboxFilterProjection.defaultFilter(
                    pendingActionCount: model.pendingActionCount,
                    unreadCount: model.unreadCount
                )
            }
            model.refreshNotifications()
        }
    }

    private func pendingActionRow(_ action: InboxPendingActionInfo) -> some View {
        Button {
            onOpenSession(WorkspaceSessionKey(hostId: action.hostId, sessionId: action.sessionId), nil)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Label(pendingActionKindLabel(action.kind), systemImage: pendingActionKindSymbol(action.kind))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    Spacer(minLength: 4)
                    if action.updatedMs > 0 {
                        Text(Date(timeIntervalSince1970: Double(action.updatedMs) / 1000), style: .relative)
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                Text(action.sessionTitle.isEmpty ? tr("untitled_session") : action.sessionTitle)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                if !action.summary.isEmpty {
                    Text(action.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                let hostName = model.displayHostLabel(for: action.hostId, fallback: action.hostLabel)
                Text([providerLabel(action.provider), hostName].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
        .accessibilityIdentifier("inbox-pending-\(action.hostId)-\(action.sessionId)")
    }

    private func noticeRow(_ notice: AgentNoticeInfo) -> some View {
        Button {
            onOpenSession(WorkspaceSessionKey(hostId: notice.hostId, sessionId: notice.sessionId), notice.id)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(notice.read ? Color.clear : noticeKindColor(notice.kind))
                    .frame(width: 7, height: 7)
                    .padding(.top, 5)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: noticeKindSymbol(notice.kind))
                            .font(.caption)
                            .foregroundStyle(noticeKindColor(notice.kind))
                        Text(notice.title.isEmpty ? tr("notice_title") : notice.title)
                            .font(.callout.weight(notice.read ? .regular : .semibold))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if notice.createdMs > 0 {
                            Text(Date(timeIntervalSince1970: Double(notice.createdMs) / 1000), style: .relative)
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    Text(noticeKindLabel(notice.kind))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    let details = [notice.question, notice.command, notice.cwd].compactMap { value -> String? in
                        guard let value, !value.isEmpty else { return nil }
                        return value
                    }
                    ForEach(Array(details.enumerated()), id: \.offset) { _, detail in
                        Text(detail)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text(model.displayHostLabel(for: notice.hostId, fallback: notice.hostLabel))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(notice.read ? Color.primary.opacity(0.03) : Color.accentColor.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
        .accessibilityIdentifier("inbox-notice-\(notice.id)")
    }

    private func badgePill(count: Int, urgent: Bool) -> some View {
        Text(WorkspaceStatusItem.badgeText(count: count))
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(urgent ? Color.black : Color.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(urgent ? Color.orange : Color.accentColor, in: Capsule())
    }
}

private extension InboxPendingActionInfo {
    var inboxRowKey: String { "\(hostId)/\(sessionId)/\(kind)" }
}
