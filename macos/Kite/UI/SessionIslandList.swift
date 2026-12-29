import Foundation

enum SessionIslandFilter: String, CaseIterable {
    case all
    case running
    case pending
}

struct SessionIslandSession: Identifiable {
    enum Activity: Equatable {
        case running, pending, other
    }

    let host: HostRecord
    let session: SessionInfo
    let connection: ConnectionStatus
    let activity: Activity
    let pendingKind: InboxPendingActionKind?
    let hasUnread: Bool
    let responding: Bool
    var id: WorkspaceSessionKey { WorkspaceSessionKey(hostId: host.id, sessionId: session.id) }

    init(
        host: HostRecord,
        session: SessionInfo,
        connection: ConnectionStatus,
        activity: Activity,
        pendingKind: InboxPendingActionKind? = nil,
        hasUnread: Bool = false,
        responding: Bool = false
    ) {
        self.host = host
        self.session = session
        self.connection = connection
        self.activity = activity
        self.pendingKind = pendingKind
        self.hasUnread = hasUnread
        self.responding = responding
    }

    var visualStatus: SessionVisualStatus {
        SessionVisualStatus.resolve(
            status: session.status,
            connection: connection,
            pendingKind: activity == .pending ? pendingKind : nil,
            archived: session.archived,
            responding: responding
        )
    }
}

struct SessionIslandList {
    let query: String
    let providers: [String]
    let selected: WorkspaceSessionKey?
    private let sessions: [SessionIslandSession]
    private let pending: [SessionIslandSession]
    private let running: [SessionIslandSession]

    var runningCount: Int { running.count }

    init(
        snapshot: CoreSnapshot?,
        archived: Bool,
        provider: String?,
        search: String,
        unreadSessionKeys: Set<WorkspaceSessionKey> = [],
        providerName: (String) -> String,
        hostMatches: (HostRecord, String) -> Bool
    ) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        self.query = query
        let workspaces = snapshot?.hostConnections ?? []
        let hosts = Dictionary(uniqueKeysWithValues: (snapshot?.hosts ?? []).map { ($0.id, $0) })
        if let host = snapshot?.selectedHost, let session = snapshot?.selectedSession {
            selected = WorkspaceSessionKey(hostId: host, sessionId: session)
        } else {
            selected = nil
        }
        let selected = self.selected
        var providers = Set<String>()
        var available: [WorkspaceSessionKey: SessionIslandSession] = [:]
        var pendingKinds: [WorkspaceSessionKey: InboxPendingActionKind] = [:]
        for action in snapshot?.pendingActions ?? [] {
            let key = WorkspaceSessionKey(hostId: action.hostId, sessionId: action.sessionId)
            // Keep approval priority if a session has both pending approval and pending question.
            if pendingKinds[key] == nil || action.kind == .approval {
                pendingKinds[key] = action.kind
            }
        }
        if let selected {
            if snapshot?.approval != nil {
                pendingKinds[selected] = .approval
            } else if pendingKinds[selected] == nil && snapshot?.question != nil {
                pendingKinds[selected] = .question
            }
        }
        for workspace in workspaces {
            providers.formUnion(workspace.providers.map(\.id))
            guard let host = hosts[workspace.hostId] else { continue }
            for session in workspace.sessions {
                providers.insert(session.provider)
                guard session.archived == archived, provider == nil || session.provider == provider else { continue }
                let key = WorkspaceSessionKey(hostId: host.id, sessionId: session.id)
                guard !session.delegatedChild || !query.isEmpty || key == selected else { continue }
                guard Self.matches(query, session: session, host: host, hosts: hosts, providerName: providerName, hostMatches: hostMatches) else { continue }
                let rawPendingKind = pendingKinds[key]
                let responding = SessionStatusResolver.isResponding(
                    hostId: host.id,
                    sessionId: session.id,
                    session: session,
                    connection: workspace.connection,
                    in: snapshot
                )
                let resolvedStatus = SessionVisualStatus.resolve(
                    status: session.status,
                    connection: workspace.connection,
                    pendingKind: rawPendingKind,
                    archived: session.archived,
                    responding: responding
                )
                let pendingKind: InboxPendingActionKind?
                let activity: SessionIslandSession.Activity
                if workspace.connection != .connected || session.archived || session.delegatedChild {
                    activity = .other
                    pendingKind = nil
                } else {
                    switch resolvedStatus {
                    case .approval:
                        activity = .pending
                        pendingKind = .approval
                    case .question:
                        activity = .pending
                        pendingKind = .question
                    case .running:
                        activity = .running
                        pendingKind = nil
                    case .paused, .failed, .offline, .none:
                        activity = .other
                        pendingKind = nil
                    }
                }
                available[key] = SessionIslandSession(
                    host: host,
                    session: session,
                    connection: workspace.connection,
                    activity: activity,
                    pendingKind: pendingKind,
                    hasUnread: unreadSessionKeys.contains(key),
                    responding: responding
                )
            }
        }
        self.providers = providers.filter { !$0.isEmpty }.sorted()
        let sessions = (snapshot?.workspaceSessionOrder ?? []).compactMap { available[$0] }
        self.sessions = sessions
        pending = sessions.filter { $0.activity == .pending }
        running = sessions.filter { $0.activity == .running }
    }

    func count(for filter: SessionIslandFilter) -> Int {
        switch filter {
        case .all: sessions.count
        case .running: running.count
        case .pending: pending.count
        }
    }

    func rows(for filter: SessionIslandFilter) -> [SessionIslandSession] {
        switch filter {
        case .all: sessions
        case .running: running
        case .pending: pending
        }
    }

    func nextRunning(after current: WorkspaceSessionKey?) -> WorkspaceSessionKey? {
        guard let first = running.first else { return nil }
        guard let current, let index = running.firstIndex(where: { $0.id == current }) else { return first.id }
        return running[(index + 1) % running.count].id
    }

    private static func matches(
        _ query: String,
        session: SessionInfo,
        host: HostRecord,
        hosts: [String: HostRecord],
        providerName: (String) -> String,
        hostMatches: (HostRecord, String) -> Bool
    ) -> Bool {
        if query.isEmpty || hostMatches(host, query) { return true }
        let fields = [
            session.title, session.preview, session.provider, providerName(session.provider),
            session.gitWorkspace?.repoName ?? "", session.gitWorkspace?.branch ?? "",
            session.handoffOrigin?.fromTitle ?? "", session.handoffOrigin?.fromMachine ?? ""
        ]
        return fields.contains { $0.localizedCaseInsensitiveContains(query) }
            || session.subagents.contains { task in
                if let id = task.hostId, let host = hosts[id], hostMatches(host, query) { return true }
                let fields = [
                    task.name, task.task, task.machine ?? "", task.provider ?? "",
                    task.provider.map(providerName) ?? "", task.role ?? "", task.label ?? ""
                ]
                return fields.contains { $0.localizedCaseInsensitiveContains(query) }
            }
    }
}
