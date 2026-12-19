import AppKit
import SwiftUI
import XCTest
@testable import Kite

final class SessionIslandSearchSnapshotTests: XCTestCase {
    @MainActor
    func testRendersSearchFocusedAndSearchClosedSnapshots() async throws {
        let suite = "Kite.SessionIslandSearchSnapshots.\(UUID().uuidString)"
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
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? SessionIslandPanel }.first {
            !existingWindows.contains(ObjectIdentifier($0)) && $0.identifier == SessionIslandController.windowID
        })
        defer {
            panel.identifier = nil
            panel.close()
            withExtendedLifetime(controller) {}
        }

        if !NSApp.isActive {
            let activating = expectation(forNotification: NSApplication.didBecomeActiveNotification, object: NSApp)
            NSApp.activate()
            await fulfillment(of: [activating], timeout: 3)
        }

        if !panel.isKeyWindow {
            let focusing = expectation(forNotification: NSWindow.didBecomeKeyNotification, object: panel)
            panel.makeKeyAndOrderFront(nil)
            await fulfillment(of: [focusing], timeout: 3)
        }

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(NSApp.isActive && panel.isKeyWindow)

        let rootView = try XCTUnwrap(panel.contentView)
        let workspace = try workspaceView(in: panel)
        XCTAssertNil(searchField(in: workspace))

        // Open search via the magnifying glass button in the list header.
        try clickFromWorkspaceTop(x: workspace.bounds.width - 169, down: 25, in: panel)
        try await waitUntil { self.searchField(in: workspace)?.currentEditor() != nil }

        let field = try XCTUnwrap(searchField(in: workspace))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)

        // U2 invariants: custom rounded container owns the focus border; AppKit field has no bezel or focus ring.
        XCTAssertEqual(field.focusRingType, .none)
        XCTAssertFalse(field.isBordered)
        XCTAssertFalse(field.isBezeled)
        XCTAssertFalse(field.drawsBackground)
        XCTAssertFalse(editor.drawsBackground)
        XCTAssertTrue(panel.firstResponder === editor)

        // Let SwiftUI publish searchEditing = true and paint the 1.5pt Focus border.
        try await Task.sleep(for: .milliseconds(150))
        rootView.layoutSubtreeIfNeeded()
        try attachSnapshot(rootView, name: "session-island-search-focused")

        // Close search via the pointer `×` button.
        try clickFromWorkspaceTop(x: workspace.bounds.width - 29, down: 65, in: panel)
        try await waitUntil { self.searchField(in: workspace) == nil }

        // U1 invariants: pointer close must not leave a focus box on the magnifying glass button.
        XCTAssertNil(searchField(in: workspace))
        XCTAssertFalse(panel.firstResponder is NSTextView)
        XCTAssertTrue(panel.firstResponder === panel, "Closing search via mouse click must clear first responder")

        try await Task.sleep(for: .milliseconds(150))
        rootView.layoutSubtreeIfNeeded()
        try attachSnapshot(rootView, name: "session-island-search-closed")
    }

    @MainActor
    private func workspaceView(in panel: NSWindow) throws -> NSView {
        try XCTUnwrap(panel.contentViewController?.children.first?.viewIfLoaded)
    }

    @MainActor
    private func searchField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.accessibilityIdentifier() == "workspace-session-search" {
            return field
        }
        return view.subviews.lazy.compactMap { self.searchField(in: $0) }.first
    }

    @MainActor
    private func clickFromWorkspaceTop(x: CGFloat, down: CGFloat, in panel: NSWindow) throws {
        let workspace = try workspaceView(in: panel)
        workspace.layoutSubtreeIfNeeded()
        let y = workspace.isFlipped ? workspace.bounds.minY + down : workspace.bounds.maxY - down
        let point = workspace.convert(NSPoint(x: workspace.bounds.minX + x, y: y), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 0
            ))
            panel.sendEvent(event)
        }
    }

    @MainActor
    private func waitUntil(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        for _ in 0..<30 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(condition(), "Search focus transition did not settle", file: file, line: line)
    }

    @MainActor
    private func attachSnapshot(_ view: NSView, name: String) throws {
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("build/presentation")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appendingPathComponent("\(name).png"), options: .atomic)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func presentationFixture() throws -> CoreSnapshot {
        let core = try KiteCore(secretStore: SearchSnapshotSecrets(), observer: SearchSnapshotObserver())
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
        func key(_ host: String, _ session: String) -> WorkspaceSessionKey {
            WorkspaceSessionKey(hostId: host, sessionId: session)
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

        snapshot.hosts = [studio, mini, runner]
        snapshot.hostConnections = [
            HostConnectionInfo(hostId: studio.id, connection: .connected, terminalBackend: .herdrCore, resources: nil,
                               sessions: [codex, claude], selectedSession: nil, providers: [], sessionSort: .title),
            HostConnectionInfo(hostId: mini.id, connection: .connected, terminalBackend: .herdrCore, resources: nil,
                               sessions: [antigravity, deepseek, notes], selectedSession: nil,
                               providers: [], sessionSort: .title),
            HostConnectionInfo(hostId: runner.id, connection: .disconnected, terminalBackend: .none, resources: nil,
                               sessions: [offline], selectedSession: nil, providers: [], sessionSort: .title)
        ]
        snapshot.workspaceSessionSort = .title
        snapshot.workspaceSessionOrder = [
            key("mini", "notes"), key("studio", "claude"), key("studio", "shared"), key("mini", "review"),
            key("runner", "shared"), key("mini", "shared")
        ]
        snapshot.pendingActions = [
            action(studio, claude, .question),
            action(mini, deepseek, .approval)
        ]
        snapshot.pendingActionCount = UInt32(snapshot.pendingActions.count)
        snapshot.selectedHost = studio.id
        snapshot.connection = .connected
        return snapshot
    }
}

private final class SearchSnapshotSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Search snapshot fixtures must not create identities")
    }
}

private final class SearchSnapshotObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}
