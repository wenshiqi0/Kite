import SwiftUI
import XCTest
@testable import Kite

final class WorkspaceManagementTests: XCTestCase {
    func testStandaloneSelectionKeepsPermissionAndClearsOnlyDependentFields() {
        var choice = StandaloneDefaultsInfo(provider: "codex", model: "first", effort: "high", policy: "strict")
        choice.selectModel("first", using: "antigravity")
        XCTAssertEqual(choice.effort, "high")
        choice.selectModel("second", using: "antigravity")
        XCTAssertNil(choice.effort)
        choice.effort = "low"
        choice.selectProvider("pi")
        XCTAssertNil(choice.model)
        XCTAssertNil(choice.effort)
        XCTAssertEqual(choice.policy, "strict")
        choice.selectProvider(nil)
        XCTAssertNil(choice.provider)
    }

    func testStandalonePickerPinsOnlyExplicitChoicesAndKeepsPolicy() {
        var draft = StandaloneDefaultsInfo.empty
        draft.policy = "human_in_the_loop"
        draft.selectModel("", using: "antigravity")
        draft.selectEffort(nil, using: "antigravity")
        XCTAssertNil(draft.provider)
        draft.selectEffort("high", using: "antigravity")
        XCTAssertEqual(draft.provider, "antigravity")
        XCTAssertNil(draft.model)
        draft.selectProvider(nil)
        draft.selectModel("gemini-4-carbon", using: "antigravity")
        XCTAssertEqual(draft.provider, "antigravity")
        XCTAssertNil(draft.effort)
        draft.selectEffort("high", using: "antigravity")
        draft.selectModel("gemini-4-carbon", using: "antigravity")
        XCTAssertEqual(draft.effort, "high")
        draft.selectProvider("codex")
        XCTAssertEqual(draft.policy, "human_in_the_loop")
        XCTAssertNil(draft.model)
        XCTAssertNil(draft.effort)
    }

    func testStandalonePickerDisplaysRealModelNamesAndModelSpecificDefaults() {
        let item = StandaloneProviderInfo(provider: "antigravity", model: "neon", effort: "xhigh", models: [
            ChatModelInfo(model: "neon", name: "Gemini Neon", description: "", efforts: ["high", "xhigh"],
                          defaultEffort: "high", modalities: []),
            ChatModelInfo(model: "carbon", name: "Gemini Carbon", description: "", efforts: ["medium", "high"],
                          defaultEffort: "medium", modalities: [])
        ])
        XCTAssertEqual(item.defaultReasoning(for: nil), "xhigh")
        XCTAssertNil(item.defaultReasoning(for: "carbon"))
        XCTAssertNil(item.defaultReasoning(for: "other"))
        XCTAssertEqual(item.label(for: "carbon"), "Gemini Carbon")
        XCTAssertEqual(item.label(for: "saved-model"), "saved-model")
    }

    @MainActor
    func testStandaloneMenusWorkWithNoExplicitProvider() async throws {
        let models = [
            ChatModelInfo(model: "neon", name: "Gemini Neon", description: "", efforts: ["high", "xhigh"],
                          defaultEffort: "xhigh", modalities: []),
            ChatModelInfo(model: "carbon", name: "Gemini Carbon", description: "", efforts: ["medium", "high"],
                          defaultEffort: "medium", modalities: [])
        ]
        let info = StandaloneSettingsInfo(defaults: .empty, defaultProvider: "antigravity", providers: [
            StandaloneProviderInfo(provider: "antigravity", model: "neon", effort: "xhigh", models: models),
            StandaloneProviderInfo(provider: "pi", model: nil, effort: nil, models: [])
        ])
        let state = StandaloneMenuFixture()
        let fields = StandaloneSettingsFields(info: info, draft: Binding(
            get: { state.draft }, set: { state.draft = $0 }
        ))
        let (window, view) = mount(fields, size: NSSize(width: 480, height: 420))
        defer { window.close() }
        func containing(_ title: String, in root: NSView) -> NSPopUpButton? {
            if let button = root as? NSPopUpButton, button.itemTitles.contains(title) { return button }
            for child in root.subviews {
                if let found = containing(title, in: child) { return found }
            }
            return nil
        }
        func choose(_ title: String) throws {
            let button = try XCTUnwrap(containing(title, in: view))
            let menu = try XCTUnwrap(button.menu)
            menu.performActionForItem(at: button.indexOfItem(withTitle: title))
        }
        try await wait(for: "default provider model menu") { containing("Gemini Carbon", in: view) != nil }
        try choose(effortLabel("high"))
        try choose("Gemini Neon")
        XCTAssertEqual(state.draft.model, "neon")
        XCTAssertEqual(state.draft.effort, "high")
        try choose(String(format: tr("standalone_model_default"), "Gemini Neon"))
        XCTAssertNil(state.draft.model)
        XCTAssertEqual(state.draft.effort, "high")
        try choose("Gemini Carbon")
        XCTAssertNil(state.draft.effort)
        try await wait(for: "model-specific efforts") { containing(effortLabel("medium"), in: view) != nil }
        XCTAssertNil(containing(effortLabel("xhigh"), in: view))
        XCTAssertEqual(containing(effortLabel("medium"), in: view)?.titleOfSelectedItem, tr("standalone_host_default"))
        XCTAssertEqual(state.draft.provider, "antigravity")
        XCTAssertEqual(state.draft.model, "carbon")
        try choose(effortLabel("high"))
        try choose(tr("standalone_strict"))
        XCTAssertEqual(state.draft.effort, "high")
        try choose(providerLabel("pi"))
        XCTAssertEqual(state.draft, StandaloneDefaultsInfo(provider: "pi", model: nil, effort: nil, policy: "strict"))
    }

    @MainActor
    func testChatMemoryWarningOnlyDrawsItsForeground() throws {
        for critical in [false, true] {
            let warning = WorkspaceHostResources.Warning(title: "resource_host_memory_warning", detail: nil, critical: critical)
            let hint = ChatResourceWarning(warning: warning) {}
            let renderer = ImageRenderer(content: hint.fixedSize().environment(\.colorScheme, .dark))
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            var visible = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    let alpha = try XCTUnwrap(bitmap.colorAt(x: x, y: y)).alphaComponent
                    if alpha > 0.05 { visible += 1 }
                }
            }
            XCTAssertGreaterThan(visible, 0)
            XCTAssertLessThan(visible, bitmap.pixelsHigh * bitmap.pixelsWide / 2)
        }
    }

    func testResourceAdmissionAndMemoryLimitUseAndroidRules() {
        var resources = profile()
        XCTAssertFalse(WorkspaceHostResources.canStart(nil))
        XCTAssertTrue(WorkspaceHostResources.canStart(resources))
        XCTAssertNil(WorkspaceHostResources.warning(resources))
        resources.limitEnforced = false
        XCTAssertFalse(WorkspaceHostResources.canStart(resources))
        XCTAssertEqual(WorkspaceHostResources.warning(resources)?.title, "resource_protection_unavailable")
        resources.budgetSupported = false
        resources.agentMemoryLimitBytes = 0
        XCTAssertTrue(WorkspaceHostResources.canStart(resources))
        XCTAssertNil(WorkspaceHostResources.warning(resources))
        resources.memoryPressure = .warning
        resources.reason = .hostMemory
        XCTAssertEqual(WorkspaceHostResources.warning(resources)?.title, "resource_host_memory_warning")
        XCTAssertEqual(WorkspaceHostResources.warning(resources)?.critical, false)
        resources.memoryPressure = .normal
        resources.reason = .none
        resources.budgetSupported = true
        resources.agentMemoryLimitBytes = 8 * 1_073_741_824
        resources.limitEnforced = true
        resources.available = false
        XCTAssertFalse(WorkspaceHostResources.canStart(resources))
        XCTAssertEqual(WorkspaceHostResources.warning(resources)?.title, "resource_unavailable")
        resources.available = true
        resources.canStartAgents = false
        resources.memoryPressure = .critical
        resources.reason = .startupReservation
        XCTAssertFalse(WorkspaceHostResources.canStart(resources))
        XCTAssertEqual(WorkspaceHostResources.warning(resources)?.title, "resource_start_paused")
        XCTAssertEqual(WorkspaceHostResources.warning(resources)?.critical, true)
        XCTAssertEqual(WorkspaceHostResources.budgetBytes(" 0.25 "), 268_435_456)
        XCTAssertEqual(WorkspaceHostResources.budgetBytes("1024"), 1_099_511_627_776)
        XCTAssertEqual(WorkspaceHostResources.budgetBytes(WorkspaceHostResources.budgetInput(2_684_354_560)), 2_684_354_560)
        for input in ["", "NaN", "Infinity", "0.249", "1024.01"] {
            XCTAssertNil(WorkspaceHostResources.budgetBytes(input), input)
        }
    }

    func testDeletionAndTerminalStayBoundToAnExactTarget() throws {
        let original = WorkspaceSessionKey(hostId: "fixture-one", sessionId: "shared")
        let archived = WorkspaceSessionKey(hostId: "fixture-two", sessionId: "shared")
        let releaseTarget = WorkspaceHostTarget(id: archived.hostId, name: "fixture-two.local")
        var state = try fixture()
        XCTAssertEqual(original.session(in: state)?.archived, false)
        XCTAssertEqual(archived.session(in: state)?.archived, true)
        XCTAssertTrue(original.isAvailable(in: state))
        XCTAssertTrue(archived.isAvailable(in: state))
        XCTAssertTrue(original.isSelected(in: state))
        XCTAssertFalse(archived.isSelected(in: state))
        XCTAssertTrue(releaseTarget.canReleaseArchived(in: state))
        state.hostConnections[1].providers[0].release = false
        XCTAssertFalse(releaseTarget.canReleaseArchived(in: state))

        let terminal = try XCTUnwrap(WorkspaceTerminalTarget(session: original, state: state))
        XCTAssertTrue(terminal.canSend(in: state))
        XCTAssertNil(WorkspaceTerminalTarget(session: archived, state: state))
        state.selectedHost = archived.hostId
        XCTAssertFalse(terminal.matches(state))
        state.selectedHost = original.hostId
        state.conversationContext = "replaced-context"
        XCTAssertFalse(terminal.canSend(in: state))
        state.conversationContext = "fixture-one/shared"
        state.selectedAgent = "replaced-agent"
        XCTAssertFalse(terminal.canSend(in: state))
        state.selectedAgent = "fixture-agent"
        state.hostConnections[0].providers[0].terminal = false
        XCTAssertNil(WorkspaceTerminalTarget(session: original, state: state))
        state.hostConnections[0].sessions = []
        XCTAssertFalse(original.isAvailable(in: state))
        XCTAssertTrue(archived.isAvailable(in: state))
        XCTAssertEqual(WorkspaceTerminalKey.allCases.map(\.rawValue), ["Up", "Down", "Enter", "Escape", "Tab"])
    }

    @MainActor
    func testOnlyConfirmationDeletesTheArchivedSessionOnTheRequestedHost() async throws {
        let state = try fixture()
        let core = WorkspaceManagementFixtureCore(state)
        let model = ClientModel(core: core)
        model.accept(state)
        let key = WorkspaceSessionKey(hostId: "fixture-two", sessionId: "shared")
        let session = try XCTUnwrap(key.session(in: state))
        let target = WorkspaceSessionDeletion(key: key, title: session.title, hostName: "fixture-two.local")
        let operation = WorkspaceManagementOperation()
        var dismissals = 0
        let keepSelection = { XCTFail("Deleting another host's session must preserve the current selection") }
        target.respond(.cancel, model: model, operation: operation, onDeletedSelection: keepSelection) { dismissals += 1 }
        XCTAssertEqual(dismissals, 1)
        XCTAssertEqual(core.calls, [])

        target.respond(.confirm, model: model, operation: operation, onDeletedSelection: keepSelection) { dismissals += 1 }
        try await wait(for: "delete completion") { dismissals == 2 }
        XCTAssertEqual(core.calls, [.delete(key)])
        XCTAssertNil(key.session(in: model.snapshot))
        XCTAssertNil(operation.failure)
        XCTAssertEqual(model.snapshot?.selectedHost, "fixture-one")
        XCTAssertEqual(model.selectedSession?.id, key.sessionId)
    }

    @MainActor
    func testReleaseAndBudgetRevalidateAtExecutionAndDisplayCoreFailures() async throws {
        let state = try fixture()
        let core = WorkspaceManagementFixtureCore(state)
        let model = ClientModel(core: core)
        model.accept(state)
        let host = WorkspaceHostTarget(id: "fixture-two", name: "fixture-two.local")
        let release = WorkspaceManagementOperation()
        let budget = WorkspaceManagementOperation()
        let releaseSucceeded: (SessionCleanupInfo) -> Void = { _ in XCTFail("Release must report failure") }
        let budgetSaved = { XCTFail("Memory budget must report failure") }
        core.update { $0.hostConnections[1].providers[0].release = false }
        host.releaseArchived(model: model, operation: release, onReleased: releaseSucceeded)
        try await wait(for: "release capability check") { release.failure == tr("archived_release_unavailable") }
        XCTAssertEqual(core.calls, [])
        core.update { $0.hostConnections[1].providers[0].release = true }
        host.releaseArchived(model: model, operation: release, onReleased: releaseSucceeded)
        try await wait(for: "release Core failure") { release.failure == "fixture release failure" }
        XCTAssertEqual(core.calls, [.release(host.id)])

        let limit = try XCTUnwrap(WorkspaceHostResources.budgetBytes("8"))
        core.update { $0.hostConnections[1].connection = .disconnected }
        host.updateResources(limit: limit, model: model, operation: budget, onUpdated: budgetSaved)
        try await wait(for: "memory budget connection check") { budget.failure == tr("resource_connect_hint") }
        XCTAssertEqual(core.calls, [.release(host.id)])
        core.update { $0.hostConnections[1].connection = .connected }
        host.updateResources(limit: limit, model: model, operation: budget, onUpdated: budgetSaved)
        try await wait(for: "memory budget Core failure") { budget.failure == "fixture budget failure" }
        XCTAssertEqual(core.calls, [.release(host.id), .budget(host.id, 8_589_934_592)])
    }

    @MainActor
    func testCompactConversationActionsOpenInPlaceAndRestoreChat() async throws {
        var state = try fixture()
        let core = WorkspaceManagementFixtureCore(state)
        let model = ClientModel(core: core)
        model.accept(state)
        let size = NSSize(width: 360, height: 510)
        let controls = SessionIslandControls()
        controls.presentation = .interactive
        let workspace = WorkspaceView(model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}, island: controls)
        let (window, view) = mount(workspace, size: size)
        defer { window.close() }
        model.requestShowActiveConversation()
        try await wait(for: "visible conversation") {
            view.layoutSubtreeIfNeeded()
            return model.isViewingConversation && self.composer(in: view) != nil
        }
        let editor = try XCTUnwrap(composer(in: view))
        model.draft = "检查工作区导航后保留这条草稿。"

        let menuButton = try XCTUnwrap(popup("chat-session-actions", in: view))
        XCTAssertGreaterThanOrEqual(menuButton.bounds.width, IconControl.hitSize)
        let menu = try XCTUnwrap(menuButton.menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        XCTAssertNil(menu.item(withTitle: swarmText("title")))
        XCTAssertNil(menu.item(withTitle: tr("new_session")), "New session was moved out of chat More menu (§3.4)")
        XCTAssertNil(menu.item(withTitle: tr("machine_settings")), "Machine settings was moved out of chat More menu (§3.4)")
        XCTAssertNotNil(menu.item(withTitle: chatExtra("turn_menu_find")))
        XCTAssertNotNil(menu.item(withTitle: tr("terminal_output")))
        XCTAssertNotNil(menu.item(withTitle: tr("archive_action")))
        XCTAssertNotNil(menu.item(withTitle: tr("delete_session_ellipsis")))
        let hosts = try XCTUnwrap(popup("workspace-hosts", in: view)?.menu)
        hosts.delegate?.menuNeedsUpdate?(hosts)
        let otherHost = try XCTUnwrap(hosts.items.first { $0.title.contains("fixture-two.local") }?.submenu)
        XCTAssertTrue(otherHost.item(withTitle: tr("open_desktop"))?.isEnabled == true)
        XCTAssertTrue(otherHost.item(withTitle: tr("release_archived_processes"))?.isEnabled == true)
        try attachSnapshot(view, name: "workspace-conversation-parity")

        let actions: [(String, NSMenu, String)] = [
            ("terminal_output", menu, "workspace-terminal-output"),
            ("delete_session_ellipsis", menu, "workspace-session-delete"),
            ("host_resources", otherHost, "workspace-host-resources"),
            ("release_archived_processes", otherHost, "workspace-release-archived")
        ]
        for (title, source, screenshot) in actions {
            try invokeMenuItem(tr(title), in: source)
            try await wait(for: screenshot) {
                view.layoutSubtreeIfNeeded()
                return !model.isViewingConversation && !editor.keyboardActive && self.pageBack(in: view) != nil
            }
            XCTAssertTrue(window.contentView === view)
            XCTAssertNil(window.attachedSheet)
            XCTAssertTrue(window.sheets.isEmpty)
            XCTAssertTrue(composer(in: view) === editor)
            XCTAssertTrue(core.calls.isEmpty)
            let pageHeight = try XCTUnwrap(controls.preferredContentSize.height)
            if title == "new_session" { XCTAssertEqual(pageHeight, 336) }
            window.setContentSize(NSSize(width: size.width, height: pageHeight))
            view.layoutSubtreeIfNeeded()
            try attachSnapshot(view, name: screenshot)
            try XCTUnwrap(pageBack(in: view)).performClick(nil)
            try await wait(for: "chat restored after \(title)") {
                view.layoutSubtreeIfNeeded()
                return model.isViewingConversation && editor.keyboardActive && self.pageBack(in: view) == nil
            }
            XCTAssertTrue(composer(in: view) === editor)
            XCTAssertEqual(model.draft, "检查工作区导航后保留这条草稿。")
            window.setContentSize(size)
        }
        XCTAssertEqual(model.snapshot?.agentOutput, state.agentOutput)

        state.revision += 1
        state.sessions[0].provider = "claude"
        state.sessions[0].archived = true
        state.hostConnections[0].sessions = state.sessions
        state.hostConnections[0].providers = [
            ProviderInfo(id: "claude", managedChat: true, models: true, attachments: true, skills: true, usage: true,
                         pause: true, terminal: false, release: true)
        ]
        model.accept(state)
        try await Task.sleep(for: .milliseconds(130))
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(popup("chat-session-actions", in: view) === menuButton)
        menu.delegate?.menuNeedsUpdate?(menu)
        XCTAssertNil(menu.item(withTitle: swarmText("title")))
        XCTAssertNil(menu.item(withTitle: tr("terminal_output")))
        XCTAssertNotNil(menu.item(withTitle: tr("restore_action")))
        XCTAssertNotNil(menu.item(withTitle: tr("delete_session_ellipsis")))
    }

    @MainActor
    func testSwarmSharesWorkspaceWithExistingChatOnWideScreens() async throws {
        var state = try fixture()
        state.sessions[0].title = "字幕编辑器交互验收"
        state.sessions[0].subagents = [
            SubagentInfo(id: "reviewer-thread", parentId: "shared", name: "审核员", task: "审核变更",
                         status: "working", updatedMs: 1, role: "reviewer"),
            SubagentInfo(id: "tester-thread", parentId: "shared", name: "测试员", task: "检查交互",
                         status: "done", updatedMs: 2)
        ]
        state.hostConnections[0].sessions = state.sessions
        state.hostConnections[0].resources = profile()
        state.conversationAvailable = true
        state.conversationRevision = 1
        state.composer.ready = true
        let messages: [(ItemRole, String)] = [
            (.user, "请检查字幕编辑器的时间轴跳转、快捷键和长视频预览。"),
            (.assistant, "我已分配两项检查。审核员正在核对快捷键和返回路径，测试员已完成 30 分钟样本的预览验证。")
        ]
        let items = messages.enumerated().map { index, message in
            ItemInfo(id: "split-\(index)", role: message.0, blocks: [.text(text: message.1)], intermediate: false, origin: nil)
        }
        let model = ClientModel(core: WorkspaceManagementFixtureCore(state, items: items))
        model.accept(state)
        let controls = SessionIslandControls()
        controls.presentation = .interactive
        let size = NSSize(width: 936, height: 630)
        let (window, view) = mount(
            WorkspaceView(model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}, island: controls)
                .frame(width: size.width, height: size.height), size: size
        )
        defer { window.close() }
        model.requestShowActiveConversation()
        try await wait(for: "visible swarm entry") {
            view.layoutSubtreeIfNeeded()
            return model.isViewingConversation && self.popup("chat-session-actions", in: view) != nil
        }
        let editor = try XCTUnwrap(composer(in: view))
        model.draft = "分栏时也保留这条草稿。"
        try toggleSwarm(in: view, window: window)
        try await wait(for: "wide swarm and visible chat") {
            view.layoutSubtreeIfNeeded()
            return controls.preferredContentSize.width == 960 && model.isViewingConversation && editor.keyboardActive
        }
        XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(composer(in: view) === editor)
        XCTAssertLessThan(editor.bounds.width, size.width / 2)
        XCTAssertEqual(model.draft, "分栏时也保留这条草稿。")
        try attachSnapshot(view, name: "workspace-chat-swarm-split")

        try toggleTasks(in: view, window: window)
        try await wait(for: "task list alongside the original chat") {
            view.layoutSubtreeIfNeeded()
            return self.pageBack(in: view) != nil && model.isViewingConversation && editor.keyboardActive
        }
        XCTAssertEqual(controls.preferredContentSize.width, 960)
        XCTAssertTrue(composer(in: view) === editor)
        XCTAssertEqual(model.draft, "分栏时也保留这条草稿。")
        try attachSnapshot(view, name: "workspace-chat-tasks-split")

        state.revision += 1
        state.sessions[0].subagents = [
            SubagentInfo(id: "delegated/fixture-two/review", parentId: "shared", name: "远端审核", task: "检查交互",
                         status: "blocked", updatedMs: 3, hostId: "fixture-two", sessionId: "review",
                         provider: "claude", connected: true)
        ]
        state.sessions[0].subagentsError = true
        state.hostConnections[0].sessions = state.sessions
        model.accept(state)
        try await Task.sleep(for: .milliseconds(130))
        let withoutSummary = try snapshot(view)
        let warningPixelsBefore = taskPanelWarningPixels(withoutSummary)
        XCTAssertGreaterThan(warningPixelsBefore, 0, "The task panel shows the unavailable notice and the blocked task")

        state.revision += 1
        state.sessions[0].workflowSummary = WorkflowStageSummaryInfo(
            total: 1, running: 0, waitingApproval: 1, waitingQuestion: 0, completed: 0, failed: 0
        )
        state.hostConnections[0].sessions = state.sessions
        model.accept(state)
        try await Task.sleep(for: .milliseconds(130))
        let withSummary = try snapshot(view)
        try attachSnapshot(withSummary, name: "workspace-chat-tasks-partial")
        // Only the stage summary changes between these frames. Its approval pill
        // must paint more warning text alongside the existing notice and row.
        XCTAssertGreaterThan(taskPanelWarningPixels(withSummary), warningPixelsBefore,
                             "The delegated approval stage should remain visible during a native read failure")

        try toggleTasks(in: view, window: window)
        try await wait(for: "ordinary width restored") { controls.preferredContentSize.width == nil }
        XCTAssertTrue(model.isViewingConversation)
        XCTAssertTrue(composer(in: view) === editor)
        XCTAssertEqual(model.draft, "分栏时也保留这条草稿。")
        XCTAssertNil(WorkspaceNavigation.panelChatWidth(in: 839))
        XCTAssertEqual(WorkspaceNavigation.panelChatWidth(in: 840), 420)
    }

    @MainActor
    func testDesktopDiagnosticsRelinquishesControlAndBlocksNewTakeoverUntilClosed() async throws {
        var state = try fixture()
        state.desktop.status = .streaming
        let core = WorkspaceManagementFixtureCore(state)
        let model = ClientModel(core: core)
        model.accept(state)
        model.gainedFocus()
        model.takeover(true)
        try await wait(for: "enter desktop operation") { core.calls == [.takeover("fixture-one", true)] }
        model.accept(try core.snapshot())
        XCTAssertTrue(model.desktopOperating)

        model.setDesktopDiagnosticsVisible(true)
        model.takeover(true)
        try await wait(for: "release desktop operation") { core.calls.count == 2 }
        XCTAssertEqual(core.calls, [.takeover("fixture-one", true), .takeover("fixture-one", false)])
        XCTAssertFalse(model.desktopOperating)
        model.setDesktopDiagnosticsVisible(false)
        model.accept(try core.snapshot())
        XCTAssertFalse(model.desktopOperating)
        model.takeover(true)
        try await wait(for: "explicitly re-enter desktop operation") { core.calls.count == 3 }
        XCTAssertEqual(core.calls.last, .takeover("fixture-one", true))
    }

    func testControlRoomReopensExistingPageAndRetainsItsReturnLocation() {
        let host = WorkspaceHostTarget(id: "fixture", name: "Fixture")
        var navigation = WorkspaceNavigation()
        navigation.open(.newSession)
        navigation.open(.controlRoom)
        navigation.open(.resources(host))
        navigation.open(.controlRoom)
        XCTAssertEqual(navigation.pages.map(\.id), [.newSession, .controlRoom])
        navigation.back(from: .resources(host.id))
        XCTAssertEqual(navigation.top?.id, .controlRoom)
        navigation.back(from: .controlRoom)
        XCTAssertEqual(navigation.top?.id, .newSession)
    }

    @MainActor
    func testHostResourcesAndTerminalSubscriptionsFollowPageActiveState() async throws {
        let state = try fixture()
        let core = WorkspaceManagementFixtureCore(state)
        let model = ClientModel(core: core)
        model.accept(state)

        let activeHost = PageActiveState(active: false)
        let hostTarget = WorkspaceHostTarget(id: "fixture-one", name: "fixture-one.local")
        let resourceHost = PageActiveHost(state: activeHost) {
            WorkspaceHostResourcesPage(model: model, host: hostTarget, onBack: {})
        }
        let (resourceWindow, resourceView) = mount(resourceHost, size: NSSize(width: 420, height: 520))
        defer { resourceWindow.contentView = nil }

        try await Task.sleep(for: .milliseconds(120))
        resourceView.layoutSubtreeIfNeeded()
        XCTAssertEqual(core.resourceWatches, [])

        activeHost.active = true
        try await wait(for: "host resource subscription") {
            core.resourceWatches == ["fixture-one"]
        }
        activeHost.active = false
        try await wait(for: "host resource subscription cancellation") {
            core.closedResourceWatches == ["fixture-one"]
        }
        resourceWindow.contentView = nil

        let activeTerminal = PageActiveState(active: false)
        let session = WorkspaceSessionKey(hostId: "fixture-one", sessionId: "shared")
        let terminalTarget = try XCTUnwrap(WorkspaceTerminalTarget(session: session, state: state))
        let terminalHost = PageActiveHost(state: activeTerminal) {
            WorkspaceTerminalPage(model: model, target: terminalTarget, onBack: {})
        }
        let (terminalWindow, terminalView) = mount(terminalHost, size: NSSize(width: 420, height: 520))
        defer { terminalWindow.contentView = nil }

        try await Task.sleep(for: .milliseconds(120))
        terminalView.layoutSubtreeIfNeeded()
        XCTAssertEqual(core.terminalWatches, [])

        activeTerminal.active = true
        try await wait(for: "terminal output subscription") {
            core.terminalWatches == ["fixture-one:fixture-agent"]
        }
        activeTerminal.active = false
        try await wait(for: "terminal output subscription cancellation") {
            core.closedTerminalWatches == ["fixture-one:fixture-agent"]
        }
    }

    private func fixture() throws -> CoreSnapshot {
        let core = try KiteCore(secretStore: WorkspaceManagementFixtureSecrets(), observer: WorkspaceManagementFixtureObserver())
        var state = try core.snapshot()
        state.revision += 1
        state.initialized = true
        let main = HostRecord(id: "fixture-one", host: "fixture-one.local", port: 22, username: "fixture",
                              terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        let other = HostRecord(id: "fixture-two", host: "fixture-two.local", port: 22, username: "fixture",
                               terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        let active = SessionInfo(
            id: "shared", provider: "codex",
            title: "视频编辑器离线回归验收：逐项核对长会话、长标题、工具轨迹和关键操作的键盘焦点",
            preview: "已经记录交互验证步骤。", cwd: nil, archived: false, updatedMs: 0,
            agentId: "fixture-agent", status: "idle", recorded: true, subagents: [], subagentsError: false
        )
        var archived = active
        archived.archived = true
        archived.title = "已归档的交互验收记录"
        let codex = ProviderInfo(id: "codex", managedChat: true, models: true, attachments: true, skills: true,
                                 usage: true, pause: true, terminal: true, release: true)
        var resources = profile()
        resources.memoryPressure = .warning
        resources.reason = .agentBudget
        resources.canStartAgents = false
        state.hosts = [main, other]
        state.hostConnections = [
            HostConnectionInfo(hostId: main.id, connection: .connected, terminalBackend: .herdrCore, resources: resources,
                               sessions: [active], selectedSession: active.id, providers: [codex], sessionSort: .recentActivity),
            HostConnectionInfo(hostId: other.id, connection: .connected, terminalBackend: .herdrCore, resources: profile(),
                               sessions: [archived], selectedSession: archived.id, providers: [codex], sessionSort: .recentActivity)
        ]
        state.workspaceSessionOrder = [
            WorkspaceSessionKey(hostId: main.id, sessionId: active.id),
            WorkspaceSessionKey(hostId: other.id, sessionId: archived.id)
        ]
        state.selectedHost = main.id
        state.selectedSession = active.id
        state.selectedAgent = "fixture-agent"
        state.connection = .connected
        state.conversationContext = "fixture-one/shared"
        state.sessions = [active]
        state.providers = [codex]
        state.agents = [
            AgentInfo(id: "fixture-agent", name: nil, agent: "codex", title: nil, status: "idle", paneId: "fixture-pane",
                      cwd: nil, canPause: true, launchPending: false, managedReady: true)
        ]
        state.agentOutput = "Fixture terminal output\n[ready] awaiting input"
        return state
    }

    private func profile() -> HostResourcesInfo {
        let gib: UInt64 = 1_073_741_824
        return HostResourcesInfo(
            available: true, problem: nil, sampledAtMs: 1, cpuPercent: 47.2, cpuCores: 8, cpuThreads: 16,
            loadOne: 3.28, loadFive: 2.21, loadFifteen: 1.39, memoryTotalBytes: 32 * gib,
            memoryAvailableBytes: 8 * gib, swapTotalBytes: 4 * gib, swapUsedBytes: gib,
            memoryPressureSome: 0, memoryPressureFull: 0, agentMemoryUsedBytes: 6 * gib,
            agentReclaimableBytes: gib, agentMemoryLimitBytes: 8 * gib, agentMigrationReservedBytes: 0,
            agentStartupReservedBytes: gib, agentKernelLimitBytes: 8 * gib, agentCpuPercent: 28,
            agentProcessCount: 5, agentOomKills: 0, budgetSupported: true, limitEnforced: true, memoryPressure: .normal,
            reason: .none, canStartAgents: true,
            processes: [ResourceProcessInfo(pid: 42, name: "codex", memoryBytes: 3 * gib, cpuPercent: 21, managed: true)],
            powerProfile: nil, cpuFreqMhz: 3240, cpuTempC: 54, gpu: nil, storageTempC: 40,
            wifiTempC: nil, packagePowerWatts: 29, sensors: [], history: []
        )
    }

    @MainActor
    private func popup(_ identifier: String, in view: NSView) -> NSPopUpButton? {
        if let popup = view as? NSPopUpButton, popup.accessibilityIdentifier() == identifier { return popup }
        return view.subviews.lazy.compactMap { self.popup(identifier, in: $0) }.first
    }

    @MainActor
    private func composer(in view: NSView) -> ComposerTextView? {
        if let editor = view as? ComposerTextView { return editor }
        return view.subviews.lazy.compactMap { self.composer(in: $0) }.first
    }

    @MainActor
    private func pageBack(in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.accessibilityIdentifier() == "workspace-page-back" {
            return button.isEnabled ? button : nil
        }
        return view.subviews.lazy.compactMap { self.pageBack(in: $0) }.first
    }

    @MainActor
    private func invokeMenuItem(_ title: String, in menu: NSMenu) throws {
        let item = try XCTUnwrap(menu.item(withTitle: title))
        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(item.isEnabled)
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
    }

    @MainActor
    private func accessibilityElement(_ id: String, in source: Any) -> NSAccessibilityProtocol? {
        guard let element = source as? NSAccessibilityProtocol else { return nil }
        if element.accessibilityIdentifier() == id { return element }
        return (element.accessibilityChildren() ?? []).lazy.compactMap { self.accessibilityElement(id, in: $0) }.first
    }

    @MainActor
    private func toggleSwarm(in view: NSView, window: NSWindow) throws {
        try togglePanel("chat-swarm", slots: 2, in: view, window: window)
    }

    @MainActor
    private func toggleTasks(in view: NSView, window: NSWindow) throws {
        try togglePanel("chat-associated-tasks", slots: 3, in: view, window: window)
    }

    @MainActor
    private func togglePanel(_ id: String, slots: CGFloat, in view: NSView, window: NSWindow) throws {
        if accessibilityElement(id, in: view)?.accessibilityPerformPress() == true { return }
        let actions = try XCTUnwrap(popup("chat-session-actions", in: view))
        let offset = slots * (IconControl.hitSize + 2)
        let position = actions.convert(NSPoint(x: actions.bounds.midX - offset, y: actions.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: position, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 0
            ))
            window.sendEvent(event)
        }
    }

    @MainActor
    private func mount<Content: View>(_ content: Content, size: NSSize) -> (NSWindow, NSView) {
        let view = NSHostingView(rootView: content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
            .preferredColorScheme(.dark))
        let window = NSWindow(contentRect: NSRect(x: -2_000, y: -2_000, width: size.width, height: size.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        return (window, view)
    }

    @MainActor
    private func wait(for expected: String, until ready: () -> Bool) async throws {
        for _ in 0..<20 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw WorkspaceManagementFixtureTimeout(expected: expected)
    }

    @MainActor
    private func snapshot(_ view: NSView) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    @MainActor
    private func taskPanelWarningPixels(_ bitmap: NSBitmapImageRep) -> Int {
        // The right panel's stage summary, notice and first task fit in its upper third.
        var count = 0
        for y in 0..<(bitmap.pixelsHigh / 3) {
            for x in (bitmap.pixelsWide / 2)..<bitmap.pixelsWide {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   color.redComponent >= 0.85, color.greenComponent >= 0.70, color.blueComponent <= 0.56 {
                    count += 1
                }
            }
        }
        return count
    }

    @MainActor
    private func attachSnapshot(_ view: NSView, name: String) throws {
        try attachSnapshot(snapshot(view), name: name)
    }

    @MainActor
    private func attachSnapshot(_ bitmap: NSBitmapImageRep, name: String) throws {
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let output = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/presentation")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try png.write(to: output.appendingPathComponent("\(name).png"), options: .atomic)
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor @Observable
private final class StandaloneMenuFixture {
    var draft = StandaloneDefaultsInfo.empty
}

private struct WorkspaceManagementFixtureTimeout: Error, CustomStringConvertible {
    let expected: String
    var description: String { "Timed out waiting for \(expected)" }
}

private final class WorkspaceManagementFixtureCore: KiteCore, @unchecked Sendable {
    enum Call: Equatable {
        case delete(WorkspaceSessionKey)
        case release(String)
        case budget(String, UInt64)
        case takeover(String, Bool)
    }

    private struct Rejected: Error, CustomStringConvertible { let description: String }
    private let lock = NSLock()
    private let items: [ItemInfo]
    private var state: CoreSnapshot
    private var recorded: [Call] = []
    private var recordedResourceWatches: [String] = []
    private var recordedTerminalWatches: [String] = []
    private var recordedClosedResourceWatches: [String] = []
    private var recordedClosedTerminalWatches: [String] = []

    init(_ state: CoreSnapshot, items: [ItemInfo] = []) {
        self.state = state
        self.items = items
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError("The workspace fixture has no Rust handle") }
    var calls: [Call] { lock.withLock { recorded } }
    var resourceWatches: [String] { lock.withLock { recordedResourceWatches } }
    var terminalWatches: [String] { lock.withLock { recordedTerminalWatches } }
    var closedResourceWatches: [String] { lock.withLock { recordedClosedResourceWatches } }
    var closedTerminalWatches: [String] { lock.withLock { recordedClosedTerminalWatches } }
    func update(_ edit: (inout CoreSnapshot) -> Void) { lock.withLock { edit(&state) } }
    override func snapshot() throws -> CoreSnapshot { lock.withLock { state } }
    override func notifications() -> [AgentNoticeInfo] { [] }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}
    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        guard !items.isEmpty && revision == 0 else {
            return ConversationDeltaInfo(context: context, revision: revision, reset: false, edits: [])
        }
        return ConversationDeltaInfo(context: context, revision: 1, reset: true,
                                     edits: [ConversationEditInfo(at: 0, remove: 0, items: items)])
    }

    override func recommendSessionHost() -> String? {
        lock.withLock {
            state.hostConnections.first { $0.connection == .connected && WorkspaceHostResources.canStart($0.resources) }?.hostId
        }
    }

    override func refreshSessionHostRecommendation() async -> String? {
        recommendSessionHost()
    }

    override func listWorktrees(hostId: String) async throws -> WorktreeInventoryInfo {
        WorktreeInventoryInfo(hostId: hostId, roots: [], repos: [])
    }

    override func deleteSession(hostId: String, sessionId: String) async throws {
        lock.withLock {
            let key = WorkspaceSessionKey(hostId: hostId, sessionId: sessionId)
            recorded.append(.delete(key))
            if let index = state.hostConnections.firstIndex(where: { $0.hostId == hostId }) {
                state.hostConnections[index].sessions.removeAll { $0.id == sessionId }
            }
            state.revision += 1
        }
    }

    override func releaseArchivedSessions(hostId: String) async throws -> SessionCleanupInfo {
        lock.withLock { recorded.append(.release(hostId)) }
        throw Rejected(description: "fixture release failure")
    }

    override func setAgentMemoryLimit(hostId: String, bytes: UInt64) async throws {
        lock.withLock { recorded.append(.budget(hostId, bytes)) }
        throw Rejected(description: "fixture budget failure")
    }

    override func setTakeover(hostId: String, enabled: Bool) async throws {
        lock.withLock {
            recorded.append(.takeover(hostId, enabled))
            state.desktop.takeover = enabled
            state.revision += 1
        }
    }

    override func subscribeHostResources(hostId: String) throws -> WorkspaceFeed {
        lock.withLock { recordedResourceWatches.append(hostId) }
        return WorkspaceManagementFixtureFeed { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.recordedClosedResourceWatches.append(hostId) }
        }
    }

    override func subscribeTerminalOutput(hostId: String, agentId: String) throws -> WorkspaceFeed {
        let target = "\(hostId):\(agentId)"
        lock.withLock { recordedTerminalWatches.append(target) }
        return WorkspaceManagementFixtureFeed { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.recordedClosedTerminalWatches.append(target) }
        }
    }
}

private final class WorkspaceManagementFixtureFeed: WorkspaceFeed, @unchecked Sendable {
    private let lock = NSLock()
    private var cancellation: (() -> Void)?

    init(_ cancellation: @escaping () -> Void) {
        self.cancellation = cancellation
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError("The workspace fixture has no Rust handle") }

    override func cancelSubscription() {
        let callback = lock.withLock {
            let callback = cancellation
            cancellation = nil
            return callback
        }
        callback?()
    }
}

@MainActor @Observable
private final class PageActiveState {
    var active: Bool
    init(active: Bool) { self.active = active }
}

private struct PageActiveHost<Content: View>: View {
    let state: PageActiveState
    let content: () -> Content
    var body: some View {
        content().environment(\.workspacePageActive, state.active)
    }
}

private final class WorkspaceManagementFixtureSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Workspace fixtures do not create identities")
    }
}

private final class WorkspaceManagementFixtureObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}
