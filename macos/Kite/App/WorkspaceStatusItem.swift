import SwiftUI

@MainActor
final class WorkspaceStatusItem: NSObject {
    static let windowID = NSUserInterfaceItemIdentifier("KiteWorkspace")
    static let contentSize = NSSize(width: 420, height: 700)

    let item: NSStatusItem
    private let content: WorkspaceView
    private var window: NSWindow?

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

    @objc private func toggle(_ button: NSStatusBarButton) {
        let window = window ?? makeWindow()
        self.window = window
        let sheet = window.attachedSheet
        if window.isVisible && window.isKeyWindow && NSApp.isActive && sheet == nil {
            window.orderOut(nil)
            return
        }
        if !window.isVisible { place(window, under: button) }
        NSApp.activate(ignoringOtherApps: true)
        if let sheet {
            window.orderFront(nil)
            sheet.makeKeyAndOrderFront(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
        }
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
        window.hidesOnDeactivate = false
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        return window
    }

    private func place(_ window: NSWindow, under button: NSStatusBarButton) {
        guard let buttonWindow = button.window, let screen = buttonWindow.screen ?? NSScreen.main else {
            window.center()
            return
        }
        let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: Self.contentSize)).size
        let width = min(size.width, bounds.width)
        let height = min(size.height, bounds.height)
        let top = min(max(anchor.minY - 8, bounds.minY + height), bounds.maxY)
        let x = min(max(anchor.midX - width / 2, bounds.minX), bounds.maxX - width)
        window.setFrame(NSRect(x: x, y: top - height, width: width, height: height), display: false)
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
