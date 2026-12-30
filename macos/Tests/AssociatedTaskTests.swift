import SwiftUI
import XCTest
@testable import Kite

final class AssociatedTaskTests: XCTestCase {
    func testNativeTitleUsesTaskPathLeafAndKeepsExecutorSecondary() {
        var child = SubagentInfo(id: "child", parentId: "parent", name: "Franklin", task: "/root/channel_oat_lanes",
                                 status: "working", updatedMs: 0)
        XCTAssertEqual(child.associatedTaskTitle, "channel_oat_lanes")
        XCTAssertEqual(child.associatedTaskExecutor, "Franklin")
        XCTAssertEqual(child.associatedTaskSource(machine: nil), "")

        child.task = "/root/"
        XCTAssertEqual(child.associatedTaskTitle, "Franklin")
        XCTAssertNil(child.associatedTaskExecutor)
        child.task = "\t  "
        XCTAssertEqual(child.associatedTaskTitle, "Franklin")

        child.task = "reviewer"
        child.name = "Delegated code review"
        child.sessionId = "delegated"
        child.provider = "antigravity"
        XCTAssertEqual(child.associatedTaskTitle, "Delegated code review")
        XCTAssertNil(child.associatedTaskExecutor)
        XCTAssertEqual(child.associatedTaskSource(machine: "Mac mini"), "Mac mini · reviewer")
    }

    func testBadgeOnlyCountsDistinctLiveWorkersOnTheirExecutionHost() throws {
        let core = try AssociatedTaskCoreFixture()
        let parent = AssociatedTaskCoreFixture.parent
        let snapshot = core.change { state in
            let native = state.hostConnections[0].sessions[0].subagents[0]
            var remote = state.hostConnections[0].sessions[0].subagents[1]
            remote.connected = true
            remote.status = "starting"
            var paused = native
            paused.id = "paused"
            paused.status = "blocked"
            state.hostConnections[0].sessions[0].subagents = [native, native, remote, paused]
        }
        let live = try XCTUnwrap(AssociatedTasks(parent: parent, in: snapshot))
        XCTAssertEqual(live.tasks.count, 3)
        XCTAssertEqual(live.activeCount, 2)
        let stale = core.change { $0.hostConnections[0].sessions[0].subagentsError = true }
        XCTAssertEqual(AssociatedTasks(parent: parent, in: stale)?.activeCount, 1)
        let offline = core.change { state in
            state.hostConnections[0].sessions[0].subagentsError = false
            state.hostConnections[0].connection = .disconnected
        }
        XCTAssertEqual(AssociatedTasks(parent: parent, in: offline)?.activeCount, 1)
        let idle = core.change { $0.hostConnections[0].sessions[0].subagents[2].status = "done" }
        let finished = try XCTUnwrap(AssociatedTasks(parent: parent, in: idle))
        XCTAssertEqual(finished.activeCount, 0)
        XCTAssertTrue(finished.hasContent)
    }

    func testAssociatedTaskButtonAppearanceStaysQuietUntilRunningOrOpen() {
        XCTAssertEqual(AssociatedTaskButton.surfaceFill(open: false), Color.clear)
        XCTAssertEqual(AssociatedTaskButton.surfaceFill(open: true), SwarmPalette.accentSurface)
        // §3.2: Swarm/Tasks plate appears ONLY when open; ready or alert alone must stay unplated.
        XCTAssertEqual(ChatPanelButtonSurface.fill(open: false, ready: true, hasAlert: false), Color.clear)
        XCTAssertEqual(ChatPanelButtonSurface.fill(open: false, ready: true, hasAlert: true), Color.clear)
        XCTAssertEqual(ChatPanelButtonSurface.fill(open: true, ready: false, hasAlert: false), SwarmPalette.accentSurface)
        // §1.5: Running count badge uses Running fill + Background text; alerts use Warning + OnWarning.
        let runningBadge = ChatPanelButtonSurface.badgeColors(hasAlert: false)
        XCTAssertEqual(runningBadge.fill, KitePalette.running)
        XCTAssertEqual(runningBadge.text, KitePalette.background)
        let alertBadge = ChatPanelButtonSurface.badgeColors(hasAlert: true)
        XCTAssertEqual(alertBadge.fill, KitePalette.warning)
        XCTAssertEqual(alertBadge.text, KitePalette.onWarning)

        XCTAssertEqual(AssociatedTaskButton.iconColor(running: false, open: false), KitePalette.muted)
        XCTAssertEqual(AssociatedTaskButton.iconColor(running: false, open: true), KitePalette.link)
        XCTAssertEqual(AssociatedTaskButton.iconColor(running: true, open: false), KitePalette.running)
        XCTAssertEqual(AssociatedTaskButton.iconColor(running: true, open: true), KitePalette.running)
        XCTAssertEqual(AssociatedTaskButton.runningRailColor(open: false), KitePalette.muted)
        XCTAssertEqual(AssociatedTaskButton.runningRailColor(open: true), KitePalette.muted)

        let start = AssociatedTaskFlowState.sample(at: 0)
        XCTAssertEqual(start.left.end, 0, accuracy: 0.001)
        XCTAssertGreaterThan(start.right.end, start.right.start)
        XCTAssertGreaterThan(start.right.opacity, 0.9)

        let half = AssociatedTaskFlowState.sample(at: AssociatedTaskFlowState.cycleDuration / 2)
        XCTAssertEqual(half.left, start.right)
        XCTAssertEqual(half.right, start.left)

        let tipArrival = AssociatedTaskFlowState.sample(at: AssociatedTaskFlowState.cycleDuration * 0.77)
        XCTAssertGreaterThan(tipArrival.left.tipGlow, 0.9)
        XCTAssertEqual(tipArrival.right.tipGlow, 0, accuracy: 0.001)
    }

    func testTaskPanelReplacesSwarmAndClosesOnHostChange() {
        let key = AssociatedTaskCoreFixture.parent
        var navigation = WorkspaceNavigation()
        navigation.open(.swarm(key))
        navigation.open(.associatedTasks(key))
        XCTAssertEqual(navigation.pages.map(\.id), [.associatedTasks(key)])
        XCTAssertEqual(navigation.top?.size, WorkspacePanelSize(width: 960, height: 640))
        navigation.discardPanels(for: key)
        XCTAssertEqual(navigation.top?.id, .associatedTasks(key))
        navigation.discardPanels(for: AssociatedTaskCoreFixture.target)
        XCTAssertTrue(navigation.pages.isEmpty)
        navigation.open(.associatedTasks(key))
        navigation.open(.swarm(key))
        navigation.back(from: .swarm(key))
        XCTAssertTrue(navigation.pages.isEmpty)
    }

    func testRefreshKeepsLastPageOnFailureAndUpdatesRevisionForNewEntries() {
        var history = AssociatedTaskHistory()
        history.receive(nil)
        XCTAssertTrue(history.failed)
        XCTAssertNil(history.entries)

        var item = ItemInfo(id: "message", role: .assistant, blocks: [.text(text: "First reply")], intermediate: false, origin: nil)
        let first = SubagentInspectionInfo(items: [item], hasOlder: true)
        history.receive(first)
        XCTAssertFalse(history.failed)
        let revision = history.revision
        let entries = history.entries

        history.receive(nil)
        XCTAssertTrue(history.failed)
        XCTAssertEqual(history.entries, entries)
        XCTAssertEqual(history.revision, revision)
        XCTAssertTrue(history.hasOlder)

        history.receive(first)
        XCTAssertFalse(history.failed)
        XCTAssertEqual(history.revision, revision)

        item.blocks = [.text(text: "Updated reply")]
        history.receive(SubagentInspectionInfo(items: [item], hasOlder: false))
        XCTAssertEqual(history.entries, [.message(item)])
        XCTAssertEqual(history.revision, revision + 1)
        XCTAssertFalse(history.hasOlder)
    }

    @MainActor
    func testNativeTaskUsesParentConnectionAndInspectsWithoutSelectingIt() async throws {
        let core = try AssociatedTaskCoreFixture()
        let model = ClientModel(core: core)
        model.accept(try core.snapshot())
        model.draft = "Parent draft"

        let parent = AssociatedTaskCoreFixture.parent
        let nativeID = AssociatedTaskCoreFixture.nativeID
        let initial = try XCTUnwrap(AssociatedTasks(parent: parent, in: model.snapshot))
        let child = try XCTUnwrap(initial.task(id: nativeID))
        XCTAssertTrue(initial.hasContent)
        XCTAssertNil(child.connected)
        XCTAssertNil(child.sessionId)
        XCTAssertTrue(child.isAvailable(parentConnected: initial.connected))
        XCTAssertNil(initial.takeoverTarget(for: child.id))

        let history = try await model.inspectTask(host: parent.hostId, parent: parent.sessionId, child: child.id)
        XCTAssertEqual(history?.items.map(\.id), ["child-message"])
        XCTAssertEqual(core.calls, [.inspect(parent, child.id)])
        XCTAssertEqual(model.snapshot?.selectedHost, parent.hostId)
        XCTAssertEqual(model.snapshot?.selectedSession, parent.sessionId)
        XCTAssertEqual(model.draft, "Parent draft")

        model.accept(core.change {
            $0.hostConnections[0].connection = .reconnecting
            $0.hostConnections[0].sessions[0].subagents[0].status = "done"
        })
        let latest = try XCTUnwrap(AssociatedTasks(parent: parent, in: model.snapshot))
        let updated = try XCTUnwrap(latest.task(id: child.id))
        XCTAssertEqual(updated.status, "done")
        XCTAssertFalse(updated.isAvailable(parentConnected: latest.connected))
    }

    @MainActor
    func testDelegatedTakeoverUsesMatchedHostAndPreservesParentDraft() async throws {
        let core = try AssociatedTaskCoreFixture()
        let model = ClientModel(core: core)
        model.accept(try core.snapshot())
        model.draft = "Parent draft"

        let parent = AssociatedTaskCoreFixture.parent
        let target = AssociatedTaskCoreFixture.target
        let childID = AssociatedTaskCoreFixture.delegatedID
        XCTAssertEqual(parent.sessionId, target.sessionId, "The host is required to disambiguate workspace sessions")
        XCTAssertNil(AssociatedTasks(parent: parent, in: model.snapshot)?.takeoverTarget(for: childID))

        model.accept(core.change {
            $0.hostConnections[0].connection = .disconnected
            $0.hostConnections[0].sessions[0].subagents[1].connected = true
            $0.hostConnections[1].connection = .connected
        })
        let route = try XCTUnwrap(AssociatedTasks(parent: parent, in: model.snapshot)?.takeoverTarget(for: childID))
        XCTAssertEqual(route, target)
        let opened = await model.open(route)
        XCTAssertTrue(opened)
        XCTAssertEqual(core.calls, [.open(target)])
        XCTAssertEqual(model.snapshot?.selectedHost, target.hostId)
        XCTAssertEqual(model.selectedSession?.title, "Delegated task")
        XCTAssertEqual(model.draft, "")

        let returned = await model.open(parent)
        XCTAssertTrue(returned)
        XCTAssertEqual(model.draft, "Parent draft")

        model.accept(core.change { $0.hostConnections[0].sessions[0].subagents.removeLast() })
        XCTAssertNil(AssociatedTasks(parent: parent, in: model.snapshot)?.takeoverTarget(for: childID))
    }

    @MainActor
    func testClientModelShutdownPreservesConnectionIntentsInsteadOfDisconnectingAll() async throws {
        let core = try AssociatedTaskCoreFixture()
        let model = ClientModel(core: core)
        model.accept(try core.snapshot())
        await model.shutdown()
        XCTAssertEqual(core.calls, [.shutdown])
    }
}

private final class TaskFixtureSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Associated task fixtures must not create identities")
    }
}

private final class TaskFixtureObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}

private final class AssociatedTaskCoreFixture: KiteCore, @unchecked Sendable {
    static let parent = WorkspaceSessionKey(hostId: "studio", sessionId: "shared-id")
    static let target = WorkspaceSessionKey(hostId: "mini", sessionId: "shared-id")
    static let nativeID = "native-thread"
    static let delegatedID = "delegated/mini/shared-id"

    enum Call: Equatable {
        case inspect(WorkspaceSessionKey, String)
        case open(WorkspaceSessionKey)
        case shutdown
        case disconnectAll
    }

    private let lock = NSLock()
    private var state: CoreSnapshot
    private var recorded: [Call] = []

    init() throws {
        let defaults = try KiteCore(secretStore: TaskFixtureSecrets(), observer: TaskFixtureObserver())
        var state = try defaults.snapshot()
        let native = SubagentInfo(id: Self.nativeID, parentId: "parent-thread", name: "Native check", task: "Inspect history",
                                  status: "working", updatedMs: 0)
        let delegated = SubagentInfo(id: Self.delegatedID, parentId: Self.parent.sessionId, name: "Delegated check", task: "Inspect history",
                                     status: "idle", updatedMs: 0, hostId: Self.target.hostId, sessionId: Self.target.sessionId,
                                     machine: "mini.local", provider: "codex", connected: false)
        let parent = SessionInfo(id: Self.parent.sessionId, provider: "codex", title: "Parent", preview: "", cwd: nil, archived: false,
                                 updatedMs: 0, agentId: nil, status: "idle", recorded: true, subagents: [native, delegated], subagentsError: false)
        let child = SessionInfo(id: Self.target.sessionId, provider: "codex", title: "Delegated task", preview: "", cwd: nil, archived: false,
                                updatedMs: 0, agentId: nil, status: "idle", recorded: true, subagents: [], subagentsError: false,
                                delegatedChild: true)
        state.hostConnections = [
            HostConnectionInfo(hostId: Self.parent.hostId, connection: .connected, terminalBackend: .herdrCore, resources: nil, sessions: [parent],
                               selectedSession: parent.id, providers: [], sessionSort: .recentActivity),
            HostConnectionInfo(hostId: Self.target.hostId, connection: .disconnected, terminalBackend: .none, resources: nil, sessions: [child],
                               selectedSession: nil, providers: [], sessionSort: .recentActivity)
        ]
        state.selectedHost = Self.parent.hostId
        state.selectedSession = parent.id
        state.sessions = [parent]
        state.connection = .connected
        state.conversationContext = "\(Self.parent.hostId)/\(parent.id)"
        self.state = state
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError("Associated task fixtures use the handle-less Core") }

    var calls: [Call] { lock.withLock { recorded } }
    override func snapshot() throws -> CoreSnapshot { lock.withLock { state } }
    override func notifications() -> [AgentNoticeInfo] { [] }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}
    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        ConversationDeltaInfo(context: context, revision: revision, reset: false, edits: [])
    }

    func change(_ update: (inout CoreSnapshot) -> Void) -> CoreSnapshot {
        lock.withLock {
            update(&state)
            state.revision += 1
            return state
        }
    }

    override func inspectSubagent(hostId: String, parentId: String, childId: String) async throws -> SubagentInspectionInfo {
        lock.withLock { recorded.append(.inspect(WorkspaceSessionKey(hostId: hostId, sessionId: parentId), childId)) }
        let item = ItemInfo(id: "child-message", role: .assistant, blocks: [.text(text: "Child history")], intermediate: false, origin: nil)
        return SubagentInspectionInfo(items: [item], hasOlder: false)
    }

    override func openWorkspaceSession(hostId: String, sessionId: String) async throws {
        try lock.withLock {
            guard let workspace = state.hostConnections.first(where: { $0.hostId == hostId }),
                  let session = workspace.sessions.first(where: { $0.id == sessionId }) else {
                throw CocoaError(.fileNoSuchFile)
            }
            recorded.append(.open(WorkspaceSessionKey(hostId: hostId, sessionId: sessionId)))
            state.selectedHost = hostId
            state.selectedSession = session.id
            state.sessions = workspace.sessions
            state.connection = workspace.connection
            state.conversationContext = "\(hostId)/\(session.id)"
            state.revision += 1
        }
    }

    override func shutdown() async throws {
        lock.withLock { recorded.append(.shutdown) }
    }

    override func disconnectAll() async throws {
        lock.withLock { recorded.append(.disconnectAll) }
    }
}
