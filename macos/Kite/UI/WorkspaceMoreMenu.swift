import SwiftUI

struct WorkspaceMoreMenu: NSViewRepresentable {
    let model: ClientModel
    let island: SessionIslandControls?
    let openLocalHost: () -> Void
    let openDesktop: () -> Void
    let openControlRoom: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(content: self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let title = tr("more_actions")
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.isBordered = false
        button.bezelStyle = .smallSquare
        button.imagePosition = .imageOnly
        (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.setAccessibilityIdentifier("workspace-more-actions")

        let heading = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let size = NSFont.preferredFont(forTextStyle: .callout, options: [:]).pointSize
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
            .applying(.init(paletteColors: [WorkspaceView.actionTint]))
        heading.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        menu.addItem(heading)
        menu.delegate = context.coordinator
        context.coordinator.menuNeedsUpdate(menu)
        button.menu = menu
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.content = self
    }

    @MainActor
    final class Coordinator: NSObject, NSMenuDelegate {
        private enum Action {
            case localHost, desktop, controlRoom, display(CGDirectDisplayID?), quit
        }

        var content: WorkspaceMoreMenu
        private var tracking = false
        private var pendingAction: Action?

        init(content: WorkspaceMoreMenu) {
            self.content = content
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            // SwiftUI may refresh throughout tracking. Keep AppKit's menu items and submenus in place until it closes.
            guard !tracking else { return }
            for item in menu.items.dropFirst() { menu.removeItem(item) }
            menu.addItem(item(tr("local_host"), action: .localHost))
            let desktop = item(tr("open_desktop"), action: .desktop)
            desktop.isEnabled = content.model.connected && !content.model.busy
            menu.addItem(desktop)
            menu.addItem(item(tr("control_room_title"), action: .controlRoom))
            if let island = content.island, island.displayOptions.count > 1 {
                let title = tr("session_island_display")
                let chooser = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                chooser.image = NSImage(systemSymbolName: "display", accessibilityDescription: nil)
                let submenu = NSMenu(title: title)
                submenu.autoenablesItems = false
                let automatic = item(tr("session_island_display_auto"), action: .display(nil))
                automatic.state = island.selectedDisplayID == nil ? .on : .off
                submenu.addItem(automatic)
                submenu.addItem(.separator())
                for display in island.displayOptions {
                    let row = item(display.name, action: .display(display.id))
                    row.state = island.currentDisplayID == display.id ? .on : .off
                    submenu.addItem(row)
                }
                chooser.submenu = submenu
                menu.addItem(chooser)
            }
            menu.addItem(.separator())
            menu.addItem(item(tr("quit_kite"), action: .quit, shortcut: "q"))
        }

        func menuWillOpen(_ menu: NSMenu) { tracking = true }

        func menuDidClose(_ menu: NSMenu) {
            tracking = false
            guard let action = pendingAction else { return }
            pendingAction = nil
            performAfterTracking(action)
        }

        private func item(_ title: String, action: Action, shortcut: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: shortcut)
            item.target = self
            item.representedObject = action
            return item
        }

        @objc private func invoke(_ item: NSMenuItem) {
            guard let action = item.representedObject as? Action else { return }
            if tracking { pendingAction = action }
            else { performAfterTracking(action) }
        }

        private func performAfterTracking(_ action: Action) {
            // A menu can dispatch its action before or after menuDidClose. The default run-loop mode
            // keeps activation and display changes outside AppKit's tracking loop in both cases.
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.tracking {
                        self.pendingAction = action
                        return
                    }
                    switch action {
                    case .localHost: self.content.openLocalHost()
                    case .desktop:
                        if self.content.model.connected && !self.content.model.busy { self.content.openDesktop() }
                    case .controlRoom: self.content.openControlRoom()
                    case .display(let id): self.content.island?.selectDisplay(id)
                    case .quit: NSApp.terminate(nil)
                    }
                }
            }
        }
    }
}
