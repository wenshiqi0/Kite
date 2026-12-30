import SwiftUI

enum SessionIslandPresentation {
    case collapsed
    case preview
    case interactive
}

struct SessionIslandDisplayOption: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
}

@MainActor @Observable
final class SessionIslandControls {
    private(set) var isPinned = false
    var presentation: SessionIslandPresentation = .collapsed
    var isDockedToTop = true
    var displayOptions: [SessionIslandDisplayOption] = []
    var selectedDisplayID: CGDirectDisplayID?
    var currentDisplayID: CGDirectDisplayID?
    var isInteractive: Bool { presentation == .interactive }

    @ObservationIgnored var motionEnabled = false
    @ObservationIgnored private(set) var preferredContentSize = WorkspacePanelSize(height: SessionIslandPlacement.initialContentHeight)
    @ObservationIgnored var onPreferredSizeChange: (() -> Void)?
    @ObservationIgnored var onActivate: (() -> Void)?
    @ObservationIgnored var onPinChange: (() -> Void)?
    @ObservationIgnored var onCollapse: (() -> Void)?
    @ObservationIgnored var onSelectDisplay: ((CGDirectDisplayID?) -> Void)?

    func togglePin() {
        isPinned.toggle()
        onPinChange?()
    }

    func activate() {
        if !isInteractive { onActivate?() }
    }

    func setPreferredContentSize(width: CGFloat?, height: CGFloat?) {
        let width = width.flatMap { $0.isFinite && $0 > 0 ? ceil($0) : nil }
        let height = height.flatMap { $0.isFinite ? ceil(max(0, $0)) : nil }
        let size = WorkspacePanelSize(width: width, height: height)
        guard preferredContentSize != size else { return }
        preferredContentSize = size
        onPreferredSizeChange?()
    }

    func collapse() { onCollapse?() }
    func selectDisplay(_ id: CGDirectDisplayID?) { onSelectDisplay?(id) }
}

struct SessionIslandNotch: Equatable {
    let frame: CGRect
    let leftWing: CGFloat
    let rightWing: CGFloat
    var centerX: CGFloat { frame.midX + (leftWing - rightWing) / 2 }
}

struct SessionIslandDisplay {
    let id: CGDirectDisplayID
    let hasBuiltInNotch: Bool

    static func preferredID(in displays: [Self], current: CGDirectDisplayID?, explicitlySelected: CGDirectDisplayID?,
                            primary: CGDirectDisplayID?, keepCurrent: Bool) -> CGDirectDisplayID? {
        let current = displays.first { $0.id == current }
        if keepCurrent, let current { return current.id }
        return displays.first { $0.id == explicitlySelected }?.id
            ?? displays.first(where: \.hasBuiltInNotch)?.id
            ?? current?.id
            ?? displays.first { $0.id == primary }?.id
            ?? displays.first?.id
    }
}

struct SessionIslandPlacement {
    static let expandedSize = CGSize(width: 468, height: 630)
    static let collapsedSize = CGSize(width: 88, height: 24)
    static let initialContentHeight: CGFloat = 342
    static let minimumExpandedHeight: CGFloat = 192
    static let bottomInset: CGFloat = 4

    let safeBounds: CGRect
    let collapsedFrame: CGRect
    let notch: SessionIslandNotch?
    private let dockBounds: CGRect
    private let centerX: CGFloat

    init(screenFrame: CGRect, visibleFrame: CGRect, safeArea: NSEdgeInsets, menuBarHeight: CGFloat,
         topLeft: CGRect? = nil, topRight: CGRect? = nil) {
        // AppKit aligns window frames to whole screen points. Keep the safe bounds inward on that grid.
        let left = ceil(max(visibleFrame.minX, screenFrame.minX + safeArea.left))
        let right = max(left, floor(min(visibleFrame.maxX, screenFrame.maxX - safeArea.right)))
        let bottom = ceil(max(visibleFrame.minY, screenFrame.minY + safeArea.bottom))
        let top = max(bottom, floor(min(visibleFrame.maxY, screenFrame.maxY - max(safeArea.top, menuBarHeight))))
        let safe = CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
        safeBounds = safe
        let margin: CGFloat = 8
        let horizontalMargin = safe.width > 2 * margin ? margin : 0
        let bottomMargin = safe.height > margin ? margin : 0
        let bounds = CGRect(x: safe.minX + horizontalMargin, y: safe.minY + bottomMargin,
                            width: safe.width - 2 * horizontalMargin, height: safe.height - bottomMargin)
        dockBounds = bounds
        let notch = Self.notch(screenFrame: screenFrame, safeTop: top, safeArea: safeArea,
                               left: topLeft, right: topRight)
        self.notch = notch
        let center = notch?.centerX ?? screenFrame.midX
        centerX = center
        if let notch {
            collapsedFrame = notch.frame
        } else {
            let gap = min(2, max(0, bounds.height - Self.collapsedSize.height))
            let compactBounds = CGRect(origin: bounds.origin,
                                       size: CGSize(width: bounds.width, height: bounds.height - gap))
            collapsedFrame = Self.anchor(Self.collapsedSize, centerX: center, in: compactBounds)
        }
    }

    @MainActor
    init(screen: NSScreen) {
        self.init(screenFrame: screen.frame, visibleFrame: screen.visibleFrame, safeArea: screen.safeAreaInsets,
                  menuBarHeight: NSStatusBar.system.thickness,
                  topLeft: screen.auxiliaryTopLeftArea, topRight: screen.auxiliaryTopRightArea)
    }

    func expandedFrame(preferredContentSize: WorkspacePanelSize = .init(), topLeft: CGPoint? = nil) -> CGRect {
        let requestedHeight = preferredContentSize.height.map { ceil($0 + Self.bottomInset) } ?? Self.expandedSize.height
        let heightLimit = preferredContentSize.width == nil ? min(dockBounds.height, Self.expandedSize.height) : dockBounds.height
        let height = min(heightLimit, max(Self.minimumExpandedHeight, requestedHeight))
        let width = min(dockBounds.width, preferredContentSize.width ?? Self.expandedSize.width)
        guard let topLeft else {
            return Self.anchor(CGSize(width: width, height: height), centerX: centerX, in: dockBounds)
        }
        let x = floor(max(safeBounds.minX, min(topLeft.x, safeBounds.maxX - width)))
        let top = floor(max(safeBounds.minY + height, min(topLeft.y, safeBounds.maxY)))
        return CGRect(x: x, y: top - height, width: width, height: height)
    }

    private static func notch(screenFrame: CGRect, safeTop: CGFloat, safeArea: NSEdgeInsets,
                              left: CGRect?, right: CGRect?) -> SessionIslandNotch? {
        guard safeArea.top > 0, let left, let right, !left.isEmpty, !right.isEmpty,
              left.maxX < right.minX, safeTop < screenFrame.maxY else { return nil }
        let leftEdge = ceil(left.maxX - min(32, left.width))
        let rightEdge = floor(right.minX + min(36, right.width))
        let leading = left.maxX - leftEdge
        let trailing = rightEdge - right.minX
        guard leading >= 18, trailing >= 24 else { return nil }
        let frame = CGRect(x: leftEdge, y: safeTop, width: rightEdge - leftEdge,
                           height: floor(screenFrame.maxY) - safeTop)
        return SessionIslandNotch(frame: frame, leftWing: leading, rightWing: trailing)
    }

    private static func anchor(_ size: CGSize, centerX: CGFloat, in bounds: CGRect) -> CGRect {
        let width = min(size.width, bounds.width)
        let height = min(size.height, bounds.height)
        let x = floor(max(bounds.minX, min(centerX - width / 2, bounds.maxX - width)))
        return CGRect(x: x, y: bounds.maxY - height, width: width, height: height)
    }
}

@MainActor
final class SessionIslandPanel: NSPanel {
    var presentation: SessionIslandPresentation = .collapsed
    var onActivate: (() -> Void)?
    var onCollapse: (() -> Void)?
    var onDrag: ((NSPoint, NSPoint) -> Void)?
    var onDragEnd: (() -> Void)?
    var onWindowClose: (() -> Void)?
    private var consumingActivationClick = false

    override var canBecomeKey: Bool { presentation == .interactive }
    override var canBecomeMain: Bool { presentation == .interactive }

    override func performClose(_ sender: Any?) { onCollapse?() }

    override func close() {
        onWindowClose?()
        super.close()
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(NSWindow.performClose(_:)) {
            return canBecomeKey && attachedSheet == nil
        }
        return super.validateMenuItem(menuItem)
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            consumingActivationClick = presentation == .collapsed
            if presentation != .interactive { onActivate?() }
            if consumingActivationClick { return }
        case .rightMouseDown where presentation == .preview:
            onActivate?()
        case .leftMouseUp where consumingActivationClick:
            consumingActivationClick = false
            return
        case .leftMouseDragged where consumingActivationClick:
            return
        default:
            break
        }
        super.sendEvent(event)
    }
}

@MainActor
final class SessionIslandNotchPanel: NSPanel {
    var onActivate: (() -> Void)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // Only this small, independently positioned piece of chrome belongs in the menu bar.
        frameRect
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            onActivate?()
        case .leftMouseUp:
            break
        default:
            super.sendEvent(event)
        }
    }
}

struct SessionIslandSurface: View {
    var controls: SessionIslandControls
    let workspace: NSViewController
    let model: ClientModel
    let animate: Bool
    let activate: () -> Void
    let pointerEntered: () -> Void
    let pointerExited: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let collapsed = controls.presentation == .collapsed
            let outline = SessionIslandOutline(isDockedToTop: controls.isDockedToTop)
            let side = min(12, size.width * 0.05)
            let bottom = min(SessionIslandPlacement.bottomInset, size.height * 0.05)

            ZStack(alignment: .top) {
                outline.fill(KitePalette.background)
                SessionIslandWorkspace(controller: workspace, isExpanded: !collapsed)
                    .frame(width: max(0, size.width - side * 2), height: max(0, size.height - bottom))
                    .frame(width: size.width, height: size.height, alignment: .top)
                    .allowsHitTesting(!collapsed)
                    .accessibilityHidden(collapsed)
                SessionIslandBadge(model: model, activate: activate)
                    .frame(width: size.width, height: SessionIslandPlacement.collapsedSize.height)
                    .opacity(collapsed ? 1 : 0)
                    .allowsHitTesting(collapsed)
                    .accessibilityHidden(!collapsed)
                    .animation(animate && !reduceMotion ? .easeOut(duration: 0.15) : nil, value: collapsed)
                if collapsed {
                    outline.stroke(.white.opacity(0.10), lineWidth: 1.5)
                        .allowsHitTesting(false)
                } else if controls.isDockedToTop {
                    SessionIslandOpenTopStroke(isDockedToTop: true)
                        .stroke(KitePalette.line, style: StrokeStyle(lineWidth: 2, lineCap: .butt))
                        .allowsHitTesting(false)
                } else {
                    outline.stroke(KitePalette.line, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(outline)
        }
        .background {
            SessionIslandPointerArea(onEnter: pointerEntered, onExit: pointerExited)
        }
        // The window frame is already outside the screen's unsafe top area.
        .ignoresSafeArea()
    }
}

struct SessionIslandNotchSurface: View {
    let notch: SessionIslandNotch
    let controls: SessionIslandControls
    let model: ClientModel
    let activate: () -> Void

    var body: some View {
        SessionIslandBadge(model: model, activate: activate, notch: notch,
                           showsContents: controls.presentation == .collapsed)
            .background(.black)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: controls.presentation == .collapsed ? 9 : 0,
                                              bottomTrailingRadius: controls.presentation == .collapsed ? 9 : 0))
            .environment(\.layoutDirection, .leftToRight)
            .ignoresSafeArea()
    }
}

private struct SessionIslandBadge: View {
    let model: ClientModel
    let activate: () -> Void
    var notch: SessionIslandNotch? = nil
    var showsContents = true

    var body: some View {
        let pending = model.pendingActionCount
        let unread = model.unreadCount
        let count = SessionIslandController.badgeText(count: model.islandBadgeCount)
        let connected = model.connected || model.snapshot?.hostConnections.contains { $0.connection == .connected } == true
        let status = connected ? tr("connected") : tr("disconnected")
        let detail = pending > 0 || unread > 0 ? String(format: tr("session_island_inbox_counts"), pending, unread) : status
        let indicator: Color = pending > 0 ? KitePalette.warning : unread > 0 ? KitePalette.link : connected ? KitePalette.success : KitePalette.muted

        return Button(action: activate) {
            if let notch {
                HStack(spacing: 0) {
                    mark.frame(width: notch.leftWing)
                    Spacer(minLength: 0)
                    HStack(spacing: 3) {
                        if count.isEmpty || notch.rightWing >= 30 {
                            Circle().fill(indicator).frame(width: count.isEmpty ? 6 : 4, height: count.isEmpty ? 6 : 4)
                        }
                        if !count.isEmpty { countText(count, pending: pending > 0) }
                    }
                    .frame(width: notch.rightWing)
                }
                .opacity(showsContents ? 1 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            } else {
                HStack(spacing: 7) {
                    mark
                    Circle().fill(indicator).frame(width: 5, height: 5)
                    if !count.isEmpty { countText(count, pending: pending > 0) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .help("Kite")
        .accessibilityLabel("Kite")
        .accessibilityValue(detail)
        .accessibilityIdentifier("session-island-collapsed")
    }

    private var mark: some View {
        Image(nsImage: KiteMark.image)
            .resizable()
            .renderingMode(.template)
            .frame(width: 13, height: 13)
            .foregroundStyle(KitePalette.text.opacity(0.92))
    }

    private func countText(_ count: String, pending: Bool) -> some View {
        Text(count)
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(pending ? KitePalette.warning : KitePalette.text)
            .lineLimit(1)
    }
}

private struct SessionIslandWorkspace: NSViewRepresentable {
    let controller: NSViewController
    let isExpanded: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.identifier = SessionIslandController.workspaceContentID
        return view
    }

    func updateNSView(_ container: NSView, context: Context) {
        if isExpanded {
            let hosted = controller.view
            if hosted.superview !== container {
                hosted.frame = container.bounds
                hosted.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(hosted)
                NSLayoutConstraint.activate([
                    hosted.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                    hosted.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                    hosted.topAnchor.constraint(equalTo: container.topAnchor),
                    hosted.bottomAnchor.constraint(equalTo: container.bottomAnchor)
                ])
            }
        } else if controller.isViewLoaded {
            // Keep one SwiftUI identity while leaving the collapsed panel free of workspace layout and hit targets.
            controller.view.removeFromSuperview()
        }
    }
}

struct SessionIslandOutline: Shape {
    let isDockedToTop: Bool

    struct Metrics {
        let topY: CGFloat
        let shoulder: CGFloat
        let topRadius: CGFloat
        let sideTopY: CGFloat
        let left: CGFloat
        let right: CGFloat
        let radius: CGFloat
    }

    static func metrics(in rect: CGRect, isDockedToTop: Bool) -> Metrics {
        let progress = min(1, max(0, (rect.height - SessionIslandPlacement.collapsedSize.height) / 80))
        let shoulder = isDockedToTop ? min(9, rect.width / 12) * progress : 0
        let maximumRadius = min(rect.height, rect.width) / 2
        let compactRadius = min(12, maximumRadius) * (1 - progress)
        let floatingRadius = isDockedToTop ? 0 : min(14, maximumRadius) * progress
        let topRadius = compactRadius + floatingRadius
        let left = rect.minX + shoulder
        let right = rect.maxX - shoulder
        let radius = min(12 + 12 * progress, min((right - left) / 2, maximumRadius))
        let topY = rect.minY
        return Metrics(
            topY: topY,
            shoulder: shoulder,
            topRadius: topRadius,
            sideTopY: topY + shoulder + topRadius,
            left: left,
            right: right,
            radius: radius
        )
    }

    func path(in rect: CGRect) -> Path {
        let metrics = Self.metrics(in: rect, isDockedToTop: isDockedToTop)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + metrics.topRadius, y: metrics.topY))
        path.addLine(to: CGPoint(x: rect.maxX - metrics.topRadius, y: metrics.topY))
        path.addQuadCurve(to: CGPoint(x: metrics.right, y: metrics.sideTopY),
                          control: CGPoint(x: metrics.right, y: metrics.topY))
        path.addLine(to: CGPoint(x: metrics.right, y: rect.maxY - metrics.radius))
        path.addQuadCurve(to: CGPoint(x: metrics.right - metrics.radius, y: rect.maxY),
                          control: CGPoint(x: metrics.right, y: rect.maxY))
        path.addLine(to: CGPoint(x: metrics.left + metrics.radius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: metrics.left, y: rect.maxY - metrics.radius),
                          control: CGPoint(x: metrics.left, y: rect.maxY))
        path.addLine(to: CGPoint(x: metrics.left, y: metrics.sideTopY))
        path.addQuadCurve(to: CGPoint(x: rect.minX + metrics.topRadius, y: metrics.topY),
                          control: CGPoint(x: metrics.left, y: metrics.topY))
        path.closeSubpath()
        return path
    }

    func openTopPath(in rect: CGRect) -> Path {
        let metrics = Self.metrics(in: rect, isDockedToTop: isDockedToTop)
        var path = Path()
        path.move(to: CGPoint(x: metrics.right, y: metrics.sideTopY))
        path.addLine(to: CGPoint(x: metrics.right, y: rect.maxY - metrics.radius))
        path.addQuadCurve(to: CGPoint(x: metrics.right - metrics.radius, y: rect.maxY),
                          control: CGPoint(x: metrics.right, y: rect.maxY))
        path.addLine(to: CGPoint(x: metrics.left + metrics.radius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: metrics.left, y: rect.maxY - metrics.radius),
                          control: CGPoint(x: metrics.left, y: rect.maxY))
        path.addLine(to: CGPoint(x: metrics.left, y: metrics.sideTopY))
        return path
    }
}

private struct SessionIslandOpenTopStroke: Shape {
    let isDockedToTop: Bool

    func path(in rect: CGRect) -> Path {
        SessionIslandOutline(isDockedToTop: isDockedToTop).openTopPath(in: rect)
    }
}

struct SessionIslandPointerArea: NSViewRepresentable {
    let onEnter: () -> Void
    let onExit: () -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView() }

    func updateNSView(_ view: TrackingView, context: Context) {
        view.onEnter = onEnter
        view.onExit = onExit
    }

    final class TrackingView: NSView {
        var onEnter: (() -> Void)?
        var onExit: (() -> Void)?
        private var area: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            self.area = area
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { onEnter?() }
        override func mouseExited(with event: NSEvent) { onExit?() }
    }
}

struct SessionIslandDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}

    final class DragView: NSView {
        private var mouseOffset: NSPoint?

        override func mouseDown(with event: NSEvent) {
            if let window {
                let location = event.locationInWindow
                mouseOffset = NSPoint(x: location.x, y: window.frame.height - location.y)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let panel = window as? SessionIslandPanel, let mouseOffset else { return }
            panel.onDrag?(mouseOffset, NSEvent.mouseLocation)
        }

        override func mouseUp(with event: NSEvent) {
            mouseOffset = nil
            let panel = window as? SessionIslandPanel
            panel?.onDragEnd?()
            panel?.invalidateShadow()
        }
    }
}
