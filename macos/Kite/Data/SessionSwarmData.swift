import Foundation
import Observation

enum SwarmProvider: String {
    case codex
    case antigravity
}

struct SwarmSessionContext {
    let provider: SwarmProvider
    let session: SessionInfo
    let connected: Bool

    init?(_ key: WorkspaceSessionKey, in snapshot: CoreSnapshot?) {
        guard let snapshot, snapshot.selectedHost == key.hostId, snapshot.selectedSession == key.sessionId,
              let host = snapshot.hostConnections.first(where: { $0.hostId == key.hostId }),
              let session = host.sessions.first(where: { $0.id == key.sessionId }),
              let provider = SwarmProvider(rawValue: session.provider) else { return nil }
        self.provider = provider
        self.session = session
        connected = snapshot.connection == .connected && host.connection == .connected
    }
}

struct CodexSwarmMember: Identifiable {
    let task: SubagentInfo
    let status: String

    var id: String { task.id }
    var title: String {
        let title = task.associatedTaskTitle
        return title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? String(id.prefix(8)) : title
    }
    var active: Bool { status == "working" || status == "starting" }
    var attention: Bool { ["blocked", "question", "failed", "error"].contains(status) }
    var completed: Bool { status == "done" || status == "completed" }
}

struct CodexSwarmPresentation {
    let members: [CodexSwarmMember]
    let failed: Bool
    let connected: Bool

    var activeCount: Int { members.count { $0.active } }
    var doneCount: Int { members.count { $0.completed } }
    var alerts: [CodexSwarmMember] { members.filter(\.attention) }

    init(tasks: [SubagentInfo], failed: Bool, connected: Bool) {
        self.failed = failed
        self.connected = connected
        members = Self.nativeThreads(in: tasks).map { task in
            let stale = failed && ["working", "starting", "blocked", "question"].contains(task.status)
            let status = connected && !stale ? task.status : "unknown"
            return CodexSwarmMember(task: task, status: status)
        }
    }

    static func nativeThreads(in tasks: [SubagentInfo]) -> [SubagentInfo] {
        // The Core also puts delegated Kite sessions in the associated task list.
        var ids = Set<String>()
        return tasks.filter { task in
            task.sessionId == nil && task.hostId == nil
                && !task.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && ids.insert(task.id).inserted
        }
    }
}

struct SwarmEntryPresentation: Equatable {
    let activeCount: Int
    let hasAlert: Bool
    let ready: Bool

    init?(context: SwarmSessionContext?, board: SwarmSnapshotInfo? = nil) {
        guard let context else { return nil }
        switch context.provider {
        case .codex:
            let swarm = CodexSwarmPresentation(tasks: context.session.subagents, failed: context.session.subagentsError,
                                               connected: context.connected)
            ready = !swarm.members.isEmpty && swarm.connected
            activeCount = swarm.activeCount
            hasAlert = swarm.failed || !swarm.alerts.isEmpty
        case .antigravity:
            let readyBoard = context.connected && board?.status == .ready ? board : nil
            ready = readyBoard != nil
            activeCount = readyBoard?.finished == false ? Int(readyBoard?.counts.active ?? 0) : 0
            hasAlert = readyBoard?.alerts.isEmpty == false
        }
    }

    var badge: String? {
        if activeCount > 99 { return "99+" }
        if activeCount > 0 { return String(activeCount) }
        return hasAlert ? "!" : nil
    }
}

struct SwarmMessageFilter: Equatable {
    var query = ""
    var member: String?
    var channel: String?

    var active: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || member != nil || channel != nil
    }

    func apply(to messages: [SwarmMessageInfo]) -> [SwarmMessageInfo] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return messages.filter { message in
            if let channel, message.channel != channel { return false }
            if let member, message.agent != member, !message.mentions.contains(member), !message.isBroadcast { return false }
            guard !search.isEmpty else { return true }
            let searchable = "\(message.agent) \(message.text) #\(message.seq) \(message.mentions.joined(separator: " "))"
            return searchable.localizedCaseInsensitiveContains(search)
        }
    }

    static func citations(in text: String, through head: UInt32) -> [UInt32] {
        guard head > 0 else { return [] }
        var seen = Set<UInt32>()
        var citations: [UInt32] = []
        for match in text.matches(of: #/(?:^|[\s(\[，。；：])#([0-9]{1,6})(?![A-Za-z0-9_])/#) {
            guard let sequence = UInt32(match.1), sequence > 0, sequence <= head,
                  seen.insert(sequence).inserted else { continue }
            citations.append(sequence)
            if citations.count == 8 { break }
        }
        return citations
    }
}

struct SwarmBoardState {
    private(set) var snapshot: SwarmSnapshotInfo?
    private(set) var etag: String?
    private(set) var refreshFailed = false
    private(set) var pageFailed = false

    var earlierOffset: UInt32? {
        guard let snapshot, snapshot.status == .ready, snapshot.messagesOffset > 0,
              !snapshot.messages.isEmpty else { return nil }
        return snapshot.messagesOffset
    }

    mutating func applyLatest(_ next: SwarmSnapshotInfo) {
        refreshFailed = false
        switch next.status {
        case .unchanged:
            guard snapshot != nil else {
                refreshFailed = true
                return
            }
            if !next.etag.isEmpty { etag = next.etag }
        case .ready:
            let previous = snapshot
            let sameBoard = previous?.status == .ready && previous?.swarmId == next.swarmId
            if sameBoard, let previous, previous.headSeq <= next.headSeq {
                snapshot = Self.prepending(previous, to: next) ?? next
            } else {
                snapshot = next
                pageFailed = false
            }
            etag = next.etag.isEmpty ? nil : next.etag
        case .empty:
            snapshot = next
            etag = next.etag.isEmpty ? nil : next.etag
            pageFailed = false
        case .unavailable:
            if snapshot?.status != .ready { snapshot = next }
            etag = nil
            refreshFailed = true
        }
    }

    mutating func applyEarlier(_ older: SwarmSnapshotInfo) {
        guard let current = snapshot, let merged = Self.prepending(older, to: current) else {
            pageFailed = true
            return
        }
        snapshot = merged
        pageFailed = false
    }

    mutating func fail(earlier: Bool) {
        if earlier { pageFailed = true } else { refreshFailed = true }
    }

    private static func prepending(_ older: SwarmSnapshotInfo, to fresh: SwarmSnapshotInfo) -> SwarmSnapshotInfo? {
        guard older.status == .ready, fresh.status == .ready, older.swarmId == fresh.swarmId,
              older.messagesOffset < fresh.messagesOffset, let first = fresh.messages.first?.seq else { return nil }

        // Offsets are positions in the board, while sequence numbers identify posts and may skip.
        let prefixCount = Int(fresh.messagesOffset - older.messagesOffset)
        guard prefixCount <= older.messages.count else { return nil }
        let prefix = older.messages.prefix(prefixCount)
        guard let last = prefix.last?.seq, last < first else { return nil }

        let overlapCount = min(older.messages.count - prefixCount, fresh.messages.count)
        let overlap = older.messages.dropFirst(prefixCount).prefix(overlapCount)
        guard overlap.map(\.seq).elementsEqual(fresh.messages.prefix(overlapCount).map(\.seq)) else { return nil }

        var merged = fresh
        merged.messages = Array(prefix) + fresh.messages
        merged.messagesOffset = older.messagesOffset
        return merged
    }
}

/// The displayed panel owns one stream of requests with, at most, one queued user action.
@MainActor @Observable
final class AntigravitySwarmLoader {
    enum Operation: Equatable { case poll, refresh, earlier }
    typealias Fetch = (WorkspaceSessionKey, String?, UInt32?) async throws -> SwarmSnapshotInfo
    typealias Subscribe = (WorkspaceSessionKey, Bool) throws -> SwarmFeed?

    private(set) var board = SwarmBoardState()
    private(set) var loading: Operation?
    private(set) var pending: Operation?

    private struct Access {
        let id = UUID()
        let session: WorkspaceSessionKey
        let canRead: () -> Bool
        let fetch: Fetch
    }

    private var lastSession: WorkspaceSessionKey?
    @ObservationIgnored private var access: Access?
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var subscription: Task<Void, Never>?
    @ObservationIgnored private var feed: SwarmFeed?
    private let interval: Duration
    private let collapsedInterval: Duration
    private var expanded = true

    init(interval: Duration = .milliseconds(2_500), collapsedInterval: Duration = .seconds(10)) {
        self.interval = interval
        self.collapsedInterval = collapsedInterval
    }

    func start(_ session: WorkspaceSessionKey, expanded: Bool = true,
               canRead: @escaping () -> Bool, subscribe: Subscribe? = nil, fetch: @escaping Fetch) {
        if access?.session == session {
            guard self.expanded != expanded else { return }
            if subscribe == nil {
                self.expanded = expanded
                if loading == nil {
                    if expanded { submit(.poll) } else { schedulePoll() }
                }
                return
            }
        }
        stop()
        if lastSession != session { board = SwarmBoardState() }
        lastSession = session
        self.expanded = expanded
        access = Access(session: session, canRead: canRead, fetch: fetch)
        if let subscribe, let feed = try? subscribe(session, expanded), let access {
            self.feed = feed
            subscription = Task { [weak self] in
                defer { feed.cancelSubscription() }
                while !Task.isCancelled, let snapshot = await feed.next() {
                    guard !Task.isCancelled, self?.access?.id == access.id else { return }
                    self?.board.applyLatest(snapshot)
                }
            }
        } else {
            submit(.poll)
        }
    }

    func board(for session: WorkspaceSessionKey) -> SwarmBoardState {
        lastSession == session ? board : SwarmBoardState()
    }

    func stop() {
        access = nil
        feed?.cancelSubscription()
        feed = nil
        request?.cancel()
        timer?.cancel()
        subscription?.cancel()
        request = nil
        timer = nil
        subscription = nil
        loading = nil
        pending = nil
    }

    func refresh() { submit(.refresh) }
    func loadEarlier() { submit(.earlier) }

    private func submit(_ operation: Operation) {
        guard let access, access.canRead() else {
            stop()
            return
        }
        if let loading {
            if loading == .poll, operation != .poll, pending == nil { pending = operation }
            return
        }
        let offset = operation == .earlier ? board.earlierOffset : nil
        guard operation != .earlier || offset != nil else { return }
        timer?.cancel()
        timer = nil
        loading = operation
        let tag = operation == .poll ? board.etag : nil
        request = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result: SwarmSnapshotInfo?
            do {
                result = try await access.fetch(access.session, tag, offset)
            } catch {
                result = nil
            }
            guard !Task.isCancelled else { return }
            self?.complete(result, operation: operation, access: access)
        }
    }

    private func complete(_ snapshot: SwarmSnapshotInfo?, operation: Operation, access: Access) {
        guard self.access?.id == access.id else { return }
        guard access.canRead() else {
            stop()
            return
        }
        if let snapshot {
            if operation == .earlier { board.applyEarlier(snapshot) } else { board.applyLatest(snapshot) }
        } else {
            board.fail(earlier: operation == .earlier)
        }
        request = nil
        loading = nil
        if let pending {
            self.pending = nil
            submit(pending)
            if loading != nil { return }
        }
        schedulePoll()
    }

    private func schedulePoll() {
        guard subscription == nil, let access else { return }
        timer?.cancel()
        let cadence = expanded ? interval : collapsedInterval
        let delay = board.refreshFailed ? max(cadence, .seconds(8)) : cadence
        timer = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, self?.access?.id == access.id else { return }
            self?.submit(.poll)
        }
    }
}
