import XCTest
@testable import Kite

private final class Wave3FixtureSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Wave 3 fixtures must not create identities")
    }
}

private final class Wave3FixtureObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}

private final class Wave3CoreFixture: KiteCore, @unchecked Sendable {
    enum Call: Equatable {
        case prepareHandoff(String, String)
        case executeHandoff(ExecuteSessionHandoffRequestInfo)
    }

    private let lock = NSLock()
    private var state: CoreSnapshot
    private var recorded: [Call] = []

    init() throws {
        let defaults = try KiteCore(secretStore: Wave3FixtureSecrets(), observer: Wave3FixtureObserver())
        var state = try defaults.snapshot()
        state.initialized = true
        state.selectedHost = "h1"
        state.selectedSession = "s1"
        state.connection = .connected
        state.conversationContext = "h1/s1"
        state.hosts = [
            HostRecord(id: "h1", host: "wen-h255.ts.net", port: 22, username: "dev",
                       terminalPath: nil, streamHost: nil, sunshinePort: 47989),
            HostRecord(id: "h2", host: "wen-mini.ts.net", port: 22, username: "dev",
                       terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        ]
        let child = SubagentInfo(
            id: "delegated/h2/child-1",
            parentId: "s1",
            name: "Implement API",
            task: "backend-worker",
            status: "working",
            updatedMs: 100,
            hostId: "h2",
            sessionId: "child-1",
            machine: "wen-mini.ts.net",
            provider: "codex",
            connected: true,
            delegationPolicy: "auto",
            inheritedFromParent: true,
            role: "implementer",
            label: "wave3-backend"
        )
        let workflow = WorkflowStageSummaryInfo(
            total: 3,
            running: 1,
            waitingApproval: 1,
            waitingQuestion: 0,
            completed: 1,
            failed: 0
        )
        let sourceSession = SessionInfo(
            id: "s1",
            provider: "antigravity",
            title: "Wave 3 Architecture",
            preview: "Ready to hand off implementation",
            cwd: "/work/kite",
            archived: false,
            updatedMs: 200,
            agentId: "a1",
            status: "idle",
            recorded: true,
            subagents: [child],
            subagentsError: false,
            delegatedChild: false,
            gitWorkspace: GitWorkspaceInfo(repoName: "Kite", repoRoot: "/work/kite", branch: "feat/wave3", linked: true, writeLocked: false),
            delegationPolicy: nil,
            inheritedFromParent: false,
            role: nil,
            label: nil,
            handoffOrigin: nil,
            workflowSummary: workflow
        )
        state.sessions = [sourceSession]
        let agyProvider = ProviderInfo(id: "antigravity", managedChat: true, models: true, attachments: true, skills: true, usage: true, pause: true, terminal: false, release: true)
        let codexProvider = ProviderInfo(id: "codex", managedChat: true, models: true, attachments: true, skills: true, usage: true, pause: true, terminal: true, release: true)
        state.hostConnections = [
            HostConnectionInfo(
                hostId: "h1",
                connection: .connected,
                terminalBackend: .herdrCore,
                resources: nil,
                sessions: [sourceSession],
                selectedSession: "s1",
                providers: [agyProvider, codexProvider],
                sessionSort: .recentActivity
            ),
            HostConnectionInfo(
                hostId: "h2",
                connection: .connected,
                terminalBackend: .herdrCore,
                resources: nil,
                sessions: [],
                selectedSession: nil,
                providers: [codexProvider],
                sessionSort: .recentActivity
            )
        ]
        state.controlRoom = ControlRoomSummaryInfo(
            connectedHosts: 2,
            totalHosts: 2,
            workingSessions: 1,
            blockedSessions: 0,
            pendingActionCount: 0,
            unreadCount: 0,
            recommendedHostId: "h2",
            hosts: []
        )
        self.state = state
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError("Wave 3 fixtures use the handle-less Core") }

    var calls: [Call] { lock.withLock { recorded } }
    override func snapshot() throws -> CoreSnapshot { lock.withLock { state } }
    override func notifications() -> [AgentNoticeInfo] { [] }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}
    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        ConversationDeltaInfo(context: context, revision: revision, reset: false, edits: [])
    }

    override func prepareSessionHandoff(hostId: String, sessionId: String) async throws -> SessionHandoffBriefInfo {
        lock.withLock {
            recorded.append(.prepareHandoff(hostId, sessionId))
            return SessionHandoffBriefInfo(
                sourceHostId: hostId,
                sourceHostLabel: "wen-h255.ts.net",
                sourceSessionId: sessionId,
                sourceProvider: "antigravity",
                title: "Wave 3 Architecture",
                cwd: "/work/kite",
                gitWorkspace: GitWorkspaceInfo(repoName: "Kite", repoRoot: "/work/kite", branch: "feat/wave3", linked: true, writeLocked: false),
                gitStatusSummary: " M crates/kite-app/src/core.rs",
                gitDiffStat: " 1 file changed, 12 insertions(+)",
                recentSummary: "Finished design review; ready to code.",
                suggestedPrompt: "Continue Wave 3 implementation on feat/wave3.",
                capturedMs: 1_700_000_000_000
            )
        }
    }

    override func executeSessionHandoff(request: ExecuteSessionHandoffRequestInfo) async throws -> SessionHandoffResultInfo {
        lock.withLock {
            recorded.append(.executeHandoff(request))
            let newID = request.sendImmediately ? "s-handoff-sent" : "s-handoff-draft"
            let origin = SessionHandoffOriginInfo(
                fromHostId: request.sourceHostId,
                fromMachine: "wen-h255.ts.net",
                fromSessionId: request.sourceSessionId,
                fromProvider: "antigravity",
                fromTitle: "Wave 3 Architecture",
                handedOffAtMs: 1_700_000_000_123
            )
            let created = SessionInfo(
                id: newID,
                provider: request.targetProvider,
                title: request.title ?? "Handed Off Task",
                preview: "",
                cwd: request.targetCwd,
                archived: false,
                updatedMs: 300,
                agentId: "a-new",
                status: request.sendImmediately ? "working" : "idle",
                recorded: true,
                subagents: [],
                subagentsError: false,
                delegatedChild: false,
                gitWorkspace: nil,
                delegationPolicy: nil,
                inheritedFromParent: false,
                role: nil,
                label: nil,
                handoffOrigin: origin,
                workflowSummary: nil
            )
            if let idx = state.hostConnections.firstIndex(where: { $0.hostId == request.targetHostId }) {
                state.hostConnections[idx].sessions.append(created)
                state.hostConnections[idx].selectedSession = newID
            }
            state.selectedHost = request.targetHostId
            state.selectedSession = newID
            state.sessions = state.hostConnections.first(where: { $0.hostId == request.targetHostId })?.sessions ?? [created]
            state.conversationContext = "\(request.targetHostId)/\(newID)"
            state.revision += 1
            return SessionHandoffResultInfo(
                hostId: request.targetHostId,
                sessionId: newID,
                initialDraft: request.sendImmediately ? "" : request.prompt,
                sent: request.sendImmediately
            )
        }
    }
}

final class WorkflowAndHandoffTests: XCTestCase {
    func testDelegationPolicyLabelsAndColors() {
        XCTAssertEqual(delegationPolicyLabel("auto", inheritedFromParent: true), tr("delegation_policy_inherited_turbo"))
        XCTAssertEqual(delegationPolicyLabel("auto", inheritedFromParent: false), tr("delegation_policy_auto"))
        XCTAssertEqual(delegationPolicyLabel("isolated_auto", inheritedFromParent: false), tr("delegation_policy_isolated_auto"))
        XCTAssertEqual(delegationPolicyLabel("human_in_the_loop", inheritedFromParent: false), tr("delegation_policy_hitl"))
        XCTAssertEqual(delegationPolicyLabel("strict", inheritedFromParent: false), tr("delegation_policy_strict"))
        XCTAssertNil(delegationPolicyLabel(nil, inheritedFromParent: false))
        XCTAssertNil(delegationPolicyLabel("", inheritedFromParent: true))
        XCTAssertNil(delegationPolicyLabel("unknown", inheritedFromParent: false))
    }

    func testWorkflowStageSummaryPillsAndSubagentLineage() throws {
        let summary = WorkflowStageSummaryInfo(
            total: 4,
            running: 1,
            waitingApproval: 1,
            waitingQuestion: 0,
            completed: 1,
            failed: 1
        )
        let pills = WorkflowStageSummaryFormatting.pills(summary)
        XCTAssertEqual(pills.map(\.kind), [.running, .waitingApproval, .completed, .failed])
        XCTAssertEqual(pills[0].label, String(format: tr("workflow_stage_running"), 1))
        XCTAssertEqual(pills[1].label, String(format: tr("workflow_stage_waiting_approval"), 1))
        XCTAssertEqual(pills[2].label, String(format: tr("workflow_stage_completed"), 1))
        XCTAssertEqual(pills[3].label, String(format: tr("workflow_stage_failed"), 1))

        let child = SubagentInfo(
            id: "c1",
            parentId: "p1",
            name: "Implement API",
            task: "backend-worker",
            status: "working",
            updatedMs: 1,
            hostId: "h2",
            sessionId: "child-1",
            machine: "wen-mini",
            provider: "codex",
            connected: true,
            delegationPolicy: "auto",
            inheritedFromParent: true,
            role: "implementer",
            label: "wave3-backend"
        )
        XCTAssertEqual(child.delegationPolicyBadgeText, tr("delegation_policy_inherited_turbo"))
        XCTAssertEqual(child.associatedTaskRoleTag, "implementer · wave3-backend")
        XCTAssertEqual(child.takeoverTarget, WorkspaceSessionKey(hostId: "h2", sessionId: "child-1"))
        XCTAssertEqual(associatedTaskStatusKey(status: "released", available: true, unreliable: false), "subagent_released")
        XCTAssertEqual(associatedTaskStatusKey(status: "stopped", available: true, unreliable: false), "subagent_stopped")
        XCTAssertEqual(sessionStatusLabel("released", connection: .connected), tr("session_released"))
        XCTAssertEqual(sessionStatusLabel("stopped", connection: .connected), tr("session_stopped"))
    }

    @MainActor
    func testHandoffOriginBadgeAndFormSelectionDefaults() throws {
        let badge = formatHandoffOriginBadge(machine: "wen-h255", provider: "antigravity")
        XCTAssertEqual(badge, String(format: tr("session_handoff_origin_badge"), "wen-h255 · Antigravity"))

        let core = try Wave3CoreFixture()
        let snapshot = try core.snapshot()
        XCTAssertEqual(SessionHandoffFormLogic.connectedHosts(in: snapshot).map(\.id), ["h1", "h2"])
        XCTAssertEqual(SessionHandoffFormLogic.defaultTargetHost(sourceHostId: "h1", snapshot: snapshot), "h2")
        // Target host h2 only advertises codex, so source antigravity falls back to codex.
        XCTAssertEqual(SessionHandoffFormLogic.preferredProvider(for: "h2", sourceProvider: "antigravity", in: snapshot), "codex")
        // Source host h1 advertises both antigravity and codex, so antigravity is preserved.
        XCTAssertEqual(SessionHandoffFormLogic.preferredProvider(for: "h1", sourceProvider: "antigravity", in: snapshot), "antigravity")

        let associated = try XCTUnwrap(AssociatedTasks(parent: WorkspaceSessionKey(hostId: "h1", sessionId: "s1"), in: snapshot))
        XCTAssertEqual(associated.workflowSummary?.total, 3)
        XCTAssertEqual(associated.takeoverTarget(for: "delegated/h2/child-1"), WorkspaceSessionKey(hostId: "h2", sessionId: "child-1"))
    }

    @MainActor
    func testPrepareAndExecuteSessionHandoffDraftFirstAndExplicitSend() async throws {
        let core = try Wave3CoreFixture()
        let model = ClientModel(core: core)
        model.accept(try core.snapshot())
        model.draft = "Original host draft"

        let brief = try await model.prepareSessionHandoff(hostId: "h1", sessionId: "s1")
        XCTAssertEqual(brief.sourceHostId, "h1")
        XCTAssertEqual(brief.gitWorkspace?.branch, "feat/wave3")
        XCTAssertEqual(brief.gitStatusSummary, " M crates/kite-app/src/core.rs")
        XCTAssertEqual(brief.gitDiffStat, " 1 file changed, 12 insertions(+)")
        XCTAssertEqual(brief.suggestedPrompt, "Continue Wave 3 implementation on feat/wave3.")

        let draftRequest = ExecuteSessionHandoffRequestInfo(
            sourceHostId: "h1",
            sourceSessionId: "s1",
            targetHostId: "h2",
            targetProvider: "codex",
            targetCwd: "/work/kite",
            title: "Wave 3 Implementation",
            prompt: brief.suggestedPrompt,
            sendImmediately: false
        )
        let draftResult = try await model.executeSessionHandoff(request: draftRequest)
        XCTAssertFalse(draftResult.sent)
        XCTAssertEqual(draftResult.hostId, "h2")
        XCTAssertEqual(draftResult.sessionId, "s-handoff-draft")
        XCTAssertEqual(model.snapshot?.selectedHost, "h2")
        XCTAssertEqual(model.snapshot?.selectedSession, "s-handoff-draft")
        XCTAssertEqual(model.draft, brief.suggestedPrompt)
        XCTAssertEqual(model.handoffNotice, tr("session_handoff_draft_ready"))
        XCTAssertEqual(model.selectedSession?.handoffOrigin?.fromSessionId, "s1")
        XCTAssertEqual(model.selectedSession?.handoffOrigin?.fromProvider, "antigravity")

        let sendRequest = ExecuteSessionHandoffRequestInfo(
            sourceHostId: "h1",
            sourceSessionId: "s1",
            targetHostId: "h2",
            targetProvider: "codex",
            targetCwd: "/work/kite",
            title: "Wave 3 Immediate",
            prompt: "Run tests immediately",
            sendImmediately: true
        )
        let sendResult = try await model.executeSessionHandoff(request: sendRequest)
        XCTAssertTrue(sendResult.sent)
        XCTAssertEqual(sendResult.sessionId, "s-handoff-sent")
        XCTAssertEqual(model.snapshot?.selectedSession, "s-handoff-sent")
        XCTAssertEqual(model.draft, "")
        XCTAssertNil(model.handoffNotice)
        XCTAssertEqual(core.calls, [
            .prepareHandoff("h1", "s1"),
            .executeHandoff(draftRequest),
            .executeHandoff(sendRequest)
        ])
    }
}
