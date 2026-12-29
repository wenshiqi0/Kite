import AppKit
import SwiftUI

struct WorkspaceMoreMenu: View {
    let model: ClientModel
    let island: SessionIslandControls?
    let openLocalHost: () -> Void
    let openControlRoom: () -> Void

    static func buildItems(
        island: SessionIslandControls?,
        openControlRoom: @escaping () -> Void,
        openLocalHost: @escaping () -> Void,
        quit: @escaping () -> Void
    ) -> [WorkspaceMenuItem] {
        var items: [WorkspaceMenuItem] = [
            .button(
                tr("control_room_title"),
                symbol: "rectangle.3.group",
                id: "workspace-control-room",
                shortcut: "r",
                modifiers: [.command, .shift],
                action: openControlRoom
            ),
            .button(
                tr("local_host"),
                symbol: "desktopcomputer",
                id: "workspace-local-host",
                action: openLocalHost
            )
        ]
        if let island, island.displayOptions.count > 1 {
            var displays: [WorkspaceMenuItem] = [
                .button(tr("session_island_display_auto"), selected: island.selectedDisplayID == nil) {
                    island.selectDisplay(nil)
                },
                .separator
            ]
            for display in island.displayOptions {
                displays.append(.button(display.name, selected: island.currentDisplayID == display.id) {
                    island.selectDisplay(display.id)
                })
            }
            items.append(.submenu(tr("session_island_display"), "display", displays))
        }
        items.append(.separator)
        items.append(.button(
            tr("quit_kite"),
            symbol: "power",
            id: "workspace-quit",
            shortcut: "q",
            modifiers: .command,
            action: quit
        ))
        return items
    }

    var body: some View {
        WorkspaceNativeMenu(
            title: tr("more_actions"), symbol: "ellipsis.circle", identifier: "workspace-more-actions",
            tint: KitePalette.mutedNS
        ) {
            Self.buildItems(
                island: island,
                openControlRoom: openControlRoom,
                openLocalHost: openLocalHost,
                quit: { NSApp.terminate(nil) }
            )
        }
    }
}

enum WorkspaceMenuItem {
    case command(
        String,
        symbol: String?,
        identifier: String?,
        shortcut: String,
        modifiers: NSEvent.ModifierFlags,
        enabled: Bool,
        selected: Bool,
        destructive: Bool,
        action: () -> Void
    )
    case submenu(String, String?, [WorkspaceMenuItem])
    case label(String)
    case separator

    static func button(
        _ title: String,
        symbol: String? = nil,
        id: String? = nil,
        shortcut: String = "",
        modifiers: NSEvent.ModifierFlags = .command,
        enabled: Bool = true,
        selected: Bool = false,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> Self {
        .command(
            title,
            symbol: symbol,
            identifier: id,
            shortcut: shortcut,
            modifiers: modifiers,
            enabled: enabled,
            selected: selected,
            destructive: destructive,
            action: action
        )
    }

    var isSeparator: Bool {
        if case .separator = self { return true }
        return false
    }

    var isCommand: Bool {
        if case .command = self { return true }
        return false
    }

    var commandTitle: String? {
        if case .command(let title, _, _, _, _, _, _, _, _) = self { return title }
        return nil
    }

    var commandID: String? {
        if case .command(_, _, let id, _, _, _, _, _, _) = self { return id }
        return nil
    }

    var commandSymbol: String? {
        if case .command(_, let symbol, _, _, _, _, _, _, _) = self { return symbol }
        return nil
    }

    var isDestructive: Bool {
        if case .command(_, _, _, _, _, _, _, let destructive, _) = self { return destructive }
        return false
    }
}

struct WorkspaceNativeMenu: NSViewRepresentable {
    let title: String
    let symbol: String
    let identifier: String
    var tint: NSColor? = KitePalette.mutedNS
    let items: () -> [WorkspaceMenuItem]

    func makeCoordinator() -> Coordinator { Coordinator(items: items) }

    func makeNSView(context: Context) -> HoverPopUpButton {
        let button = HoverPopUpButton(frame: .zero, pullsDown: true)
        button.isBordered = false
        button.focusRingType = .none
        button.bezelStyle = .smallSquare
        button.imagePosition = .imageOnly
        (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.setAccessibilityIdentifier(identifier)

        let baseTint = tint ?? KitePalette.mutedNS
        let heading = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        button.configureSymbol(name: symbol, baseTint: baseTint, heading: heading)

        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        menu.addItem(heading)
        menu.delegate = context.coordinator
        context.coordinator.button = button
        context.coordinator.menuNeedsUpdate(menu)
        button.menu = menu
        return button
    }

    func updateNSView(_ button: HoverPopUpButton, context: Context) {
        context.coordinator.items = items
        context.coordinator.button = button
    }

    final class HoverPopUpButton: NSPopUpButton {
        private var trackingArea: NSTrackingArea?
        private var symbolName = ""
        private var baseTint: NSColor = KitePalette.mutedNS
        private weak var headingItem: NSMenuItem?
        private var hovering = false
        private var menuOpen = false

        func configureSymbol(name: String, baseTint: NSColor, heading: NSMenuItem) {
            self.symbolName = name
            self.baseTint = baseTint
            self.headingItem = heading
            updateHeadingImage()
        }

        func setMenuOpen(_ open: Bool) {
            guard menuOpen != open else { return }
            menuOpen = open
            if !open { hovering = false }
            updateHeadingImage()
            needsDisplay = true
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            super.mouseEntered(with: event)
            guard isEnabled else { return }
            hovering = true
            updateHeadingImage()
            needsDisplay = true
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            hovering = false
            updateHeadingImage()
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            if isEnabled && (hovering || menuOpen) {
                let pillSize: CGFloat = 28
                let pillRect = NSRect(
                    x: (bounds.width - pillSize) / 2,
                    y: (bounds.height - pillSize) / 2,
                    width: pillSize,
                    height: pillSize
                )
                let fill = menuOpen ? KitePalette.selectedNS : KitePalette.iconHoverNS
                fill.setFill()
                NSBezierPath(roundedRect: pillRect, xRadius: 8, yRadius: 8).fill()
            }
            super.draw(dirtyRect)
        }

        private func updateHeadingImage() {
            guard let headingItem, !symbolName.isEmpty else { return }
            let tintColor = (hovering || menuOpen) ? KitePalette.textNS : baseTint
            let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
                .applying(.init(paletteColors: [tintColor]))
            headingItem.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration)
            if menu != nil {
                synchronizeTitleAndSelectedItem()
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSMenuDelegate {
        var items: () -> [WorkspaceMenuItem]
        weak var button: HoverPopUpButton?
        private var tracking = false
        private var pendingAction: (() -> Void)?

        init(items: @escaping () -> [WorkspaceMenuItem]) {
            self.items = items
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            // SwiftUI can update while AppKit tracks the menu. Keep the tracked items and submenus stable.
            guard !tracking else { return }
            for item in menu.items.dropFirst() { menu.removeItem(item) }
            for entry in items() { menu.addItem(item(for: entry)) }
        }

        func menuWillOpen(_ menu: NSMenu) {
            tracking = true
            button?.setMenuOpen(true)
        }

        func menuDidClose(_ menu: NSMenu) {
            tracking = false
            button?.setMenuOpen(false)
            guard let action = pendingAction else { return }
            pendingAction = nil
            performAfterTracking(action)
        }

        private func item(for entry: WorkspaceMenuItem) -> NSMenuItem {
            switch entry {
            case let .command(title, symbol, identifier, shortcut, modifiers, enabled, selected, destructive, action):
                // AppKit NSMenuItem requires an uppercase keyEquivalent when .shift is in the modifier mask;
                // a lowercase keyEquivalent with [.command, .shift] silently matches plain Command instead.
                let resolvedKey = modifiers.contains(.shift) ? shortcut.uppercased() : shortcut.lowercased()
                let item = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: resolvedKey)
                if !resolvedKey.isEmpty {
                    item.keyEquivalentModifierMask = modifiers
                }
                item.target = self
                item.representedObject = action
                item.isEnabled = enabled
                item.state = selected ? .on : .off
                if let identifier { item.identifier = NSUserInterfaceItemIdentifier(identifier) }
                if destructive && enabled {
                    item.attributedTitle = NSAttributedString(
                        string: title,
                        attributes: [
                            .foregroundColor: KitePalette.errorNS,
                            .font: NSFont.menuFont(ofSize: 0)
                        ]
                    )
                }
                if let symbol {
                    let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                    if destructive && enabled {
                        let config = NSImage.SymbolConfiguration(paletteColors: [KitePalette.errorNS])
                        item.image = base?.withSymbolConfiguration(config)
                    } else {
                        item.image = base
                    }
                }
                return item
            case let .submenu(title, symbol, children):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
                let submenu = NSMenu(title: title)
                submenu.autoenablesItems = false
                for child in children { submenu.addItem(self.item(for: child)) }
                item.submenu = submenu
                return item
            case let .label(title):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                return item
            case .separator:
                return .separator()
            }
        }

        @objc private func invoke(_ item: NSMenuItem) {
            guard item.isEnabled, let action = item.representedObject as? () -> Void else { return }
            if tracking { pendingAction = action }
            else { performAfterTracking(action) }
        }

        private func performAfterTracking(_ action: @escaping () -> Void) {
            // Menu actions can arrive before or after menuDidClose. Default mode keeps them outside tracking.
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.tracking { self.pendingAction = action }
                    else { action() }
                }
            }
        }
    }
}
