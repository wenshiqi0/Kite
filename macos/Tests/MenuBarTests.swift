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

private final class IslandClickTarget: NSView {
    var mouseDowns = 0
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { mouseDowns += 1 }
}

final class MenuBarTests: XCTestCase {
    @MainActor
    func testIslandAnchorsBelowTheMenuBarAtTheCenterOfASecondaryDisplay() {
        let screenFrame = NSRect(x: -1800, y: -300, width: 1680, height: 1040)
        let visibleFrame = NSRect(x: -1800, y: -300, width: 1680, height: 1010)
        let island = SessionIslandPlacement(screenFrame: screenFrame, visibleFrame: visibleFrame, safeArea: .init(),
                                            menuBarHeight: 24)
        XCTAssertEqual(island.expandedFrame(), NSRect(x: -1194, y: 80, width: 468, height: 630))
        XCTAssertEqual(island.collapsedFrame, NSRect(x: -1004, y: 684, width: 88, height: 24))
        XCTAssertNil(island.notch)
        XCTAssertEqual(island.expandedFrame(preferredContentSize: .init(height: 250)),
                       NSRect(x: -1194, y: 456, width: 468, height: 254))
        XCTAssertEqual(island.expandedFrame(preferredContentSize: .init(height: 1_000)), island.expandedFrame())
    }

    @MainActor
    func testIslandExtendsOnlyTheSidesOfTheNotchInsideTheMenuBar() throws {
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let visible = NSRect(x: 0, y: 0, width: 1512, height: 960)
        let left = NSRect(x: 0, y: 945, width: 652, height: 37)
        let right = NSRect(x: 860, y: 945, width: 652, height: 37)
        let island = SessionIslandPlacement(screenFrame: screen, visibleFrame: visible,
                                            safeArea: NSEdgeInsets(top: 37, left: 0, bottom: 0, right: 0),
                                            menuBarHeight: 22, topLeft: left, topRight: right)
        let notch = try XCTUnwrap(island.notch)
        XCTAssertEqual(notch.frame, NSRect(x: 620, y: 945, width: 276, height: 37))
        XCTAssertEqual(notch.frame.minX + notch.leftWing, left.maxX)
        XCTAssertEqual(notch.frame.maxX - notch.rightWing, right.minX)
        XCTAssertEqual(island.collapsedFrame, notch.frame)
        XCTAssertEqual(island.expandedFrame(), NSRect(x: 522, y: 315, width: 468, height: 630))
        XCTAssertEqual(island.expandedFrame().maxY, notch.frame.minY)
        XCTAssertEqual(island.expandedFrame(preferredContentSize: .init(height: 250)),
                       NSRect(x: 522, y: 691, width: 468, height: 254))
        let controlRoom = island.expandedFrame(preferredContentSize: WorkspacePage.controlRoom.size)
        let swarm = island.expandedFrame(preferredContentSize: .init(width: 960, height: 640))
        XCTAssertEqual(controlRoom, NSRect(x: 366, y: 301, width: 780, height: 644))
        XCTAssertEqual(swarm, NSRect(x: 276, y: 301, width: 960, height: 644))
        XCTAssertEqual(controlRoom.midX, notch.centerX)
        XCTAssertEqual(swarm.midX, notch.centerX)
    }

    @MainActor
    func testIslandFitsNarrowDisplaysAndConstrainsDraggingToVisibleBounds() {
        let smallScreen = NSRect(x: 44, y: 1200, width: 312, height: 544)
        let visible = NSRect(x: 44, y: 1200, width: 312, height: 520)
        let compact = SessionIslandPlacement(screenFrame: smallScreen, visibleFrame: visible, safeArea: .init(),
                                              menuBarHeight: 24)
        XCTAssertEqual(compact.expandedFrame(), NSRect(x: 52, y: 1208, width: 296, height: 512))
        let wide = WorkspacePanelSize(width: 960, height: 640)
        XCTAssertEqual(compact.expandedFrame(preferredContentSize: wide), compact.expandedFrame())
        XCTAssertEqual(compact.expandedFrame(preferredContentSize: wide, topLeft: NSPoint(x: 600, y: -500)),
                       NSRect(x: 60, y: 1200, width: 296, height: 512))
        let narrowDisplay = NSRect(x: -140, y: 820, width: 12, height: 116)
        let narrow = SessionIslandPlacement(screenFrame: narrowDisplay, visibleFrame: narrowDisplay, safeArea: .init(),
                                            menuBarHeight: 24)
        XCTAssertEqual(narrow.expandedFrame(), NSRect(x: -140, y: 828, width: 12, height: 84))
        XCTAssertEqual(narrow.collapsedFrame.width, 12)
        XCTAssertTrue(narrow.safeBounds.contains(narrow.collapsedFrame))
    }

    func testIslandAlignsFractionalScreenCentersToAppKitWholePoints() throws {
        let screen = CGRect(x: 0, y: 0, width: 1727, height: 1121)
        let visible = CGRect(x: 0, y: 0, width: 1727, height: 1084)
        let placement = SessionIslandPlacement(
            screenFrame: screen, visibleFrame: visible,
            safeArea: NSEdgeInsets(top: 37, left: 0, bottom: 0, right: 0), menuBarHeight: 37,
            topLeft: CGRect(x: 0, y: 1084, width: 771, height: 37),
            topRight: CGRect(x: 956, y: 1084, width: 771, height: 37)
        )
        XCTAssertEqual(try XCTUnwrap(placement.notch).centerX, 863.5)
        XCTAssertEqual(placement.expandedFrame(), CGRect(x: 629, y: 454, width: 468, height: 630))
        XCTAssertEqual(placement.expandedFrame(preferredContentSize: .init(height: 260), topLeft: CGPoint(x: 629.5, y: 999.5)),
                       CGRect(x: 629, y: 735, width: 468, height: 264))
    }

    func testExpandedIslandUsesShortReverseCornersAtTheMenuBarAndRoundedCornersWhenDragged() {
        let bounds = CGRect(x: 0, y: 0, width: 468, height: 300)
        let docked = SessionIslandOutline(isDockedToTop: true).path(in: bounds)
        XCTAssertTrue(docked.contains(CGPoint(x: 11, y: 0.5)))
        XCTAssertTrue(docked.contains(CGPoint(x: 457, y: 0.5)))
        XCTAssertFalse(docked.contains(CGPoint(x: 4, y: 11)))
        XCTAssertTrue(docked.contains(CGPoint(x: 11, y: 11)))

        let detached = SessionIslandOutline(isDockedToTop: false).path(in: bounds)
        XCTAssertFalse(detached.contains(CGPoint(x: 1, y: 0.5)))
        XCTAssertTrue(detached.contains(CGPoint(x: 4, y: 16)))
        let capsule = SessionIslandOutline(isDockedToTop: true)
            .path(in: CGRect(origin: .zero, size: SessionIslandPlacement.collapsedSize))
        XCTAssertFalse(capsule.contains(CGPoint(x: 0.5, y: 0.5)))
        XCTAssertTrue(capsule.contains(CGPoint(x: 44, y: 0.5)))
    }

    func testIslandPrefersTheBuiltInNotchAtLaunchAndAfterOpeningTheLid() {
        let external = SessionIslandDisplay(id: 7, hasBuiltInNotch: false)
        let builtIn = SessionIslandDisplay(id: 23, hasBuiltInNotch: true)
        XCTAssertEqual(SessionIslandDisplay.preferredID(in: [external, builtIn], current: nil,
                                                       explicitlySelected: nil, primary: 7, keepCurrent: false), 23)
        XCTAssertEqual(SessionIslandDisplay.preferredID(in: [external], current: 23,
                                                       explicitlySelected: nil, primary: 7, keepCurrent: false), 7)
        XCTAssertEqual(SessionIslandDisplay.preferredID(in: [external, builtIn], current: 7,
                                                       explicitlySelected: nil, primary: 7, keepCurrent: false), 23)
    }

    func testIslandKeepsAnExplicitScreenAndDoesNotMoveAnActiveWorkspace() {
        let external = SessionIslandDisplay(id: 7, hasBuiltInNotch: false)
        let builtIn = SessionIslandDisplay(id: 23, hasBuiltInNotch: true)
        XCTAssertEqual(SessionIslandDisplay.preferredID(in: [external, builtIn], current: 7,
                                                       explicitlySelected: nil, primary: 7, keepCurrent: true), 7)
        XCTAssertEqual(SessionIslandDisplay.preferredID(in: [external, builtIn], current: 23,
                                                       explicitlySelected: 7, primary: 23, keepCurrent: false), 7)
        XCTAssertEqual(SessionIslandDisplay.preferredID(in: [builtIn], current: 7,
                                                       explicitlySelected: 7, primary: 23, keepCurrent: true), 23)
        XCTAssertEqual(SessionIslandDisplay.preferredID(in: [external, builtIn], current: 23,
                                                       explicitlySelected: 7, primary: 23, keepCurrent: true), 23)
        XCTAssertNil(SessionIslandDisplay.preferredID(in: [], current: 7,
                                                     explicitlySelected: 7, primary: 23, keepCurrent: true))
    }

    @MainActor
    func testNotchSurfaceFitsTheMaximumBadgeAndKeepsTheCameraAreaClear() throws {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 945)
        let left = CGRect(x: 0, y: 945, width: 663.5, height: 37)
        let right = CGRect(x: 848.5, y: 945, width: 663.5, height: 37)
        let placement = SessionIslandPlacement(screenFrame: screen, visibleFrame: visible,
                                              safeArea: NSEdgeInsets(top: 37, left: 0, bottom: 0, right: 0),
                                              menuBarHeight: 37, topLeft: left, topRight: right)
        let notch = try XCTUnwrap(placement.notch)
        XCTAssertEqual(notch.frame.width - notch.leftWing - notch.rightWing, 185)

        let core = try KiteCore(secretStore: PresentationSecrets(), observer: PresentationObserver())
        let model = ClientModel()
        var state = try core.snapshot()
        state.initialized = true
        state.pendingActionCount = 120
        model.accept(state)
        XCTAssertEqual(SessionIslandController.badgeText(count: model.inboxBadgeCount), "99+")

        let surface = SessionIslandNotchSurface(
            notch: notch, controls: SessionIslandControls(), model: model, activate: {}
        )
        let renderer = ImageRenderer(content: surface.frame(width: notch.frame.width, height: notch.frame.height))
        renderer.scale = 2
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        XCTAssertEqual(bitmap.pixelsWide, Int(notch.frame.width * renderer.scale))
        XCTAssertEqual(bitmap.pixelsHigh, Int(notch.frame.height * renderer.scale))
        for x in [0, bitmap.pixelsWide - 1] {
            let corners = try [0, bitmap.pixelsHigh - 1].map {
                try XCTUnwrap(bitmap.colorAt(x: x, y: $0)).alphaComponent
            }
            XCTAssertEqual(corners.sorted(), [0, 1])
        }
        let center = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?
            .usingColorSpace(.deviceRGB))
        XCTAssertEqual(center.alphaComponent, 1)
        XCTAssertEqual(max(center.redComponent, center.greenComponent, center.blueComponent), 0, accuracy: 0.01)
        let cameraLeft = Int(notch.leftWing * renderer.scale)
        let cameraRight = bitmap.pixelsWide - Int(notch.rightWing * renderer.scale)
        let litColumns = (0..<bitmap.pixelsWide).filter { x in
            (0..<bitmap.pixelsHigh).contains { y in
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                return color.alphaComponent > 0.5 && max(color.redComponent, color.greenComponent, color.blueComponent) > 0.2
            }
        }
        let mark = litColumns.filter { $0 < cameraLeft }
        let count = litColumns.filter { $0 >= cameraRight }
        XCTAssertFalse(litColumns.contains { (cameraLeft..<cameraRight).contains($0) })
        XCTAssertGreaterThan(mark.count, 12)
        XCTAssertGreaterThan(count.count, 32)
        XCTAssertGreaterThan(try XCTUnwrap(mark.first), 4)
        XCTAssertLessThan(try XCTUnwrap(count.last), bitmap.pixelsWide - 4)
        try attachSnapshot(bitmap, name: "session-island-notch")
    }

    @MainActor
    func testExpandedNotchSurfaceMeetsTheSimulatedMenuBarWithoutAnExtraHeaderInset() async throws {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let placement = SessionIslandPlacement(
            screenFrame: screen, visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            safeArea: NSEdgeInsets(top: 37, left: 0, bottom: 0, right: 0), menuBarHeight: 37,
            topLeft: CGRect(x: 0, y: 945, width: 663.5, height: 37),
            topRight: CGRect(x: 848.5, y: 945, width: 663.5, height: 37)
        )
        let notch = try XCTUnwrap(placement.notch)
        let panel = placement.expandedFrame()
        XCTAssertEqual(panel.maxY, notch.frame.minY)

        let model = ClientModel()
        let core = try KiteCore(secretStore: PresentationSecrets(), observer: PresentationObserver())
        var state = try core.snapshot()
        state.initialized = true
        state.pendingActionCount = 2
        state.unreadTotal = 7
        let host = HostRecord(id: "studio", host: "studio.local", port: 22, username: "fixture",
                              terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        let session = SessionInfo(id: "captions", provider: "codex", title: "字幕编辑器快捷预览",
                                  preview: "确认快捷预览的回归样本都已覆盖。", cwd: nil, archived: false,
                                  updatedMs: Int64(Date().timeIntervalSince1970 * 1_000), agentId: "fixture",
                                  status: "working", recorded: true, subagents: [], subagentsError: false, delegatedChild: false)
        state.hosts = [host]
        state.hostConnections = [HostConnectionInfo(hostId: host.id, connection: .connected, terminalBackend: .herdrCore,
                                                    resources: nil, sessions: [session], selectedSession: nil,
                                                    providers: [], sessionSort: .recentActivity)]
        state.workspaceSessionOrder = [WorkspaceSessionKey(hostId: host.id, sessionId: session.id)]
        model.accept(state)

        let controls = SessionIslandControls()
        controls.presentation = .interactive
        let workspace = NSHostingController(rootView: WorkspaceView(
            model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}, island: controls
        ).preferredColorScheme(.dark))
        workspace.sizingOptions = []
        let cap = SessionIslandNotchSurface(notch: notch, controls: controls, model: model, activate: {})
        let surface = SessionIslandSurface(controls: controls, workspace: workspace, model: model, animate: false,
                                           activate: {}, pointerEntered: {}, pointerExited: {})
        let stageWidth = panel.width + 96
        func makeStage(panelHeight: CGFloat) -> some View {
            VStack(spacing: 0) {
                Color.black.overlay {
                    cap.frame(width: notch.frame.width, height: notch.frame.height)
                }
                .frame(height: notch.frame.height)
                surface.frame(width: panel.width, height: panelHeight)
            }
            .frame(width: stageWidth, height: panelHeight + notch.frame.height)
            .background(Color(red: 36 / 255, green: 39 / 255, blue: 42 / 255))
            .preferredColorScheme(.dark)
        }
        let hostView = NSHostingController(rootView: makeStage(panelHeight: panel.height))
        hostView.sizingOptions = []
        hostView.addChild(workspace)
        let initialSize = CGSize(width: stageWidth, height: panel.height + notch.frame.height)
        let fixture = NSWindow(contentRect: CGRect(origin: .zero, size: initialSize), styleMask: [.borderless],
                               backing: .buffered, defer: false)
        fixture.isReleasedWhenClosed = false
        fixture.contentViewController = hostView
        fixture.setContentSize(initialSize)
        defer { fixture.close() }
        try await Task.sleep(for: .milliseconds(120))
        hostView.view.layoutSubtreeIfNeeded()
        XCTAssertNotNil(controls.preferredContentSize.height)
        let fitted = placement.expandedFrame(preferredContentSize: controls.preferredContentSize)
        XCTAssertLessThan(fitted.height, panel.height)
        let total = CGSize(width: stageWidth, height: fitted.height + notch.frame.height)
        hostView.rootView = makeStage(panelHeight: fitted.height)
        fixture.setContentSize(total)
        try await Task.sleep(for: .milliseconds(100))
        let view = hostView.view
        view.layoutSubtreeIfNeeded()
        let rendered = try XCTUnwrap(workspace.viewIfLoaded)
        let inStage = rendered.convert(rendered.bounds, to: view)
        let firstContentY = view.isFlipped ? inStage.minY - view.bounds.minY : view.bounds.maxY - inStage.maxY
        XCTAssertEqual(firstContentY, notch.frame.height, accuracy: 1)
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let scaleX = CGFloat(image.pixelsWide) / total.width
        let scaleY = CGFloat(image.pixelsHigh) / total.height
        let insetX = Int(((total.width - panel.width) / 2 + 11) * scaleX)
        let centerX = image.pixelsWide / 2
        let panelTop = Int((notch.frame.height * scaleY).rounded())
        let backgroundY = panelTop + Int((6 * scaleY).rounded())
        func colorAt(_ x: Int, _ y: Int) throws -> NSColor {
            try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
        }
        let expected = try colorAt(centerX, backgroundY)
        let menuBar = try colorAt(centerX, panelTop / 2)
        let outerBackground = try colorAt(0, backgroundY)
        XCTAssertEqual(expected.alphaComponent, 1, accuracy: 0.004)
        XCTAssertGreaterThan(expected.redComponent - menuBar.redComponent, 0.025)
        XCTAssertGreaterThan(outerBackground.redComponent - expected.redComponent, 0.025)
        for x in [insetX, centerX, image.pixelsWide - insetX - 1] {
            for y in panelTop..<(panelTop + Int((2 * scaleY).rounded())) {
                let pixel = try colorAt(x, y)
                XCTAssertEqual(pixel.alphaComponent, expected.alphaComponent, accuracy: 0.004)
                XCTAssertEqual(pixel.redComponent, expected.redComponent, accuracy: 0.012)
                XCTAssertEqual(pixel.greenComponent, expected.greenComponent, accuracy: 0.012)
                XCTAssertEqual(pixel.blueComponent, expected.blueComponent, accuracy: 0.012)
            }
        }
        try attachSnapshot(image, name: "session-island-notch-expanded")
    }

    @MainActor
    func testPreviewClickActivatesAndReachesTheTargetOnTheSameClick() throws {
        let panel = SessionIslandPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 80),
                                       styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let target = IslandClickTarget()
        panel.contentView = target
        panel.orderBack(nil)
        defer { panel.close() }
        var activations = 0
        panel.onActivate = { [weak panel] in
            activations += 1
            panel?.presentation = .interactive
        }

        try click(NSPoint(x: 40, y: 40), in: target)
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(target.mouseDowns, 0)

        panel.presentation = .preview
        try click(NSPoint(x: 40, y: 40), in: target)
        XCTAssertEqual(activations, 2)
        XCTAssertEqual(target.mouseDowns, 1)
    }

    @MainActor
    func testCollapsedAndPreviewIslandKeepFocusAndReuseTheWorkspaceAcrossPinning() async throws {
        let core = try KiteCore(secretStore: PresentationSecrets(), observer: PresentationObserver())
        let model = ClientModel()
        var state = try core.snapshot()
        state.initialized = true
        state.pendingActionCount = 2
        state.unreadTotal = 7
        model.accept(state)

        let island = SessionIslandController(content: WorkspaceView(
            model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}
        ), animateTransitions: false)
        let focus = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 120, height: 80),
                             styleMask: [.titled], backing: .buffered, defer: false)
        focus.isReleasedWhenClosed = false
        defer { focus.close() }
        if !NSApp.isActive {
            let activating = expectation(forNotification: NSApplication.didBecomeActiveNotification, object: NSApp)
            NSApp.activate()
            await fulfillment(of: [activating], timeout: 3)
        }
        let focusing = expectation(forNotification: NSWindow.didBecomeKeyNotification, object: focus)
        focus.makeKeyAndOrderFront(nil)
        await fulfillment(of: [focusing], timeout: 3)
        XCTAssertTrue(NSApp.isActive)
        XCTAssertTrue(NSApp.keyWindow === focus, "The unrelated window must hold focus before testing passive island states")

        island.showCollapsed()
        let panel = try XCTUnwrap(NSApp.windows.first { $0.identifier == SessionIslandController.windowID } as? SessionIslandPanel)
        defer {
            for sheet in panel.sheets { panel.endSheet(sheet) }
            panel.identifier = nil
            panel.close()
        }
        let controller = try XCTUnwrap(panel.contentViewController?.children.first)
        let notch = NSApp.windows.first { $0.identifier == SessionIslandController.notchWindowID && $0.isVisible }
        let collapsedSurface = notch ?? panel
        XCTAssertTrue(collapsedSurface.isVisible)
        XCTAssertEqual(panel.isVisible, notch == nil)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(collapsedSurface.canBecomeKey)
        XCTAssertFalse(island.isWorkspaceFocused)
        XCTAssertNil(controller.viewIfLoaded?.window)
        XCTAssertTrue(NSApp.keyWindow === focus)
        try await Task.sleep(for: .milliseconds(120))
        let chip = try XCTUnwrap(collapsedSurface.contentView)
        chip.layoutSubtreeIfNeeded()
        try attachSnapshot(chip, name: "session-island-collapsed")
        if let notch, let screen = notch.screen {
            XCTAssertEqual(notch.frame.maxY, screen.frame.maxY, accuracy: 1)
        }

        state.revision += 1
        state.pendingHostKey = HostKeyConfirmation(hostId: "fixture", address: "studio.local:22", fingerprint: "SHA256:fixture")
        model.accept(state)
        island.showPreview()
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(panel.presentation, .preview)
        XCTAssertTrue(controller.viewIfLoaded?.window === panel)
        XCTAssertNil(panel.attachedSheet)
        XCTAssertFalse(island.isWorkspaceFocused)
        XCTAssertTrue(NSApp.keyWindow === focus)
        if let notch {
            XCTAssertTrue(notch.isVisible)
            XCTAssertEqual(panel.frame.maxY, notch.frame.minY, accuracy: 1)
            XCTAssertLessThan(panel.level.rawValue, notch.level.rawValue)
        }

        state.revision += 1
        state.pendingHostKey = nil
        model.accept(state)
        if let notchView = notch?.contentView {
            try click(NSPoint(x: 16, y: notchView.bounds.midY), in: notchView)
        } else {
            island.showWorkspace()
        }
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertTrue(panel.isKeyWindow)
        try await Task.sleep(for: .milliseconds(120))
        let screen = try XCTUnwrap(panel.screen)
        let placement = SessionIslandPlacement(screen: screen)
        XCTAssertNotNil(island.controls.preferredContentSize.height)
        XCTAssertEqual(panel.frame, placement.expandedFrame(preferredContentSize: island.controls.preferredContentSize))
        let shortView = try XCTUnwrap(panel.contentView)
        shortView.layoutSubtreeIfNeeded()
        try attachSnapshot(shortView, name: "session-island-short")

        let originalTop = panel.frame.maxY
        let boundsBeforeMenu = panel.frame
        let menu = NSMenu()
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        let wide = WorkspacePanelSize(width: 780, height: 260)
        island.controls.setPreferredContentSize(width: wide.width, height: wide.height)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(panel.frame, boundsBeforeMenu)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(panel.frame, placement.expandedFrame(preferredContentSize: wide))
        XCTAssertEqual(panel.frame.maxY, originalTop, accuracy: 1)
        XCTAssertTrue(controller.viewIfLoaded?.window === panel)
        shortView.layoutSubtreeIfNeeded()
        let workspaceView = try XCTUnwrap(controller.viewIfLoaded)
        let viewport = try XCTUnwrap(workspaceView.superview)
        XCTAssertEqual(workspaceView.frame, viewport.bounds)
        let hosts = try XCTUnwrap(popUpButtons(in: shortView).first { $0.accessibilityLabel() == tr("hosts") })
        try assertPopupHit(hosts, in: shortView, at: NSPoint(x: hosts.bounds.midX, y: 3))
        let proposedDrag = NSPoint(x: placement.safeBounds.minX + 20, y: originalTop - 20)
        let offset = NSPoint(x: 12, y: 12)
        panel.onDrag?(offset, NSPoint(x: proposedDrag.x + offset.x, y: proposedDrag.y - offset.y))
        let dragged = placement.expandedFrame(preferredContentSize: wide, topLeft: proposedDrag)
        XCTAssertEqual(panel.frame, dragged)
        XCTAssertFalse(island.controls.isDockedToTop)

        island.controls.setPreferredContentSize(width: nil, height: nil)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(panel.frame, dragged)
        panel.onDragEnd?()
        try await Task.sleep(for: .milliseconds(120))
        let movedTopLeft = NSPoint(x: dragged.minX, y: dragged.maxY)
        XCTAssertEqual(panel.frame, placement.expandedFrame(topLeft: movedTopLeft))
        island.controls.togglePin()
        island.applicationDeactivated(Notification(name: NSApplication.didResignActiveNotification))
        XCTAssertEqual(panel.presentation, .interactive)

        island.controls.collapse()
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(island.controls.isPinned)
        XCTAssertEqual(panel.presentation, .collapsed)
        XCTAssertEqual(panel.isVisible, notch == nil)
        XCTAssertNil(controller.viewIfLoaded?.window)
        XCTAssertFalse(island.isWorkspaceFocused)
        island.showWorkspace()
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(panel.contentViewController?.children.first === controller)
        XCTAssertTrue(controller.viewIfLoaded?.window === panel)
        XCTAssertTrue(island.controls.isDockedToTop)
        XCTAssertEqual(panel.frame.maxY, originalTop, accuracy: 1)
        island.controls.togglePin()
        island.applicationDeactivated(Notification(name: NSApplication.didResignActiveNotification))
        XCTAssertEqual(panel.presentation, .collapsed)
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
    private func clickCollapsedIsland() throws {
        let cap = NSApp.windows.first { $0.identifier == SessionIslandController.notchWindowID && $0.isVisible }
        let capsule = NSApp.windows.first { $0.identifier == SessionIslandController.windowID && $0.isVisible }
        let view = try XCTUnwrap((cap ?? capsule)?.contentView)
        let x = cap == nil ? view.bounds.midX : view.bounds.minX + 16
        try click(NSPoint(x: x, y: view.bounds.midY), in: view)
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
        let island = SessionIslandController(content: WorkspaceView(
            model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}
        ))
        island.showCollapsed()
        try clickCollapsedIsland()
        let window = try XCTUnwrap(NSApp.windows.first { $0.identifier == SessionIslandController.windowID && $0.isVisible })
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

                island.applicationDeactivated(Notification(name: NSApplication.didResignActiveNotification, object: NSApp))
                XCTAssertTrue(island.controls.isInteractive, "A native menu must survive a tracking-time focus notification")
                XCTAssertTrue(window.isVisible)
                XCTAssertTrue(popup.window === window)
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
    func testAddMachineKeepsKeyboardFocusThroughTrustAndIslandReactivation() async throws {
        try await exerciseMachineEditor(HostDraft())
    }

    @MainActor
    func testEditMachineKeepsKeyboardFocusThroughTrustAndIslandReactivation() async throws {
        let host = HostRecord(id: "edit-fixture", host: "edit.local", port: 2222, username: "fixture",
                              terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        try await exerciseMachineEditor(HostDraft(host, alias: "Editing fixture"))
    }

    @MainActor
    private func exerciseMachineEditor(_ draft: HostDraft) async throws {
        let delegate = AppDelegate()
        let model = delegate.model
        let island = SessionIslandController(content: WorkspaceView(
            model: model, openDesktop: delegate.showDesktop, openLocalHost: delegate.showLocalHost,
            openSettings: delegate.showSettings, editor: draft
        ))
        let core = try KiteCore(secretStore: PresentationSecrets(), observer: PresentationObserver())
        var state = try core.snapshot()
        state.initialized = true
        state.deviceId = "fixture-device-id"
        state.deviceKey = DeviceKeyInfo(publicKeyOpenssh: "ssh-ed25519 fixture", fingerprint: "SHA256:fixture")
        model.accept(state)
        NSApp.activate(ignoringOtherApps: true)
        island.showCollapsed()
        try clickCollapsedIsland()
        let window = try XCTUnwrap(NSApp.windows.first { $0.identifier == SessionIslandController.windowID && $0.isVisible })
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
        island.toggleFromIsland()
        XCTAssertTrue(NSApp.keyWindow === sheet)
        XCTAssertTrue(port.currentEditor() === editor)
        XCTAssertEqual(editor.selectedRange(), caret)
        island.toggleFromIsland()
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
    private func key(_ text: String, code: UInt16, in window: NSWindow,
                     modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                     windowNumber: window.windowNumber, context: nil, characters: text,
                                     charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    @MainActor
    func testSettingsSelectionAndControlRoomShortcutKeepTheWorkspaceAndFocus() async throws {
        let delegate = AppDelegate()
        let previousMenu = NSApp.mainMenu
        defer { NSApp.mainMenu = previousMenu }
        delegate.installMainMenu()
        let model = delegate.model
        let core = try KiteCore(secretStore: PresentationSecrets(), observer: PresentationObserver())
        var state = try core.snapshot()
        state.initialized = true
        state.deviceId = "fixturedeviceid"
        state.deviceKey = DeviceKeyInfo(publicKeyOpenssh: "ssh-ed25519 fixture", fingerprint: "SHA256:fixture")
        model.accept(state)

        let island = delegate.sessionIsland()
        island.showCollapsed()
        let panel = try XCTUnwrap(NSApp.windows.first { $0.identifier == SessionIslandController.windowID })
        defer { panel.close() }
        let focusing = expectation(forNotification: NSWindow.didBecomeKeyNotification, object: panel)
        try clickCollapsedIsland()
        await fulfillment(of: [focusing], timeout: 3)
        let panelView = try XCTUnwrap(panel.contentView)
        try await waitForLayout(panelView) { panel.isKeyWindow }
        let placement = SessionIslandPlacement(screen: try XCTUnwrap(panel.screen))
        try await waitForLayout(panelView) { panel.frame == placement.expandedFrame(preferredContentSize: island.controls.preferredContentSize) }

        delegate.showSettings()
        let settings = try XCTUnwrap(NSApp.windows.first { $0.identifier?.rawValue == "KiteSettings" && $0.isVisible })
        defer { settings.close() }
        try await Task.sleep(for: .milliseconds(100))
        let settingsView = try XCTUnwrap(settings.contentView)
        settingsView.layoutSubtreeIfNeeded()
        XCTAssertTrue(NSApp.keyWindow === settings)
        let field = try XCTUnwrap(textFields(in: settingsView).first { $0.isSelectable && $0.stringValue == "fixturedeviceid" })
        field.selectText(nil)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(settings.firstResponder === editor)
        let selection = NSRange(location: 3, length: 6)
        editor.setSelectedRange(selection)
        let originalFrame = panel.frame

        for index in 0..<3 {
            state.revision += 1
            state.agentOutput = "Streaming output while Settings is selected (index)"
            model.accept(state)
            island.controls.setPreferredContentSize(width: 780, height: CGFloat(380 + index * 20))
            try await Task.sleep(for: .milliseconds(65))
            XCTAssertTrue(NSApp.keyWindow === settings)
            XCTAssertTrue(settings.firstResponder === editor)
            XCTAssertEqual(editor.selectedRange(), selection)
            XCTAssertEqual(panel.frame, originalFrame)
        }

        let visibleWindows = NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init)
        let appMenu = try XCTUnwrap(NSApp.mainMenu?.items.first?.submenu)
        let roomItem = try XCTUnwrap(appMenu.item(withTitle: tr("control_room_title")))
        XCTAssertEqual(roomItem.keyEquivalent, "r")
        XCTAssertEqual(roomItem.keyEquivalentModifierMask, [.command, .shift])
        XCTAssertTrue(roomItem.target === delegate)
        let shortcut = try key("r", code: 15, in: settings, modifiers: [.command, .shift])
        NSApp.sendEvent(shortcut)
        let roomFrame = placement.expandedFrame(preferredContentSize: WorkspacePage.controlRoom.size)
        try await waitForLayout(panelView) { panel.isKeyWindow && panel.frame == roomFrame }
        XCTAssertEqual(Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init)), Set(visibleWindows))
        XCTAssertNil(panel.attachedSheet)
        let back = try XCTUnwrap(nativeView(NSButton.self, in: panelView) { $0.accessibilityIdentifier() == "workspace-page-back" })
        try await waitForLayout(panelView) { panel.firstResponder === back }

        for index in 0..<3 {
            state.revision += 1
            state.agentOutput = "Streaming output while Control Room is selected (index)"
            model.accept(state)
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            try await Task.sleep(for: .milliseconds(65))
            XCTAssertTrue(NSApp.keyWindow === panel)
            XCTAssertTrue(panel.firstResponder === back)
            XCTAssertEqual(panel.frame, roomFrame)
        }

        NSApp.sendEvent(try key("\u{1b}", code: 53, in: panel))
        try await waitForLayout(panelView) {
            let size = island.controls.preferredContentSize
            return size.width == nil && panel.frame == placement.expandedFrame(preferredContentSize: size) && back.window == nil
        }
        XCTAssertEqual(panel.frame.width, originalFrame.width)
        XCTAssertEqual(panel.frame.maxY, originalFrame.maxY)
        XCTAssertTrue(NSApp.keyWindow === panel)
        XCTAssertTrue(settings.isVisible)
        settings.makeKeyAndOrderFront(nil)
        XCTAssertTrue(NSApp.keyWindow === settings)
        XCTAssertTrue(settings.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), selection)

        XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true))
        XCTAssertTrue(NSApp.keyWindow === panel)
        XCTAssertTrue(delegate.sessionIsland() === island)
    }

    @MainActor
    func testIslandKeepsOneWorkspaceThroughSettingsAndTrustSheet() async throws {
        let delegate = AppDelegate()
        let model = delegate.model
        let island = SessionIslandController(content: WorkspaceView(
            model: model, openDesktop: delegate.showDesktop, openLocalHost: delegate.showLocalHost,
            openSettings: delegate.showSettings
        ), animateTransitions: false)
        let icon = KiteMark.image
        XCTAssertTrue(icon.isTemplate)
        XCTAssertEqual(icon.size, NSSize(width: 17, height: 17))
        XCTAssertFalse(NSApp.windows.contains { $0.identifier == SessionIslandController.windowID })

        island.showCollapsed()
        let window = try XCTUnwrap(NSApp.windows.first { $0.identifier == SessionIslandController.windowID } as? SessionIslandPanel)
        defer {
            for sheet in window.sheets { window.endSheet(sheet) }
            window.identifier = nil
            window.close()
        }
        XCTAssertEqual(window.presentation, .collapsed)
        XCTAssertFalse(window.canBecomeKey)
        let closeMenuItem = NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        XCTAssertFalse(window.validateMenuItem(closeMenuItem))
        let content = window.contentViewController
        try clickCollapsedIsland()
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.canBecomeKey)
        XCTAssertTrue(window.validateMenuItem(closeMenuItem))
        XCTAssertEqual(window.level, .normal)
        XCTAssertFalse(window.styleMask.contains(.titled))
        XCTAssertFalse(window.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(window.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenAuxiliary))
        let hostedView = try XCTUnwrap(window.contentView)
        hostedView.layoutSubtreeIfNeeded()
        let screen = try XCTUnwrap(window.screen)
        let placement = SessionIslandPlacement(screen: screen)
        XCTAssertEqual(hostedView.bounds.width, placement.expandedFrame().width, accuracy: 1)
        XCTAssertEqual(window.frame.midX, placement.expandedFrame().midX, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, placement.expandedFrame().maxY, accuracy: 1)
        try await Task.sleep(for: .milliseconds(120))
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
        island.toggleFromIsland()
        XCTAssertTrue(window.isVisible, "Clicking the island should refocus an unfocused workspace")
        XCTAssertEqual(window.frame, anchoredFrame, "Refocusing the workspace should return it to the top-center anchor")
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
        island.toggleFromIsland()
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.attachedSheet === sheet, "The island should keep the current sheet attached")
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
        island.toggleFromIsland()
        XCTAssertEqual(window.isVisible, placement.notch == nil)
        XCTAssertEqual(window.presentation, .collapsed)
        XCTAssertFalse(window.canBecomeKey)
        XCTAssertFalse(island.isWorkspaceFocused)
        try clickCollapsedIsland()
        XCTAssertEqual(window.presentation, .interactive)
        window.performClose(nil)
        XCTAssertEqual(window.presentation, .collapsed)
        try clickCollapsedIsland()
        XCTAssertEqual(window.presentation, .interactive)
        XCTAssertTrue(window.contentViewController === content)
        XCTAssertEqual(model.draft, "Workspace draft")
        XCTAssertEqual(NSApp.windows.filter { $0.identifier == SessionIslandController.windowID }.count, 1)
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
        workspace.identifier = SessionIslandController.windowID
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
        let lowerEdgeHit = scroll.hitTest(lowerEdge)
        XCTAssertTrue(
            lowerEdgeHit === editor,
            "Clicks at the bottom of the empty field must reach its editor (hit=\(String(describing: lowerEdgeHit)), lowerEdge=\(lowerEdge), scroll.frame=\(scroll.frame), contentView.frame=\(scroll.contentView.frame), contentView.bounds=\(scroll.contentView.bounds), editor.frame=\(editor.frame), editor.bounds=\(editor.bounds), editor.subviews=\(editor.subviews), scroll.subviews=\(scroll.subviews))"
        )
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertFalse(editor.showsPlaceholder, "The prompt must disappear before the first keystroke")
        XCTAssertTrue(editor.shouldDrawInsertionPoint)
        XCTAssertEqual(editor.insertionPointColor, KitePalette.focusNS)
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
        let size = SessionIslandController.contentSize
        let chatSize = NSSize(width: size.width, height: 620)
        try await capture(WorkspaceView(model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}), name: "menu-bar-list", size: size)
        try await capture(ChatPane(model: model).frame(width: chatSize.width, height: chatSize.height), name: "compact-chat", size: chatSize)
        let optionsSize = NSSize(width: 340, height: 460)
        let collapsed = try await capture(WorkspaceDetailPage(title: tr("session_options"), onBack: {}) {
            ChatSessionOptions(model: model, target: model.destination)
        }, name: "session-options", size: optionsSize)
        let expanded = try await capture(WorkspaceDetailPage(title: tr("session_options"), onBack: {}) {
            ChatSessionOptions(model: model, target: model.destination, permissionsExpanded: true)
        }, name: "session-permissions", size: optionsSize)
        XCTAssertEqual(collapsed, optionsSize)
        XCTAssertEqual(expanded, optionsSize)
    }

    @MainActor
    func testChatBubblesRenderMixedContent() async throws {
        let model = ClientModel()
        let tool = ToolInfo(kind: .read, intent: "读取工作目录摘要", target: "notes.md", detail: nil,
                            phase: .completed, waitsFor: nil, hidden: false, name: "read",
                            arguments: "notes.md", output: "就绪", complete: true, failed: false, computer: false)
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
        let size = NSSize(width: SessionIslandController.contentSize.width, height: 420)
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
        try attachSnapshot(bitmap, name: name)
    }

    @MainActor
    private func attachSnapshot(_ bitmap: NSBitmapImageRep, name: String) throws {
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
