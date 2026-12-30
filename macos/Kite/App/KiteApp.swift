import SwiftUI
import Darwin

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }

    let model = ClientModel()
    let host = LocalHostModel()
    private var startup: Task<Void, Never>?
    private var clipboard: Task<Void, Never>?
    private var networkMonitor: ConnectionNetworkMonitor<DefaultNetworkRoute>?
    private var workspace: SessionIslandController?
    private var desktopWindow: NSWindowController?
    private weak var workspaceBeforeDesktop: NSWindow?
    private var hostWindow: NSWindowController?
    private var settingsWindow: NSWindowController?
    private var windowVisibilityObservers: [NSObjectProtocol] = []
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        installMainMenu()
        let island = sessionIsland()
        model.onRequestFocusWorkspace = { [weak self] in
            self?.focusWorkspace()
        }
        model.isWorkspaceSessionVisible = { [weak self] hostId, sessionId in
            guard let self,
                  self.workspace?.isWorkspaceFocused == true,
                  self.model.navigationRequest == nil,
                  self.model.isViewingConversation else { return false }
            return self.model.snapshot?.selectedHost == hostId
                && self.model.snapshot?.selectedSession == sessionId
        }
        let observedNames: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.willCloseNotification
        ]
        windowVisibilityObservers = observedNames.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard (note.object as? NSWindow)?.identifier == SessionIslandController.windowID else { return }
                    self?.model.workspaceVisibilityChanged()
                }
            }
        }
        island.showCollapsed()
        networkMonitor = .system { [weak model] available in
            model?.networkChanged(available: available)
        }
        // Initialization, connection recovery, and clipboard monitoring belong to the app.
        startup = Task {
            await model.initialize()
            #if DEBUG
            if let index = CommandLine.arguments.firstIndex(of: "--identity-probe"),
               CommandLine.arguments.indices.contains(index + 1) {
                model.writeIdentityProbe(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
                exit(0)
            }
            #endif
        }
        clipboard = Task { await model.runClipboard() }
    }

    func sessionIsland() -> SessionIslandController {
        if let workspace { return workspace }
        let island = SessionIslandController(content: WorkspaceView(
            model: model,
            openDesktop: { [weak self] in self?.showDesktop() },
            openLocalHost: { [weak self] in self?.showLocalHost() },
            openSettings: { [weak self] in self?.showSettings() },
            openDesktopOperate: { [weak self] in self?.showDesktopAndToggleOperate() }
        ))
        workspace = island
        return island
    }

    func showDesktop() {
        if desktopWindow == nil {
            desktopWindow = makeWindow(title: tr("remote_desktop"), name: "KiteDesktop", size: NSSize(width: 1100, height: 740),
                                       content: DesktopWindow(model: model, returnToChat: { [weak self] in
                                           self?.focusChatFromDesktop()
                                       }).preferredColorScheme(.dark))
            desktopWindow?.window?.delegate = self
        }
        if desktopWindow?.window?.isKeyWindow != true {
            let keyWindow = NSApp.keyWindow
            workspaceBeforeDesktop = keyWindow?.identifier == SessionIslandController.windowID && keyWindow?.isVisible == true ? keyWindow : nil
        }
        show(desktopWindow)
        model.startDesktop()
    }

    func showDesktopAndToggleOperate() {
        let alreadyFocused = desktopWindow?.window?.isKeyWindow == true && desktopWindow?.window?.isVisible == true
        if !alreadyFocused {
            showDesktop()
        }
        guard model.snapshot?.desktop.status == .streaming else { return }
        if desktopWindow?.window?.isKeyWindow == true {
            model.gainedFocus()
        }
        model.takeover(!model.desktopOperating)
    }

    func focusWorkspace() {
        workspace?.showWorkspace()
    }

    func focusChatFromDesktop() {
        model.takeover(false)
        workspace?.showWorkspace()
    }

    @objc func toggleDesktopShortcut() {
        if desktopWindow?.window?.isKeyWindow == true && desktopWindow?.window?.isVisible == true {
            if model.snapshot?.desktop.status == .streaming {
                model.takeover(!model.desktopOperating)
            } else {
                focusChatFromDesktop()
            }
        } else {
            showDesktop()
        }
    }

    func windowDidBecomeKey(_ notification: Notification) { model.gainedFocus() }
    func windowDidResignKey(_ notification: Notification) { model.lostFocus() }

    func windowWillClose(_ notification: Notification) {
        model.closeDesktop()
        let desktop = desktopWindow?.window
        let workspace = workspaceBeforeDesktop
        workspaceBeforeDesktop = nil
        // AppKit picks a replacement key window as part of closing the desktop.
        DispatchQueue.main.async { [weak desktop, weak workspace] in
            guard desktop?.isVisible == false, let workspace, workspace.isVisible,
                  workspace.canBecomeKey, workspace.attachedSheet == nil,
                  NSApp.isActive, NSApp.keyWindow == nil, NSApp.modalWindow == nil else { return }
            workspace.makeKey()
        }
    }

    @objc func showControlRoom() {
        sessionIsland().showWorkspace()
        model.requestControlRoom()
    }

    @objc func showLocalHost() {
        if hostWindow == nil {
            hostWindow = makeWindow(title: tr("local_host"), name: "KiteLocalHost", size: NSSize(width: 680, height: 760),
                                    content: LocalHostView(host: host).preferredColorScheme(.dark))
        }
        show(hostWindow)
    }

    @objc func showSettings() {
        if settingsWindow == nil {
            settingsWindow = makeWindow(title: tr("settings"), name: "KiteSettings", size: SettingsView.windowSize,
                                        style: [.titled, .closable], content: SettingsView(model: model).preferredColorScheme(.dark))
        }
        show(settingsWindow)
    }

    // Auxiliary windows are created only on demand.
    private func makeWindow<Content: View>(title: String, name: String, size: NSSize,
                                          style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable],
                                          content: Content) -> NSWindowController {
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.styleMask = style
        window.identifier = NSUserInterfaceItemIdentifier(name)
        window.title = title
        window.isReleasedWhenClosed = false
        window.setContentSize(size)
        window.center()
        window.setFrameAutosaveName(name)
        return NSWindowController(window: window)
    }

    private func show(_ controller: NSWindowController?) {
        guard let window = controller?.window else { return }
        workspace?.prepareToShowAuxiliaryWindow()
        if !window.isKeyWindow || !window.isVisible { window.makeKeyAndOrderFront(nil) }
        if !NSApp.isActive { NSApp.activate() }
    }

    func installMainMenu() {
        let main = NSMenu()
        func addMenu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            let menu = NSMenu(title: title)
            main.addItem(item)
            item.submenu = menu
            return menu
        }

        let app = addMenu("Kite")
        let controlRoom = app.addItem(withTitle: tr("control_room_title"), action: #selector(showControlRoom), keyEquivalent: "r")
        controlRoom.target = self
        controlRoom.keyEquivalentModifierMask = [.command, .shift]
        app.addItem(withTitle: tr("settings"), action: #selector(showSettings), keyEquivalent: ",").target = self
        app.addItem(withTitle: tr("local_host"), action: #selector(showLocalHost), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: tr("close_window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        app.addItem(withTitle: tr("quit_kite"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let edit = addMenu(tr("edit_menu"))
        edit.addItem(withTitle: tr("undo"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: tr("redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: tr("cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: tr("copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: tr("paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: tr("select_all"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let connection = addMenu(tr("connection"))
        connection.addItem(withTitle: tr("disconnect"), action: #selector(disconnect), keyEquivalent: "").target = self
        let desktop = connection.addItem(withTitle: tr("open_desktop"), action: #selector(toggleDesktopShortcut), keyEquivalent: "d")
        desktop.target = self
        desktop.keyEquivalentModifierMask = [.command, .shift]
        let handoff = connection.addItem(withTitle: tr("session_handoff_action"), action: #selector(triggerSessionHandoff), keyEquivalent: "h")
        handoff.target = self
        handoff.keyEquivalentModifierMask = [.command, .shift]
        let watch = connection.addItem(withTitle: tr("watch"), action: #selector(watchDesktop), keyEquivalent: "w")
        watch.target = self
        watch.keyEquivalentModifierMask = [.command, .option]
        NSApp.mainMenu = main
    }

    @objc private func disconnect() { model.disconnect() }
    @objc private func watchDesktop() { model.takeover(false) }
    @objc private func triggerSessionHandoff() { model.requestSessionHandoff() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(disconnect) {
            return model.connected || model.recovering
        }
        if item.action == #selector(toggleDesktopShortcut) {
            return model.connected || desktopWindow?.window?.isVisible == true
        }
        if item.action == #selector(triggerSessionHandoff) {
            return model.connected && model.selectedHost != nil && model.selectedSession != nil && !model.busy
        }
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if desktopWindow?.window?.isKeyWindow == true { model.gainedFocus() }
        model.workspaceVisibilityChanged()
    }

    func applicationDidResignActive(_ notification: Notification) {
        model.lostFocus()
        model.workspaceVisibilityChanged()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        focusWorkspace()
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        for observer in windowVisibilityObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowVisibilityObservers.removeAll()
        networkMonitor?.stop()
        networkMonitor = nil
        clipboard?.cancel()
        Task {
            await startup?.value
            await model.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
