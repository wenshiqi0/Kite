import AppKit
import SwiftUI
import XCTest
@testable import Kite

@MainActor
private final class MockSystemNotificationCenter: SystemNotificationDelivering {
    var onOpenTarget: (@MainActor (String, String, String?) -> Void)?
    var shouldSuppressPresentation: (@MainActor (String, String) -> Bool)?
    var authorizationRequests = 0
    var delivered: [SystemNotificationContent] = []
    var removedIDs: [[String]] = []
    var removedAllCount = 0
    var shouldDeliver = true

    func requestAuthorizationIfNeeded() { authorizationRequests += 1 }

    func deliver(_ content: SystemNotificationContent) async -> Bool {
        guard shouldDeliver else { return false }
        delivered.append(content)
        return true
    }

    func removeDelivered(ids: [String]) { removedIDs.append(ids) }
    func removeAllDelivered() { removedAllCount += 1 }
}

private final class InboxFixtureSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Inbox fixtures must not create identities")
    }
}

private final class InboxFixtureObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}

private final class InboxCoreFixture: KiteCore, @unchecked Sendable {
    enum Call: Equatable {
        case acknowledge(String, Bool, Bool)
        case markAllRead
        case markSessionRead(String, String)
        case setTakeover(String, Bool)
        case captureHandoff(String)
        case uploadAttachment(String, String, String, String)
        case promptAgent(String, String, String)
        case respondApproval(String, String, String, UInt32)
        case answerQuestion(String, String, String)
    }

    private let lock = NSLock()
    private var state: CoreSnapshot
    private var noticeList: [AgentNoticeInfo]
    private var handoffResponse: DesktopHandoffInfo
    private var recorded: [Call] = []
    private var uploadedBytes: [Data] = []
    private var holdOpenGate: (started: XCTestExpectation, armed: Bool, continuation: CheckedContinuation<Void, Never>?)?
    private var holdOpenReleased = false
    private var holdConnectGate: (started: XCTestExpectation, continuation: CheckedContinuation<Void, Never>?)?
    private var holdConnectReleased = false

    func holdNextOpen(started: XCTestExpectation) {
        lock.withLock {
            holdOpenReleased = false
            holdOpenGate = (started: started, armed: true, continuation: nil)
        }
    }

    func releaseHeldOpen() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            holdOpenReleased = true
            let c = holdOpenGate?.continuation
            holdOpenGate = nil
            return c
        }
        cont?.resume()
    }

    func holdNextConnect(started: XCTestExpectation) {
        lock.withLock {
            holdConnectReleased = false
            holdConnectGate = (started: started, continuation: nil)
        }
    }

    func releaseHeldConnect() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            holdConnectReleased = true
            let c = holdConnectGate?.continuation
            holdConnectGate = nil
            return c
        }
        cont?.resume()
    }

    init(
        notices: [AgentNoticeInfo] = [],
        handoff: DesktopHandoffInfo? = nil
    ) throws {
        let defaults = try KiteCore(secretStore: InboxFixtureSecrets(), observer: InboxFixtureObserver())
        var state = try defaults.snapshot()
        state.initialized = true
        state.selectedHost = "h1"
        state.connection = .connected
        state.selectedSession = "s1"
        state.selectedAgent = "agent-1"
        state.conversationContext = "h1/s1"
        state.hosts = [
            HostRecord(id: "h1", host: "studio.local", port: 22, username: "dev",
                       terminalPath: nil, streamHost: nil, sunshinePort: 47989),
            HostRecord(id: "h2", host: "mini.local", port: 22, username: "dev",
                       terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        ]
        state.sessions = [
            SessionInfo(id: "s1", provider: "codex", title: "Deploy staging", preview: "", cwd: "/work",
                        archived: false, updatedMs: 1_000, agentId: "agent-1", status: "working",
                        recorded: true, subagents: [], subagentsError: false)
        ]
        state.agents = [
            AgentInfo(id: "agent-1", name: nil, agent: "codex", title: nil, status: "working",
                      paneId: "pane-1", cwd: "/work", canPause: true, launchPending: false, managedReady: true)
        ]
        state.providers = [
            ProviderInfo(id: "codex", managedChat: true, models: true, attachments: true, skills: true,
                         usage: false, pause: true, terminal: true, release: true)
        ]
        state.agentPause = .running
        state.composer.ready = true
        state.desktop.status = .streaming
        state.desktop.width = 1920
        state.desktop.height = 1080
        state.desktop.takeover = true
        self.state = state
        self.noticeList = notices
        self.handoffResponse = handoff ?? DesktopHandoffInfo(
            hostId: "h1",
            available: true,
            reason: nil,
            backend: "x11",
            display: ":10",
            activeWindowTitle: "Chrome - Staging",
            width: 1920,
            height: 1080,
            screenshotPng: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
            screenshotSha256: String(repeating: "a", count: 64),
            capturedMs: 1_700_000_000_000
        )
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError("Inbox fixtures use the handle-less Core") }

    var calls: [Call] { lock.withLock { recorded } }
    var uploadedPayloads: [Data] { lock.withLock { uploadedBytes } }

    override func snapshot() throws -> CoreSnapshot { lock.withLock { state } }
    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        ConversationDeltaInfo(context: context, revision: revision, reset: false, edits: [])
    }

    override func notifications() -> [AgentNoticeInfo] { lock.withLock { noticeList } }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}

    @discardableResult
    func change(_ update: (inout CoreSnapshot) -> Void) -> CoreSnapshot {
        lock.withLock {
            update(&state)
            state.revision += 1
            return state
        }
    }

    func setNotices(_ notices: [AgentNoticeInfo]) {
        lock.withLock {
            noticeList = notices
            state.unreadTotal = UInt32(notices.filter { !$0.read }.count)
            state.notificationRevision &+= 1
            state.revision += 1
        }
    }

    override func acknowledgeNotification(id: String, read: Bool, alerted: Bool) async throws {
        lock.withLock {
            recorded.append(.acknowledge(id, read, alerted))
            if let index = noticeList.firstIndex(where: { $0.id == id }) {
                if read { noticeList[index].read = true }
                if alerted { noticeList[index].alerted = true }
            }
            state.unreadTotal = UInt32(noticeList.filter { !$0.read }.count)
            state.notificationRevision &+= 1
            state.revision += 1
        }
    }

    override func acknowledgeNotifications(readIds: [String], alertedIds: [String]) async throws {
        for id in readIds { try await acknowledgeNotification(id: id, read: true, alerted: true) }
        for id in alertedIds { try await acknowledgeNotification(id: id, read: false, alerted: true) }
    }

    override func markAllNotificationsRead() async throws {
        lock.withLock {
            recorded.append(.markAllRead)
            for index in noticeList.indices { noticeList[index].read = true }
            state.unreadTotal = 0
            state.notificationRevision &+= 1
            state.revision += 1
        }
    }

    override func markSessionNotificationsRead(hostId: String, sessionId: String) async throws {
        lock.withLock {
            recorded.append(.markSessionRead(hostId, sessionId))
            for index in noticeList.indices where noticeList[index].hostId == hostId && noticeList[index].sessionId == sessionId {
                noticeList[index].read = true
            }
            state.unreadTotal = UInt32(noticeList.filter { !$0.read }.count)
            state.notificationRevision &+= 1
            state.revision += 1
        }
    }

    override func connect(hostId: String) async throws {
        let startedExp: XCTestExpectation? = lock.withLock {
            guard !holdConnectReleased else { return nil }
            return holdConnectGate?.started
        }
        if let startedExp {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let shouldResumeNow: Bool = lock.withLock {
                    if holdConnectReleased {
                        holdConnectGate = nil
                        return true
                    }
                    holdConnectGate = (started: startedExp, continuation: cont)
                    return false
                }
                startedExp.fulfill()
                if shouldResumeNow { cont.resume() }
            }
        }
    }

    override func openWorkspaceSession(hostId: String, sessionId: String) async throws {
        let startedExp: XCTestExpectation? = lock.withLock {
            guard !holdOpenReleased, var gate = holdOpenGate, gate.armed else { return nil }
            gate.armed = false
            holdOpenGate = gate
            return gate.started
        }
        if let startedExp {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let shouldResumeNow: Bool = lock.withLock {
                    if holdOpenReleased {
                        holdOpenGate = nil
                        return true
                    }
                    holdOpenGate = (started: startedExp, armed: false, continuation: cont)
                    return false
                }
                startedExp.fulfill()
                if shouldResumeNow { cont.resume() }
            }
        }
        try lock.withLock {
            guard state.hosts.contains(where: { $0.id == hostId }),
                  state.sessions.contains(where: { $0.id == sessionId }) else {
                throw KiteError.InvalidState(details: "session not found")
            }
            state.selectedHost = hostId
            state.selectedSession = sessionId
            state.revision += 1
        }
    }

    override func setTakeover(hostId: String, enabled: Bool) async throws {
        lock.withLock {
            recorded.append(.setTakeover(hostId, enabled))
            state.desktop.takeover = enabled
            state.revision += 1
        }
    }

    override func captureDesktopHandoff(hostId: String) async throws -> DesktopHandoffInfo {
        lock.withLock {
            recorded.append(.captureHandoff(hostId))
            return handoffResponse
        }
    }

    override func uploadAttachment(hostId: String, agentId: String, localPath: String, name: String, mime: String, retryId: String?) async throws {
        let bytes = try Data(contentsOf: URL(fileURLWithPath: localPath))
        lock.withLock {
            recorded.append(.uploadAttachment(hostId, agentId, name, mime))
            uploadedBytes.append(bytes)
            let file = AttachmentInfo(id: "handoff-upload", name: name, mime: mime, size: UInt64(bytes.count), generatedImage: false)
            state.composer.uploads.append(UploadInfo(file: file, sent: UInt64(bytes.count), ready: true, failed: false, localPath: localPath))
            state.revision += 1
        }
    }

    override func promptAgent(hostId: String, agentId: String, text: String) async throws {
        lock.withLock { recorded.append(.promptAgent(hostId, agentId, text)) }
    }

    override func respondApproval(hostId: String, agentId: String, requestId: String, choice: UInt32) async throws {
        lock.withLock { recorded.append(.respondApproval(hostId, agentId, requestId, choice)) }
    }

    override func answerQuestion(hostId: String, agentId: String, requestId: String, answers: [QuestionAnswerInfo]) async throws {
        lock.withLock { recorded.append(.answerQuestion(hostId, agentId, requestId)) }
    }
}

final class InboxAndHandoffTests: XCTestCase {
    @MainActor
    func testSnapshotBurstDeliversOnlyNewestRevision() async throws {
        let core = try InboxCoreFixture()
        var revisions: [UInt64] = []
        let delivered = expectation(description: "delivered latest snapshot")
        let observer = StateObserver { snapshot in
            revisions.append(snapshot.revision)
            delivered.fulfill()
        }
        let first = try core.snapshot()
        let last = core.change { $0.unreadTotal = 5 }
        observer.stateChanged(snapshot: first)
        observer.stateChanged(snapshot: last)
        observer.stateChanged(snapshot: first)
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(revisions, [last.revision])
    }

    @MainActor
    func testIslandBadgeUsesCoreCountsAndClearsWhenInboxIsEmpty() throws {
        let core = try InboxCoreFixture()
        let model = ClientModel()

        func expectIslandBadge(_ count: Int, text: String, line: UInt = #line) {
            XCTAssertEqual(model.islandBadgeCount, count, line: line)
            XCTAssertEqual(SessionIslandController.badgeText(count: model.islandBadgeCount), text, line: line)
        }

        func expectInboxBadge(_ count: Int, text: String, line: UInt = #line) {
            XCTAssertEqual(model.inboxBadgeCount, count, line: line)
            XCTAssertEqual(SessionIslandController.badgeText(count: model.inboxBadgeCount), text, line: line)
        }

        func setPending(_ actions: [InboxPendingActionInfo]) {
            model.accept(core.change { snapshot in
                snapshot.pendingActions = actions
                snapshot.pendingActionCount = UInt32(actions.count)
            })
        }

        model.accept(try core.snapshot())
        expectIslandBadge(0, text: "")
        expectInboxBadge(0, text: "")

        // Unread notices update the collapsed island badge, while Inbox badge counts pending ONLY (§3.2).
        core.setNotices((1...4).map { i in
            AgentNoticeInfo(id: "notice-\(i)", hostId: i.isMultiple(of: 2) ? "h1" : "h2", sessionId: "s\(i)",
                            title: "Completed job \(i)", kind: .completed, createdMs: Int64(i), read: false, alerted: true)
        })
        model.accept(try core.snapshot())
        expectIslandBadge(4, text: "4")
        expectInboxBadge(0, text: "")

        let actions = (1...120).map { i in
            InboxPendingActionInfo(hostId: i.isMultiple(of: 2) ? "h1" : "h2", hostLabel: "", sessionId: "s\(i)",
                                   sessionTitle: "Job \(i)", provider: "codex", kind: .approval, summary: "Review",
                                   updatedMs: Int64(i))
        }
        setPending(Array(actions.prefix(2)))
        expectIslandBadge(2, text: "2")
        expectInboxBadge(2, text: "2")
        setPending(actions)
        expectIslandBadge(120, text: "99+")
        expectInboxBadge(120, text: "99+")

        setPending([])
        expectIslandBadge(4, text: "4")
        expectInboxBadge(0, text: "")
        core.setNotices([])
        model.accept(try core.snapshot())
        expectIslandBadge(0, text: "")
        expectInboxBadge(0, text: "")
    }

    func testNotificationDeliveryPlannerSuppressesFocusedAndCoalescesBursts() {
        let now: Int64 = 10_000_000
        let items = [
            // Focused session: must be marked read+alerted, never delivered.
            NotificationDeliveryItem(id: "focused-1", hostId: "h1", sessionId: "s1", createdMs: now - 1_000, read: false, alerted: false),
            // Unfocused session burst: only newest delivered, older marked alerted-only.
            NotificationDeliveryItem(id: "burst-new", hostId: "h2", sessionId: "s2", createdMs: now - 2_000, read: false, alerted: false),
            NotificationDeliveryItem(id: "burst-old", hostId: "h2", sessionId: "s2", createdMs: now - 5_000, read: false, alerted: false),
            // Stale notice (> 1 hour): marked alerted-only, never delivered.
            NotificationDeliveryItem(id: "stale", hostId: "h2", sessionId: "s3", createdMs: now - 4_000_000, read: false, alerted: false),
            // Already read but unalerted: marked alerted-only.
            NotificationDeliveryItem(id: "read-unalerted", hostId: "h2", sessionId: "s4", createdMs: now - 1_000, read: true, alerted: false)
        ]

        let plan = NotificationDeliveryPlanner.plan(
            items: items,
            nowMs: now,
            notificationsEnabled: true,
            isFocusedOnSession: { host, session in host == "h1" && session == "s1" }
        )
        XCTAssertEqual(plan.markReadAndAlerted, ["focused-1"])
        XCTAssertEqual(plan.deliverIDs, ["burst-new"])
        XCTAssertEqual(plan.markAlertedOnly, ["burst-old", "stale", "read-unalerted"])

        let disabledPlan = NotificationDeliveryPlanner.plan(
            items: items,
            nowMs: now,
            notificationsEnabled: false,
            isFocusedOnSession: { _, _ in false }
        )
        XCTAssertTrue(disabledPlan.deliverIDs.isEmpty)
    }

    func testInboxFiltersKeepExpiredActionsInNotificationHistory() {
        let notices = [
            AgentNoticeInfo(id: "3", hostId: "h2", sessionId: "s3", title: "Done", kind: .completed, createdMs: 2, read: false, alerted: false, hostLabel: "mini"),
            AgentNoticeInfo(id: "1", hostId: "h1", sessionId: "s1", title: "Approve", kind: .attention, createdMs: 4, read: false, alerted: false, hostLabel: "studio"),
            AgentNoticeInfo(id: "4", hostId: "h2", sessionId: "s4", title: "Err", kind: .failed, createdMs: 1, read: false, alerted: false, hostLabel: "mini"),
            AgentNoticeInfo(id: "2", hostId: "h1", sessionId: "s2", title: "Ask", kind: .question, createdMs: 3, read: true, alerted: true, hostLabel: "studio")
        ]
        let action = InboxPendingActionInfo(hostId: "h1", hostLabel: "studio", sessionId: "s1", sessionTitle: "Approve",
                                            provider: "codex", kind: .approval, summary: "Review request", updatedMs: 5)

        // Inbox has strictly two sections (Pending + History) and NO `.unread` filter (§3.2).
        XCTAssertEqual(InboxFilter.allCases, [.pending, .history])

        let active = InboxFilterProjection(pendingActions: [action], notices: notices)
        XCTAssertEqual(active.rows(for: .pending), .pending([action]))
        // History notices are sorted newest-first regardless of input order.
        XCTAssertEqual(active.historyNotices.map(\.id), ["1", "2", "3", "4"])
        XCTAssertEqual(active.rows(for: .history), .notices(active.historyNotices))
        XCTAssertEqual(InboxFilter.allCases.map { active.rows(for: $0).count }, [1, 4])

        let resolved = InboxFilterProjection(pendingActions: [], notices: notices)
        XCTAssertEqual(resolved.rows(for: .pending), .pending([]))
        XCTAssertEqual(InboxFilter.allCases.map { resolved.rows(for: $0).count }, [0, 4])
        XCTAssertEqual(InboxFilterProjection.noticeStatus(.question), tr("inbox_notice_question_history"))
        XCTAssertEqual(InboxFilterProjection.noticeStatus(.attention), tr("inbox_notice_attention_history"))

        // Inbox cards use the same compact host formatter as session rows: alias first, domain-stripped, never IP/host:port.
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "Studio Box", host: "wenshiqideMac-mini.local", fallback: "raw"), "Studio Box")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: nil, host: "wenshiqideMac-mini.local", fallback: ""), "wenshiqideMac-mini")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: nil, host: nil, fallback: "build-01.corp.internal"), "build-01")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: nil, host: "192.168.1.42", fallback: "192.168.1.42"), "")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: nil, host: nil, fallback: "[2001:db8::1]:22"), "")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "Mini", host: "192.168.1.42", fallback: ""), "Mini")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "Lab 192.168.1.42", host: "wenshiqideMac-mini.local", fallback: ""), "wenshiqideMac-mini")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "Lab 192.168.1.42:2222", host: "192.168.1.42", fallback: ""), "")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "myhost:2222", host: "192.168.1.42", fallback: ""), "")
        // B-5: Full-width / CJK punctuation, full-width ASCII, and prefix/colon boundaries on BOTH alias and fallback.
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "A （10.0.0.1）", host: "studio.local", fallback: ""), "studio")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "主机：192.168.1.2", host: "studio.local", fallback: ""), "studio")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "节点（[fe80::1]）", host: "10.0.0.1", fallback: ""), "")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "foo（user@10.0.0.1）", host: "studio.local", fallback: ""), "studio")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "A（１０．０．０．１）", host: "studio.local", fallback: ""), "studio")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "A（10．0．0．1）", host: "studio.local", fallback: ""), "studio")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "服务器（IP：10.0.0.1:22）", host: "studio.local", fallback: ""), "studio")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "服务器（IP：studio.local:22）", host: "10.0.0.1", fallback: ""), "")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "节点（fe80::abcd-备用）", host: "studio.local", fallback: ""), "studio")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "节点（2001:db8::abcd-prod）", host: "10.0.0.1", fallback: ""), "")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "2001:0db8:0000:0000:0000:ff00:0042:8329-prod", host: "studio.local", fallback: ""), "studio")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "node（studio：22）", host: "10.0.0.1", fallback: ""), "")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: nil, host: nil, fallback: "服务器（IP：10.0.0.1:22）"), "")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: nil, host: nil, fallback: "节点（fe80::abcd-备用）"), "")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: nil, host: nil, fallback: "A（10．0．0．1）"), "")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: nil, host: nil, fallback: "研发主机（深圳）"), "研发主机（深圳）")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "研发主机（深圳）", host: "10.0.0.1", fallback: ""), "研发主机（深圳）")
        XCTAssertEqual(InboxFilterProjection.hostLabel(alias: "主机：北京", host: "10.0.0.1", fallback: ""), "主机：北京")
    }

    func testEmptyInboxHasZeroRowsInEveryFilter() {
        let empty = InboxFilterProjection(pendingActions: [], notices: [])
        for filter in InboxFilter.allCases {
            XCTAssertEqual(empty.rows(for: filter).count, 0)
        }
    }

    func testInboxResolvesNotificationHarnessByHostAndSession() throws {
        let core = try InboxCoreFixture()
        var snapshot = try core.snapshot()
        var remoteSession = try XCTUnwrap(snapshot.sessions.first)
        remoteSession.provider = "claude"
        snapshot.hostConnections = [
            HostConnectionInfo(hostId: "h2", connection: .connected, terminalBackend: .none, resources: nil,
                               sessions: [remoteSession], selectedSession: nil, providers: [], sessionSort: snapshot.sessionSort)
        ]
        var notice = AgentNoticeInfo(id: "notice", hostId: "h2", sessionId: "s1", title: "Done",
                                    kind: .completed, createdMs: 1, read: true, alerted: true)
        XCTAssertEqual(InboxFilterProjection.provider(for: notice, snapshot: snapshot), "claude")
        notice.hostId = "h1"
        XCTAssertEqual(InboxFilterProjection.provider(for: notice, snapshot: snapshot), "codex")
        notice.hostId = "other-host"
        XCTAssertNil(InboxFilterProjection.provider(for: notice, snapshot: snapshot))
        notice.hostId = "h2"
        notice.sessionId = "missing-session"
        XCTAssertNil(InboxFilterProjection.provider(for: notice, snapshot: snapshot))
    }

    @MainActor
    func testCompactInboxRendersPendingAndHistoryWithoutReadingNotices() async throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let notices = [
            AgentNoticeInfo(id: "complete", hostId: "h1", sessionId: "s1", title: "Deploy staging completed",
                            kind: .completed, createdMs: now - 90_000, read: false, alerted: true),
            AgentNoticeInfo(id: "old-question", hostId: "h1", sessionId: "s1", title: "Staging configuration review",
                            kind: .question, createdMs: now - 47_000_000, read: true, alerted: true,
                            question: "Which environment should this deployment target?")
        ] + (2..<200).map { index in
            AgentNoticeInfo(id: "archived-\(index)", hostId: "h2", sessionId: "s2", title: "Completed job \(index)",
                            kind: .completed, createdMs: now - 48_000_000 - Int64(index), read: true, alerted: true)
        }
        let core = try InboxCoreFixture()
        core.setNotices(notices)
        let notifier = MockSystemNotificationCenter()
        let model = ClientModel(core: core, systemNotifications: notifier)
        model.isWorkspaceSessionVisible = { _, _ in false }
        model.accept(try core.snapshot())

        let size = NSSize(width: 224, height: 320)
        func page() -> some View {
            let onOpen: (WorkspaceSessionKey, String?) -> Void = { _, _ in
                XCTFail("Rendering the Inbox opened a session")
            }
            return InboxView(model: model, onOpenSession: onOpen)
                .frame(width: size.width, height: size.height)
                .background(SessionIslandStyle.background)
                .preferredColorScheme(.dark)
        }

        let view = NSHostingView(rootView: page())
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }

        for _ in 0..<25 {
            if model.notifications == notices { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.notifications, notices)
        func renderedPage() throws -> Data {
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(view.bounds.size, size)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }

        try await Task.sleep(for: .milliseconds(50))
        let historyOnlyPng = try renderedPage()
        let historyAttachment = XCTAttachment(data: historyOnlyPng, uniformTypeIdentifier: "public.png")
        historyAttachment.name = "compact-inbox-history"
        historyAttachment.lifetime = .keepAlways
        add(historyAttachment)

        XCTAssertEqual(model.pendingActionCount, 0)
        XCTAssertEqual(model.inboxBadgeCount, 0)
        XCTAssertEqual(model.unreadTotal, 1)
        XCTAssertEqual(core.notifications(), notices)
        XCTAssertTrue(core.calls.isEmpty)
        XCTAssertEqual(notifier.removedAllCount, 0)

        let projection = InboxFilterProjection(pendingActions: model.pendingActions, notices: model.notifications)
        XCTAssertEqual(InboxFilter.allCases.map { projection.rows(for: $0).count }, [0, 200])

        core.change {
            let pending = InboxPendingActionInfo(
                hostId: "h1", hostLabel: "studio.local", sessionId: "s-pending", sessionTitle: "Pending approval",
                provider: "codex", kind: .approval, summary: "Approve command", updatedMs: now
            )
            $0.pendingActions = [pending]
            $0.pendingActionCount = 1
        }
        model.accept(try core.snapshot())
        view.rootView = page()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.pendingActionCount, 1)
        XCTAssertEqual(model.inboxBadgeCount, 1)
        let bothPng = try renderedPage()
        let bothAttachment = XCTAttachment(data: bothPng, uniformTypeIdentifier: "public.png")
        bothAttachment.name = "compact-inbox-pending-and-history"
        bothAttachment.lifetime = .keepAlways
        add(bothAttachment)

        core.change {
            $0.pendingActions = []
            $0.pendingActionCount = 0
        }
        var readNotices = notices
        readNotices[0].read = true
        core.setNotices(readNotices)
        model.accept(try core.snapshot())
        view.rootView = page()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.unreadTotal, 0)
        XCTAssertEqual(model.inboxBadgeCount, 0)
        XCTAssertTrue(core.calls.isEmpty)
    }

    @MainActor
    func testSystemNotificationClickOnlyNavigatesAndMarkAllReadClearsBadge() async throws {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let notice = AgentNoticeInfo(
            id: "h2/" + String(repeating: "b", count: 64),
            hostId: "h2",
            sessionId: "s2",
            title: "Build finished",
            kind: .attention,
            createdMs: nowMs - 1_000,
            read: false,
            alerted: false,
            hostLabel: "mini.local"
        )
        let core = try InboxCoreFixture(notices: [notice])
        core.change {
            $0.unreadTotal = 1
            $0.notificationRevision = 1
        }
        let notifier = MockSystemNotificationCenter()
        let model = ClientModel(core: core, systemNotifications: notifier)
        var focusRequests = 0
        model.onRequestFocusWorkspace = { focusRequests += 1 }
        model.isWorkspaceSessionVisible = { _, _ in false }

        model.accept(try core.snapshot())
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(model.unreadTotal, 1)
        XCTAssertEqual(model.islandBadgeCount, 1)
        XCTAssertEqual(model.inboxBadgeCount, 0, "Inbox badge counts pending actions only (§3.2)")
        XCTAssertEqual(notifier.delivered.count, 1)
        XCTAssertEqual(notifier.delivered[0].hostId, "h2")
        XCTAssertEqual(notifier.delivered[0].sessionId, "s2")
        XCTAssertEqual(notifier.delivered[0].body, tr("notice_attention"))
        XCTAssertTrue(core.calls.contains(.acknowledge(notice.id, false, true)))

        // Clicking the OS notification must ONLY navigate to (host_id, session_id).
        notifier.onOpenTarget?("h2", "s2", notice.id)
        XCTAssertEqual(model.navigationRequest?.session, WorkspaceSessionKey(hostId: "h2", sessionId: "s2"))
        XCTAssertEqual(focusRequests, 1)
        XCTAssertFalse(core.calls.contains { call in
            switch call {
            case .promptAgent, .respondApproval, .answerQuestion: true
            default: false
            }
        })

        model.markAllNotificationsRead()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(core.calls.contains(.markAllRead))
        XCTAssertEqual(notifier.removedAllCount, 1)
        XCTAssertEqual(model.pendingActionCount, 0)
        XCTAssertEqual(model.unreadTotal, 0)
        XCTAssertEqual(model.islandBadgeCount, 0)
        XCTAssertEqual(model.inboxBadgeCount, 0)
    }

    @MainActor
    func testOrphanNoticeOpenMarksReadBeforeOpenAndShowsToastAndEmptyTitleRendersUntitled() async throws {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let orphanNotice = AgentNoticeInfo(
            id: "orphan-notice-1",
            hostId: "removed-host",
            sessionId: "deleted-session",
            title: "",
            kind: .completed,
            createdMs: nowMs - 1_000,
            read: false,
            alerted: true,
            hostLabel: "gone.local"
        )
        let core = try InboxCoreFixture(notices: [orphanNotice])
        core.change {
            $0.unreadTotal = 1
            $0.notificationRevision = 1
            $0.pendingActions = [
                InboxPendingActionInfo(
                    hostId: "h1", hostLabel: "studio", sessionId: "s1",
                    sessionTitle: "", provider: "codex", kind: .approval,
                    summary: "Check", updatedMs: nowMs
                )
            ]
            $0.pendingActionCount = 1
        }
        let model = ClientModel(core: core, systemNotifications: MockSystemNotificationCenter())
        model.isWorkspaceSessionVisible = { _, _ in false }
        model.accept(try core.snapshot())
        for _ in 0..<20 {
            if !model.notifications.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        // Empty sessionTitle and empty notice.title render "未命名会话" (never hex ID).
        XCTAssertEqual(InboxFilterProjection.displayTitle(""), "未命名会话")
        XCTAssertEqual(InboxFilterProjection.displayTitle("   \n "), "未命名会话")
        XCTAssertEqual(InboxFilterProjection.displayTitle("Deploy staging"), "Deploy staging")
        let inboxHost = NSHostingView(rootView: InboxView(model: model, onOpenSession: { _, _ in })
            .frame(width: 320, height: 420)
            .preferredColorScheme(.dark))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 420),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = inboxHost
        window.orderBack(nil)
        defer { window.contentView = nil }
        inboxHost.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertGreaterThan(inboxHost.fittingSize.height, 80)

        // Opening an orphan session via WorkspaceView navigationRequest clears unread BEFORE open and shows toast!
        let wsHost = NSHostingView(rootView: WorkspaceView(
            model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}
        ).frame(width: 444, height: 560).preferredColorScheme(.dark))
        let wsWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 444, height: 560),
                                styleMask: [.borderless], backing: .buffered, defer: false)
        wsWindow.contentView = wsHost
        defer { wsWindow.contentView = nil }
        wsHost.layoutSubtreeIfNeeded()

        model.requestNavigation(hostId: "removed-host", sessionId: "deleted-session", noticeId: orphanNotice.id)
        for _ in 0..<30 {
            wsHost.layoutSubtreeIfNeeded()
            if model.workspaceToast == tr("session_missing_marked_read")
                && model.unreadTotal == 0
                && core.calls.contains(.markSessionRead("removed-host", "deleted-session"))
                && core.calls.contains(.acknowledge(orphanNotice.id, true, true)) {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(core.calls.contains(.markSessionRead("removed-host", "deleted-session")))
        XCTAssertTrue(core.calls.contains(.acknowledge(orphanNotice.id, true, true)))
        XCTAssertEqual(model.workspaceToast, "会话已不存在，已标为已读")
        XCTAssertEqual(model.unreadTotal, 0)

        // Queued navigationRequest while model.busy == true (exclusive connect) is NOT dropped and drains once busy clears!
        core.change {
            $0.unreadTotal = 2
            $0.sessions.append(SessionInfo(
                id: "s2", provider: "codex", title: "Queued Target", preview: "", cwd: "/tmp",
                archived: false, updatedMs: nowMs, agentId: "a2", status: "idle",
                recorded: true, subagents: [], subagentsError: false, unreadCount: 2
            ))
        }
        model.accept(try core.snapshot())
        let busyGate = XCTestExpectation(description: "connect holds model.busy")
        core.holdNextConnect(started: busyGate)
        model.connect("h1")
        await fulfillment(of: [busyGate], timeout: 2)
        XCTAssertTrue(model.busy)

        model.requestNavigation(hostId: "h1", sessionId: "s2")
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertNotNil(model.navigationRequest, "navigationRequest must stay queued while model.busy == true")

        core.releaseHeldConnect()
        for _ in 0..<30 {
            wsHost.layoutSubtreeIfNeeded()
            if !model.busy && model.navigationRequest == nil && model.snapshot?.selectedSession == "s2" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNil(model.navigationRequest)
        XCTAssertEqual(model.snapshot?.selectedSession, "s2", "Queued navigationRequest must drain once busy clears")

        // Opening a session must NOT hold model.busy; a newer navigationRequest preempts it via latest-wins!
        let openGate = XCTestExpectation(description: "slow open does not hold model.busy")
        core.holdNextOpen(started: openGate)
        defer { core.releaseHeldOpen() }
        let firstOpen = Task { await model.openSessionWithOutcome(WorkspaceSessionKey(hostId: "h1", sessionId: "s1")) }
        await fulfillment(of: [openGate], timeout: 2)
        XCTAssertFalse(model.busy, "openSessionWithOutcome must not lock global model.busy")

        // While s1 is still blocked inside Core, s2 preempts it immediately via latest-wins!
        model.requestNavigation(hostId: "h1", sessionId: "s2")
        for _ in 0..<30 {
            wsHost.layoutSubtreeIfNeeded()
            if model.navigationRequest == nil && model.snapshot?.selectedSession == "s2" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let firstOutcome = await firstOpen.value
        XCTAssertEqual(firstOutcome, .superseded)
        XCTAssertNil(model.navigationRequest)
        XCTAssertEqual(model.snapshot?.selectedSession, "s2")
    }

    @MainActor
    func testDesktopHandoffExitsTakeoverAttachesScreenshotAndDraftWithoutAutoSending() async throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        let handoff = DesktopHandoffInfo(
            hostId: "h1",
            available: true,
            reason: nil,
            backend: "x11",
            display: ":10",
            activeWindowTitle: "Chrome - Staging",
            width: 1920,
            height: 1080,
            screenshotPng: png,
            screenshotSha256: String(repeating: "c", count: 64),
            capturedMs: 1_700_000_000_000
        )
        let core = try InboxCoreFixture(handoff: handoff)
        let notifier = MockSystemNotificationCenter()
        let model = ClientModel(core: core, systemNotifications: notifier)
        var focusCount = 0
        model.onRequestFocusWorkspace = { focusCount += 1 }
        model.accept(try core.snapshot())
        model.gainedFocus()
        model.takeover(true)
        await Task.yield()
        model.draft = "请帮我看下这个报错"

        let ok = await model.handoffDesktopToChat()
        XCTAssertTrue(ok)
        XCTAssertFalse(model.desktopOperating)
        XCTAssertEqual(focusCount, 1)
        XCTAssertEqual(model.showActiveConversationTrigger, 1)
        XCTAssertTrue(core.calls.contains(.setTakeover("h1", false)))
        XCTAssertTrue(core.calls.contains(.captureHandoff("h1")))
        XCTAssertEqual(core.uploadedPayloads, [png])
        XCTAssertTrue(model.draft.hasPrefix("请帮我看下这个报错\n\n"))
        XCTAssertTrue(model.draft.contains("Chrome - Staging"))
        XCTAssertTrue(model.draft.contains("1920×1080"))
        XCTAssertTrue(model.draft.contains(tr("desktop_handoff_draft_screenshot_attached")))
        // Iron law: Desktop Handoff MUST NEVER auto-send chat messages.
        XCTAssertFalse(core.calls.contains {
            if case .promptAgent = $0 { return true }
            return false
        })
    }

    @MainActor
    func testDesktopHandoffUnavailableDegradesGracefullyWithoutAutoSending() async throws {
        let handoff = DesktopHandoffInfo(
            hostId: "h1",
            available: false,
            reason: "agent_desktop_actions_unavailable_on_macos",
            backend: "macos",
            display: nil,
            activeWindowTitle: nil,
            width: 0,
            height: 0,
            screenshotPng: nil,
            screenshotSha256: nil,
            capturedMs: 1_700_000_000_000
        )
        let core = try InboxCoreFixture(handoff: handoff)
        let model = ClientModel(core: core, systemNotifications: MockSystemNotificationCenter())
        model.accept(try core.snapshot())
        model.draft = "Keep existing draft"

        let ok = await model.handoffDesktopToChat()
        XCTAssertTrue(ok)
        XCTAssertEqual(model.draft, "Keep existing draft")
        XCTAssertEqual(model.handoffNotice, tr("desktop_handoff_unavailable"))
        XCTAssertTrue(core.uploadedPayloads.isEmpty)
        XCTAssertFalse(core.calls.contains {
            if case .promptAgent = $0 { return true }
            return false
        })
    }

    @MainActor
    func testReconnectAutoResumeKeepsDesktopWatchOnly() async throws {
        let core = try InboxCoreFixture()
        let model = ClientModel(core: core, systemNotifications: MockSystemNotificationCenter())
        model.accept(try core.snapshot())
        model.gainedFocus()
        model.takeover(true)
        XCTAssertTrue(model.desktopOperating)

        // Simulate transient SSH drop.
        model.accept(core.change {
            $0.connection = .reconnecting
            $0.desktop.status = .idle
            $0.desktop.takeover = false
        })
        XCTAssertFalse(model.desktopOperating)
        XCTAssertFalse(model.media.input.enabled)

        // Simulate Core auto-resuming watch-only stream upon reconnect.
        model.accept(core.change {
            $0.connection = .connected
            $0.desktop.status = .streaming
            $0.desktop.takeover = false
        })
        XCTAssertFalse(model.desktopOperating, "Auto-resumed desktop stream on reconnect must remain watch-only")
        XCTAssertFalse(model.media.input.enabled)
    }
}
