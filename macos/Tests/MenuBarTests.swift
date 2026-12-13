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

private struct DisclosureFixture: View {
    let onExpansion: (Bool) -> Void
    let onChildClick: () -> Void
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: { expanded }, set: { value in
            expanded = value
            onExpansion(value)
        })) {
            Button(action: onChildClick) {
                Text("Child action")
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
        } label: {
            Text("Permissions")
        }
        .disclosureGroupStyle(FullWidthDisclosureStyle())
        .frame(width: 280, height: 120, alignment: .topLeading)
    }
}

final class MenuBarTests: XCTestCase {
    @MainActor
    func testWorkspaceAnchorsToTopRightOfSecondaryDisplay() {
        let visibleFrame = NSRect(x: -1800, y: -300, width: 1680, height: 1010)
        let frame = WorkspaceStatusItem.topRightFrame(of: NSSize(width: 420, height: 728), in: visibleFrame)
        XCTAssertEqual(frame, NSRect(x: -548, y: -26, width: 420, height: 728))
    }

    @MainActor
    func testWorkspaceFitsSmallerVisibleDisplayBounds() {
        let size = NSSize(width: 420, height: 728)
        let smallDisplay = NSRect(x: 44, y: 1200, width: 312, height: 520)
        XCTAssertEqual(WorkspaceStatusItem.topRightFrame(of: size, in: smallDisplay),
                       NSRect(x: 52, y: 1208, width: 296, height: 504))
        let narrowVisibleArea = NSRect(x: -140, y: 820, width: 12, height: 92)
        XCTAssertEqual(WorkspaceStatusItem.topRightFrame(of: size, in: narrowVisibleArea),
                       NSRect(x: -140, y: 828, width: 12, height: 76))
    }

    @MainActor
    func testWorkspaceFooterAcceptsClicksInIconPaddingAtCompactWidths() async throws {
        var settingsOpened = 0
        let content = NSHostingController(rootView: WorkspaceView(
            model: ClientModel(), openDesktop: {}, openLocalHost: {}, openSettings: { settingsOpened += 1 }
        ))
        content.sizingOptions = []
        let window = NSWindow(contentViewController: content)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }

        for width: CGFloat in [420, 296] {
            let previousCount = settingsOpened
            window.setContentSize(NSSize(width: width, height: 504))
            try await Task.sleep(for: .milliseconds(100))
            let view = content.view
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(view.bounds.width, width, accuracy: 1)

            let popups = popUpButtons(in: view)
            let hosts = try XCTUnwrap(popups.first { $0.accessibilityLabel() == tr("hosts") })
            let footerY = hosts.convert(hosts.bounds, to: view).midY
            let moreActions = try XCTUnwrap(popups.first {
                $0 !== hosts && abs($0.convert($0.bounds, to: view).midY - footerY) < 1
            })
            XCTAssertGreaterThanOrEqual(moreActions.bounds.width, 34)
            XCTAssertGreaterThanOrEqual(moreActions.bounds.height, 34)
            try assertPopupHit(moreActions, in: view, at: NSPoint(x: moreActions.bounds.midX, y: 3))

            let menuFrame = moreActions.convert(moreActions.bounds, to: view)
            // Click the Settings target beside the menu, above the gear itself.
            try click(NSPoint(x: menuFrame.minX - 17, y: menuFrame.minY + 3), in: view)
            XCTAssertEqual(settingsOpened, previousCount + 1)
        }
    }

    @MainActor
    func testDisclosureTitleAndPaddingToggleWithoutInterceptingChildClick() async throws {
        var expansions: [Bool] = []
        var childClicks = 0
        let view = NSHostingView(rootView: DisclosureFixture(
            onExpansion: { expansions.append($0) }, onChildClick: { childClicks += 1 }
        ))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        view.layoutSubtreeIfNeeded()

        let title = NSPoint(x: 42, y: 17)
        let rowPadding = NSPoint(x: view.bounds.maxX - 5, y: 3)
        try click(title, in: view)
        XCTAssertEqual(expansions, [true])

        try await Task.sleep(for: .milliseconds(50))
        view.layoutSubtreeIfNeeded()
        try click(NSPoint(x: 32, y: 51), in: view)
        XCTAssertEqual(childClicks, 1)
        XCTAssertEqual(expansions, [true])

        try click(rowPadding, in: view)
        XCTAssertEqual(expansions, [true, false])
    }

    @MainActor
    private func click(_ point: NSPoint, in view: NSView) throws {
        let window = try XCTUnwrap(view.window)
        let location = view.convert(point, to: nil)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
            ))
            window.sendEvent(event)
        }
    }

    @MainActor
    func testHostsMenuKeepsItsNativeItemsDuringTrackingAndRefreshesOnReopen() async throws {
        let model = ClientModel()
        let core = try KiteCore(secretStore: PresentationSecrets(), observer: PresentationObserver())
        var state = try core.snapshot()
        state.initialized = true
        let host = HostRecord(id: "fixture", host: "before.fixture", port: 22, username: "fixture",
                              terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        let other = HostRecord(id: "second-fixture", host: "other.fixture", port: 22, username: "fixture",
                               terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        state.hosts = [host, other]
        model.accept(state)
        let status = WorkspaceStatusItem(content: WorkspaceView(
            model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}
        ))
        defer { NSStatusBar.system.removeStatusItem(status.item) }
        try XCTUnwrap(status.item.button).performClick(nil)
        let window = try XCTUnwrap(NSApp.windows.first { $0.identifier == WorkspaceStatusItem.windowID && $0.isVisible })
        defer {
            for pending in window.sheets { window.endSheet(pending) }
            window.identifier = nil
            window.close()
        }
        try await Task.sleep(for: .milliseconds(100))
        window.contentView?.layoutSubtreeIfNeeded()
        let popup = try XCTUnwrap(popUpButtons(in: window.contentView).first { $0.accessibilityLabel() == tr("hosts") })
        let menu = try XCTUnwrap(popup.menu)
        XCTAssertTrue(popup.pullsDown)
        XCTAssertNotNil(popup.image)
        XCTAssertGreaterThanOrEqual(popup.bounds.width, 34)
        XCTAssertGreaterThanOrEqual(popup.bounds.height, 34)
        try assertPopupHit(popup, in: XCTUnwrap(window.contentView), at: NSPoint(x: popup.bounds.midX, y: 3))
        let beforeTitle = "\(host.host) · \(connectionLabel(.disconnected))"
        let afterTitle = "after.fixture · \(connectionLabel(.connected))"

        state.revision += 1
        state.hosts[0].host = "after.fixture"
        state.hosts.swapAt(0, 1)
        state.hostConnections = [HostConnectionInfo(hostId: host.id, connection: .connected, terminalBackend: .herdrCore, resources: nil, sessions: [],
                                                   selectedSession: nil, providers: [], sessionSort: .recentActivity)]
        let updated = state
        let updatedWhileTracking = expectation(description: "Model revision accepted during native menu tracking")
        let timer = Timer(timeInterval: 0.15, repeats: false) { _ in
            MainActor.assumeIsolated {
                defer {
                    menu.cancelTrackingWithoutAnimation()
                    updatedWhileTracking.fulfill()
                }
                let add = menu.item(withTitle: tr("add_host"))
                let row = menu.item(withTitle: beforeTitle)
                let submenu = row?.submenu
                let connect = submenu?.item(withTitle: tr("connect"))
                XCTAssertNotNil(add)
                XCTAssertNotNil(row)
                XCTAssertNotNil(connect)

                model.accept(updated)
                window.contentView?.layoutSubtreeIfNeeded()
                menu.update()
                XCTAssertTrue(popup.menu === menu)
                XCTAssertTrue(menu.item(withTitle: tr("add_host")) === add)
                XCTAssertTrue(menu.item(withTitle: beforeTitle) === row)
                XCTAssertTrue(row?.submenu === submenu)
                XCTAssertTrue(submenu?.item(withTitle: tr("connect")) === connect)
                XCTAssertNil(menu.item(withTitle: afterTitle))
            }
        }
        RunLoop.main.add(timer, forMode: .eventTracking)
        defer { timer.invalidate() }
        popup.performClick(nil)
        await fulfillment(of: [updatedWhileTracking], timeout: 3)

        let previous = try XCTUnwrap(menu.item(withTitle: beforeTitle)?.submenu)
        let edit = try XCTUnwrap(previous.item(withTitle: tr("machine_settings")))
        let editorOpened = expectation(forNotification: NSWindow.willBeginSheetNotification, object: window)
        previous.performActionForItem(at: previous.index(of: edit))
        await fulfillment(of: [editorOpened], timeout: 3)
        let editorSheet = try XCTUnwrap(window.attachedSheet)
        editorSheet.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(textFields(in: editorSheet.contentView).contains { $0.stringValue == "after.fixture" })
        let editorClosed = expectation(forNotification: NSWindow.didEndSheetNotification, object: window)
        NSApp.sendEvent(try key("\u{1b}", code: 53, in: editorSheet))
        await fulfillment(of: [editorClosed], timeout: 3)

        let reopened = expectation(description: "Native popup opened again with refreshed rows")
        let reopenTimer = Timer(timeInterval: 0.15, repeats: false) { _ in
            MainActor.assumeIsolated {
                XCTAssertNil(menu.item(withTitle: beforeTitle))
                XCTAssertNotNil(menu.item(withTitle: afterTitle)?.submenu?.item(withTitle: tr("disconnect")))
                menu.cancelTrackingWithoutAnimation()
                reopened.fulfill()
            }
        }
        RunLoop.main.add(reopenTimer, forMode: .eventTracking)
        defer { reopenTimer.invalidate() }
        popup.performClick(nil)
        await fulfillment(of: [reopened], timeout: 3)
    }

    @MainActor
    private func assertPopupHit(_ popup: NSPopUpButton, in view: NSView, at point: NSPoint, line: UInt = #line) throws {
        let hit = try XCTUnwrap(view.hitTest(popup.convert(point, to: view.superview)), line: line)
        XCTAssertTrue(hit === popup || hit.isDescendant(of: popup), "A click in the padding must reach the native control", line: line)
    }

    @MainActor
    private func popUpButtons(in view: NSView?) -> [NSPopUpButton] {
        guard let view else { return [] }
        return (view as? NSPopUpButton).map { [$0] } ?? view.subviews.flatMap { popUpButtons(in: $0) }
    }

    @MainActor
    func testAddMachineKeepsKeyboardFocusThroughTrustAndStatusItemReactivation() async throws {
        try await exerciseMachineEditor(HostDraft())
    }

    @MainActor
    func testEditMachineKeepsKeyboardFocusThroughTrustAndStatusItemReactivation() async throws {
        let host = HostRecord(id: "edit-fixture", host: "edit.local", port: 2222, username: "fixture",
                              terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        try await exerciseMachineEditor(HostDraft(host, alias: "Editing fixture"))
    }

    @MainActor
    private func exerciseMachineEditor(_ draft: HostDraft) async throws {
        let delegate = AppDelegate()
        let model = delegate.model
        let status = WorkspaceStatusItem(content: WorkspaceView(
            model: model, openDesktop: delegate.showDesktop, openLocalHost: delegate.showLocalHost,
            openSettings: delegate.showSettings, editor: draft
        ))
        defer { NSStatusBar.system.removeStatusItem(status.item) }
        let button = try XCTUnwrap(status.item.button)
        let core = try KiteCore(secretStore: PresentationSecrets(), observer: PresentationObserver())
        var state = try core.snapshot()
        state.initialized = true
        state.deviceId = "fixture-device-id"
        state.deviceKey = DeviceKeyInfo(publicKeyOpenssh: "ssh-ed25519 fixture", fingerprint: "SHA256:fixture")
        model.accept(state)
        NSApp.activate(ignoringOtherApps: true)
        button.performClick(nil)
        let window = try XCTUnwrap(NSApp.windows.first { $0.identifier == WorkspaceStatusItem.windowID && $0.isVisible })
        defer {
            for pending in window.sheets { window.endSheet(pending) }
            window.identifier = nil
            window.close()
        }
        try await Task.sleep(for: .milliseconds(350))
        let sheet = try XCTUnwrap(window.attachedSheet)
        sheet.contentView?.layoutSubtreeIfNeeded()
        let editorFields = textFields(in: sheet.contentView).map(\.stringValue)
        XCTAssertTrue(editorFields.contains("ssh-ed25519 fixture"),
                      "HostEditor must display the device SSH public key; got \(editorFields)")
        let port = try XCTUnwrap(textFields(in: sheet.contentView).first { $0.isEditable && $0.stringValue == draft.port })
        XCTAssertTrue(sheet.makeFirstResponder(port))
        let editor = try XCTUnwrap(port.currentEditor() as? NSTextView)
        editor.setSelectedRange(NSRange(location: draft.port.utf16.count, length: 0))
        NSApp.sendEvent(try key("4", code: 21, in: sheet))
        XCTAssertEqual(editor.string, draft.port + "4")

        let caret = NSRange(location: 1, length: 0)
        editor.setSelectedRange(caret)
        for tick in 1...3 {
            state.revision += 1
            state.agentOutput = "Background update \(tick)"
            model.accept(state)
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertTrue(sheet.firstResponder === editor)
            XCTAssertEqual(editor.selectedRange(), caret)
        }

        state.revision += 1
        state.pendingHostKey = HostKeyConfirmation(hostId: "fixture", address: "studio.local:22", fingerprint: "SHA256:fixture")
        model.accept(state)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(window.attachedSheet === sheet)
        XCTAssertEqual(window.sheets.count, 1, "Trust presentation must wait until machine editing ends")
        XCTAssertTrue(NSApp.keyWindow === sheet)
        XCTAssertTrue(sheet.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), caret)

        delegate.showSettings()
        let settings = try XCTUnwrap(NSApp.windows.first { $0.identifier?.rawValue == "KiteSettings" && $0.isVisible })
        defer {
            settings.identifier = nil
            settings.close()
        }
        settings.contentView?.layoutSubtreeIfNeeded()
        let settingsFields = textFields(in: settings.contentView).map(\.stringValue)
        XCTAssertTrue(settingsFields.contains("SHA256:fixture"),
                      "SettingsView must display the SSH public key fingerprint; got \(settingsFields)")
        XCTAssertTrue(settingsFields.contains("fixture-device-id"),
                      "SettingsView must display deviceId alongside SSH fingerprint; got \(settingsFields)")
        XCTAssertTrue(NSApp.keyWindow === settings)
        button.performClick(nil)
        XCTAssertTrue(NSApp.keyWindow === sheet)
        XCTAssertTrue(port.currentEditor() === editor)
        XCTAssertEqual(editor.selectedRange(), caret)
        button.performClick(nil)
        XCTAssertTrue(NSApp.keyWindow === sheet)
        XCTAssertTrue(sheet.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), caret)

        NSApp.sendEvent(try key("5", code: 23, in: sheet))
        XCTAssertEqual(editor.string, String(draft.port.prefix(1)) + "5" + draft.port.dropFirst() + "4")

        let dismissing = expectation(forNotification: NSWindow.didEndSheetNotification, object: window)
        NSApp.sendEvent(try key("\u{1b}", code: 53, in: sheet))
        await fulfillment(of: [dismissing], timeout: 3)
        try await Task.sleep(for: .milliseconds(350))
        let trust = try XCTUnwrap(window.attachedSheet)
        XCTAssertFalse(trust === sheet, "The trust prompt must be presented after canceling machine editing")
        let trustDismissed = expectation(forNotification: NSWindow.didEndSheetNotification, object: window)
        state.revision += 1
        state.pendingHostKey = nil
        model.accept(state)
        await fulfillment(of: [trustDismissed], timeout: 3)
    }

    @MainActor
    private func textFields(in view: NSView?) -> [NSTextField] {
        guard let view else { return [] }
        return (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { textFields(in: $0) }
    }

    @MainActor
    private func key(_ text: String, code: UInt16, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                     windowNumber: window.windowNumber, context: nil, characters: text,
                                     charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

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
        XCTAssertTrue(window.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertEqual(window.frame.width, 420)
        let hostedView = try XCTUnwrap(window.contentView)
        hostedView.layoutSubtreeIfNeeded()
        XCTAssertEqual(hostedView.bounds.width, 420)
        let screen = try XCTUnwrap(window.screen)
        XCTAssertEqual(window.frame.maxX, screen.visibleFrame.maxX - 8, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, screen.visibleFrame.maxY - 8, accuracy: 1)
        let anchoredFrame = window.frame

        delegate.showSettings()
        let settings = try XCTUnwrap(NSApp.windows.first { $0.identifier?.rawValue == "KiteSettings" && $0.isVisible })
        defer {
            settings.identifier = nil
            if settings.isVisible { settings.close() }
        }
        XCTAssertTrue(settings.isVisible)
        XCTAssertEqual(settings.frame.width, 420)
        XCTAssertTrue(window.isVisible, "Opening another Kite window must leave the workspace visible")
        window.setFrameOrigin(NSPoint(x: anchoredFrame.minX - 24, y: anchoredFrame.minY - 24))
        button.performClick(nil)
        XCTAssertTrue(window.isVisible, "Clicking the status item should refocus an unfocused workspace")
        XCTAssertEqual(window.frame, anchoredFrame, "Refocusing the workspace should return it to the top-right anchor")
        settings.close()

        let core = try KiteCore(secretStore: PresentationSecrets(), observer: PresentationObserver())
        var state = try core.snapshot()
        state.initialized = true
        state.deviceId = "fixture-device-id"
        state.deviceKey = DeviceKeyInfo(publicKeyOpenssh: "ssh-ed25519 fixture", fingerprint: "SHA256:fixture")
        state.connection = .awaitingTrust
        state.pendingHostKey = HostKeyConfirmation(hostId: "fixture", address: "studio.local:22",
                                                  fingerprint: "SHA256:0123456789012345678901234567890123456789012")
        XCTAssertEqual(connectionLabel(.awaitingTrust), tr("awaiting_trust"))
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
        let trustFields = textFields(in: trustView).map(\.stringValue)
        XCTAssertTrue(trustFields.contains("SHA256:0123456789012345678901234567890123456789012"),
                      "TrustSheet must show the pending host fingerprint; got \(trustFields)")
        try attachSnapshot(trustView, name: "workspace-trust")

        let dismissing = expectation(forNotification: NSWindow.didEndSheetNotification, object: window)
        let hostKeyChanged = FailureInfo(kind: .hostKeyChanged, details: "host key changed", username: "fixture",
                                         trustedFingerprint: "SHA256:old", presentedFingerprint: "SHA256:new")
        state.revision += 1
        state.connection = .failed
        state.pendingHostKey = nil
        state.selectedHost = "fixture"
        state.hosts = [HostRecord(id: "fixture", host: "studio.local", port: 22, username: "fixture",
                                  terminalPath: nil, streamHost: nil, sunshinePort: 47989)]
        state.failure = hostKeyChanged
        model.accept(state)
        await fulfillment(of: [dismissing], timeout: 3)
        XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(model.diagnostic, .core(host: "fixture", failure: hostKeyChanged))
        XCTAssertEqual(model.diagnostic?.details, "host key changed")
        try await Task.sleep(for: .milliseconds(100))
        window.contentView?.layoutSubtreeIfNeeded()

        model.draft = "Workspace draft"
        NSApp.activate(ignoringOtherApps: true)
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
        let host = HostRecord(id: "fixture-host", host: "studio.local", port: 22, username: "fixture", terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        let other = HostRecord(id: "fixture-offline", host: "offline.local", port: 22, username: "fixture", terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        let active = SessionInfo(id: "shared-id", provider: "codex", title: "状态栏交互优化：很长的会话标题也应保持列表整齐", preview: "已完成会话列表与聊天导航，接下来检查桌面窗口和状态栏常驻体验。", cwd: nil, archived: false, updatedMs: 1_796_025_600_000, agentId: "fixture-agent", status: "working", recorded: true, subagents: [], subagentsError: false, delegatedChild: false)
        var offline = active
        offline.title = "另一台机器上的会话"
        offline.preview = "离线时保留预览，重新连接后继续对话。"
        offline.status = "question"
        state.hosts = [host, other]
        state.hostConnections = [
            HostConnectionInfo(hostId: host.id, connection: .connected, terminalBackend: .herdrCore, resources: nil, sessions: [active], selectedSession: active.id, providers: [], sessionSort: .recentActivity),
            HostConnectionInfo(hostId: other.id, connection: .disconnected, terminalBackend: .none, resources: nil, sessions: [offline], selectedSession: nil, providers: [], sessionSort: .recentActivity)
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
