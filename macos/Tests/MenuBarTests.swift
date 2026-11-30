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
    func testDesktopCloseReleasesInputAndReopensTheSameWindow() async throws {
        let delegate = AppDelegate()
        let existing = Set(NSApp.windows.map { ObjectIdentifier($0) })
        delegate.showDesktop()
        let window = try XCTUnwrap(NSApp.windows.first { !existing.contains(ObjectIdentifier($0)) })
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        window.contentView?.layoutSubtreeIfNeeded()
        let content = window.contentViewController

        delegate.showDesktop()
        XCTAssertEqual(NSApp.windows.filter { !existing.contains(ObjectIdentifier($0)) }.count, 1)
        XCTAssertTrue(window.isVisible)
        delegate.model.media.input.enabled = true
        window.close()
        XCTAssertFalse(delegate.model.media.input.enabled, "Closing the desktop must release operation immediately")
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp))

        delegate.showDesktop()
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.contentViewController === content, "Reopening must reuse the desktop surface")
    }

    @MainActor
    func testCompactListAndLongComposerRender() async throws {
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
        state.composer.ready = true
        state.composer.model = "a-model-with-a-deliberately-long-name-for-compact-layout"
        state.composer.effort = "extra-high-reasoning"
        state.composer.models = [ChatModelInfo(model: state.composer.model, name: state.composer.model, description: "", efforts: [state.composer.effort], defaultEffort: state.composer.effort, modalities: ["text"])]
        state.composer.settings = [
            SessionSettingInfo(id: "permissions", name: "Permissions", currentValue: "full", options: [SettingChoiceInfo(value: "full", name: "A deliberately long permission setting")]),
            SessionSettingInfo(id: "service_tier", name: "Speed", currentValue: "fast", options: [SettingChoiceInfo(value: "fast", name: "Fast")])
        ]
        let model = ClientModel()
        model.accept(state)
        model.draft = "状态栏收起后保留这条草稿。"
        XCTAssertEqual(sessionStatusLabel(offline.status, connection: .disconnected), tr("disconnected"))
        try await capture(WorkspaceView(model: model, openDesktop: {}, openLocalHost: {}), name: "menu-bar-list", size: NSSize(width: 560, height: 700))
        try await capture(ChatPane(model: model).frame(width: 560, height: 620), name: "compact-chat", size: NSSize(width: 560, height: 620))
    }

    @MainActor
    private func capture<Content: View>(_ content: Content, name: String, size: NSSize) async throws {
        let view = NSHostingView(rootView: content.preferredColorScheme(.dark))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        view.layoutSubtreeIfNeeded()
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
