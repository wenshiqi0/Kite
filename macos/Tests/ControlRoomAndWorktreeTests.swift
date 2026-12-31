import XCTest
@testable import Kite

private final class Wave2FixtureSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Wave 2 fixtures must not create identities")
    }
}

private final class Wave2FixtureObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}

private final class Wave2CoreFixture: KiteCore, @unchecked Sendable {
    enum Call: Equatable {
        case refreshControlRoom
        case listWorktrees(String)
        case createWorktree(String, CreateWorktreeRequestInfo)
        case removeWorktree(String, String, Bool)
    }

    private let lock = NSLock()
    private var state: CoreSnapshot
    private var inventory: WorktreeInventoryInfo
    private var recorded: [Call] = []

    init() throws {
        let defaults = try KiteCore(secretStore: Wave2FixtureSecrets(), observer: Wave2FixtureObserver())
        var state = try defaults.snapshot()
        state.initialized = true
        state.selectedHost = "h-harness"
        state.connection = .connected
        state.terminalBackend = .none
        state.hosts = [
            HostRecord(id: "h-harness", host: "box-a.ts.net", port: 22, username: "dev",
                       terminalPath: nil, streamHost: nil, sunshinePort: 47989),
            HostRecord(id: "h-hc", host: "box-b.ts.net", port: 22, username: "dev",
                       terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        ]
        let claudeUsage = AccountUsageInfo(
            status: .unavailable,
            unavailable: .noData,
            loading: false,
            stale: false,
            plan: "max",
            buckets: [],
            ordinaryUsageAllowed: nil,
            resetCredits: nil,
            updatedMs: 1_700_000_000_000
        )
        let telemetry = ControlRoomTelemetryInfo(
            available: true,
            sampledAtMs: 1_700_000_000_000,
            cpuPercent: 24.5,
            memoryUsedBytes: 16 * 1_073_741_824,
            memoryTotalBytes: 64 * 1_073_741_824,
            agentMemoryUsedBytes: 4 * 1_073_741_824,
            agentMemoryLimitBytes: 24 * 1_073_741_824,
            memoryPressure: .normal,
            canStartAgents: true,
            cpuTempC: 58.0,
            gpuPercent: 12.0,
            gpuTempC: 45.0,
            packagePowerWatts: 32.5,
            profileLabel: "balanced"
        )
        state.controlRoom = ControlRoomSummaryInfo(
            connectedHosts: 2,
            totalHosts: 2,
            workingSessions: 1,
            blockedSessions: 1,
            pendingActionCount: 1,
            unreadCount: 2,
            recommendedHostId: "h-harness",
            hosts: [
                ControlRoomHostSummaryInfo(
                    hostId: "h-harness",
                    hostLabel: "box-a",
                    address: "box-a.ts.net",
                    connection: .connected,
                    terminalBackend: .none,
                    activeSessions: 2,
                    workingSessions: 1,
                    blockedSessions: 0,
                    pendingActionCount: 0,
                    unreadCount: 1,
                    placementScore: 91,
                    telemetry: telemetry,
                    accountUsageStatus: .ready,
                    providersUsage: [
                        ProviderAccountUsageInfo(provider: "claude", accountLabel: "work-max", usage: claudeUsage)
                    ],
                    usageUpdatedMs: 1_700_000_000_000
                ),
                ControlRoomHostSummaryInfo(
                    hostId: "h-hc",
                    hostLabel: "box-b",
                    address: "box-b.ts.net",
                    connection: .connected,
                    terminalBackend: .herdrCore,
                    activeSessions: 1,
                    workingSessions: 0,
                    blockedSessions: 1,
                    pendingActionCount: 1,
                    unreadCount: 1,
                    placementScore: 76,
                    telemetry: nil,
                    accountUsageStatus: .ready,
                    providersUsage: [],
                    usageUpdatedMs: nil
                )
            ]
        )
        state.hostConnections = [
            HostConnectionInfo(
                hostId: "h-harness",
                connection: .connected,
                terminalBackend: .none,
                resources: nil,
                sessions: [],
                selectedSession: nil,
                providers: [
                    ProviderInfo(id: "antigravity", managedChat: true, models: true, attachments: true, skills: true,
                                 usage: true, pause: true, terminal: false, release: true)
                ],
                sessionSort: .recentActivity
            )
        ]
        self.state = state
        self.inventory = WorktreeInventoryInfo(
            hostId: "h-harness",
            roots: ["/work"],
            repos: [
                WorktreeRepoInfo(
                    repoRoot: "/work/kite",
                    repoName: "kite",
                    worktrees: [
                        WorktreeInfo(path: "/work/kite", branch: "main", headSha: "abc1234", linked: false, dirty: false, activeSessionIds: [], writeLockedBy: nil),
                        WorktreeInfo(path: "/work/kite-feat", branch: "feat/wave2", headSha: "def5678", linked: true, dirty: false, activeSessionIds: [], writeLockedBy: nil)
                    ]
                )
            ]
        )
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError("Wave 2 fixtures use the handle-less Core") }

    var calls: [Call] { lock.withLock { recorded } }
    override func snapshot() throws -> CoreSnapshot { lock.withLock { state } }
    override func notifications() -> [AgentNoticeInfo] { [] }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}
    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        ConversationDeltaInfo(context: context, revision: revision, reset: false, edits: [])
    }

    override func refreshControlRoom() async throws -> ControlRoomSummaryInfo {
        lock.withLock {
            recorded.append(.refreshControlRoom)
            state.revision += 1
            return state.controlRoom
        }
    }

    override func listWorktrees(hostId: String) async throws -> WorktreeInventoryInfo {
        lock.withLock {
            recorded.append(.listWorktrees(hostId))
            return inventory
        }
    }

    override func createWorktree(hostId: String, request: CreateWorktreeRequestInfo) async throws -> WorktreeInfo {
        lock.withLock {
            recorded.append(.createWorktree(hostId, request))
            let created = WorktreeInfo(
                path: "/work/kite-\(request.branch)",
                branch: request.branch,
                headSha: "1112223",
                linked: true,
                dirty: false,
                activeSessionIds: [],
                writeLockedBy: nil
            )
            inventory.repos[0].worktrees.append(created)
            return created
        }
    }

    override func removeWorktree(hostId: String, path: String, force: Bool) async throws {
        lock.withLock {
            recorded.append(.removeWorktree(hostId, path, force))
            inventory.repos[0].worktrees.removeAll { $0.path == path }
        }
    }
}

final class ControlRoomAndWorktreeTests: XCTestCase {
    func testTerminalBackendLabelsAndProviderNames() {
        XCTAssertEqual(terminalBackendLabel(.herdrCore), tr("terminal_backend_herdr_core"))
        XCTAssertEqual(terminalBackendLabel(.none), tr("terminal_backend_none"))
        XCTAssertEqual(accountUsageProviderName("codex"), "Codex")
        XCTAssertEqual(accountUsageProviderName("claude"), "Claude")
        XCTAssertEqual(accountUsageProviderName("antigravity"), "Antigravity")
        XCTAssertEqual(accountUsageProviderName("pi"), "Pi")
    }

    func testControlRoomTelemetryFormatting() {
        let telemetry = ControlRoomTelemetryInfo(
            available: true,
            sampledAtMs: 1,
            cpuPercent: 31.2,
            memoryUsedBytes: 8 * 1_073_741_824,
            memoryTotalBytes: 32 * 1_073_741_824,
            agentMemoryUsedBytes: 2 * 1_073_741_824,
            agentMemoryLimitBytes: 12 * 1_073_741_824,
            memoryPressure: .warning,
            canStartAgents: true,
            cpuTempC: 64.0,
            gpuPercent: 25.0,
            gpuTempC: 51.0,
            packagePowerWatts: 28.0,
            profileLabel: "balanced"
        )
        let chips = ControlRoomFormatting.telemetryChips(telemetry)
        XCTAssertTrue(chips.contains { $0.contains("31%") })
        XCTAssertTrue(chips.contains { $0.contains("8.0/32.0 GiB") })
        XCTAssertTrue(chips.contains { $0.contains("2.0/12.0 GiB") })
        XCTAssertTrue(chips.contains { $0.contains("GPU 25%") })
        XCTAssertEqual(memoryPressureLabel(.warning), tr("control_room_pressure_warning"))
    }

    func testSessionProjectGrouperPreservesOrderAndGroupsUngroupedLast() {
        struct Item: Equatable {
            let id: String
            let workspace: GitWorkspaceInfo?
        }
        let wsA = GitWorkspaceInfo(repoName: "Kite", repoRoot: "/work/kite", branch: "main", linked: false, writeLocked: false)
        let wsAFeat = GitWorkspaceInfo(repoName: "Kite", repoRoot: "/work/kite", branch: "feat/x", linked: true, writeLocked: true)
        let wsB = GitWorkspaceInfo(repoName: "Docs", repoRoot: "/work/docs", branch: "main", linked: false, writeLocked: false)
        let rows = [
            Item(id: "1", workspace: wsA),
            Item(id: "2", workspace: nil),
            Item(id: "3", workspace: wsB),
            Item(id: "4", workspace: wsAFeat),
            Item(id: "5", workspace: nil)
        ]

        let groups = SessionProjectGrouper.group(rows, otherTitle: tr("project_group_other"), workspaceOf: \.workspace)
        XCTAssertEqual(groups.map(\.title), ["Kite", "Docs", tr("project_group_other")])
        XCTAssertEqual(groups[0].rows.map(\.id), ["1", "4"])
        XCTAssertEqual(groups[1].rows.map(\.id), ["3"])
        XCTAssertEqual(groups[2].rows.map(\.id), ["2", "5"])
        XCTAssertTrue(groups[0].isGitRepo)
        XCTAssertFalse(groups[2].isGitRepo)
    }

    func testNewSessionScansOnlyOnFirstExpansionPerHost() {
        var disclosure = WorktreeDisclosure.unopened
        XCTAssertNil(disclosure.scanHost("host-a", collapsible: true))
        XCTAssertEqual(disclosure.scanHost("host-a", collapsible: false), "host-a")
        disclosure.toggle()
        XCTAssertEqual(disclosure.scanHost("host-a", collapsible: true), "host-a")
        disclosure.toggle()
        XCTAssertEqual(disclosure, .collapsed)
        XCTAssertEqual(disclosure.scanHost("host-a", collapsible: true), "host-a")
        disclosure.toggle()
        XCTAssertEqual(disclosure.scanHost("host-a", collapsible: true), "host-a")
        XCTAssertNil(WorktreeDisclosure.unopened.scanHost("host-b", collapsible: true))
    }

    func testWorktreeRemovalPolicyEnforcesSafetyGuards() {
        let main = WorktreeInfo(path: "/work/kite", branch: "main", headSha: "aaa", linked: false, dirty: false, activeSessionIds: [], writeLockedBy: nil)
        let active = WorktreeInfo(path: "/work/kite-a", branch: "feat/a", headSha: "bbb", linked: true, dirty: false, activeSessionIds: ["s1"], writeLockedBy: "s1")
        let dirty = WorktreeInfo(path: "/work/kite-d", branch: "feat/d", headSha: "ccc", linked: true, dirty: true, activeSessionIds: [], writeLockedBy: nil)
        let clean = WorktreeInfo(path: "/work/kite-c", branch: "feat/c", headSha: "ddd", linked: true, dirty: false, activeSessionIds: [], writeLockedBy: nil)

        XCTAssertEqual(WorktreeRemovalPolicy.evaluate(main), .blockedMain)
        XCTAssertFalse(WorktreeRemovalPolicy.evaluate(main).canAttemptRemoval)
        XCTAssertEqual(WorktreeRemovalPolicy.evaluate(active), .blockedActiveSessions(1))
        XCTAssertFalse(WorktreeRemovalPolicy.evaluate(active).canAttemptRemoval)
        XCTAssertEqual(WorktreeRemovalPolicy.evaluate(dirty), .confirmDirty)
        XCTAssertTrue(WorktreeRemovalPolicy.evaluate(dirty).canAttemptRemoval)
        XCTAssertEqual(WorktreeRemovalPolicy.evaluate(clean), .confirmClean)
        XCTAssertTrue(WorktreeRemovalPolicy.evaluate(clean).canAttemptRemoval)
    }

    @MainActor
    func testControlRoomRefreshWorktreeCrudAndHerdrFreeConnection() async throws {
        let core = try Wave2CoreFixture()
        let model = ClientModel(core: core)
        model.accept(try core.snapshot())

        XCTAssertEqual(model.snapshot?.terminalBackend, TerminalBackendKind.none)
        XCTAssertTrue(model.connected)
        XCTAssertNil(model.snapshot?.failure)

        let refreshed = try await model.refreshControlRoom()
        let summary = try XCTUnwrap(refreshed)
        XCTAssertEqual(summary.connectedHosts, 2)
        XCTAssertEqual(summary.recommendedHostId, "h-harness")
        XCTAssertEqual(summary.hosts[0].terminalBackend, TerminalBackendKind.none)
        XCTAssertEqual(summary.hosts[0].providersUsage.first?.provider, "claude")
        XCTAssertEqual(summary.hosts[0].providersUsage.first?.accountLabel, "work-max")
        XCTAssertEqual(summary.hosts[0].providersUsage.first?.usage.plan, "max")
        XCTAssertEqual(summary.hosts[1].terminalBackend, .herdrCore)

        let inventory = try await model.listWorktrees(hostId: "h-harness")
        XCTAssertEqual(inventory.repos.first?.repoName, "kite")
        XCTAssertEqual(inventory.repos.first?.worktrees.count, 2)

        let request = CreateWorktreeRequestInfo(repoRoot: "/work/kite", branch: "p1-ui", baseRef: "main", path: nil, createBranch: true)
        let created = try await model.createWorktree(hostId: "h-harness", request: request)
        XCTAssertEqual(created.branch, "p1-ui")
        XCTAssertTrue(created.linked)

        try await model.removeWorktree(hostId: "h-harness", path: created.path, force: false)
        XCTAssertEqual(core.calls, [
            .refreshControlRoom,
            .listWorktrees("h-harness"),
            .createWorktree("h-harness", request),
            .removeWorktree("h-harness", created.path, false)
        ])
    }
}
