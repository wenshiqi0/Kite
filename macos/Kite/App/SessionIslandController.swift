import SwiftUI
import QuartzCore

@MainActor
final class SessionIslandController: NSObject {
    static let windowID = NSUserInterfaceItemIdentifier("KiteWorkspace")
    static let notchWindowID = NSUserInterfaceItemIdentifier("KiteSessionIslandNotch")
    static let workspaceContentID = NSUserInterfaceItemIdentifier("KiteSessionIslandContent")
    static let contentSize = SessionIslandPlacement.expandedSize

    private enum ResizeStyle {
        case immediate
        case smooth
    }

    let controls = SessionIslandControls()
    private let content: WorkspaceView
    private let animateTransitions: Bool
    private var window: SessionIslandPanel?
    private var notchWindow: SessionIslandNotchPanel?
    private var visibleNotch: SessionIslandNotch?
    private var showsIslandOnScreenAvailability = false
    private var movedTopLeft: NSPoint?
    private var isDragging = false
    private var trackingMenus: Set<ObjectIdentifier> = []
    private var pendingFocusLossCollapse = false
    private var pendingWorkspaceActivation = false
    private var hoverTask: Task<Void, Never>?
    private var resizeTask: Task<Void, Never>?
    private var appliedPreferredSize = WorkspacePanelSize(height: SessionIslandPlacement.initialContentHeight)
    private var frameAnimationTarget: NSRect?
    private var frameAnimationGeneration: UInt64 = 0
    private var waitForPointerExit = false

    var isWorkspaceFocused: Bool {
        guard let window else { return false }
        return controls.isInteractive && NSApp.isActive && window.isVisible && window.isOnActiveSpace
            && window.isKeyWindow && window.attachedSheet == nil
    }

    init(content: WorkspaceView, animateTransitions: Bool = true) {
        self.content = content
        self.animateTransitions = animateTransitions
        super.init()
        controls.motionEnabled = animateTransitions
        controls.onActivate = { [weak self] in self?.showWorkspace() }
        controls.onCollapse = { [weak self] in self?.collapseWorkspace() }
        controls.onPinChange = { [weak self] in self?.updateWindowLevel() }
        controls.onPreferredSizeChange = { [weak self] in self?.schedulePreferredSizeUpdate() }
        controls.onSelectDisplay = { [weak self] id in self?.selectDisplay(id) }
        updateDisplayOptions()
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(screenLayoutChanged(_:)),
                                  name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        notifications.addObserver(self, selector: #selector(applicationDeactivated(_:)),
                                  name: NSApplication.didResignActiveNotification, object: NSApp)
        notifications.addObserver(self, selector: #selector(keyWindowChanged(_:)),
                                  name: NSWindow.didBecomeKeyNotification, object: nil)
        notifications.addObserver(self, selector: #selector(applicationActivated(_:)),
                                  name: NSApplication.didBecomeActiveNotification, object: NSApp)
        notifications.addObserver(self, selector: #selector(sheetEnded(_:)),
                                  name: NSWindow.didEndSheetNotification, object: nil)
        notifications.addObserver(self, selector: #selector(popoverEnded(_:)),
                                  name: NSPopover.didCloseNotification, object: nil)
        notifications.addObserver(self, selector: #selector(menuTrackingChanged(_:)),
                                  name: NSMenu.didBeginTrackingNotification, object: nil)
        notifications.addObserver(self, selector: #selector(menuTrackingChanged(_:)),
                                  name: NSMenu.didEndTrackingNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeSpaceChanged(_:)),
                                                          name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    nonisolated static func badgeText(count: Int) -> String {
        guard count > 0 else { return "" }
        return count > 99 ? "99+" : "\(count)"
    }

    func showCollapsed() {
        showsIslandOnScreenAvailability = true
        guard window == nil else { return }
        present(.collapsed, on: selectedScreen, animated: false)
    }

    func showWorkspace() {
        if !trackingMenus.isEmpty {
            pendingWorkspaceActivation = true
            return
        }
        activate(on: selectedScreen)
    }

    func showPreview() {
        guard controls.presentation == .collapsed, NSApp.modalWindow == nil else { return }
        present(.preview, on: selectedScreen)
    }

    func collapseWorkspace(animated: Bool = true) {
        guard let window, controls.presentation != .collapsed, !hasTransientInteraction else { return }
        hoverTask?.cancel()
        resizeTask?.cancel()
        pendingFocusLossCollapse = false
        pendingWorkspaceActivation = false
        isDragging = false
        let screen = selectedScreen(keepCurrent: false)
        waitForPointerExit = screen.map { SessionIslandPlacement(screen: $0).collapsedFrame.contains(NSEvent.mouseLocation) } ?? false
        // Dropping key status through AppKit also gives text input and native popovers a normal focus transition.
        if window.isKeyWindow {
            frameAnimationGeneration &+= 1
            frameAnimationTarget = nil
            window.presentation = .collapsed
            window.orderOut(nil)
        }
        present(.collapsed, on: screen, animated: animated)
    }

    func toggleFromIsland() {
        if isWorkspaceFocused {
            collapseWorkspace()
        } else {
            showWorkspace()
        }
    }

    func prepareToShowAuxiliaryWindow() {
        hoverTask?.cancel()
        pendingWorkspaceActivation = false
        if controls.presentation == .preview {
            collapseWorkspace(animated: false)
        } else if controls.isInteractive, trackingMenus.isEmpty, NSApp.modalWindow == nil,
                  let window, window.level != .normal {
            window.level = .normal
        }
    }

    private func activate(on screen: NSScreen?) {
        hoverTask?.cancel()
        pendingFocusLossCollapse = false
        pendingWorkspaceActivation = false
        if let modal = NSApp.modalWindow {
            if !modal.isKeyWindow { modal.makeKeyAndOrderFront(nil) }
            if !NSApp.isActive { NSApp.activate() }
            return
        }
        guard let window = present(.interactive, on: screen) else { return }
        let keyTarget = window.attachedSheet ?? window
        if !keyTarget.isKeyWindow { keyTarget.makeKeyAndOrderFront(nil) }
        if !NSApp.isActive { NSApp.activate() }
    }

    @discardableResult
    private func present(
        _ presentation: SessionIslandPresentation,
        on screen: NSScreen?,
        animated: Bool = true,
        resize: ResizeStyle = .immediate
    ) -> SessionIslandPanel? {
        guard let screen else {
            controls.currentDisplayID = nil
            frameAnimationGeneration &+= 1
            frameAnimationTarget = nil
            window?.orderOut(nil)
            placeNotch(nil)
            return nil
        }
        let screenID = Self.identifier(of: screen)
        let sameDisplay = screenID == controls.currentDisplayID
        if !sameDisplay || presentation == .collapsed { movedTopLeft = nil }
        if !sameDisplay { controls.currentDisplayID = screenID }
        let placement = SessionIslandPlacement(screen: screen)
        let window = window ?? makeWindow()
        self.window = window
        if !isSizeUpdateSuspended { appliedPreferredSize = controls.preferredContentSize }
        let expandedFrame = placement.expandedFrame(preferredContentSize: appliedPreferredSize, topLeft: movedTopLeft)
        let notch = movedTopLeft == nil ? placement.notch : nil
        updateDockedAppearance(for: expandedFrame, in: placement)
        let presentationChanged = controls.presentation != presentation
        if presentationChanged { controls.presentation = presentation }
        window.presentation = presentation
        if presentation == .interactive {
            if presentationChanged { updateWindowLevel() }
        } else if window.level != .floating {
            window.level = .floating
        }
        placeNotch(notch)
        if presentation == .collapsed, notch != nil {
            frameAnimationGeneration &+= 1
            frameAnimationTarget = nil
            if window.isVisible { window.orderOut(nil) }
        } else {
            let frame = presentation == .collapsed ? placement.collapsedFrame : expandedFrame
            let animatePresentation = animated && sameDisplay && presentationChanged
            let animateResize = resize == .smooth && sameDisplay && presentation == .interactive
            setFrame(
                frame,
                on: window,
                animated: animatePresentation || animateResize,
                presentationChange: animatePresentation
            )
            if !window.isVisible { window.orderFrontRegardless() }
        }
        return window
    }

    private func makeWindow() -> SessionIslandPanel {
        var workspace = content
        workspace.island = controls
        let controller = NSHostingController(rootView: workspace.preferredColorScheme(.dark))
        controller.sizingOptions = []
        let surface = SessionIslandSurface(
            controls: controls, workspace: controller, model: content.model, animate: animateTransitions,
            activate: { [weak self] in self?.showWorkspace() },
            pointerEntered: { [weak self] in self?.pointerEnteredIsland() },
            pointerExited: { [weak self] in self?.pointerExitedIsland() }
        )
        let hosting = NSHostingController(rootView: surface.preferredColorScheme(.dark))
        hosting.sizingOptions = []
        hosting.addChild(controller)
        let panel = SessionIslandPanel(contentRect: NSRect(origin: .zero, size: SessionIslandPlacement.collapsedSize),
                                       styleMask: [.borderless], backing: .buffered, defer: false)
        panel.contentViewController = hosting
        panel.identifier = Self.windowID
        panel.title = "Kite"
        panel.tabbingMode = .disallowed
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.animationBehavior = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isRestorable = false
        panel.isReleasedWhenClosed = false
        panel.onActivate = { [weak self] in self?.showWorkspace() }
        panel.onCollapse = { [weak self] in self?.collapseWorkspace() }
        panel.onDrag = { [weak self] offset, pointer in self?.dragIsland(offset: offset, pointer: pointer) }
        panel.onDragEnd = { [weak self] in self?.finishDrag() }
        panel.onWindowClose = { [weak self] in
            self?.notchWindow?.close()
            self?.notchWindow = nil
            self?.visibleNotch = nil
        }
        return panel
    }

    private func placeNotch(_ notch: SessionIslandNotch?) {
        guard let notch else {
            notchWindow?.orderOut(nil)
            return
        }
        let panel = notchWindow ?? makeNotchWindow()
        notchWindow = panel
        if visibleNotch != notch {
            let surface = SessionIslandNotchSurface(
                notch: notch, controls: controls, model: content.model,
                activate: { [weak self] in self?.toggleFromIsland() }
            )
            .background {
                SessionIslandPointerArea(onEnter: { [weak self] in self?.pointerEnteredIsland() },
                                         onExit: { [weak self] in self?.pointerExitedIsland() })
            }
            let host = NSHostingController(rootView: surface)
            host.sizingOptions = []
            panel.contentViewController = host
            visibleNotch = notch
        }
        if panel.frame != notch.frame { panel.setFrame(notch.frame, display: true) }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func makeNotchWindow() -> SessionIslandNotchPanel {
        let panel = SessionIslandNotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                            backing: .buffered, defer: false)
        panel.identifier = Self.notchWindowID
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.animationBehavior = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isRestorable = false
        panel.isReleasedWhenClosed = false
        panel.onActivate = { [weak self] in self?.toggleFromIsland() }
        return panel
    }

    private func containsIslandPointer() -> Bool {
        let pointer = NSEvent.mouseLocation
        return (notchWindow?.isVisible == true && notchWindow?.frame.contains(pointer) == true)
            || (window?.isVisible == true && window?.frame.contains(pointer) == true)
    }

    private func pointerEnteredIsland() {
        hoverTask?.cancel()
        guard controls.presentation == .collapsed, !waitForPointerExit,
              !hasOtherKeyWindow, !hasTransientInteraction else { return }
        hoverTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
            guard let self, self.containsIslandPointer(), !self.hasOtherKeyWindow, !self.hasTransientInteraction else { return }
            self.showPreview()
        }
    }

    private func pointerExitedIsland() {
        hoverTask?.cancel()
        waitForPointerExit = false
        guard controls.presentation == .preview else { return }
        hoverTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            guard let self, self.controls.presentation == .preview, !self.containsIslandPointer() else { return }
            self.collapseWorkspace()
        }
    }

    @objc private func screenLayoutChanged(_ notification: Notification) {
        updateDisplayOptions()
        guard window != nil else {
            if showsIslandOnScreenAvailability { showCollapsed() }
            return
        }
        hoverTask?.cancel()
        let screen = selectedScreen
        if hasTransientInteraction, screen.flatMap(Self.identifier(of:)) == controls.currentDisplayID { return }
        present(controls.presentation, on: screen, animated: false)
    }

    @objc private func activeSpaceChanged(_ notification: Notification) {
        guard window != nil else { return }
        if controls.presentation == .preview {
            collapseWorkspace(animated: false)
        } else if controls.isInteractive && !NSApp.isActive {
            collapseAfterFocusLoss()
        } else {
            screenLayoutChanged(notification)
        }
    }

    @objc func applicationDeactivated(_ notification: Notification) {
        collapseAfterFocusLoss()
        updateWindowLevel()
    }

    @objc private func applicationActivated(_ notification: Notification) {
        pendingFocusLossCollapse = false
        keyWindowChanged(notification)
    }

    private func collapseAfterFocusLoss() {
        guard controls.isInteractive, !controls.isPinned else { return }
        if hasTransientInteraction {
            pendingFocusLossCollapse = true
        } else {
            collapseWorkspace()
        }
    }

    private func settleAfterTransientInteraction() {
        // The native menu may still be unwinding, and another owned window can become key on this turn.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.pendingWorkspaceActivation, self.trackingMenus.isEmpty {
                self.showWorkspace()
                return
            }
            guard !self.hasTransientInteraction else { return }
            if self.pendingFocusLossCollapse {
                self.pendingFocusLossCollapse = false
                if !NSApp.isActive { self.collapseAfterFocusLoss() }
            }
            self.updateWindowLevel()
            self.schedulePreferredSizeUpdate()
        }
    }

    @objc private func keyWindowChanged(_ notification: Notification) {
        if hasOtherKeyWindow {
            hoverTask?.cancel()
            if controls.presentation == .preview { collapseWorkspace(animated: false) }
        }
        updateWindowLevel()
        schedulePreferredSizeUpdate()
    }

    @objc private func sheetEnded(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        settleAfterTransientInteraction()
    }

    @objc private func popoverEnded(_ notification: Notification) {
        settleAfterTransientInteraction()
    }

    @objc private func menuTrackingChanged(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        let id = ObjectIdentifier(menu)
        if notification.name == NSMenu.didBeginTrackingNotification {
            trackingMenus.insert(id)
            hoverTask?.cancel()
            resizeTask?.cancel()
        } else {
            trackingMenus.remove(id)
            settleAfterTransientInteraction()
        }
    }

    private var hasTransientInteraction: Bool {
        !trackingMenus.isEmpty || NSApp.modalWindow != nil || window?.attachedSheet != nil
            || window?.childWindows?.contains(where: \.isVisible) == true
    }

    private var hasOtherKeyWindow: Bool {
        guard NSApp.isActive, let key = NSApp.keyWindow else { return false }
        guard let window else { return true }
        return key !== window && key.sheetParent !== window && key.parent !== window
    }

    private var isSizeUpdateSuspended: Bool {
        isDragging || hasTransientInteraction || (controls.isInteractive && hasOtherKeyWindow)
    }

    private func schedulePreferredSizeUpdate() {
        guard controls.presentation != .collapsed, appliedPreferredSize != controls.preferredContentSize else { return }
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            await Task.yield()
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            guard let self, self.controls.presentation != .collapsed, !self.isSizeUpdateSuspended else { return }
            self.present(self.controls.presentation, on: self.selectedScreen, animated: false, resize: .smooth)
        }
    }

    private func updateWindowLevel() {
        guard let window, controls.isInteractive, !hasTransientInteraction else { return }
        let level: NSWindow.Level = controls.isPinned && !hasOtherKeyWindow ? .floating : .normal
        if window.level != level { window.level = level }
    }

    private var selectedScreen: NSScreen? {
        selectedScreen(keepCurrent: controls.presentation != .collapsed || window?.attachedSheet != nil || NSApp.modalWindow != nil)
    }

    private func selectedScreen(keepCurrent: Bool) -> NSScreen? {
        let screens = NSScreen.screens
        let primary = NSScreen.main
        let displays = screens.compactMap { screen in
            Self.identifier(of: screen).map { id in
                SessionIslandDisplay(id: id, hasBuiltInNotch: CGDisplayIsBuiltin(id) != 0
                                     && SessionIslandPlacement(screen: screen).notch != nil)
            }
        }
        let preferred = SessionIslandDisplay.preferredID(in: displays, current: controls.currentDisplayID,
                                                         explicitlySelected: controls.selectedDisplayID,
                                                         primary: primary.flatMap(Self.identifier(of:)), keepCurrent: keepCurrent)
        return screens.first { Self.identifier(of: $0) == preferred } ?? primary ?? screens.first
    }

    private static func identifier(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private func updateDisplayOptions() {
        let options = NSScreen.screens.compactMap { screen in
            Self.identifier(of: screen).map { SessionIslandDisplayOption(id: $0, name: screen.localizedName) }
        }
        if controls.displayOptions != options { controls.displayOptions = options }
    }

    private func selectDisplay(_ id: CGDirectDisplayID?) {
        guard !isDragging, window?.attachedSheet == nil, NSApp.modalWindow == nil,
              id == nil || controls.displayOptions.contains(where: { $0.id == id }) else { return }
        hoverTask?.cancel()
        if controls.selectedDisplayID != id { controls.selectedDisplayID = id }
        movedTopLeft = nil
        present(controls.presentation, on: selectedScreen(keepCurrent: false), animated: false)
    }

    private func dragIsland(offset: NSPoint, pointer: NSPoint) {
        guard let window, controls.isInteractive, window.attachedSheet == nil,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) else { return }
        isDragging = true
        resizeTask?.cancel()
        if frameAnimationTarget != nil {
            frameAnimationGeneration &+= 1
            frameAnimationTarget = nil
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                window.animator().setFrame(window.frame, display: false)
            }
        }
        let placement = SessionIslandPlacement(screen: screen)
        let width = placement.expandedFrame(preferredContentSize: appliedPreferredSize).width
        let proposed = NSPoint(x: pointer.x - min(width, offset.x), y: pointer.y + offset.y)
        let frame = placement.expandedFrame(preferredContentSize: appliedPreferredSize, topLeft: proposed)
        let target = Self.identifier(of: screen)
        if let target, target != controls.currentDisplayID {
            controls.selectedDisplayID = target
            controls.currentDisplayID = target
        }
        movedTopLeft = NSPoint(x: frame.minX, y: frame.maxY)
        updateDockedAppearance(for: frame, in: placement)
        placeNotch(nil)
        window.setFrame(frame, display: true)
    }

    private func finishDrag() {
        guard isDragging else { return }
        isDragging = false
        schedulePreferredSizeUpdate()
    }

    private func updateDockedAppearance(for frame: NSRect, in placement: SessionIslandPlacement) {
        let isDocked = abs(frame.maxY - placement.safeBounds.maxY) < 0.5
        if controls.isDockedToTop != isDocked { controls.isDockedToTop = isDocked }
    }

    private func setFrame(
        _ frame: NSRect,
        on window: SessionIslandPanel,
        animated: Bool,
        presentationChange: Bool
    ) {
        let currentTarget = frameAnimationTarget ?? window.frame
        guard currentTarget != frame else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated && animateTransitions && window.isVisible && !reduceMotion && !isDragging {
            let reference = window.frame
            let widthChanged = abs(frame.width - reference.width) >= 0.5
            let heightDelta = abs(frame.height - reference.height)
            let duration: Double = if presentationChange {
                KiteMotion.pageDuration
            } else if widthChanged || heightDelta >= 24 {
                KiteMotion.windowDuration
            } else {
                0.12
            }
            frameAnimationGeneration &+= 1
            let generation = frameAnimationGeneration
            frameAnimationTarget = frame
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = KiteMotion.windowCurve
                context.allowsImplicitAnimation = true
                window.animator().setFrame(frame, display: true)
            } completionHandler: { [weak self, weak window] in
                MainActor.assumeIsolated {
                    if self?.frameAnimationGeneration == generation {
                        self?.frameAnimationTarget = nil
                    }
                    window?.invalidateShadow()
                }
            }
        } else {
            frameAnimationGeneration &+= 1
            frameAnimationTarget = nil
            window.setFrame(frame, display: true)
            window.invalidateShadow()
        }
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
