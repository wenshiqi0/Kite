import SwiftUI
import Darwin

@main
struct KiteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        MenuBarExtra("Kite", systemImage: "paperplane") {
            WorkspaceView(model: delegate.model, openDesktop: delegate.showDesktop, openLocalHost: delegate.showLocalHost)
                .preferredColorScheme(.dark)
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu(tr("connection")) {
                Button(tr("disconnect")) { delegate.model.disconnect() }.disabled(!delegate.model.connected && !delegate.model.recovering)
                Button(tr("watch")) { delegate.model.takeover(false) }.keyboardShortcut("w", modifiers: [.command, .option])
            }
            CommandGroup(after: .appSettings) {
                Button(tr("local_host")) { delegate.showLocalHost() }
            }
        }
        Settings { SettingsView(model: delegate.model).preferredColorScheme(.dark) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = ClientModel()
    let host = LocalHostModel()
    private var startup: Task<Void, Never>?
    private var clipboard: Task<Void, Never>?
    private var desktopWindow: NSWindowController?
    private var hostWindow: NSWindowController?
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        // These tasks belong to the app, so hiding the menu bar panel cannot
        // cancel initialization, connection recovery or clipboard monitoring.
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

    func showDesktop() {
        if desktopWindow == nil {
            desktopWindow = makeWindow(title: tr("remote_desktop"), name: "KiteDesktop", size: NSSize(width: 1100, height: 740),
                                       content: DesktopWindow(model: model).preferredColorScheme(.dark))
        }
        show(desktopWindow)
        model.startDesktop()
    }

    func showLocalHost() {
        if hostWindow == nil {
            hostWindow = makeWindow(title: tr("local_host"), name: "KiteLocalHost", size: NSSize(width: 680, height: 760),
                                    content: LocalHostView(host: host).preferredColorScheme(.dark))
        }
        show(hostWindow)
    }

    // Auxiliary windows are created only on demand. No regular Window scene is
    // restored at launch, including on the macOS 14 deployment baseline.
    private func makeWindow<Content: View>(title: String, name: String, size: NSSize, content: Content) -> NSWindowController {
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.title = title
        window.isReleasedWhenClosed = false
        window.setContentSize(size)
        window.center()
        window.setFrameAutosaveName(name)
        return NSWindowController(window: window)
    }

    private func show(_ controller: NSWindowController?) {
        NSApp.activate(ignoringOtherApps: true)
        controller?.showWindow(nil)
        controller?.window?.makeKeyAndOrderFront(nil)
    }

    func applicationDidResignActive(_ notification: Notification) { model.lostFocus() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        clipboard?.cancel()
        Task {
            await startup?.value
            await model.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct WindowLifecycle: NSViewRepresentable {
    let model: ClientModel
    func makeNSView(context: Context) -> LifecycleView { LifecycleView(model: model) }
    func updateNSView(_ view: LifecycleView, context: Context) {}
}
@MainActor
final class LifecycleView: NSView {
    let model: ClientModel
    private var observers: [NSObjectProtocol] = []
    init(model: ClientModel) { self.model = model; super.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    override func viewDidMoveToWindow() {
        observers.forEach(NotificationCenter.default.removeObserver); observers.removeAll()
        guard let window else { model.lostFocus(); return }
        if window.isKeyWindow { model.gainedFocus() }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.gainedFocus() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.lostFocus() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.closeDesktop() }
        })
    }
}
