import SwiftUI
import XCTest
@testable import Kite

final class SessionIslandListTests: XCTestCase {
    @MainActor
    func testAlertsUseLivePendingActionsAndCompositeSessionKeys() throws {
        let snapshot = try fixture()
        let list = listing(snapshot)
        XCTAssertEqual(list.rows(for: .pending).map(\.id), [key("studio", "claude"), key("mini", "review")])
        XCTAssertEqual(list.rows(for: .running).map(\.id), [key("studio", "shared"), key("mini", "shared")])
        XCTAssertEqual(list.count(for: .all), 6)
        XCTAssertEqual(list.runningCount, 2)
        XCTAssertEqual(list.rows(for: .all).first { $0.id == key("runner", "shared") }?.activity, .other)
        XCTAssertEqual(list.rows(for: .all).first { $0.id == key("runner", "shared") }?.connection, .disconnected)
    }

    @MainActor
    func testAllFilterAndSearchComposeWithProviderAndArchiveScope() throws {
        let snapshot = try fixture()
        let list = listing(snapshot)
        XCTAssertEqual(list.rows(for: .all).first?.id, key("mini", "notes"))
        XCTAssertEqual(Set(list.providers), ["antigravity", "claude", "codex", "dsh", "ply"])

        let brand = listing(snapshot, provider: "dsh", search: " DeepSeek ")
        XCTAssertEqual(brand.query, "DeepSeek")
        XCTAssertEqual(brand.rows(for: .all).map(\.id), [key("mini", "review")])
        XCTAssertEqual(brand.count(for: .pending), 1)
        XCTAssertEqual(brand.count(for: .running), 0)
        XCTAssertEqual(listing(snapshot, provider: "codex", search: "wen-mini").count(for: .all), 0)
        XCTAssertEqual(listing(snapshot, search: "wen-mini").rows(for: .all).map(\.id), [
            key("mini", "notes"), key("mini", "review"), key("mini", "shared"), key("mini", "child")
        ])

        let archived = listing(snapshot, archived: true, provider: "claude")
        XCTAssertEqual(archived.rows(for: .all).map(\.id), [key("mini", "archive")])
        XCTAssertEqual(archived.count(for: .running), 0)
        XCTAssertEqual(archived.runningCount, 0)
        XCTAssertEqual(listing(snapshot, search: "引导文案").rows(for: .all).map(\.id), [key("mini", "child")])
    }

    @MainActor
    func testSessionRowPresentationEnforcesInfoBudgetBanlistAndStatusRules() throws {
        let host = HostRecord(id: "studio", host: "wen-h255", port: 22, username: "fixture",
                              terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        let noisySession = SessionInfo(
            id: "sess-1234", provider: "codex", title: "重构客户端交互",
            preview: "正在排查轮次轨道间距", cwd: "/work/Kite", archived: false,
            updatedMs: Int64(Date.now.timeIntervalSince1970 * 1000) - 5_000,
            agentId: "agent-5678", status: "working", recorded: true,
            subagents: [], subagentsError: false, delegatedChild: false,
            gitWorkspace: GitWorkspaceInfo(repoName: "Kite", repoRoot: "/work/Kite", branch: "feat/ui-spec", linked: true, writeLocked: true),
            delegationPolicy: "auto", inheritedFromParent: true, role: nil, label: nil,
            handoffOrigin: SessionHandoffOriginInfo(fromHostId: "mini", fromMachine: "wen-mini", fromSessionId: "prev", fromProvider: "antigravity", fromTitle: "设计", handedOffAtMs: 1),
            workflowSummary: WorkflowStageSummaryInfo(total: 3, running: 1, waitingApproval: 1, waitingQuestion: 0, completed: 1, failed: 0)
        )
        let runningRow = SessionIslandSession(host: host, session: noisySession, connection: .connected, activity: .running)
        let runningPres = SessionRowPresentation(row: runningRow, hostDisplayName: "wen-h255")
        XCTAssertEqual(runningPres.status, .running)
        XCTAssertNil(runningPres.statusLabel, "Running status shows only a dot on the harness icon, never text (§1.4)")
        XCTAssertEqual(runningPres.status.dotColor, KitePalette.running)
        XCTAssertEqual(runningPres.status.accessibilityLabel, tr("session_status_running"))

        // None of §2.2's banned fields may appear in the row's visible text fragments.
        let joinedVisible = runningPres.visibleTextFragments.joined(separator: " ")
        for banned in ["wen-h255", "Codex", "Kite@feat/ui-spec", "feat/ui-spec", "写锁", "写入锁", "交接自", "继承 Turbo", "sess-1234", "agent-5678"] {
            XCTAssertFalse(joinedVisible.contains(banned), "Banned metadata '\(banned)' leaked onto session row")
        }
        // Hover tooltip keeps host, provider, and repo@branch discoverable (§2.2).
        XCTAssertTrue(runningPres.tooltip.contains("wen-h255"))
        XCTAssertTrue(runningPres.tooltip.contains("Codex"))
        XCTAssertTrue(runningPres.tooltip.contains("Kite@feat/ui-spec"))

        // Verify all §1.4 status mappings.
        XCTAssertEqual(SessionVisualStatus.resolve(status: "question", connection: .connected).textLabel, tr("session_status_question"))
        XCTAssertEqual(SessionVisualStatus.resolve(status: "blocked", connection: .connected).textLabel, tr("session_status_approval"))
        XCTAssertEqual(SessionVisualStatus.resolve(status: "paused", connection: .connected).textLabel, tr("session_status_paused"))
        XCTAssertEqual(SessionVisualStatus.resolve(status: "failed", connection: .connected).textLabel, tr("session_status_failed"))
        let offline = SessionVisualStatus.resolve(status: "working", connection: .disconnected)
        XCTAssertEqual(offline.textLabel, tr("session_status_offline"))
        XCTAssertEqual(offline.iconOpacity, 0.40, accuracy: 0.01)
        XCTAssertNil(offline.dotColor)
        for quiet in ["done", "completed", "idle", "saved", "released", "stopped", "unknown"] {
            let s = SessionVisualStatus.resolve(status: quiet, connection: .connected)
            XCTAssertEqual(s, .none, "Quiet status '\(quiet)' must show nothing")
            XCTAssertNil(s.dotColor)
            XCTAssertNil(s.textLabel)
        }
    }

    @MainActor
    func testSelectedSessionRespondingPhaseUnifiesHeaderListRowDotFilterAndCounts() throws {
        var snapshot = try fixture()
        // Convert mini/notes ("done" -> "idle") into the selected session with active responsePhase = .responding
        // and no pending question/approval.
        let selectedKey = key("mini", "notes")
        for idx in snapshot.hostConnections.indices where snapshot.hostConnections[idx].hostId == "mini" {
            for sIdx in snapshot.hostConnections[idx].sessions.indices where snapshot.hostConnections[idx].sessions[sIdx].id == "notes" {
                snapshot.hostConnections[idx].sessions[sIdx].status = "idle"
            }
            snapshot.hostConnections[idx].selectedSession = "notes"
        }
        // Add an unselected idle session on the same host to prove responsePhase never bleeds across sessions.
        let siblingIdle = SessionInfo(
            id: "idle-sibling", provider: "codex", title: "空闲会话", preview: "等待指令",
            cwd: nil, archived: false, updatedMs: 1, agentId: nil, status: "idle",
            recorded: true, subagents: [], subagentsError: false
        )
        for idx in snapshot.hostConnections.indices where snapshot.hostConnections[idx].hostId == "mini" {
            snapshot.hostConnections[idx].sessions.append(siblingIdle)
        }
        snapshot.workspaceSessionOrder.append(key("mini", "idle-sibling"))
        snapshot.selectedHost = "mini"
        snapshot.selectedSession = "notes"
        snapshot.connection = .connected

        let miniHost = try XCTUnwrap(snapshot.hosts.first { $0.id == "mini" })

        // Verify all in-progress response phases (.sending, .thinking, .tool, .responding).
        for phase in [ResponsePhase.sending, .thinking, .tool, .responding] {
            snapshot.responsePhase = phase
            let miniConnection = try XCTUnwrap(snapshot.hostConnections.first { $0.hostId == "mini" })
            let notesSession = try XCTUnwrap(miniConnection.sessions.first { $0.id == "notes" })

            let model = ClientModel(core: SessionIslandChatFixture(snapshot))
            model.accept(snapshot)
            let details = SessionInfoDetails(model: model, host: miniHost, connection: miniConnection, session: notesSession)
            XCTAssertEqual(details.visualStatus, .running, "Header / SessionInfo must show Running during \(phase)")

            let list = listing(snapshot)
            let runningRow = try XCTUnwrap(list.rows(for: .all).first { $0.id == selectedKey })
            XCTAssertEqual(runningRow.activity, .running)
            XCTAssertEqual(runningRow.visualStatus, .running, "Row status dot must match header during \(phase)")
            let rowPres = SessionRowPresentation(row: runningRow, hostDisplayName: "wen-mini")
            XCTAssertEqual(rowPres.status, .running)
            XCTAssertEqual(rowPres.status.dotColor, KitePalette.running)
            XCTAssertNil(rowPres.statusLabel)

            XCTAssertTrue(list.rows(for: .running).contains { $0.id == selectedKey }, "运行中 filter must include responding selected session")
            XCTAssertEqual(list.count(for: .running), 3, "Baseline 2 working/starting + 1 responding idle selected session = 3")
            XCTAssertEqual(list.runningCount, 3)

            // Unselected idle sibling on the same host MUST remain quiet (.none / .other).
            let siblingRow = try XCTUnwrap(list.rows(for: .all).first { $0.id == key("mini", "idle-sibling") })
            XCTAssertEqual(siblingRow.activity, .other)
            XCTAssertEqual(siblingRow.visualStatus, .none)
            XCTAssertFalse(list.rows(for: .running).contains { $0.id == key("mini", "idle-sibling") })
        }

        // Pending question/approval takes precedence over responsePhase = .responding everywhere (header + row + filters).
        snapshot.responsePhase = .responding
        snapshot.pendingActions.append(InboxPendingActionInfo(
            hostId: "mini", hostLabel: "wen-mini", sessionId: "notes",
            sessionTitle: "海外版演示脚本与字幕", provider: "ply",
            kind: .question, summary: "请确认", updatedMs: 2
        ))
        do {
            let miniConnection = try XCTUnwrap(snapshot.hostConnections.first { $0.hostId == "mini" })
            let notesSession = try XCTUnwrap(miniConnection.sessions.first { $0.id == "notes" })
            let model = ClientModel(core: SessionIslandChatFixture(snapshot))
            model.accept(snapshot)
            let details = SessionInfoDetails(model: model, host: miniHost, connection: miniConnection, session: notesSession)
            XCTAssertEqual(details.visualStatus, .question)

            let list = listing(snapshot)
            let pendingRow = try XCTUnwrap(list.rows(for: .all).first { $0.id == selectedKey })
            XCTAssertEqual(pendingRow.activity, .pending)
            XCTAssertEqual(pendingRow.visualStatus, .question)
            XCTAssertFalse(list.rows(for: .running).contains { $0.id == selectedKey })
            XCTAssertTrue(list.rows(for: .pending).contains { $0.id == selectedKey })
            XCTAssertEqual(list.count(for: .running), 2)
        }

        // Adding an approval pending action gives approval priority over question in both header and list.
        snapshot.pendingActions.append(InboxPendingActionInfo(
            hostId: "mini", hostLabel: "wen-mini", sessionId: "notes",
            sessionTitle: "海外版演示脚本与字幕", provider: "ply",
            kind: .approval, summary: "需要审批", updatedMs: 3
        ))
        do {
            let miniConnection = try XCTUnwrap(snapshot.hostConnections.first { $0.hostId == "mini" })
            let notesSession = try XCTUnwrap(miniConnection.sessions.first { $0.id == "notes" })
            let model = ClientModel(core: SessionIslandChatFixture(snapshot))
            model.accept(snapshot)
            let details = SessionInfoDetails(model: model, host: miniHost, connection: miniConnection, session: notesSession)
            XCTAssertEqual(details.visualStatus, .approval)

            let list = listing(snapshot)
            let pendingRow = try XCTUnwrap(list.rows(for: .all).first { $0.id == selectedKey })
            XCTAssertEqual(pendingRow.visualStatus, .approval)
        }

        // Disconnected host overrides responsePhase = .responding (offline, not running).
        snapshot.pendingActions.removeAll { $0.hostId == "mini" && $0.sessionId == "notes" }
        for idx in snapshot.hostConnections.indices where snapshot.hostConnections[idx].hostId == "mini" {
            snapshot.hostConnections[idx].connection = .disconnected
        }
        do {
            let miniConnection = try XCTUnwrap(snapshot.hostConnections.first { $0.hostId == "mini" })
            let notesSession = try XCTUnwrap(miniConnection.sessions.first { $0.id == "notes" })
            let model = ClientModel(core: SessionIslandChatFixture(snapshot))
            model.accept(snapshot)
            let details = SessionInfoDetails(model: model, host: miniHost, connection: miniConnection, session: notesSession)
            XCTAssertEqual(details.visualStatus, .offline)

            let list = listing(snapshot)
            let offlineRow = try XCTUnwrap(list.rows(for: .all).first { $0.id == selectedKey })
            XCTAssertEqual(offlineRow.activity, .other)
            XCTAssertEqual(offlineRow.visualStatus, .offline)
            XCTAssertFalse(list.rows(for: .running).contains { $0.id == selectedKey })
        }
    }

    @MainActor
    func testPiProviderIsListedAndSearchableByDisplayName() throws {
        var snapshot = try fixture()
        var piSession = try XCTUnwrap(snapshot.hostConnections[0].sessions.first)
        piSession.id = "pi-session"
        piSession.provider = "pi"
        piSession.title = "验证 RPC 会话"
        piSession.preview = "检查流式事件与模型切换"
        piSession.status = "idle"
        piSession.archived = false
        piSession.delegatedChild = false
        snapshot.hostConnections[0].sessions.append(piSession)
        snapshot.workspaceSessionOrder.append(key("studio", "pi-session"))

        let list = listing(snapshot)
        XCTAssertTrue(list.providers.contains("pi"))

        let filtered = listing(snapshot, provider: "pi", search: " Pi ")
        XCTAssertEqual(filtered.query, "Pi")
        XCTAssertEqual(filtered.rows(for: .all).map(\.id), [key("studio", "pi-session")])
    }

    @MainActor
    func testJumpWrapsAfterTheSelectedSessionAndDropsDisconnectedCandidates() throws {
        var snapshot = try fixture()
        let list = listing(snapshot)
        let first = list.nextRunning(after: nil)
        let second = list.nextRunning(after: first)
        XCTAssertEqual(first, key("studio", "shared"))
        XCTAssertEqual(second, key("mini", "shared"))
        XCTAssertEqual(list.nextRunning(after: second), first)
        XCTAssertEqual(list.nextRunning(after: key("runner", "shared")), first)
        XCTAssertNil(listing(snapshot, provider: "ply").nextRunning(after: first))

        snapshot.hostConnections[0].connection = .reconnecting
        let reconnecting = listing(snapshot)
        XCTAssertEqual(reconnecting.runningCount, 1)
        XCTAssertEqual(reconnecting.nextRunning(after: first), second)
        XCTAssertEqual(reconnecting.nextRunning(after: second), second)
        XCTAssertEqual(reconnecting.rows(for: .pending).map(\.id), [key("mini", "review")])
    }

    @MainActor
    func testSessionRowOpensFromItsTitleAndOuterPadding() async throws {
        let row = try XCTUnwrap(listing(fixture()).rows(for: .running).first)
        var opened: [WorkspaceSessionKey] = []
        let size = NSSize(width: 320, height: SessionIslandRow.fixedHeight)
        let view = NSHostingView(rootView: SessionIslandRow(
            model: ClientModel(), row: row, selected: false, canHandoff: false,
            open: { opened.append(row.id) }, handoff: {}, archive: {}, delete: {}
        ).frame(width: size.width, height: size.height).preferredColorScheme(.dark))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        view.layoutSubtreeIfNeeded()
        for point in [NSPoint(x: 95, y: 39), NSPoint(x: 309, y: 5)] {
            try click(view.convert(point, to: nil), in: window)
        }
        XCTAssertEqual(opened, [row.id, row.id])
    }

    @MainActor
    func testSubagentHeaderLaysOutHorizontallyWhenSpacePermitsAndWrapsWhenNarrow() throws {
        let completed = WorkflowStageSummaryInfo(
            total: 2, running: 0, waitingApproval: 0, waitingQuestion: 0, completed: 2, failed: 0
        )
        let crowded = WorkflowStageSummaryInfo(
            total: 5, running: 1, waitingApproval: 1, waitingQuestion: 0, completed: 2, failed: 1
        )
        let horizontal = NSHostingView(
            rootView: SubagentTreeHeaderLabel(count: 2, workflowSummary: completed)
                .frame(width: 360, alignment: .leading)
        )
        horizontal.frame = NSRect(x: 0, y: 0, width: 360, height: 100)
        horizontal.layoutSubtreeIfNeeded()
        let singleLineHeight = horizontal.fittingSize.height

        let narrow = NSHostingView(
            rootView: SubagentTreeHeaderLabel(count: 5, workflowSummary: crowded)
                .frame(width: 140, alignment: .leading)
        )
        narrow.frame = NSRect(x: 0, y: 0, width: 140, height: 100)
        narrow.layoutSubtreeIfNeeded()
        let wrappedHeight = narrow.fittingSize.height

        XCTAssertLessThan(singleLineHeight, 26, "Subagent count and summary pills should fit on one row when horizontal space permits")
        XCTAssertGreaterThan(wrappedHeight, singleLineHeight + 10, "Crowded summary pills should fall back to stacked lines when narrow")

        let child = SubagentInfo(
            id: "child-1", parentId: "parent-1", name: "worker", task: "Check layout", status: "done",
            updatedMs: 1_000, hostId: "mini", sessionId: "child-session", machine: "wen-mini",
            provider: "pi", connected: true, delegationPolicy: nil, inheritedFromParent: false,
            role: nil, label: nil
        )
        let secondChild = SubagentInfo(
            id: "child-2", parentId: "parent-1", name: "reviewer", task: "Verify docs", status: "done",
            updatedMs: 1_000, hostId: "mini", sessionId: "child-session-2", machine: "wen-mini",
            provider: "pi", connected: true, delegationPolicy: nil, inheritedFromParent: false,
            role: nil, label: nil
        )
        var snapshot = try fixture()
        var piSession = try XCTUnwrap(snapshot.hostConnections[0].sessions.first)
        piSession.id = "pi-subagents"
        piSession.provider = "pi"
        piSession.title = "拉取 html review 文档"
        piSession.preview = "已拉取并整理为纯文本文件"
        piSession.status = "done"
        piSession.subagents = [child, secondChild]
        piSession.workflowSummary = completed
        snapshot.hostConnections[0].sessions.append(piSession)
        snapshot.workspaceSessionOrder.append(key("studio", "pi-subagents"))
        let model = ClientModel()
        model.accept(snapshot)
        let row = try XCTUnwrap(listing(snapshot).rows(for: .all).first { $0.id == key("studio", "pi-subagents") })
        let rowView = NSHostingView(
            rootView: SessionIslandRow(
                model: model, row: row, selected: false, canHandoff: false,
                open: {}, handoff: {}, archive: {}, delete: {}
            )
            .padding(12)
            .frame(width: 440, alignment: .leading)
            .background(SessionIslandStyle.background)
            .preferredColorScheme(.dark)
        )
        rowView.appearance = NSAppearance(named: .darkAqua)
        rowView.frame = NSRect(x: 0, y: 0, width: 440, height: 140)
        rowView.layoutSubtreeIfNeeded()
        let fitted = rowView.fittingSize
        rowView.frame = NSRect(x: 0, y: 0, width: 440, height: fitted.height)
        rowView.layoutSubtreeIfNeeded()
        var plain = row.session
        plain.subagents = []
        plain.workflowSummary = nil
        let plainRow = SessionIslandSession(host: row.host, session: plain, connection: row.connection, activity: row.activity)
        let plainView = NSHostingView(rootView: SessionIslandRow(
            model: model, row: plainRow, selected: false, canHandoff: false,
            open: {}, handoff: {}, archive: {}, delete: {}
        ).padding(12).frame(width: 440, alignment: .leading))
        plainView.frame = rowView.frame
        plainView.layoutSubtreeIfNeeded()
        XCTAssertEqual(fitted.height, plainView.fittingSize.height, accuracy: 1,
                       "Tasks must not add a disclosure or stage strip below a session")
        XCTAssertEqual(fitted.height, SessionIslandRow.fixedHeight + 24, accuracy: 1,
                       "Session row height must stay fixed at 52pt plus 24pt vertical padding")
        try attachSnapshot(rowView, name: "session-island-subagent-row")
    }

    @MainActor
    func testPreviewJumpOpensChatInTheSameIslandAndPreservesDraft() async throws {
        var snapshot = try presentationFixture()
        snapshot.selectedSession = "shared"
        snapshot.sessions = snapshot.hostConnections[0].sessions
        snapshot.conversationContext = "studio/shared"
        let core = SessionIslandChatFixture(snapshot)
        let model = ClientModel(core: core)
        model.accept(snapshot)
        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        let controller = SessionIslandController(content: WorkspaceView(
            model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}
        ), animateTransitions: false)
        controller.showCollapsed()
        controller.showPreview()
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? SessionIslandPanel }.first {
            !existingWindows.contains(ObjectIdentifier($0)) && $0.identifier == SessionIslandController.windowID
        })
        defer {
            panel.identifier = nil
            panel.close()
            withExtendedLifetime(controller) {}
        }
        try await Task.sleep(for: .milliseconds(150))
        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.presentation, .preview)
        XCTAssertFalse(model.isViewingConversation)
        let workspace = try workspaceView(in: panel)
        // Row 5 in workspaceSessionOrder is mini/shared (header 48 + controls 42 + 5 * 54 + 26 = 386).
        try clickFromWorkspaceTop(x: workspace.bounds.midX, down: 386, in: panel)
        let editor = try await waitForComposer(in: panel)
        let target = key("mini", "shared")
        XCTAssertEqual(panel.presentation, .interactive)
        XCTAssertEqual(core.opened, [target])
        XCTAssertEqual(model.snapshot?.selectedHost, target.hostId)
        XCTAssertEqual(model.snapshot?.selectedSession, target.sessionId)
        XCTAssertEqual(model.selectedSession?.provider, "antigravity")
        XCTAssertTrue(model.isViewingConversation)
        XCTAssertEqual(model.chatEntries.count, 3)
        XCTAssertTrue(editor.window === panel)

        let draft = "请先把三段长视频的回归结果整理成表格。"
        editor.insertText(draft, replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(model.draft, draft)
        controller.collapseWorkspace(animated: false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(panel.presentation, .collapsed)
        XCTAssertNil(editor.window)
        controller.showWorkspace()
        let reopened = try await waitForComposer(in: panel)
        XCTAssertTrue(panel.contentView === content)
        XCTAssertTrue(reopened.window === panel)
        XCTAssertTrue(model.isViewingConversation)
        XCTAssertEqual(model.draft, draft)
        XCTAssertEqual(reopened.string, draft)
        XCTAssertEqual(core.opened, [target])
        try attachSnapshot(content, name: "session-island-chat")
    }

    @MainActor
    func testInlineInboxReturnsToSearchAndChatAndDoesNotReadTheHiddenConversation() async throws {
        var snapshot = try presentationFixture()
        snapshot.unreadCount = 2
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        let notices = [
            AgentNoticeInfo(id: "render-ready", hostId: "mini", sessionId: "shared",
                            title: "字幕编辑器预览回归已完成", kind: .completed, createdMs: now - 360_000,
                            read: false, alerted: true, hostLabel: "wen-mini"),
            AgentNoticeInfo(id: "previous-question", hostId: "studio", sessionId: "shared",
                            title: "会话面板键盘导航复查", kind: .question, createdMs: now - 2_700_000,
                            read: false, alerted: true, question: "需要把搜索焦点移到标题吗？", hostLabel: "wen-h255"),
            AgentNoticeInfo(id: "old-release", hostId: "runner", sessionId: "shared",
                            title: "上周安装包检查结束", kind: .completed, createdMs: now - 7_200_000,
                            read: true, alerted: true, hostLabel: "linux-dev")
        ]
        let core = SessionIslandChatFixture(snapshot, notices: notices)
        let model = ClientModel(core: core)
        model.accept(snapshot)
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        let controller = SessionIslandController(content: WorkspaceView(
            model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}
        ), animateTransitions: false)
        model.isWorkspaceSessionVisible = { [weak controller, weak model] host, session in
            controller?.isWorkspaceFocused == true && model?.isViewingConversation == true
                && model?.snapshot?.selectedHost == host && model?.snapshot?.selectedSession == session
        }
        if !NSApp.isActive {
            let activating = expectation(forNotification: NSApplication.didBecomeActiveNotification, object: NSApp)
            NSApp.activate()
            await fulfillment(of: [activating], timeout: 3)
        }
        controller.showWorkspace()
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? SessionIslandPanel }.first {
            $0.identifier == SessionIslandController.windowID && !existing.contains(ObjectIdentifier($0))
        })
        defer {
            panel.identifier = nil
            panel.close()
            withExtendedLifetime(controller) {}
        }
        if !panel.isKeyWindow {
            let focusing = expectation(forNotification: NSWindow.didBecomeKeyNotification, object: panel)
            panel.makeKeyAndOrderFront(nil)
            await fulfillment(of: [focusing], timeout: 3)
        }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(NSApp.isActive && panel.isKeyWindow)
        let workspace = try workspaceView(in: panel)
        let rootView = try XCTUnwrap(panel.contentView)
        let childCount = panel.childWindows?.count ?? 0
        XCTAssertFalse(textFields(in: workspace).contains { $0.isEditable })
        try clickFromWorkspaceTop(x: workspace.bounds.width - 169, down: 25, in: panel)
        try await Task.sleep(for: .milliseconds(100))
        let searchField = try XCTUnwrap(textFields(in: workspace).first { $0.isEditable })
        XCTAssertTrue(panel.makeFirstResponder(searchField))
        let search = try XCTUnwrap(searchField.currentEditor() as? NSTextView)
        search.insertText("字幕编辑器", replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        try await Task.sleep(for: .milliseconds(120))
        let notificationsLoaded = core.notificationLoadCount
        try clickFromWorkspaceTop(x: workspace.bounds.width - 134, down: 25, in: panel)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertGreaterThan(core.notificationLoadCount, notificationsLoaded)
        XCTAssertTrue(panel.contentView === rootView)
        XCTAssertEqual(panel.childWindows?.count ?? 0, childCount)
        XCTAssertNil(panel.attachedSheet)
        XCTAssertFalse(model.isViewingConversation)
        try attachSnapshot(rootView, name: "session-island-inbox")

        try inboxBackButton(in: panel).performClick(nil)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(textFields(in: workspace).contains { $0.stringValue == "字幕编辑器" })
        XCTAssertFalse(model.isViewingConversation)
        // Only mini/shared matches "字幕编辑器" under .all (.title sort order); click the first filtered session row.
        try clickFromWorkspaceTop(x: workspace.bounds.midX, down: 158, in: panel)
        let composer = try await waitForComposer(in: panel)
        let draft = "确认快捷预览的回归样本都已覆盖。"
        XCTAssertTrue(panel.makeFirstResponder(composer))
        composer.insertText(draft, replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.snapshot?.selectedHost, "mini")
        XCTAssertTrue(model.isViewingConversation)
        let reads = core.readCount

        // Row 2 right-aligned action slots for antigravity session: [inbox] [swarm] [desktop] [more] -> inbox center is ~137pt from right, 55pt down.
        try clickFromWorkspaceTop(x: workspace.bounds.width - 137, down: 55, in: panel)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(model.isViewingConversation)
        XCTAssertFalse(panel.firstResponder === composer)
        XCTAssertTrue(panel.firstResponder === (try inboxBackButton(in: panel)))
        XCTAssertEqual(core.readCount, reads)
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53
        ))
        panel.sendEvent(escape)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertTrue(model.isViewingConversation)
        XCTAssertTrue(mountedComposer(in: panel.contentView, window: panel) === composer)
        XCTAssertEqual(composer.string, draft)
        XCTAssertEqual(model.draft, draft)
        XCTAssertEqual(core.opened, [key("mini", "shared")])

        try clickFromWorkspaceTop(x: 29, down: 25, in: panel)
        try await Task.sleep(for: .milliseconds(120))
        try clickFromWorkspaceTop(x: workspace.bounds.width - 29, down: 65, in: panel)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(textFields(in: workspace).contains { $0.isEditable })
        let find = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f",
            isARepeat: false, keyCode: 3
        ))
        panel.sendEvent(find)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(textFields(in: workspace).first { $0.isEditable }?.stringValue, "")
    }

    @MainActor
    private func workspaceView(in panel: NSWindow) throws -> NSView {
        try XCTUnwrap(panel.contentViewController?.children.first?.viewIfLoaded)
    }

    @MainActor
    private func clickFromWorkspaceTop(x: CGFloat, down: CGFloat, in panel: NSWindow) throws {
        try click(workspacePoint(x: x, down: down, in: panel), in: panel)
    }

    @MainActor
    private func workspacePoint(x: CGFloat, down: CGFloat, in panel: NSWindow) throws -> NSPoint {
        let workspace = try workspaceView(in: panel)
        workspace.layoutSubtreeIfNeeded()
        let y = workspace.isFlipped ? workspace.bounds.minY + down : workspace.bounds.maxY - down
        return workspace.convert(NSPoint(x: workspace.bounds.minX + x, y: y), to: nil)
    }

    @MainActor
    private func inboxBackButton(in panel: NSWindow) throws -> NSButton {
        let root = try XCTUnwrap(panel.contentView)
        let point = try workspacePoint(x: 29, down: 25, in: panel)
        let button = try XCTUnwrap(inboxBackButton(in: root))
        XCTAssertTrue(button.bounds.contains(button.convert(point, from: nil)))
        return button
    }

    @MainActor
    private func inboxBackButton(in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.accessibilityIdentifier() == "workspace-inbox-back" { return button }
        return view.subviews.lazy.compactMap { self.inboxBackButton(in: $0) }.first
    }

    @MainActor
    private func textFields(in view: NSView) -> [NSTextField] {
        if let field = view as? NSTextField { return [field] }
        return view.subviews.flatMap { textFields(in: $0) }
    }

    @MainActor
    private func click(_ point: NSPoint, in window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 0
            ))
            window.sendEvent(event)
        }
    }

    @MainActor
    private func waitForComposer(in window: NSWindow) async throws -> ComposerTextView {
        for _ in 0..<40 {
            window.contentView?.layoutSubtreeIfNeeded()
            if let editor = mountedComposer(in: window.contentView, window: window) { return editor }
            try await Task.sleep(for: .milliseconds(25))
        }
        return try XCTUnwrap(mountedComposer(in: window.contentView, window: window))
    }

    @MainActor
    private func mountedComposer(in view: NSView?, window: NSWindow) -> ComposerTextView? {
        if let editor = view as? ComposerTextView, editor.window === window { return editor }
        return view?.subviews.lazy.compactMap { self.mountedComposer(in: $0, window: window) }.first
    }

    @MainActor
    func testRendersTheSessionIslandInItsWindow() async throws {
        let suite = "Kite.SessionIslandPresentation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ClientModel(defaults: defaults)
        let snapshot = try presentationFixture()
        model.accept(snapshot)
        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        let controller = SessionIslandController(content: WorkspaceView(
            model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}
        ), animateTransitions: false)
        controller.showWorkspace()
        let window = try XCTUnwrap(NSApp.windows.first {
            !existingWindows.contains(ObjectIdentifier($0)) && $0.identifier == SessionIslandController.windowID && $0.isVisible
        })
        defer {
            window.identifier = nil
            window.close()
            withExtendedLifetime(controller) {}
        }
        try await Task.sleep(for: .milliseconds(300))
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(view.bounds.width, 280)
        XCTAssertGreaterThan(view.bounds.height, 440, "Recent includes the completed and disconnected fixture sessions")
        try attachSnapshot(view, name: "session-island")
        let fullHeight = window.frame.height
        let top = window.frame.maxY
        var shorter = snapshot
        shorter.revision += 1
        let visible = key("studio", "shared")
        shorter.workspaceSessionOrder = [visible]
        shorter.pendingActions = []
        shorter.pendingActionCount = 0
        for index in shorter.hostConnections.indices {
            let host = shorter.hostConnections[index].hostId
            shorter.hostConnections[index].sessions.removeAll {
                key(host, $0.id) != visible
            }
        }
        model.accept(shorter)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertLessThan(window.frame.height, fullHeight - 100)
        XCTAssertEqual(window.frame.maxY, top, accuracy: 1)
        view.layoutSubtreeIfNeeded()
        try attachSnapshot(view, name: "session-island-one")
        shorter.revision += 1
        shorter.workspaceSessionOrder = []
        for index in shorter.hostConnections.indices { shorter.hostConnections[index].sessions = [] }
        model.accept(shorter)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertLessThan(window.frame.height, fullHeight - 100)
        XCTAssertEqual(window.frame.maxY, top, accuracy: 1)
    }

    @MainActor
    private func listing(_ snapshot: CoreSnapshot, archived: Bool = false, provider: String? = nil, search: String = "") -> SessionIslandList {
        SessionIslandList(snapshot: snapshot, archived: archived, provider: provider, search: search, providerName: HarnessIcon.name(for:)) {
            $0.host.localizedCaseInsensitiveContains($1)
        }
    }

    private func key(_ host: String, _ session: String) -> WorkspaceSessionKey {
        WorkspaceSessionKey(hostId: host, sessionId: session)
    }

    private func presentationFixture() throws -> CoreSnapshot {
        var snapshot = try fixture()
        snapshot.pendingActions = snapshot.pendingActions.filter {
            ($0.hostId == "studio" && $0.kind == .question) || $0.hostId == "mini"
        }
        snapshot.pendingActionCount = UInt32(snapshot.pendingActions.count)
        return snapshot
    }

    private func fixture() throws -> CoreSnapshot {
        let core = try KiteCore(secretStore: SessionIslandFixtureSecrets(), observer: SessionIslandFixtureObserver())
        var snapshot = try core.snapshot()
        snapshot.initialized = true
        snapshot.revision += 1

        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        func session(_ id: String, _ provider: String, _ title: String, _ preview: String, _ status: String, age: Int64) -> SessionInfo {
            SessionInfo(id: id, provider: provider, title: title, preview: preview, cwd: nil, archived: false,
                        updatedMs: now - age * 1000, agentId: nil, status: status, recorded: true,
                        subagents: [], subagentsError: false)
        }
        func host(_ id: String, _ name: String) -> HostRecord {
            HostRecord(id: id, host: name, port: 22, username: "fixture", terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        }
        func action(_ host: HostRecord, _ session: SessionInfo, _ kind: InboxPendingActionKind) -> InboxPendingActionInfo {
            InboxPendingActionInfo(hostId: host.id, hostLabel: host.host, sessionId: session.id, sessionTitle: session.title,
                                   provider: session.provider, kind: kind, summary: session.preview, updatedMs: session.updatedMs)
        }

        let studio = host("studio", "wen-h255")
        let mini = host("mini", "wen-mini")
        let runner = host("runner", "linux-dev")
        let codex = session("shared", "codex", "[验收] 会话列表与聊天切换", "已跑通会话导航，正在检查多屏和键盘焦点", "working", age: 12)
        let claude = session("claude", "claude", "[待决] Sigma 挑战图改做 11 月回顾", "两版封面已完成，等你定下标题与主视觉", "question", age: 360)
        let antigravity = session("shared", "antigravity", "[开发] 字幕编辑器快速预览", "已完成时间轴联动，正在回归长视频预览", "starting", age: 130)
        let deepseek = session("review", "dsh", "[审阅] 媒体处理依赖升级", "申请读取变更记录并对比两份锁文件", "working", age: 720)
        let notes = session("notes", "ply", "海外版演示脚本与字幕", "三段脚本和英文字幕已对齐，等下一轮彩排", "done", age: 2_520)
        let offline = session("shared", "codex", "周五发布候选核对", "重新连接后继续检查安装包和版本说明", "question", age: 10_800)
        var archive = session("archive", "claude", "已封存的试演记录", "归档预览", "done", age: 43_200)
        archive.archived = true
        var child = session("child", "ply", "核对引导文案", "页面用词检查", "working", age: 48)
        child.delegatedChild = true

        snapshot.hosts = [studio, mini, runner]
        snapshot.hostConnections = [
            HostConnectionInfo(hostId: studio.id, connection: .connected, terminalBackend: .herdrCore, resources: nil,
                               sessions: [codex, claude], selectedSession: nil, providers: [], sessionSort: .title),
            HostConnectionInfo(hostId: mini.id, connection: .connected, terminalBackend: .herdrCore, resources: nil,
                               sessions: [antigravity, deepseek, notes, archive, child], selectedSession: nil,
                               providers: [], sessionSort: .title),
            HostConnectionInfo(hostId: runner.id, connection: .disconnected, terminalBackend: .none, resources: nil,
                               sessions: [offline], selectedSession: nil, providers: [], sessionSort: .title)
        ]
        snapshot.workspaceSessionSort = .title
        snapshot.workspaceSessionOrder = [
            key("mini", "notes"), key("studio", "claude"), key("studio", "shared"), key("mini", "review"),
            key("runner", "shared"), key("mini", "shared"), key("mini", "archive"), key("mini", "child")
        ]
        snapshot.pendingActions = [
            action(studio, claude, .approval), action(studio, claude, .question),
            action(mini, deepseek, .approval), action(runner, offline, .question)
        ]
        snapshot.pendingActionCount = 3
        snapshot.selectedHost = studio.id
        snapshot.connection = .connected
        return snapshot
    }

    @MainActor
    private func attachSnapshot(_ view: NSView, name: String) throws {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/presentation")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appendingPathComponent("\(name).png"), options: .atomic)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private final class SessionIslandFixtureSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Session island fixtures must not create identities")
    }
}

private final class SessionIslandFixtureObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}

private final class SessionIslandChatFixture: KiteCore, @unchecked Sendable {
    private let lock = NSLock()
    private var state: CoreSnapshot
    private let notices: [AgentNoticeInfo]
    private var opens: [WorkspaceSessionKey] = []
    private var reads = 0
    private var notificationLoads = 0

    init(_ snapshot: CoreSnapshot, notices: [AgentNoticeInfo] = []) {
        state = snapshot
        self.notices = notices
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError("The session-island fixture has no Rust handle") }

    var opened: [WorkspaceSessionKey] { lock.withLock { opens } }
    var readCount: Int { lock.withLock { reads } }
    var notificationLoadCount: Int { lock.withLock { notificationLoads } }
    override func snapshot() throws -> CoreSnapshot { lock.withLock { state } }
    override func notifications() -> [AgentNoticeInfo] {
        lock.withLock {
            notificationLoads += 1
            return notices
        }
    }
    override func markSessionNotificationsRead(hostId: String, sessionId: String) async throws { lock.withLock { reads += 1 } }
    override func acknowledgeNotifications(readIds: [String], alertedIds: [String]) async throws { lock.withLock { reads += readIds.count } }

    override func subscribeSwarm(hostId: String, sessionId: String, expanded: Bool) throws -> SwarmFeed? {
        nil
    }

    override func antigravitySwarm(hostId: String, sessionId: String, etag: String?, before: UInt32?) async throws -> SwarmSnapshotInfo {
        SwarmSnapshotInfo(status: .empty, etag: "", swarmId: "", title: "", conversationId: sessionId,
                          currentMember: "", headSeq: 0, finished: false, updatedMs: 0,
                          goal: nil, headline: "", phase: nil,
                          counts: SwarmCountsInfo(active: 0, waiting: 0, killed: 0, doneTasks: 0, totalTasks: 0),
                          channels: [], members: [], threads: [], alerts: [], messages: [],
                          messagesOffset: 0, totalMessages: 0, unreadAfterSeq: 0, edges: [])
    }

    override func openWorkspaceSession(hostId: String, sessionId: String) async throws {
        try lock.withLock {
            guard let workspace = state.hostConnections.first(where: { $0.hostId == hostId }),
                  let session = workspace.sessions.first(where: { $0.id == sessionId }) else {
                throw CocoaError(.fileNoSuchFile)
            }
            opens.append(WorkspaceSessionKey(hostId: hostId, sessionId: sessionId))
            let agent = "\(hostId)-agent"
            state.selectedHost = hostId
            state.selectedSession = sessionId
            state.selectedAgent = agent
            state.sessions = workspace.sessions
            state.connection = workspace.connection
            state.agents = [AgentInfo(id: agent, name: nil, agent: session.provider, title: nil, status: "idle", paneId: "fixture",
                                      cwd: nil, canPause: false, launchPending: false, managedReady: true)]
            state.providers = [ProviderInfo(id: session.provider, managedChat: true, models: true, attachments: true,
                                             skills: false, usage: false, pause: false, terminal: true, release: true)]
            state.conversationContext = "\(hostId)/\(sessionId)"
            state.conversationAvailable = true
            state.conversationRevision += 1
            state.agentPause = .running
            state.composer.ready = true
            state.revision += 1
        }
    }

    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        guard context == "mini/shared" else {
            return ConversationDeltaInfo(context: context, revision: revision, reset: false, edits: [])
        }
        let messages: [(ItemRole, String)] = [
            (.user, "帮我检查字幕编辑器的快速预览。重点看跳转时间轴后，字幕能不能跟上画面。"),
            (.assistant, "短视频的跳转已通过。我在 30 分钟样本中发现首帧有时会沿用上一条字幕，正在定位。"),
            (.assistant, "已补上拖动时间轴后的刷新，接下来会用三段长视频复查。")
        ]
        let items = messages.enumerated().map { index, message in
            ItemInfo(id: "preview-\(index)", role: message.0, blocks: [.text(text: message.1)], intermediate: false, origin: nil)
        }
        return ConversationDeltaInfo(context: context, revision: max(1, revision), reset: true,
                                     edits: [ConversationEditInfo(at: 0, remove: 0, items: items)])
    }
}
