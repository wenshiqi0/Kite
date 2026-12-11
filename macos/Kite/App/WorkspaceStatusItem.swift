import SwiftUI

@MainActor
final class WorkspaceStatusItem: NSObject {
    static let windowID = NSUserInterfaceItemIdentifier("KiteWorkspace")
    static let contentSize = NSSize(width: 420, height: 700)

    let item: NSStatusItem
    private let content: WorkspaceView
    private var window: NSWindow?
    private(set) var badgePendingCount = 0
    private(set) var badgeUnreadCount = 0

    var isWorkspaceFocused: Bool {
        NSApp.isActive && window?.isVisible == true && window?.isKeyWindow == true
    }

    init(content: WorkspaceView) {
        self.content = content
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        if let button = item.button {
            button.image = KiteMark.image
            button.imagePosition = .imageOnly
            button.toolTip = "Kite"
            button.setAccessibilityLabel("Kite")
            button.target = self
            button.action = #selector(toggle(_:))
        }
    }

    static func badgeText(count: Int) -> String {
        guard count > 0 else { return "" }
        return count > 99 ? "99+" : "\(count)"
    }

    func updateBadge(pendingCount: Int, unreadCount: Int) {
        let pending = max(0, pendingCount)
        let unread = max(0, unreadCount)
        guard pending != badgePendingCount || unread != badgeUnreadCount else { return }
        badgePendingCount = pending
        badgeUnreadCount = unread
        guard let button = item.button else { return }
        let displayCount = pending > 0 ? pending : unread
        if displayCount <= 0 {
            item.length = NSStatusItem.squareLength
            button.attributedTitle = NSAttributedString(string: "")
            button.title = ""
            button.image = KiteMark.image
            button.imagePosition = .imageOnly
            button.toolTip = "Kite"
            button.setAccessibilityLabel("Kite")
            return
        }
        let text = Self.badgeText(count: displayCount)
        item.length = NSStatusItem.variableLength
        button.image = KiteMark.image
        button.imagePosition = .imageLeading
        var attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: pending > 0 ? .semibold : .medium)
        ]
        if pending > 0 {
            attributes[.foregroundColor] = NSColor.systemOrange
        }
        let prefix = pending > 0 ? " ● " : " "
        button.attributedTitle = NSAttributedString(string: prefix + text, attributes: attributes)
        let label = pending > 0
            ? String(format: tr("inbox_badge_pending"), pending)
            : String(format: tr("inbox_badge_unread"), unread)
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    func showWorkspace() {
        let window = window ?? makeWindow()
        self.window = window
        if !window.isVisible {
            if let button = item.button, let screen = invokingScreen(for: button) {
                place(window, on: screen)
            } else {
                window.center()
            }
        }
        if let sheet = window.attachedSheet {
            window.orderFront(nil)
            if !sheet.isKeyWindow { sheet.makeKeyAndOrderFront(nil) }
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
    }

    @objc private func toggle(_ button: NSStatusBarButton) {
        let window = window ?? makeWindow()
        self.window = window
        let screen = invokingScreen(for: button)
        let sheet = window.attachedSheet
        let sameDisplay = screen == nil || window.screen?.frame == screen?.frame
        if sameDisplay && window.isVisible && window.isOnActiveSpace && window.isKeyWindow && NSApp.isActive && sheet == nil {
            window.orderOut(nil)
            return
        }
        if let screen { place(window, on: screen) }
        else if !window.isVisible { window.center() }
        if NSApp.isActive && window.isOnActiveSpace && sheet?.isKeyWindow == true { return }
        // Order the workspace into the current Space before activating Kite.
        if let sheet {
            window.orderFront(nil)
            if !sheet.isKeyWindow { sheet.makeKeyAndOrderFront(nil) }
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: content.preferredColorScheme(.dark))
        hosting.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.contentSize),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentViewController = hosting
        window.identifier = Self.windowID
        window.title = "Kite"
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.hidesOnDeactivate = false
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        return window
    }

    private func invokingScreen(for button: NSStatusBarButton) -> NSScreen? {
        let screens = NSScreen.screens
        let pointer = NSEvent.mouseLocation
        let pointerScreen = screens.first { $0.frame.contains(pointer) }
        if let pointerScreen {
            let menuBarBottom = min(pointerScreen.visibleFrame.maxY, pointerScreen.frame.maxY - NSStatusBar.system.thickness)
            if pointer.y >= menuBarBottom { return pointerScreen }
        }
        return button.window?.screen ?? pointerScreen ?? NSScreen.main ?? screens.first
    }

    private func place(_ window: NSWindow, on screen: NSScreen) {
        let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: Self.contentSize)).size
        let frame = Self.topRightFrame(of: size, in: screen.visibleFrame)
        if window.frame != frame { window.setFrame(frame, display: false) }
    }

    static func topRightFrame(of size: NSSize, in visibleFrame: NSRect) -> NSRect {
        let margin: CGFloat = 8
        let bounds = visibleFrame.insetBy(dx: visibleFrame.width > 2 * margin ? margin : 0,
                                         dy: visibleFrame.height > 2 * margin ? margin : 0)
        let width = min(size.width, bounds.width)
        let height = min(size.height, bounds.height)
        return NSRect(x: bounds.maxX - width, y: bounds.maxY - height, width: width, height: height)
    }
}

@MainActor
enum KiteMark {
    static let image: NSImage = {
        let image = NSImage(size: NSSize(width: 17, height: 17), flipped: true) { _ in
            NSColor.black.set()
            let diamond = NSBezierPath()
            diamond.move(to: NSPoint(x: 9.5, y: 0.75))
            diamond.line(to: NSPoint(x: 15.5, y: 5.5))
            diamond.line(to: NSPoint(x: 8.5, y: 11.75))
            diamond.line(to: NSPoint(x: 2.75, y: 5.5))
            diamond.close()
            diamond.fill()

            let tail = NSBezierPath()
            tail.lineWidth = 1.4
            tail.lineCapStyle = .round
            tail.move(to: NSPoint(x: 8.5, y: 11))
            tail.curve(to: NSPoint(x: 4.5, y: 16), controlPoint1: NSPoint(x: 10, y: 15), controlPoint2: NSPoint(x: 4.5, y: 13))
            tail.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }()
}
