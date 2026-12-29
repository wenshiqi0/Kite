import SwiftUI
import XCTest
@testable import Kite

final class WorkspaceMoreMenuTests: XCTestCase {
    @MainActor
    func testMoreMenuTracksNativeSubmenuAcrossSnapshotsAndRunsActionsAfterClosing() async throws {
        let core = try KiteCore(secretStore: MoreMenuSecrets(), observer: MoreMenuObserver())
        var state = try core.snapshot()
        state.initialized = true
        state.connection = .connected
        let delegate = AppDelegate()
        let model = delegate.model
        model.accept(state)
        let controller = delegate.sessionIsland()
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        controller.showCollapsed()
        let window = try XCTUnwrap(NSApp.windows.first {
            $0.identifier == SessionIslandController.windowID && !existing.contains(ObjectIdentifier($0))
        })
        defer {
            window.identifier = nil
            window.close()
            withExtendedLifetime(delegate) {}
        }
        controller.showWorkspace()
        let view = try XCTUnwrap(window.contentView)
        try await waitForLayout(view, describing: "The workspace did not become the active key window") {
            NSApp.isActive && window.isKeyWindow && morePopup(in: view) != nil
        }

        let island = controller.controls
        let firstDisplay = SessionIslandDisplayOption(id: try XCTUnwrap(island.currentDisplayID), name: "Built-in Display")
        let otherDisplay = SessionIslandDisplayOption(id: .max, name: "External Display")
        let extraDisplay = SessionIslandDisplayOption(id: .max - 1, name: "Another Display")
        island.displayOptions = [firstDisplay, otherDisplay]
        let selected = expectation(description: "Display action ran after tracking")
        island.onSelectDisplay = { id in
            XCTAssertEqual(id, otherDisplay.id)
            island.selectedDisplayID = id
            island.currentDisplayID = id
            selected.fulfill()
        }
        defer { island.onSelectDisplay = nil }

        let popup = try XCTUnwrap(morePopup(in: view))
        let menu = try XCTUnwrap(popup.menu)
        XCTAssertTrue(popup.pullsDown)
        XCTAssertNotNil(popup.image)
        XCTAssertGreaterThanOrEqual(popup.bounds.width, IconControl.hitSize)
        XCTAssertGreaterThanOrEqual(popup.bounds.height, IconControl.hitSize)

        var changed = state
        changed.revision += 1
        changed.connection = .failed
        changed.failure = FailureInfo(kind: .hostKeyChanged, details: "Fixture key changed",
                                      username: "fixture", trustedFingerprint: "old", presentedFingerprint: "new")
        var cleared = changed
        cleared.revision += 1
        cleared.failure = nil
        let snapshots = [changed, cleared]
        let began = expectation(forNotification: NSMenu.didBeginTrackingNotification, object: menu)
        let ended = expectation(forNotification: NSMenu.didEndTrackingNotification, object: menu)
        let tracking = TrackingSequence()
        let displayTimer = Timer(timeInterval: 0.10, repeats: true) { timer in
            MainActor.assumeIsolated {
                do {
                    if tracking.items == nil {
                        let chooser = try XCTUnwrap(menu.item(withTitle: tr("session_island_display")))
                        let submenu = try XCTUnwrap(chooser.submenu)
                        tracking.items = (
                            chooser, submenu, try XCTUnwrap(submenu.item(withTitle: otherDisplay.name)),
                            try XCTUnwrap(menu.item(withTitle: tr("control_room_title")))
                        )
                        XCTAssertNil(menu.item(withTitle: tr("open_desktop")), "WorkspaceMoreMenu must not include session-scoped Open Desktop (§3.6)")
                        XCTAssertEqual(submenu.item(withTitle: firstDisplay.name)?.state, .on)
                        island.displayOptions.append(extraDisplay)
                    }
                    let items = try XCTUnwrap(tracking.items)
                    view.layoutSubtreeIfNeeded()
                    menu.update()
                    XCTAssertTrue(self.morePopup(in: view) === popup)
                    XCTAssertTrue(popup.menu === menu)
                    XCTAssertTrue(menu.item(withTitle: tr("session_island_display")) === items.chooser)
                    XCTAssertTrue(items.chooser.submenu === items.submenu)
                    XCTAssertTrue(items.submenu.item(withTitle: otherDisplay.name) === items.display)
                    XCTAssertNil(items.submenu.item(withTitle: extraDisplay.name))
                    XCTAssertTrue(items.controlRoom.isEnabled)

                    if snapshots.indices.contains(tracking.nextSnapshot) {
                        let snapshot = snapshots[tracking.nextSnapshot]
                        tracking.nextSnapshot += 1
                        model.accept(snapshot)
                        XCTAssertEqual(model.snapshot?.revision, snapshot.revision)
                        return
                    }
                    items.submenu.performActionForItem(at: items.submenu.index(of: items.display))
                    XCTAssertNil(island.selectedDisplayID)
                } catch {
                    XCTFail("The actively tracked display submenu was unavailable: \(error)")
                    selected.fulfill()
                }
                timer.invalidate()
                menu.cancelTrackingWithoutAnimation()
            }
        }
        RunLoop.main.add(displayTimer, forMode: .eventTracking)
        defer { displayTimer.invalidate() }
        popup.performClick(nil)
        await fulfillment(of: [began, ended, selected], timeout: 3)
        XCTAssertEqual(island.currentDisplayID, otherDisplay.id)

        let roomMenuClosed = expectation(forNotification: NSMenu.didEndTrackingNotification, object: menu)
        let visibleWindows = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        let previousFrame = window.frame
        let roomTimer = Timer(timeInterval: 0.10, repeats: false) { _ in
            MainActor.assumeIsolated {
                defer { menu.cancelTrackingWithoutAnimation() }
                let submenu = menu.item(withTitle: tr("session_island_display"))?.submenu
                XCTAssertEqual(submenu?.item(withTitle: otherDisplay.name)?.state, .on)
                XCTAssertEqual(submenu?.item(withTitle: firstDisplay.name)?.state, .off)
                XCTAssertNotNil(submenu?.item(withTitle: extraDisplay.name))
                XCTAssertNil(menu.item(withTitle: tr("open_desktop")))
                guard let room = menu.item(withTitle: tr("control_room_title")) else {
                    XCTFail("The Control Room was unavailable in the reopened menu")
                    return
                }
                menu.performActionForItem(at: menu.index(of: room))
                XCTAssertEqual(window.frame, previousFrame)
                XCTAssertNil(island.preferredContentSize.width)
                XCTAssertTrue(window.isKeyWindow)
            }
        }
        RunLoop.main.add(roomTimer, forMode: .eventTracking)
        defer { roomTimer.invalidate() }
        popup.performClick(nil)
        await fulfillment(of: [roomMenuClosed], timeout: 3)
        let placement = SessionIslandPlacement(screen: try XCTUnwrap(window.screen))
        let roomFrame = placement.expandedFrame(preferredContentSize: WorkspacePage.controlRoom.size)
        try await waitForLayout(view) { window.frame == roomFrame }
        let back = try XCTUnwrap(nativeView(NSButton.self, in: view) { $0.accessibilityIdentifier() == "workspace-page-back" })
        try await waitForLayout(view) { window.firstResponder === back }
        var later = cleared
        later.revision += 1
        later.agentOutput = "Another workspace update"
        model.accept(later)
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertEqual(Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init)), visibleWindows)
        XCTAssertTrue(window.isKeyWindow)
        XCTAssertTrue(window.firstResponder === back)
        XCTAssertNil(window.attachedSheet)

        back.performClick(nil)
        try await waitForLayout(view) {
            island.preferredContentSize.width == nil && window.frame.width == previousFrame.width && back.window == nil
        }
        XCTAssertTrue(window.isKeyWindow)
        XCTAssertTrue(morePopup(in: view) === popup)
    }

    func testConversationMoreMenuEnforcesTaxonomyBoundsOrderingAndBanlist() {
        let actions = WorkspaceConversationMenuActions(
            onFind: {}, onTurnsAndBookmarks: {}, onHandoff: {},
            onTogglePause: {}, onTerminal: {}, onToggleArchive: {}, onDelete: {}
        )
        let bannedTitles = Set([
            tr("new_session"),
            tr("open_desktop"),
            tr("machine_settings"),
            tr("control_room_title"),
            tr("desktop_operate_now"),
            tr("desktop_watch_now"),
            tr("error_diagnostics")
        ])

        for showTurns in [false, true] {
            for canPause in [false, true] {
                for hasTerminal in [false, true] {
                    let state = WorkspaceConversationMenuState(
                        connected: true,
                        canHandoff: true,
                        archived: false,
                        canPause: canPause,
                        isPaused: false,
                        hasTerminal: hasTerminal,
                        showTurnsAndBookmarks: showTurns
                    )
                    let items = WorkspaceConversationMenuBuilder.build(state: state, actions: actions)
                    let commands = items.filter(\.isCommand)
                    let separatorCount = items.filter(\.isSeparator).count
                    let groupCount = separatorCount + 1

                    XCTAssertLessThanOrEqual(commands.count, WorkspaceConversationMenuBuilder.maxCommandCount)
                    XCTAssertLessThanOrEqual(groupCount, WorkspaceConversationMenuBuilder.maxGroupCount)
                    XCTAssertEqual(commands.last?.commandID, "chat-delete-session", "Delete must always be last (§3.3)")
                    XCTAssertEqual(commands.last?.isDestructive, true)
                    XCTAssertTrue(commands.allSatisfy { $0.commandSymbol != nil }, "Every command in macOS More menu must have a leading icon (§3.3)")
                    XCTAssertEqual(commands.contains { $0.commandID == "chat-turns-and-bookmarks" }, showTurns)
                    for cmd in commands {
                        if let title = cmd.commandTitle {
                            XCTAssertFalse(bannedTitles.contains(title), "Banned §3.4 item '\(title)' must not appear in conversation More menu")
                        }
                    }
                }
            }
        }

        // WorkspaceMoreMenu must exclude Open Desktop (§3.6).
        let workspaceItems = WorkspaceMoreMenu.buildItems(island: nil, openControlRoom: {}, openLocalHost: {}, quit: {})
        XCTAssertFalse(workspaceItems.contains { $0.commandTitle == tr("open_desktop") })
        XCTAssertEqual(workspaceItems.compactMap(\.commandTitle), [tr("control_room_title"), tr("local_host"), tr("quit_kite")])
    }

    func testConversationHeaderKeepsDesktopPermanentlyLeftOfMoreAcrossAllCombinations() {
        for badgeCount in [0, 1, 5] {
            for hasTasks in [false, true] {
                for hasSwarm in [false, true] {
                    let slots = WorkspaceConversationHeaderAction.build(
                        inboxBadgeCount: badgeCount,
                        hasAssociatedTasks: hasTasks,
                        hasSwarm: hasSwarm
                    )
                    XCTAssertLessThanOrEqual(slots.count, WorkspaceConversationHeaderAction.maxSlotCount)
                    XCTAssertEqual(slots.last, .more, "More must always occupy index 0 from right (§3.2)")
                    XCTAssertEqual(slots[slots.count - 2], .desktop, "Desktop must stay permanently left of More (§3.2)")
                    XCTAssertEqual(slots.contains(.inbox), badgeCount > 0, "Inbox must appear only when count > 0 (§3.2)")
                    XCTAssertEqual(slots.contains(.tasks), hasTasks)
                    XCTAssertEqual(slots.contains(.swarm), hasSwarm)
                }
            }
        }
    }

    @MainActor
    func testShiftCommandMenuShortcutsDoNotInterceptPlainCommandKeyEquivalents() throws {
        var controlRoomOpened = 0
        var quitTriggered = 0
        let menuView = WorkspaceNativeMenu(
            title: tr("more_actions"),
            symbol: "ellipsis.circle",
            identifier: "test-more-actions"
        ) {
            WorkspaceMoreMenu.buildItems(
                island: nil,
                openControlRoom: { controlRoomOpened += 1 },
                openLocalHost: {},
                quit: { quitTriggered += 1 }
            )
        }
        let host = NSHostingView(rootView: menuView.frame(width: 40, height: 40))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 80, height: 80),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.close() }

        func keyEvent(keyCode: UInt16, chars: String, modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode
            ))
        }

        // Plain ⌘R must NOT trigger ⇧⌘R Control Room item (prevents ControlRoomParityTests regression).
        XCTAssertFalse(window.performKeyEquivalent(with: try keyEvent(keyCode: 15, chars: "r", modifiers: .command)))
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        XCTAssertEqual(controlRoomOpened, 0)

        // ⇧⌘R MUST trigger Control Room.
        XCTAssertTrue(window.performKeyEquivalent(with: try keyEvent(keyCode: 15, chars: "R", modifiers: [.command, .shift])))
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        XCTAssertEqual(controlRoomOpened, 1)

        // ⇧⌘Q must NOT trigger ⌘Q Quit; plain ⌘Q MUST trigger it.
        XCTAssertFalse(window.performKeyEquivalent(with: try keyEvent(keyCode: 12, chars: "Q", modifiers: [.command, .shift])))
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        XCTAssertEqual(quitTriggered, 0)

        XCTAssertTrue(window.performKeyEquivalent(with: try keyEvent(keyCode: 12, chars: "q", modifiers: .command)))
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        XCTAssertEqual(quitTriggered, 1)

        // Verify conversation More menu ⇧⌘F and ⇧⌘H also reject plain ⌘F and ⌘H.
        var findCount = 0
        var handoffCount = 0
        let chatMenuView = WorkspaceNativeMenu(
            title: tr("session_actions"),
            symbol: "ellipsis.circle",
            identifier: "test-chat-actions"
        ) {
            WorkspaceConversationMenuBuilder.build(
                state: WorkspaceConversationMenuState(
                    connected: true, canHandoff: true, archived: false,
                    canPause: false, isPaused: false, hasTerminal: false, showTurnsAndBookmarks: false
                ),
                actions: WorkspaceConversationMenuActions(
                    onFind: { findCount += 1 }, onTurnsAndBookmarks: {},
                    onHandoff: { handoffCount += 1 }, onTogglePause: {},
                    onTerminal: {}, onToggleArchive: {}, onDelete: {}
                )
            )
        }
        let chatHost = NSHostingView(rootView: chatMenuView.frame(width: 40, height: 40))
        window.contentView = chatHost
        chatHost.layoutSubtreeIfNeeded()

        XCTAssertFalse(window.performKeyEquivalent(with: try keyEvent(keyCode: 3, chars: "f", modifiers: .command)))
        XCTAssertFalse(window.performKeyEquivalent(with: try keyEvent(keyCode: 4, chars: "h", modifiers: .command)))
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        XCTAssertEqual(findCount, 0)
        XCTAssertEqual(handoffCount, 0)

        XCTAssertTrue(window.performKeyEquivalent(with: try keyEvent(keyCode: 3, chars: "F", modifiers: [.command, .shift])))
        XCTAssertTrue(window.performKeyEquivalent(with: try keyEvent(keyCode: 4, chars: "H", modifiers: [.command, .shift])))
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        XCTAssertEqual(findCount, 1)
        XCTAssertEqual(handoffCount, 1)
    }

    @MainActor
    private func morePopup(in view: NSView) -> NSPopUpButton? {
        if let popup = view as? NSPopUpButton, popup.accessibilityLabel() == tr("more_actions") { return popup }
        return view.subviews.lazy.compactMap { self.morePopup(in: $0) }.first
    }

    @MainActor
    private final class TrackingSequence {
        var nextSnapshot = 0
        var items: (chooser: NSMenuItem, submenu: NSMenu, display: NSMenuItem, controlRoom: NSMenuItem)?
    }
}

private final class MoreMenuSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Menu fixtures must not create identities")
    }
}

private final class MoreMenuObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}
