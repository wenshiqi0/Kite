import SwiftUI

private enum InboxRowID: Hashable {
    case pending(WorkspaceSessionKey, InboxPendingActionKind)
    case notice(String)
}

/// Strictly two Inbox sections per `docs/spec/client-interaction.md` §3.2:
/// Pending actions first, then Notice history (no `.unread` category/filter).
enum InboxFilter: String, CaseIterable, Identifiable {
    case pending
    case history

    var id: String { rawValue }

    var labelKey: String {
        switch self {
        case .pending: "inbox_filter_pending"
        case .history: "inbox_section_history"
        }
    }

    var emptyKey: String {
        switch self {
        case .pending: "inbox_empty_pending"
        case .history: "inbox_empty_all"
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

    let pendingActions: [InboxPendingActionInfo]
    let historyNotices: [AgentNoticeInfo]

    init(pendingActions: [InboxPendingActionInfo], notices: [AgentNoticeInfo]) {
        self.pendingActions = pendingActions
        // Preserve newest-first ordering (§3.2).
        historyNotices = notices.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.createdMs != rhs.element.createdMs {
                    return lhs.element.createdMs > rhs.element.createdMs
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    func rows(for section: InboxFilter) -> Rows {
        switch section {
        case .pending: .pending(pendingActions)
        case .history: .notices(historyNotices)
        }
    }

    var isEmpty: Bool {
        pendingActions.isEmpty && historyNotices.isEmpty
    }

    fileprivate var orderedIdentifiers: [InboxRowID] {
        pendingActions.map(\.inboxRowKey) + historyNotices.map { .notice($0.id) }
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

    /// Applies the same compact host-label rule as session rows (§2.2):
    /// alias first, then domain-stripped hostname, never raw IP/port/user.
    static func hostLabel(alias: String?, host: String?, fallback: String) -> String {
        let candidateHost = (host?.isEmpty == false ? host : nil) ?? fallback
        return SessionHostLabelFormatter.format(alias: alias, host: candidateHost) ?? ""
    }

    static func displayTitle(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? tr("untitled_session") : trimmed
    }
}

struct InboxView: View {
    @Bindable var model: ClientModel
    let keyboardActive: Bool
    let onBack: (() -> Void)?
    let onOpenSession: (WorkspaceSessionKey, String?) -> Void
    @State private var cursor = PanelRowCursor<InboxRowID>()
    @State private var markAllReadHovering = false
    @FocusState private var resultsFocused: Bool
    @FocusState private var markAllReadFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        model: ClientModel,
        keyboardActive: Bool = true,
        onBack: (() -> Void)? = nil,
        onOpenSession: @escaping (WorkspaceSessionKey, String?) -> Void
    ) {
        self.model = model
        self.keyboardActive = keyboardActive
        self.onBack = onBack
        self.onOpenSession = onOpenSession
    }

    var body: some View {
        // Counts and rows use the same Core data. The notification list refreshes asynchronously after a snapshot.
        let projection = InboxFilterProjection(pendingActions: model.pendingActions, notices: model.notifications)

        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                toolbar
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
            .padding(.bottom, 6)
            .measuredForSessionIsland(.inboxControls)

            PanelResultList(
                rows: projection.orderedIdentifiers,
                cursor: $cursor,
                focus: $resultsFocused,
                allowsKeyboardFocus: keyboardActive,
                canOpen: !model.busy,
                label: tr("inbox_title"),
                open: { open($0, in: projection) },
                escape: onBack
            ) { focusedRow in
                LazyVStack(alignment: .leading, spacing: 6) {
                    sectionHeader(
                        title: tr(InboxFilter.pending.labelKey),
                        count: projection.pendingActions.count,
                        topPadding: 2,
                        identifier: "inbox-section-pending"
                    )
                    if projection.pendingActions.isEmpty {
                        sectionEmpty(tr(InboxFilter.pending.emptyKey), identifier: "inbox-empty-pending")
                    } else {
                        ForEach(projection.pendingActions, id: \.inboxRowKey) { action in
                            pendingActionRow(action, focused: focusedRow == action.inboxRowKey)
                                .id(action.inboxRowKey)
                        }
                    }

                    sectionHeader(
                        title: tr(InboxFilter.history.labelKey),
                        count: projection.historyNotices.count,
                        topPadding: 10,
                        identifier: "inbox-section-history"
                    )
                    if projection.historyNotices.isEmpty {
                        sectionEmpty(tr(InboxFilter.history.emptyKey), identifier: "inbox-empty-history")
                    } else {
                        ForEach(projection.historyNotices, id: \.id) { notice in
                            noticeRow(notice, focused: focusedRow == .notice(notice.id))
                                .id(InboxRowID.notice(notice.id))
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
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            markAllReadButton
        }
        .frame(minHeight: 28)
    }

    private func sectionHeader(title: String, count: Int, topPadding: CGFloat, identifier: String) -> some View {
        HStack(spacing: 5) {
            Text(title)
                .fontWeight(.semibold)
                .lineLimit(1)
            Spacer(minLength: 0)
            Text("\(count)")
                .monospacedDigit()
        }
        .font(.system(size: 12))
        .foregroundStyle(KitePalette.muted)
        .padding(.horizontal, 4)
        .padding(.top, topPadding)
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier(identifier)
    }

    private func sectionEmpty(_ text: String, identifier: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(KitePalette.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
            .accessibilityIdentifier(identifier)
    }

    private var markAllReadButton: some View {
        let enabled = model.unreadTotal > 0 || model.notifications.contains(where: { !$0.read })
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

    private func open(_ id: InboxRowID, in projection: InboxFilterProjection) {
        switch id {
        case .pending(let key, _):
            onOpenSession(key, nil)
        case .notice(let noticeID):
            if let notice = projection.historyNotices.first(where: { $0.id == noticeID }) {
                onOpenSession(WorkspaceSessionKey(hostId: notice.hostId, sessionId: notice.sessionId), notice.id)
            }
        }
    }

    private func formattedHostLabel(hostId: String, fallback: String) -> String {
        let recordHost = model.snapshot?.hosts.first(where: { $0.id == hostId })?.host
        return InboxFilterProjection.hostLabel(
            alias: model.hostAlias(for: hostId),
            host: recordHost,
            fallback: fallback
        )
    }

    private func pendingActionRow(_ action: InboxPendingActionInfo, focused: Bool) -> some View {
        Button {
            onOpenSession(WorkspaceSessionKey(hostId: action.hostId, sessionId: action.sessionId), nil)
        } label: {
            InboxCard(
                title: InboxFilterProjection.displayTitle(action.sessionTitle),
                provider: action.provider,
                host: formattedHostLabel(hostId: action.hostId, fallback: action.hostLabel),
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
                title: InboxFilterProjection.displayTitle(notice.title),
                provider: InboxFilterProjection.provider(for: notice, snapshot: model.snapshot) ?? "",
                host: formattedHostLabel(hostId: notice.hostId, fallback: notice.hostLabel),
                status: InboxFilterProjection.noticeStatus(notice.kind),
                symbol: noticeKindSymbol(notice.kind),
                tone: noticeTone(notice.kind),
                timestamp: notice.createdMs,
                emphasized: false,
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

private struct InboxCard<Details: View>: View {
    let title: String
    let provider: String
    let host: String
    let status: String
    let symbol: String
    let tone: KiteStatusTone
    let timestamp: Int64
    let emphasized: Bool
    var unread = false
    @ViewBuilder let details: Details

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if unread {
                Circle()
                    .fill(KitePalette.link)
                    .frame(width: 6, height: 6)
                    .padding(.top, 12)
                    .accessibilityHidden(true)
                    .accessibilityIdentifier("inbox-notice-unread-dot")
            }
            HarnessIcon(provider: provider, size: 30, decorative: false)
                .help(HarnessIcon.name(for: provider))
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 14, weight: emphasized ? .semibold : .medium))
                    .foregroundStyle(KitePalette.text)
                    .lineLimit(2)
                if !host.isEmpty {
                    PanelSessionMetadata(host: host)
                }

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
