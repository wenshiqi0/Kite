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
            state.unreadCount = UInt32(notices.filter { !$0.read }.count)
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
            state.unreadCount = UInt32(noticeList.filter { !$0.read }.count)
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
            state.unreadCount = 0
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
            state.unreadCount = UInt32(noticeList.filter { !$0.read }.count)
            state.notificationRevision &+= 1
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
        let last = core.change { $0.unreadCount = 5 }
        observer.stateChanged(snapshot: first)
        observer.stateChanged(snapshot: last)
        observer.stateChanged(snapshot: first)
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(revisions, [last.revision])
    }

    @MainActor
    func testStatusItemBadgeUpdatesAndRestoresTemplateIcon() throws {
        let model = ClientModel()
        let status = WorkspaceStatusItem(content: WorkspaceView(
            model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}
        ))
        defer { NSStatusBar.system.removeStatusItem(status.item) }
        let button = try XCTUnwrap(status.item.button)

        XCTAssertEqual(status.item.length, NSStatusItem.squareLength)
        XCTAssertEqual(button.imagePosition, .imageOnly)
        XCTAssertTrue(button.image?.isTemplate == true)
        XCTAssertEqual(button.image?.size, NSSize(width: 17, height: 17))

        status.updateBadge(pendingCount: 0, unreadCount: 4)
        XCTAssertEqual(status.item.length, NSStatusItem.variableLength)
        XCTAssertEqual(button.imagePosition, .imageLeading)
        XCTAssertTrue(button.attributedTitle.string.contains("4"))
        XCTAssertEqual(button.toolTip, String(format: tr("inbox_badge_unread"), 4))

        status.updateBadge(pendingCount: 2, unreadCount: 5)
        XCTAssertTrue(button.attributedTitle.string.contains("2"))
        XCTAssertEqual(button.toolTip, String(format: tr("inbox_badge_pending"), 2))

        status.updateBadge(pendingCount: 120, unreadCount: 120)
        XCTAssertTrue(button.attributedTitle.string.contains("99+"))

        status.updateBadge(pendingCount: 0, unreadCount: 0)
        XCTAssertEqual(status.item.length, NSStatusItem.squareLength)
        XCTAssertEqual(button.imagePosition, .imageOnly)
        XCTAssertEqual(button.title, "")
        XCTAssertEqual(button.toolTip, "Kite")
        XCTAssertTrue(button.image?.isTemplate == true)
        XCTAssertEqual(button.image?.size, NSSize(width: 17, height: 17))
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

    func testInboxFilterProjection() {
        XCTAssertEqual(InboxFilterProjection.defaultFilter(pendingActionCount: 1, unreadCount: 5), .pending)
        XCTAssertEqual(InboxFilterProjection.defaultFilter(pendingActionCount: 0, unreadCount: 2), .unread)
        XCTAssertEqual(InboxFilterProjection.defaultFilter(pendingActionCount: 0, unreadCount: 0), .all)

        let notices = [
            AgentNoticeInfo(id: "1", hostId: "h1", sessionId: "s1", title: "Approve", kind: .attention, createdMs: 4, read: false, alerted: false, hostLabel: "studio"),
            AgentNoticeInfo(id: "2", hostId: "h1", sessionId: "s2", title: "Ask", kind: .question, createdMs: 3, read: true, alerted: true, hostLabel: "studio"),
            AgentNoticeInfo(id: "3", hostId: "h2", sessionId: "s3", title: "Done", kind: .completed, createdMs: 2, read: false, alerted: false, hostLabel: "mini"),
            AgentNoticeInfo(id: "4", hostId: "h2", sessionId: "s4", title: "Err", kind: .failed, createdMs: 1, read: false, alerted: false, hostLabel: "mini")
        ]
        XCTAssertEqual(InboxFilterProjection.filteredNotices(notices, filter: .pending).map(\.id), ["1", "2", "4"])
        XCTAssertEqual(InboxFilterProjection.filteredNotices(notices, filter: .unread).map(\.id), ["1", "3", "4"])
        XCTAssertEqual(InboxFilterProjection.filteredNotices(notices, filter: .all).map(\.id), ["1", "2", "3", "4"])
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
            $0.unreadCount = 1
            $0.notificationRevision = 1
        }
        let notifier = MockSystemNotificationCenter()
        let model = ClientModel(core: core, systemNotifications: notifier)
        var badges: [(Int, Int)] = []
        var focusRequests = 0
        model.onBadgeChange = { badges.append(($0, $1)) }
        model.onRequestFocusWorkspace = { focusRequests += 1 }
        model.isWorkspaceSessionVisible = { _, _ in false }

        model.accept(try core.snapshot())
        try await Task.sleep(for: .milliseconds(80))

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
        XCTAssertEqual(badges.last?.0, 0)
        XCTAssertEqual(badges.last?.1, 0)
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
