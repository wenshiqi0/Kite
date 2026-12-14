import Foundation

enum SessionIslandFilter: String {
    case recent
    case all
    case running
    case pending
    case allSessions
}

struct SessionIslandSession: Identifiable {
    enum Activity: Equatable {
        case running, pending, other
    }

    let host: HostRecord
    let session: SessionInfo
    let connection: ConnectionStatus
    let activity: Activity
    var id: WorkspaceSessionKey { WorkspaceSessionKey(hostId: host.id, sessionId: session.id) }
}

struct SessionIslandList {
    let query: String
    let providers: [String]
    let selected: WorkspaceSessionKey?
    private let sessions: [SessionIslandSession]
    private let alerts: [SessionIslandSession]
    private let pending: [SessionIslandSession]
    private let running: [SessionIslandSession]

    var runningCount: Int { running.count }

    init(
        snapshot: CoreSnapshot?,
        archived: Bool,
        provider: String?,
        search: String,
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
        let pendingKeys = Set((snapshot?.pendingActions ?? []).map {
            WorkspaceSessionKey(hostId: $0.hostId, sessionId: $0.sessionId)
        })
        for workspace in workspaces {
            providers.formUnion(workspace.providers.map(\.id))
            guard let host = hosts[workspace.hostId] else { continue }
            for session in workspace.sessions {
                providers.insert(session.provider)
                guard session.archived == archived, provider == nil || session.provider == provider else { continue }
                let key = WorkspaceSessionKey(hostId: host.id, sessionId: session.id)
                guard !session.delegatedChild || !query.isEmpty || key == selected else { continue }
                guard Self.matches(query, session: session, host: host, hosts: hosts, providerName: providerName, hostMatches: hostMatches) else { continue }
                let activity: SessionIslandSession.Activity
                if workspace.connection != .connected || session.archived || session.delegatedChild {
                    activity = .other
                } else if pendingKeys.contains(key) {
                    activity = .pending
                } else if session.status == "working" || session.status == "starting" {
                    activity = .running
                } else {
                    activity = .other
                }
                available[key] = SessionIslandSession(host: host, session: session, connection: workspace.connection, activity: activity)
            }
        }
        self.providers = providers.filter { !$0.isEmpty }.sorted()
        let sessions = (snapshot?.workspaceSessionOrder ?? []).compactMap { available[$0] }
        self.sessions = sessions
        alerts = sessions.filter { $0.activity != .other }
        pending = alerts.filter { $0.activity == .pending }
        running = alerts.filter { $0.activity == .running }
    }

    func count(for filter: SessionIslandFilter) -> Int {
        switch filter {
        case .all: alerts.count
        case .running: running.count
        case .pending: pending.count
        case .recent, .allSessions: sessions.count
        }
    }

    func rows(for filter: SessionIslandFilter) -> [SessionIslandSession] {
        switch filter {
        case .all: alerts
        case .running: running
        case .pending: pending
        case .recent: sessions.sorted { $0.session.updatedMs > $1.session.updatedMs }
        case .allSessions: sessions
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
