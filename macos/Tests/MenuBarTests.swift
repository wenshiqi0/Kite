import XCTest
import SwiftUI
@testable import Kite

private final class PresentationSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Presentation fixtures must not create identities")
    }
}

private final class PresentationObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}

final class MenuBarTests: XCTestCase {
    @MainActor
    func testStatusItemKeepsOneWorkspaceThroughSettingsAndTrustSheet() async throws {
        let delegate = AppDelegate()
        let model = delegate.model
        let status = WorkspaceStatusItem(content: WorkspaceView(
            model: model, openDesktop: delegate.showDesktop, openLocalHost: delegate.showLocalHost,
            openSettings: delegate.showSettings
        ))
        defer { NSStatusBar.system.removeStatusItem(status.item) }
        let button = try XCTUnwrap(status.item.button)
        let icon = try XCTUnwrap(button.image)
        XCTAssertTrue(icon.isTemplate)
        XCTAssertEqual(icon.size, NSSize(width: 17, height: 17))
        XCTAssertFalse(NSApp.windows.contains { $0.identifier == WorkspaceStatusItem.windowID })

        button.performClick(nil)
        let window = try XCTUnwrap(NSApp.windows.first { $0.identifier == WorkspaceStatusItem.windowID })
        defer { window.close() }
        let content = window.contentViewController
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.canBecomeKey)
        XCTAssertEqual(window.level, .normal)
        XCTAssertEqual(window.frame.width, 420)
        let hostedView = try XCTUnwrap(window.contentView)
        hostedView.layoutSubtreeIfNeeded()
        XCTAssertEqual(hostedView.bounds.width, 420)

        delegate.showSettings()
        let settings = try XCTUnwrap(NSApp.windows.first { $0.identifier?.rawValue == "KiteSettings" })
        defer { settings.close() }
        XCTAssertTrue(settings.isVisible)
        XCTAssertEqual(settings.frame.width, 420)
        XCTAssertTrue(window.isVisible, "Opening another Kite window must leave the workspace visible")
        button.performClick(nil)
        XCTAssertTrue(window.isVisible, "Clicking the status item should refocus an unfocused workspace")
        settings.close()

        let core = try KiteCore(secretStore: PresentationSecrets(), observer: PresentationObserver())
        var state = try core.snapshot()
        state.initialized = true
        state.pendingHostKey = HostKeyConfirmation(hostId: "fixture", address: "studio.local:22",
                                                  fingerprint: "SHA256:0123456789012345678901234567890123456789012")
        let presenting = expectation(forNotification: NSWindow.willBeginSheetNotification, object: window)
        model.accept(state)
        await fulfillment(of: [presenting], timeout: 3)
        let sheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertTrue(sheet.sheetParent === window)
        XCTAssertLessThanOrEqual(sheet.frame.width, window.frame.width)
        XCTAssertTrue(window.isVisible)
        button.performClick(nil)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.attachedSheet === sheet, "The status item should keep the current sheet attached")
        let trustView = try XCTUnwrap(sheet.contentView)
        trustView.layoutSubtreeIfNeeded()
        try attachSnapshot(trustView, name: "workspace-trust")

        let dismissing = expectation(forNotification: NSWindow.didEndSheetNotification, object: window)
        state.revision += 1
        state.pendingHostKey = nil
        model.accept(state)
        await fulfillment(of: [dismissing], timeout: 3)
        XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(window.isVisible)

        model.draft = "Workspace draft"
        window.makeKeyAndOrderFront(nil)
        button.performClick(nil)
        XCTAssertFalse(window.isVisible)
        button.performClick(nil)
        XCTAssertTrue(window.isVisible)
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)
        button.performClick(nil)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.contentViewController === content)
        XCTAssertEqual(model.draft, "Workspace draft")
        XCTAssertEqual(NSApp.windows.filter { $0.identifier == WorkspaceStatusItem.windowID }.count, 1)
    }

    @MainActor
    func testDesktopCloseReleasesInputAndReopensTheSameWindow() async throws {
        let delegate = AppDelegate()
        let model = delegate.model
        let core = try KiteCore(secretStore: PresentationSecrets(), observer: PresentationObserver())
        var state = try core.snapshot()
        state.initialized = true
        state.selectedHost = "desktop-fixture"
        state.desktop.status = .streaming
        state.desktop.width = 1920
        state.desktop.height = 1080
        model.accept(state)
        let workspace = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 130),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
        workspace.identifier = WorkspaceStatusItem.windowID
        workspace.isReleasedWhenClosed = false
        let hosting = NSHostingController(rootView: ChatComposer(model: model).preferredColorScheme(.dark))
        hosting.sizingOptions = []
        workspace.contentViewController = hosting
        workspace.setContentSize(NSSize(width: 420, height: 130))
        defer {
            workspace.identifier = nil
            workspace.close()
        }
        NSApp.activate(ignoringOtherApps: true)
        workspace.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(100))
        workspace.contentView?.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(composerEditor(in: workspace.contentView))
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        XCTAssertEqual(workspace.frame.width, 420)
        XCTAssertEqual(scroll.frame.height, 54)
        XCTAssertGreaterThan(scroll.frame.width, 300)
        XCTAssertTrue(workspace.makeFirstResponder(editor))
        XCTAssertTrue(NSApp.keyWindow === workspace)

        let existing = Set(NSApp.windows.map { ObjectIdentifier($0) })
        delegate.showDesktop()
        let window = try XCTUnwrap(NSApp.windows.first { !existing.contains(ObjectIdentifier($0)) })
        defer { if window.isVisible { window.close() } }
        try await Task.sleep(for: .milliseconds(150))
        window.contentView?.layoutSubtreeIfNeeded()
        let content = window.contentViewController

        delegate.showDesktop()
        XCTAssertEqual(NSApp.windows.filter { !existing.contains(ObjectIdentifier($0)) }.count, 1)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(NSApp.keyWindow === window)
        model.takeover(true)
        state.revision += 1
        state.desktop.takeover = true
        model.accept(state)
        try await Task.sleep(for: .milliseconds(100))
        let canvas = try XCTUnwrap(model.media.presenter.view)
        XCTAssertTrue(model.media.input.enabled)
        XCTAssertTrue(window.makeFirstResponder(canvas))
        canvas.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: currentSelection)
        XCTAssertTrue(canvas.hasMarkedText())

        let handoff = expectation(forNotification: NSWindow.didBecomeKeyNotification, object: workspace)
        window.close()
        XCTAssertFalse(model.media.input.enabled, "Closing the desktop must release operation immediately")
        XCTAssertFalse(canvas.hasMarkedText())
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp))
        await fulfillment(of: [handoff], timeout: 3)
        XCTAssertTrue(NSApp.keyWindow === workspace)
        XCTAssertTrue(workspace.firstResponder === editor)
        XCTAssertFalse(canvas.performKeyEquivalent(with: try returnKey(in: workspace, modifiers: .command)))
        NSApp.sendEvent(try returnKey(in: workspace))
        XCTAssertEqual(model.draft, "\n", "The workspace accepts local keystrokes after the desktop closes")

        editor.setMarkedText("hao", selectedRange: NSRange(location: 3, length: 0), replacementRange: currentSelection)
        canvas.takeover = false
        canvas.takeover = false
        XCTAssertTrue(editor.hasMarkedText(), "A hidden desktop update must leave the chat conversion intact")
        editor.insertText("好", replacementRange: currentSelection)
        XCTAssertEqual(model.draft, "\n好")

        delegate.showDesktop()
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.contentViewController === content, "Reopening must reuse the desktop surface")
        state.revision += 1
        model.accept(state)
        XCTAssertFalse(model.media.input.enabled, "A stale takeover report must not re-arm a reopened desktop")

        workspace.orderOut(nil)
        window.close()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(workspace.isVisible)

        workspace.makeKeyAndOrderFront(nil)
        delegate.showDesktop()
        let auxiliary = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
        auxiliary.isReleasedWhenClosed = false
        auxiliary.makeKeyAndOrderFront(nil)
        defer { auxiliary.close() }
        XCTAssertTrue(NSApp.keyWindow === auxiliary)
        window.close()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(NSApp.keyWindow === auxiliary, "Closing a background desktop must leave the current key window alone")
    }

    @MainActor
    func testNativeComposerFirstInputAndMarkedTextUseOneEditor() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 396, height: 54),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = ComposerScrollView(frame: NSRect(x: 0, y: 0, width: 396, height: 54))
        let editor = scroll.editor
        window.contentView = scroll
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(100))
        window.makeFirstResponder(nil)
        scroll.layoutSubtreeIfNeeded()

        XCTAssertTrue(editor.showsPlaceholder)
        XCTAssertEqual(editor.frame.height, scroll.contentSize.height)
        let lowerEdge = editor.convert(NSPoint(x: 10, y: editor.bounds.maxY - 3), to: scroll.superview)
        XCTAssertTrue(scroll.hitTest(lowerEdge) === editor, "Clicks at the bottom of the empty field must reach its editor")
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertFalse(editor.showsPlaceholder, "The prompt must disappear before the first keystroke")
        XCTAssertTrue(editor.shouldDrawInsertionPoint)
        XCTAssertEqual(editor.insertionPointColor, NSColor.textColor)
        XCTAssertEqual(editor.font, NSFont.systemFont(ofSize: NSFont.systemFontSize))
        let caretScreenRect = editor.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        let caret = editor.convert(window.convertFromScreen(caretScreenRect), from: nil)
        XCTAssertEqual(caret.minX, editor.textContainerOrigin.x, accuracy: 1)
        XCTAssertGreaterThan(caret.height, 0)
        XCTAssertLessThanOrEqual(caret.maxY, editor.bounds.maxY)

        var edits: [String] = []
        var submissions: [String] = []
        editor.onEdit = { edits.append($0) }
        editor.onSubmit = { [weak editor] in if let editor { submissions.append(editor.string) } }
        editor.insertText("中", replacementRange: currentSelection)
        XCTAssertEqual(edits, ["中"])
        XCTAssertFalse(editor.showsPlaceholder)
        editor.setMarkedText("wen", selectedRange: NSRange(location: 3, length: 0), replacementRange: currentSelection)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(edits, ["中"])
        let marked = editor.markedRange()
        let selection = editor.selectedRange()
        editor.applyDraft("An asynchronous draft update")
        XCTAssertEqual(editor.string, "中wen")
        XCTAssertEqual(editor.markedRange(), marked)
        XCTAssertEqual(editor.selectedRange(), selection)
        NSApp.sendEvent(try returnKey(in: window, modifiers: .command))
        XCTAssertTrue(submissions.isEmpty, "Cmd+Return must leave an active conversion unsent")
        XCTAssertTrue(editor.hasMarkedText())

        editor.insertText("文", replacementRange: currentSelection)
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(edits, ["中", "中文"])
        editor.applyDraft("中文")
        XCTAssertEqual(editor.selectedRange().location, 2)
        NSApp.sendEvent(try returnKey(in: window, modifiers: .command))
        NSApp.sendEvent(try returnKey(in: window, modifiers: .command, repeatKey: true))
        XCTAssertEqual(submissions, ["中文"])
        editor.undoManager?.removeAllActions()
        editor.breakUndoCoalescing()
        NSApp.sendEvent(try returnKey(in: window))
        XCTAssertEqual(edits.last, "中文\n")
        XCTAssertTrue(editor.undoManager?.canUndo == true)
        editor.undoManager?.undo()
        XCTAssertEqual(editor.string, "中文")
    }

    private var currentSelection: NSRange { NSRange(location: NSNotFound, length: 0) }

    @MainActor
    private func composerEditor(in view: NSView?) -> ComposerTextView? {
        if let editor = view as? ComposerTextView { return editor }
        return view?.subviews.lazy.compactMap { self.composerEditor(in: $0) }.first
    }

    @MainActor
    private func returnKey(in window: NSWindow, modifiers: NSEvent.ModifierFlags = [], repeatKey: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                     windowNumber: window.windowNumber, context: nil, characters: "\r",
                                     charactersIgnoringModifiers: "\r", isARepeat: repeatKey, keyCode: 36))
    }

    @MainActor
    func testCompactListAndSessionOptionsRender() async throws {
        // An uninitialized Core supplies record defaults only. No SSH,
        // Keychain, model turn or real desktop is involved in these fixtures.
        let core = try KiteCore(secretStore: PresentationSecrets(), observer: PresentationObserver())
        var state = try core.snapshot()
        state.revision += 1
        state.initialized = true
        let host = HostRecord(id: "fixture-host", host: "studio.local", port: 22, username: "fixture", herdrPath: nil, streamHost: nil, sunshinePort: 47989)
        let other = HostRecord(id: "fixture-offline", host: "offline.local", port: 22, username: "fixture", herdrPath: nil, streamHost: nil, sunshinePort: 47989)
        let active = SessionInfo(id: "shared-id", provider: "codex", title: "状态栏交互优化：很长的会话标题也应保持列表整齐", preview: "已完成会话列表与聊天导航，接下来检查桌面窗口和状态栏常驻体验。", cwd: nil, archived: false, updatedMs: 1_796_025_600_000, agentId: "fixture-agent", status: "working", recorded: true, subagents: [], subagentsError: false, delegatedChild: false)
        var offline = active
        offline.title = "另一台机器上的会话"
        offline.preview = "离线时保留预览，重新连接后继续对话。"
        offline.status = "question"
        state.hosts = [host, other]
        state.hostConnections = [
            HostConnectionInfo(hostId: host.id, connection: .connected, resources: nil, sessions: [active], selectedSession: active.id, providers: [], sessionSort: .recentActivity),
            HostConnectionInfo(hostId: other.id, connection: .disconnected, resources: nil, sessions: [offline], selectedSession: nil, providers: [], sessionSort: .recentActivity)
        ]
        state.workspaceSessionOrder = [WorkspaceSessionKey(hostId: host.id, sessionId: active.id), WorkspaceSessionKey(hostId: other.id, sessionId: offline.id)]
        state.selectedHost = host.id
        state.selectedSession = active.id
        state.sessions = [active]
        state.connection = .connected
        state.selectedAgent = "fixture-agent"
        state.agents = [AgentInfo(id: "fixture-agent", name: nil, agent: "codex", title: nil, status: "idle", paneId: "fixture", cwd: nil, canPause: false, launchPending: false, managedReady: true)]
        state.providers = [ProviderInfo(id: "codex", managedChat: true, models: true, attachments: true, skills: true, usage: true, pause: true, terminal: true, release: true)]
        state.composer.ready = true
        state.composer.model = "a-model-with-a-deliberately-long-name-for-compact-layout"
        state.composer.effort = "xhigh"
        state.composer.models = [ChatModelInfo(model: state.composer.model, name: state.composer.model, description: "", efforts: ["high", "xhigh"], defaultEffort: "high", modalities: ["text"])]
        let approval = SessionSettingInfo(id: "approval_policy", name: "Tool approval", currentValue: "never", options: [
            SettingChoiceInfo(value: "default", name: "Use current host setting"),
            SettingChoiceInfo(value: "on-request", name: "on-request"),
            SettingChoiceInfo(value: "never", name: "never")
        ])
        let sandbox = SessionSettingInfo(id: "sandbox_mode", name: "File access", currentValue: "danger-full-access", options: [
            SettingChoiceInfo(value: "default", name: "Use current host setting"),
            SettingChoiceInfo(value: "workspace-write", name: "workspace-write"),
            SettingChoiceInfo(value: "danger-full-access", name: "danger-full-access")
        ])
        state.composer.settings = [
            approval, sandbox,
            SessionSettingInfo(id: "service_tier", name: "Speed", currentValue: "fast", options: [
                SettingChoiceInfo(value: "default", name: "Standard"), SettingChoiceInfo(value: "fast", name: "Fast")
            ])
        ]
        state.composer.usage = AccountUsageInfo(status: .ready, unavailable: .none, loading: false, stale: false, plan: "pro", buckets: [
            UsageBucketInfo(id: "codex", name: "Codex", primary: UsageWindowInfo(remainingPercent: 82, durationMins: 300, resetsAt: nil),
                            secondary: UsageWindowInfo(remainingPercent: 64, durationMins: 10_080, resetsAt: nil),
                            credits: nil, limitReached: false, spendControlReached: false)
        ], ordinaryUsageAllowed: true, resetCredits: nil, updatedMs: nil)
        XCTAssertEqual(approval.optionTitle, tr("permission_approval"))
        XCTAssertEqual(approval.currentLabel, tr("permission_never"))
        XCTAssertEqual(approval.description(for: approval.currentValue), tr("permission_never_hint"))
        XCTAssertEqual(sandbox.optionTitle, tr("permission_file_access"))
        XCTAssertEqual(sandbox.currentLabel, tr("permission_full_access"))
        XCTAssertEqual(sandbox.description(for: sandbox.currentValue), tr("permission_full_access_hint"))
        XCTAssertEqual(state.composer.settings.filter(\.isPermission).map(\.id), ["approval_policy", "sandbox_mode"])
        let unfamiliar = SessionSettingInfo(id: "owned-control", name: "Provider setting", currentValue: "unique", options: [
            SettingChoiceInfo(value: "unique", name: "Provider label")
        ])
        XCTAssertEqual(unfamiliar.optionTitle, "Provider setting")
        XCTAssertEqual(unfamiliar.currentLabel, "Provider label")
        let model = ClientModel()
        model.accept(state)
        model.draft = "状态栏收起后保留这条草稿。"
        XCTAssertEqual(sessionStatusLabel(offline.status, connection: .disconnected), tr("disconnected"))
        let size = WorkspaceStatusItem.contentSize
        let chatSize = NSSize(width: size.width, height: 620)
        try await capture(WorkspaceView(model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}), name: "menu-bar-list", size: size)
        try await capture(ChatPane(model: model).frame(width: chatSize.width, height: chatSize.height), name: "compact-chat", size: chatSize)
        let collapsed = try await capture(SessionOptionsPopover(model: model, target: model.destination)
            .background(Color(nsColor: .windowBackgroundColor)), name: "session-options")
        let expanded = try await capture(SessionOptionsPopover(model: model, target: model.destination, permissionsExpanded: true)
            .background(Color(nsColor: .windowBackgroundColor)), name: "session-permissions")
        XCTAssertEqual(collapsed.width, 340)
        XCTAssertEqual(expanded.width, collapsed.width)
        XCTAssertGreaterThan(expanded.height, collapsed.height)
        XCTAssertLessThan(expanded.height, chatSize.width)
    }

    @MainActor
    func testChatBubblesRenderMixedContent() async throws {
        let model = ClientModel()
        let tool = ToolInfo(label: "读取文件", summary: "读取工作目录摘要", name: "read", arguments: "notes.md", output: "就绪", complete: true, failed: false, computer: false)
        let file = AttachmentInfo(id: "fixture-file", name: "检查记录.txt", mime: "text/plain", size: 20, generatedImage: false)
        let messages = [
            ItemInfo(id: "user", role: .user, blocks: [.text(text: "请看一下。")], intermediate: false, origin: nil),
            ItemInfo(id: "assistant", role: .assistant, blocks: [.text(text: "收到。")], intermediate: false, origin: nil),
            ItemInfo(id: "assistant-long", role: .assistant, blocks: [
                .text(text: "已经检查 **工作目录** 和配置文件。下面的工具结果可以展开，附件保留了可下载的检查记录。"),
                .tool(tool: tool), .attachment(file: file)
            ], intermediate: false, origin: nil),
            ItemInfo(id: "tool", role: .tool, blocks: [.tool(tool: tool)], intermediate: true, origin: nil),
            ItemInfo(id: "skill", role: .user, blocks: [.skillContext(name: "审查", path: "fixture/SKILL.md", content: "查阅文件。")], intermediate: false, origin: nil)
        ]
        let size = NSSize(width: WorkspaceStatusItem.contentSize.width, height: 420)
        let history = VStack(alignment: .leading, spacing: 12) {
            ForEach(messages, id: \.id) { MessageRow(model: model, message: $0) }
        }.padding(16).frame(width: size.width, height: size.height, alignment: .top)
            .background(Color(nsColor: .textBackgroundColor))
        let capturedSize = try await capture(history, name: "chat-bubbles", size: size)
        XCTAssertEqual(capturedSize, size)
    }

    @MainActor
    @discardableResult
    private func capture<Content: View>(_ content: Content, name: String, size: NSSize? = nil) async throws -> NSSize {
        let view = NSHostingView(rootView: content.preferredColorScheme(.dark))
        let size = size ?? view.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        view.layoutSubtreeIfNeeded()
        try attachSnapshot(view, name: name)
        return view.bounds.size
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
