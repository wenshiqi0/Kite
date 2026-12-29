import AppKit
import Observation
import QuartzCore
import SwiftUI

struct ChatTranscriptScope: Hashable {
    let host: String?
    let conversation: String
}

/// Pure horizontal content-lane geometry shared between `ChatTranscriptViewport` and tests.
/// Enforces `docs/spec/client-interaction.md` §4.1 & §5.1 (independent leading/trailing insets + wide-window 820pt centering).
struct ChatTranscriptHorizontalLayout: Equatable, Sendable {
    let originX: CGFloat
    let contentWidth: CGFloat

    var contentMaxX: CGFloat { originX + contentWidth }

    static func metrics(
        viewportWidth: CGFloat,
        leadingInset: CGFloat,
        trailingInset: CGFloat,
        maxContentWidth: CGFloat? = nil
    ) -> ChatTranscriptHorizontalLayout {
        let available = max(1, viewportWidth - leadingInset - trailingInset)
        let width = maxContentWidth.map { min(available, $0) } ?? available
        let extra = max(0, available - width)
        let originX = leadingInset + floor(extra / 2)
        return ChatTranscriptHorizontalLayout(originX: originX, contentWidth: width)
    }
}

private struct ChatContentWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var chatContentWidth: CGFloat {
        get { self[ChatContentWidthKey.self] }
        set { self[ChatContentWidthKey.self] = newValue }
    }
}

final class ChatTranscriptFooterView: NSView {}

/// Unified cross-client §5.8 chat viewport follow-zone & smooth-motion parameters.
enum ChatTailFollowConfig {
    static let enterFollowDistance: CGFloat = 24.0
    static let leaveFollowDistance: CGFloat = 48.0
    static let smoothTimeConstantMs: Double = 64.0
    static let maxSmoothStepError: CGFloat = 96.0
    static let maxFrameDtMs: Double = 1_000.0 / 30.0
    static let arrivalTolerancePx: CGFloat = 0.5
    static let explicitShortDistanceCap: CGFloat = 320.0
    static let explicitShortDurationMs: Double = 180.0
    static let discreteGestureIdleMs: UInt64 = 80
}

enum ChatTailFollowState: Equatable, Sendable {
    case attached
    case detached
}

enum ChatScrollDirection: Equatable, Sendable {
    case towardEarlier
    case towardLatest
}

/// Pure, deterministic §5.8 motion equations shared between `ChatTranscriptViewport` and tests.
enum ChatTailSmoothMotion {
    static func arrivalTolerancePt(backingScale: CGFloat) -> CGFloat {
        ChatTailFollowConfig.arrivalTolerancePx / max(1.0, backingScale)
    }

    static func onePixelPt(backingScale: CGFloat) -> CGFloat {
        1.0 / max(1.0, backingScale)
    }

    /// Unified §5.8 exponential smooth-follow step:
    /// `dt = clamp(elapsedMs, 0, 33⅓)`, `e = max(0, targetBottom - presentedOffset)`,
    /// `advance = min(e, 96) * (1 - exp(-dt / 64))`, arrival tolerance `0.5 px`.
    static func smoothFollowStep(
        presentedOffset: CGFloat,
        targetBottom: CGFloat,
        elapsedMs: Double,
        backingScale: CGFloat = 1.0,
        reducedMotion: Bool = false
    ) -> (nextOffset: CGFloat, arrived: Bool) {
        let tolerance = arrivalTolerancePt(backingScale: backingScale)
        if targetBottom <= presentedOffset {
            return (targetBottom, true)
        }
        let error = targetBottom - presentedOffset
        if reducedMotion || error <= tolerance {
            return (targetBottom, true)
        }
        let dt = min(max(elapsedMs, 0.0), ChatTailFollowConfig.maxFrameDtMs)
        let alpha = 1.0 - exp(-dt / ChatTailFollowConfig.smoothTimeConstantMs)
        let advance = min(error, ChatTailFollowConfig.maxSmoothStepError) * CGFloat(alpha)
        let next = min(targetBottom, presentedOffset + advance)
        if targetBottom - next <= tolerance {
            return (targetBottom, true)
        }
        return (next, false)
    }

    /// Spec §5.8: explicit return animates over 180 ms when `0 < D <= min(320, V)` and tail is measured.
    static func shouldAnimateExplicitReturn(
        distance: CGFloat,
        viewportHeight: CGFloat,
        tailMeasured: Bool,
        reducedMotion: Bool
    ) -> Bool {
        guard !reducedMotion, tailMeasured, viewportHeight > 0 else { return false }
        let cap = min(ChatTailFollowConfig.explicitShortDistanceCap, viewportHeight)
        return distance > 0 && distance <= cap
    }

    /// Cubic ease-out `1 - (1 - t)^3` over `180 ms`.
    static func explicitReturnOffset(
        startOffset: CGFloat,
        targetBottom: CGFloat,
        elapsedMs: Double
    ) -> (offset: CGFloat, finished: Bool) {
        let t = min(1.0, max(0.0, elapsedMs / ChatTailFollowConfig.explicitShortDurationMs))
        let eased = 1.0 - pow(1.0 - t, 3.0)
        if t >= 1.0 {
            return (targetBottom, true)
        }
        let next = startOffset + (targetBottom - startOffset) * CGFloat(eased)
        return (next, false)
    }
}

final class ChatTailTracker {
    private(set) var state: ChatTailFollowState = .attached
    var following: Bool { state == .attached }

    private(set) var scope: ChatTranscriptScope?
    private(set) var lastOffset: CGFloat = 0
    private(set) var lastContentHeight: CGFloat = 0
    private(set) var lastViewportHeight: CGFloat = 0
    private(set) var tailMeasured = true
    private(set) var backingScale: CGFloat = 1.0

    private(set) var isLiveScrolling = false
    private(set) var isDiscreteUserGestureActive = false
    private(set) var isScrollbarDragging = false
    var isUserInteracting: Bool { isLiveScrolling || isDiscreteUserGestureActive || isScrollbarDragging }

    private(set) var reattachEligible = false
    private(set) var navigationGeneration: UInt64 = 0
    private var liveLastOffset: CGFloat = 0
    private var lastValidOffersJump = false

    var maxOffset: CGFloat { max(0, lastContentHeight - lastViewportHeight) }

    /// Canonical distance from presented scroll offset to measured bottom `D = M - clamp(S, 0, M)`.
    /// Returns `nil` when viewport geometry is invalid or the tail is unmeasured.
    var distanceToBottom: CGFloat? {
        guard lastViewportHeight > 0, tailMeasured else { return nil }
        let m = maxOffset
        let s = min(max(lastOffset, 0), m)
        return m - s
    }

    var isAtLatest: Bool {
        guard let d = distanceToBottom else { return false }
        return d <= ChatTailSmoothMotion.arrivalTolerancePt(backingScale: backingScale)
    }

    /// Spec §5.8: visible when `Detached` and at least `1` physical pixel of unseen content exists below.
    /// Transient invalid viewport measurements or transient unmeasured tail preserve prior visibility;
    /// hiding never mutates `state`.
    var offersJump: Bool {
        guard lastViewportHeight > 0 else { return lastValidOffersJump }
        if state == .attached {
            lastValidOffersJump = false
            return false
        }
        if !tailMeasured {
            return lastValidOffersJump
        }
        let onePx = ChatTailSmoothMotion.onePixelPt(backingScale: backingScale)
        let m = maxOffset
        let s = min(max(lastOffset, 0), m)
        let next = (m - s) >= onePx
        lastValidOffersJump = next
        return next
    }

    func reset(scope: ChatTranscriptScope) {
        self.scope = scope
        state = .attached
        lastOffset = 0
        lastContentHeight = 0
        lastViewportHeight = 0
        tailMeasured = true
        isLiveScrolling = false
        isDiscreteUserGestureActive = false
        isScrollbarDragging = false
        reattachEligible = false
        liveLastOffset = 0
        lastValidOffersJump = false
        navigationGeneration &+= 1
    }

    func setBackingScale(_ scale: CGFloat) {
        backingScale = max(1.0, scale)
    }

    /// Explicit detach (inspection, text selection, load-older, explicit jump to turn/find target).
    func hold() {
        state = .detached
        isDiscreteUserGestureActive = false
        reattachEligible = false
        navigationGeneration &+= 1
    }

    /// Zero-threshold immediate upward detach on the very first intentional upward input event
    /// (even 0.1 logical unit inside `D <= 24`).
    func noteIntentionalUpwardInput() {
        state = .detached
        reattachEligible = false
        navigationGeneration &+= 1
    }

    /// Clears transient discrete gesture state (e.g., when explicit return or live gesture supersedes it).
    func cancelDiscreteUserGesture() {
        isDiscreteUserGestureActive = false
        reattachEligible = false
    }

    func beginScrollbarDrag() {
        isScrollbarDragging = true
        isDiscreteUserGestureActive = false
        reattachEligible = false
    }

    @discardableResult
    func endScrollbarDrag(
        offset: CGFloat,
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        tailMeasured: Bool = true
    ) -> Bool {
        isScrollbarDragging = false
        isDiscreteUserGestureActive = false
        let d = Self.computeDistance(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
        if state == .detached && reattachEligible && tailMeasured && d <= ChatTailFollowConfig.leaveFollowDistance {
            state = .attached
        }
        reattachEligible = false
        syncGeometry(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight, tailMeasured: tailMeasured)
        return state == .attached && (!tailMeasured || d > ChatTailSmoothMotion.arrivalTolerancePt(backingScale: backingScale))
    }

    /// Explicit return to latest (`回到最新` or generation-validated confirmed send).
    func jump() {
        state = .attached
        isDiscreteUserGestureActive = false
        isScrollbarDragging = false
        reattachEligible = false
    }

    /// Validates scope and navigation generation before honoring a confirmed send return (§5.8 F7–F8).
    @discardableResult
    func applyConfirmedSendReturn(
        _ intent: ChatConfirmedSendReturn,
        currentScope: ChatTranscriptScope,
        externalNavigationGeneration: UInt64? = nil
    ) -> Bool {
        guard intent.host == currentScope.host,
              intent.conversation == currentScope.conversation else {
            return false
        }
        if let ext = externalNavigationGeneration, intent.navigationGeneration != ext {
            return false
        }
        if externalNavigationGeneration == nil, intent.navigationGeneration != navigationGeneration {
            return false
        }
        jump()
        return true
    }

    func syncGeometry(
        offset: CGFloat,
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        tailMeasured: Bool = true
    ) {
        lastOffset = offset
        lastContentHeight = contentHeight
        lastViewportHeight = viewportHeight
        self.tailMeasured = tailMeasured
        if isLiveScrolling {
            liveLastOffset = offset
        }
        // Spec §5.8 passive hysteresis: if an armed gesture moves past D > 48 via passive content growth
        // (or loses tail measurement), clear reattach eligibility so returning into (24, 48] won't reattach.
        if reattachEligible {
            let d = Self.computeDistance(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
            if !tailMeasured || d > ChatTailFollowConfig.leaveFollowDistance {
                reattachEligible = false
            }
        }
    }

    func beginLiveScroll(
        offset: CGFloat,
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        tailMeasured: Bool = true
    ) {
        let previousOffset = lastOffset
        let maxY = max(0, contentHeight - viewportHeight)
        isLiveScrolling = true
        isDiscreteUserGestureActive = false
        liveLastOffset = offset

        let isBottomRubberBandRebound = previousOffset > maxY + 0.05 && offset >= maxY - 0.5
        if !isBottomRubberBandRebound && offset < min(previousOffset, maxY) - 0.001 {
            if state == .attached {
                noteIntentionalUpwardInput()
            } else {
                navigationGeneration &+= 1
                if reattachEligible {
                    let d = Self.computeDistance(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
                    if !tailMeasured || d > ChatTailFollowConfig.leaveFollowDistance {
                        reattachEligible = false
                    }
                }
            }
        } else if offset > previousOffset + 0.001 {
            navigationGeneration &+= 1
            if state == .detached {
                updateReattachEligibility(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight, tailMeasured: tailMeasured)
            }
        }
        syncGeometry(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight, tailMeasured: tailMeasured)
    }

    func didLiveScroll(
        offset: CGFloat,
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        tailMeasured: Bool = true
    ) {
        let maxY = max(0, contentHeight - viewportHeight)
        let isBottomRubberBandRebound = liveLastOffset > maxY + 0.05 && offset >= maxY - 0.5
        if !isBottomRubberBandRebound && offset < min(liveLastOffset, maxY) - 0.001 {
            if state == .attached {
                noteIntentionalUpwardInput()
            } else {
                navigationGeneration &+= 1
                if reattachEligible {
                    // Within an active detached gesture, 24 < D <= 48 preserves reattach eligibility;
                    // retreating past D > 48 clears eligibility (§5.8 directional hysteresis).
                    let d = Self.computeDistance(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
                    if !tailMeasured || d > ChatTailFollowConfig.leaveFollowDistance {
                        reattachEligible = false
                    }
                }
            }
        } else if offset > liveLastOffset + 0.001 {
            navigationGeneration &+= 1
            if state == .detached {
                updateReattachEligibility(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight, tailMeasured: tailMeasured)
            }
        } else if reattachEligible {
            let d = Self.computeDistance(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
            if !tailMeasured || d > ChatTailFollowConfig.leaveFollowDistance {
                reattachEligible = false
            }
        }
        liveLastOffset = offset
        syncGeometry(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight, tailMeasured: tailMeasured)
    }

    @discardableResult
    func endLiveScroll(
        offset: CGFloat,
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        tailMeasured: Bool = true
    ) -> Bool {
        isLiveScrolling = false
        let d = Self.computeDistance(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
        if state == .detached && reattachEligible && tailMeasured && d <= ChatTailFollowConfig.leaveFollowDistance {
            state = .attached
        }
        reattachEligible = false
        syncGeometry(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight, tailMeasured: tailMeasured)
        return state == .attached && (!tailMeasured || d > ChatTailSmoothMotion.arrivalTolerancePt(backingScale: backingScale))
    }

    /// Discrete mouse wheel / keyboard / non-live scrollbar gesture step.
    func recordDiscreteUserScroll(
        direction: ChatScrollDirection,
        offset: CGFloat,
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        tailMeasured: Bool = true
    ) {
        isDiscreteUserGestureActive = true
        navigationGeneration &+= 1
        switch direction {
        case .towardEarlier:
            if state == .attached {
                noteIntentionalUpwardInput()
            } else if reattachEligible {
                let d = Self.computeDistance(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
                if !tailMeasured || d > ChatTailFollowConfig.leaveFollowDistance {
                    reattachEligible = false
                }
            }
        case .towardLatest:
            if state == .detached {
                updateReattachEligibility(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight, tailMeasured: tailMeasured)
            }
        }
        syncGeometry(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight, tailMeasured: tailMeasured)
    }

    /// Called after the 80 ms discrete gesture quiet timeout expires.
    @discardableResult
    func endDiscreteUserScroll(
        offset: CGFloat,
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        tailMeasured: Bool = true
    ) -> Bool {
        isDiscreteUserGestureActive = false
        let d = Self.computeDistance(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
        if state == .detached && reattachEligible && tailMeasured && d <= ChatTailFollowConfig.leaveFollowDistance {
            state = .attached
        }
        reattachEligible = false
        syncGeometry(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight, tailMeasured: tailMeasured)
        return state == .attached && (!tailMeasured || d > ChatTailSmoothMotion.arrivalTolerancePt(backingScale: backingScale))
    }

    /// Handles non-live bounds changes (scrollbar drag, accessibility scroll, content shrink clamping).
    /// When `deferReattachUntilQuiet` is `true`, downward reattach uses the 80 ms discrete gesture quiet timeout.
    func didNonLiveBoundsChange(
        offset: CGFloat,
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        tailMeasured: Bool = true,
        deferReattachUntilQuiet: Bool = false
    ) {
        let maxY = max(0, contentHeight - viewportHeight)
        let shrunk = contentHeight < lastContentHeight - 0.5 || viewportHeight > lastViewportHeight + 0.5
        if offset < min(lastOffset, maxY) - 0.001 {
            if state == .attached {
                noteIntentionalUpwardInput()
            } else {
                navigationGeneration &+= 1
                if reattachEligible {
                    let d = Self.computeDistance(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
                    if !tailMeasured || d > ChatTailFollowConfig.leaveFollowDistance {
                        reattachEligible = false
                    }
                }
            }
        } else if !shrunk && offset > lastOffset + 0.001 {
            navigationGeneration &+= 1
            if state == .detached && tailMeasured && maxY > 0.5 {
                updateReattachEligibility(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight, tailMeasured: tailMeasured)
                if deferReattachUntilQuiet {
                    isDiscreteUserGestureActive = true
                } else if reattachEligible {
                    state = .attached
                    reattachEligible = false
                }
            }
        } else if reattachEligible {
            let d = Self.computeDistance(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
            if !tailMeasured || d > ChatTailFollowConfig.leaveFollowDistance {
                reattachEligible = false
            }
        }
        syncGeometry(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight, tailMeasured: tailMeasured)
    }

    private func updateReattachEligibility(
        offset: CGFloat,
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        tailMeasured: Bool
    ) {
        guard tailMeasured, viewportHeight > 0 else {
            reattachEligible = false
            return
        }
        let d = Self.computeDistance(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
        if d <= ChatTailFollowConfig.enterFollowDistance {
            reattachEligible = true
        } else if d > ChatTailFollowConfig.leaveFollowDistance {
            reattachEligible = false
        }
        // In (24, 48], intentionally preserve existing `reattachEligible` (hysteresis band).
    }

    private static func computeDistance(offset: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        let m = max(0, contentHeight - viewportHeight)
        let s = min(max(offset, 0), m)
        return m - s
    }
}

struct ChatTranscriptViewport<Row: Identifiable & Equatable, RowContent: View>: View {
    let scope: ChatTranscriptScope
    let rows: [Row]
    var contentInset: CGFloat = 16
    var leadingInset: CGFloat? = nil
    var trailingInset: CGFloat? = nil
    var maxContentWidth: CGFloat? = nil
    var rowSpacing: CGFloat = 12
    var keyboardActive = true
    var loadOlder: (() -> Void)? = nil
    var scrollToID: Row.ID? = nil
    var didScrollToID: (Row.ID) -> Void = { _ in }
    var confirmedSendReturn: ChatConfirmedSendReturn? = nil
    var currentNavigationGeneration: UInt64? = nil
    var trackedVisibilityRowID: Row.ID? = nil
    var onTrackedRowVisibilityChanged: ((Bool) -> Void)? = nil
    var onViewportHostReady: ((NSView?) -> Void)? = nil
    var reducedMotionOverride: Bool? = nil
    var estimatedHeight: ((Row, CGFloat) -> CGFloat)? = nil
    var onPrewarm: ((Row) -> Void)? = nil
    var onUserScrollStart: (() -> Void)? = nil
    var onActiveRowsChanged: ((_ visible: [(id: Row.ID, minY: CGFloat)], _ viewportHeight: CGFloat) -> Void)? = nil
    let onLayoutMetric: ((_ frameMs: Double, _ rowCount: Int, _ cachedHeights: Int) -> Void)?
    let metricClock: (() -> CFTimeInterval)?
    let onLayoutPass: (() -> Void)?
    let rowContent: (_ row: Row, _ hold: @escaping () -> Void) -> RowContent

    @State private var controls = ChatTranscriptControls()
    @Environment(\.kiteMotion) private var kiteMotion
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    init(
        scope: ChatTranscriptScope,
        rows: [Row],
        contentInset: CGFloat = 16,
        leadingInset: CGFloat? = nil,
        trailingInset: CGFloat? = nil,
        maxContentWidth: CGFloat? = nil,
        rowSpacing: CGFloat = 12,
        keyboardActive: Bool = true,
        loadOlder: (() -> Void)? = nil,
        scrollToID: Row.ID? = nil,
        didScrollToID: @escaping (Row.ID) -> Void = { _ in },
        confirmedSendReturn: ChatConfirmedSendReturn? = nil,
        currentNavigationGeneration: UInt64? = nil,
        trackedVisibilityRowID: Row.ID? = nil,
        onTrackedRowVisibilityChanged: ((Bool) -> Void)? = nil,
        onViewportHostReady: ((NSView?) -> Void)? = nil,
        reducedMotionOverride: Bool? = nil,
        estimatedHeight: ((Row, CGFloat) -> CGFloat)? = nil,
        onPrewarm: ((Row) -> Void)? = nil,
        onUserScrollStart: (() -> Void)? = nil,
        onActiveRowsChanged: ((_ visible: [(id: Row.ID, minY: CGFloat)], _ viewportHeight: CGFloat) -> Void)? = nil,
        onLayoutMetric: ((_ frameMs: Double, _ rowCount: Int, _ cachedHeights: Int) -> Void)? = nil,
        metricClock: (() -> CFTimeInterval)? = nil,
        onLayoutPass: (() -> Void)? = nil,
        @ViewBuilder rowContent: @escaping (_ row: Row, _ hold: @escaping () -> Void) -> RowContent
    ) {
        self.scope = scope
        self.rows = rows
        self.contentInset = contentInset
        self.leadingInset = leadingInset
        self.trailingInset = trailingInset
        self.maxContentWidth = maxContentWidth
        self.rowSpacing = rowSpacing
        self.keyboardActive = keyboardActive
        self.loadOlder = loadOlder
        self.scrollToID = scrollToID
        self.didScrollToID = didScrollToID
        self.confirmedSendReturn = confirmedSendReturn
        self.currentNavigationGeneration = currentNavigationGeneration
        self.trackedVisibilityRowID = trackedVisibilityRowID
        self.onTrackedRowVisibilityChanged = onTrackedRowVisibilityChanged
        self.onViewportHostReady = onViewportHostReady
        self.reducedMotionOverride = reducedMotionOverride
        self.estimatedHeight = estimatedHeight
        self.onPrewarm = onPrewarm
        self.onUserScrollStart = onUserScrollStart
        self.onActiveRowsChanged = onActiveRowsChanged
        self.onLayoutMetric = onLayoutMetric
        self.metricClock = metricClock
        self.onLayoutPass = onLayoutPass
        self.rowContent = rowContent
    }

    private var effectiveLeadingInset: CGFloat { leadingInset ?? contentInset }
    private var effectiveTrailingInset: CGFloat { trailingInset ?? contentInset }
    private var effectiveReducedMotion: Bool {
        reducedMotionOverride ?? (kiteMotion.reduceMotion || systemReduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    var body: some View {
        ChatTranscriptTableRepresentable(
            scope: scope,
            rows: rows,
            contentInset: contentInset,
            leadingInset: effectiveLeadingInset,
            trailingInset: effectiveTrailingInset,
            maxContentWidth: maxContentWidth,
            rowSpacing: rowSpacing,
            keyboardActive: keyboardActive,
            loadOlder: loadOlder,
            scrollToID: scrollToID,
            didScrollToID: didScrollToID,
            confirmedSendReturn: confirmedSendReturn,
            currentNavigationGeneration: currentNavigationGeneration,
            trackedVisibilityRowID: trackedVisibilityRowID,
            onTrackedRowVisibilityChanged: onTrackedRowVisibilityChanged,
            onViewportHostReady: onViewportHostReady,
            reducedMotion: effectiveReducedMotion,
            estimatedHeight: estimatedHeight,
            onPrewarm: onPrewarm,
            onUserScrollStart: onUserScrollStart,
            onActiveRowsChanged: onActiveRowsChanged,
            onLayoutMetric: onLayoutMetric,
            metricClock: metricClock,
            onLayoutPass: onLayoutPass,
            controls: controls,
            rowContent: rowContent
        )
        .overlay(alignment: .bottom) {
            ChatLatestButton(controls: controls)
                .padding(.leading, effectiveLeadingInset)
                .padding(.trailing, effectiveTrailingInset)
                .disabled(!keyboardActive)
        }
    }
}

@MainActor @Observable
private final class ChatTranscriptControls {
    private(set) var showJump = false
    @ObservationIgnored var jumpAction: (() -> Void)?
    @ObservationIgnored private var scheduled = false
    @ObservationIgnored private var pendingShowJump = false

    func updateShowJump(_ next: Bool) {
        pendingShowJump = next
        guard showJump != next, !scheduled else { return }
        scheduled = true
        Task { @MainActor in
            scheduled = false
            if showJump != pendingShowJump {
                showJump = pendingShowJump
            }
        }
    }
}

private struct ChatLatestButton: View {
    let controls: ChatTranscriptControls
    @State private var hovering = false

    var body: some View {
        if controls.showJump {
            Button {
                controls.jumpAction?()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(KitePalette.link)
                    Text(tr("latest"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KitePalette.text)
                }
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(hovering ? KitePalette.surfaceHover : KitePalette.surface, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(hovering ? KitePalette.outline : KitePalette.line, lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.32), radius: 10, x: 0, y: 4)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .onHover { hovering = $0 }
            .help(tr("latest")).accessibilityLabel(tr("latest"))
            .accessibilityIdentifier("chat-latest")
            .padding(.bottom, 12)
        }
    }
}

private struct ChatTranscriptCellBody<Content: View>: View {
    let rowID: AnyHashable
    let width: CGFloat
    let colorScheme: ColorScheme
    let openURL: OpenURLAction
    let openChatReadingPage: @MainActor (ChatReadingPage) -> Void
    let content: Content

    var body: some View {
        content
            .frame(width: width > 0 ? width : nil, alignment: .topLeading)
            .frame(maxWidth: width > 0 ? nil : .infinity, alignment: .topLeading)
            .id(rowID)
            .tint(KitePalette.link)
            .environment(\.chatContentWidth, width)
            .environment(\.colorScheme, colorScheme)
            .environment(\.openURL, openURL)
            .environment(\.openChatReadingPage, openChatReadingPage)
    }
}

private final class TranscriptTableView: NSTableView {
    override var acceptsFirstResponder: Bool { false }
    var onLayoutDidRun: (() -> Void)?
    var onDrawDidRun: (() -> Void)?

    override func layout() {
        super.layout()
        onLayoutDidRun?()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        onDrawDidRun?()
    }
}

private final class TranscriptVerticalScroller: NSScroller {
    var onIntentionalUpwardInput: (() -> Void)?
    var onDiscreteScrollWillMove: ((ChatScrollDirection) -> Void)?
    var onDiscreteScrollDidMove: ((ChatScrollDirection) -> Void)?
    var onScrollbarDragWillStart: (() -> Void)?
    var onScrollbarDragDidEnd: (() -> Void)?
    private var isTrackingThumb = false
    private var lastTrackedFloatValue: Float = 0

    override func mouseDown(with event: NSEvent) {
        let part = testPart(event.locationInWindow)
        let localPoint = convert(event.locationInWindow, from: nil)
        switch part {
        case .decrementPage, .decrementLine:
            onIntentionalUpwardInput?()
            onDiscreteScrollWillMove?(.towardEarlier)
            super.mouseDown(with: event)
            onDiscreteScrollDidMove?(.towardEarlier)
        case .incrementPage, .incrementLine:
            onDiscreteScrollWillMove?(.towardLatest)
            super.mouseDown(with: event)
            onDiscreteScrollDidMove?(.towardLatest)
        case .knobSlot:
            // Clicking the track above the thumb pages/jumps toward earlier content:
            // detach BEFORE AppKit moves the clip view (§5.8 zero-threshold upward detach).
            let knobRect = rect(for: .knob)
            let isAboveKnob = !knobRect.isEmpty && (isFlipped ? localPoint.y < knobRect.minY : localPoint.y > knobRect.maxY)
            onScrollbarDragWillStart?()
            if isAboveKnob {
                onIntentionalUpwardInput?()
            }
            isTrackingThumb = true
            lastTrackedFloatValue = floatValue
            defer {
                isTrackingThumb = false
                onScrollbarDragDidEnd?()
            }
            super.mouseDown(with: event)
        case .knob:
            onScrollbarDragWillStart?()
            isTrackingThumb = true
            lastTrackedFloatValue = floatValue
            defer {
                isTrackingThumb = false
                onScrollbarDragDidEnd?()
            }
            super.mouseDown(with: event)
        default:
            super.mouseDown(with: event)
        }
    }

    override func sendAction(_ action: Selector?, to target: Any?) -> Bool {
        if isTrackingThumb {
            let current = floatValue
            if current < lastTrackedFloatValue {
                // Zero-threshold upward thumb drag / jump-to-spot delta: detach BEFORE NSScrollView moves clipView.
                onIntentionalUpwardInput?()
            }
            lastTrackedFloatValue = current
        }
        return super.sendAction(action, to: target)
    }
}

private final class TranscriptScrollView: NSScrollView {
    override class var isCompatibleWithResponsiveScrolling: Bool { false }
    var onLayoutWillRun: (() -> Void)?
    var onLayoutDidRun: (() -> Void)?
    var onIntentionalUpwardInput: (() -> Void)?
    var onDiscreteScrollWillMove: ((ChatScrollDirection) -> Void)?
    var onDiscreteScrollDidMove: ((ChatScrollDirection) -> Void)?
    var isBottomRubberBandOverscrolled: (() -> Bool)?

    override func wantsForwardedScrollEvents(for axis: NSEvent.GestureAxis) -> Bool {
        axis == .vertical
    }

    override func scrollWheel(with event: NSEvent) {
        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY
        let dx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.deltaX
        // Spec §5.8: zero threshold for intentional upward input (even 0.1 unit inside D <= 24).
        let isVerticalDominant = abs(dy) > 0 && abs(dy) >= abs(dx)
        let isDiscrete = event.phase.isEmpty && event.momentumPhase.isEmpty

        if isVerticalDominant && dy > 0 {
            let rubberBandRebound = !event.momentumPhase.isEmpty && (isBottomRubberBandOverscrolled?() == true)
            if !rubberBandRebound {
                onIntentionalUpwardInput?()
            }
        }
        if isDiscrete && isVerticalDominant {
            let dir: ChatScrollDirection = dy > 0 ? .towardEarlier : .towardLatest
            onDiscreteScrollWillMove?(dir)
            super.scrollWheel(with: event)
            onDiscreteScrollDidMove?(dir)
            return
        }
        super.scrollWheel(with: event)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 116, 126, 115: // PageUp, Up Arrow, Home
            onIntentionalUpwardInput?()
            onDiscreteScrollWillMove?(.towardEarlier)
            super.keyDown(with: event)
            onDiscreteScrollDidMove?(.towardEarlier)
        case 121, 125, 119: // PageDown, Down Arrow, End
            onDiscreteScrollWillMove?(.towardLatest)
            super.keyDown(with: event)
            onDiscreteScrollDidMove?(.towardLatest)
        default:
            super.keyDown(with: event)
        }
    }

    override func layout() {
        if let table = documentView as? NSTableView,
           let column = table.tableColumns.first,
           contentSize.width > 0,
           abs(column.width - contentSize.width) > 0.5 {
            column.width = contentSize.width
        }
        onLayoutWillRun?()
        super.layout()
        onLayoutDidRun?()
    }
}

private final class TranscriptHostingController<Content: View>: NSHostingController<Content> {
    var onViewDidLayout: (() -> Void)?

    override func viewDidLayout() {
        super.viewDidLayout()
        onViewDidLayout?()
    }
}

private final class TranscriptCellView<Row: Equatable, Content: View>: NSTableCellView {
    let hostingController: TranscriptHostingController<Content>
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    var leadingInset: CGFloat = 16
    var trailingInset: CGFloat = 16
    var maxContentWidth: CGFloat? = nil
    var rowID: AnyHashable?
    var renderedRow: Row?
    var renderedWidth: CGFloat = 0
    var renderedColorScheme: ColorScheme?
    private(set) var isLayingOutHostedView = false

    override var isFlipped: Bool { true }

    init(rootView: Content) {
        hostingController = TranscriptHostingController(rootView: rootView)
        hostingController.sizingOptions = []
        super.init(frame: .zero)
        addSubview(hostingController.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let horizontal = ChatTranscriptHorizontalLayout.metrics(
            viewportWidth: bounds.width,
            leadingInset: leadingInset,
            trailingInset: trailingInset,
            maxContentWidth: maxContentWidth
        )
        let target = NSRect(
            x: horizontal.originX,
            y: topInset,
            width: horizontal.contentWidth,
            height: max(1, bounds.height - topInset - bottomInset)
        )
        if hostingController.view.frame != target {
            isLayingOutHostedView = true
            defer { isLayingOutHostedView = false }
            hostingController.view.frame = target
        }
    }

    func measureContentHeight(forWidth width: CGFloat) -> CGFloat {
        let measured = hostingController.sizeThatFits(
            in: CGSize(width: max(1, width), height: .greatestFiniteMagnitude)
        ).height
        return max(1, measured.isFinite ? ceil(measured) : ChatTranscriptLayoutConstants.estimatedRowHeight)
    }
}

private enum ChatTranscriptLayoutConstants {
    static let rowCellID = NSUserInterfaceItemIdentifier("ChatTranscriptRowCell")
    static let footerCellID = NSUserInterfaceItemIdentifier("ChatTranscriptFooterCell")
    static let estimatedRowHeight: CGFloat = 28
    static let maxAdaptiveRowHeight: CGFloat = 240
    static let idlePremeasureInitialDelayMs = 250
    static let idlePremeasureBatchDelayMs = 50
    static let idlePremeasureMaxRowsPerBatch = 4
    static let idlePremeasureLookaheadPrewarmCount = 4
    static let idlePremeasureBudgetMs: Double = 4.0
    static let idlePremeasureMaxAboveDistance = 48
    static let idlePremeasureMaxBelowDistance = 24
}

private struct ChatTranscriptTableRepresentable<Row: Identifiable & Equatable, RowContent: View>: NSViewRepresentable {
    let scope: ChatTranscriptScope
    let rows: [Row]
    let contentInset: CGFloat
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let maxContentWidth: CGFloat?
    let rowSpacing: CGFloat
    let keyboardActive: Bool
    let loadOlder: (() -> Void)?
    let scrollToID: Row.ID?
    let didScrollToID: (Row.ID) -> Void
    let confirmedSendReturn: ChatConfirmedSendReturn?
    let currentNavigationGeneration: UInt64?
    let trackedVisibilityRowID: Row.ID?
    let onTrackedRowVisibilityChanged: ((Bool) -> Void)?
    let onViewportHostReady: ((NSView?) -> Void)?
    let reducedMotion: Bool
    let estimatedHeight: ((Row, CGFloat) -> CGFloat)?
    let onPrewarm: ((Row) -> Void)?
    let onUserScrollStart: (() -> Void)?
    let onActiveRowsChanged: ((_ visible: [(id: Row.ID, minY: CGFloat)], _ viewportHeight: CGFloat) -> Void)?
    let onLayoutMetric: ((_ frameMs: Double, _ rowCount: Int, _ cachedHeights: Int) -> Void)?
    let metricClock: (() -> CFTimeInterval)?
    let onLayoutPass: (() -> Void)?
    let controls: ChatTranscriptControls
    let rowContent: (_ row: Row, _ hold: @escaping () -> Void) -> RowContent

    func makeCoordinator() -> Coordinator {
        Coordinator(controls: controls, rowContent: rowContent, didScrollToID: didScrollToID)
    }

    static func dismantleNSView(_ scrollView: TranscriptScrollView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    func makeNSView(context: Context) -> TranscriptScrollView {
        let scrollView = TranscriptScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.verticalScroller = TranscriptVerticalScroller()
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerKnobStyle = .light
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none

        let tableView = TranscriptTableView()
        tableView.headerView = nil
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.focusRingType = .none
        tableView.intercellSpacing = .zero
        tableView.usesAutomaticRowHeights = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ChatTranscriptColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)

        let coordinator = context.coordinator
        tableView.dataSource = coordinator
        tableView.delegate = coordinator
        scrollView.documentView = tableView

        coordinator.loadOlder = loadOlder
        coordinator.attach(scrollView: scrollView, tableView: tableView)
        coordinator.apply(
            scope: scope,
            rows: rows,
            contentInset: contentInset,
            leadingInset: leadingInset,
            trailingInset: trailingInset,
            maxContentWidth: maxContentWidth,
            rowSpacing: rowSpacing,
            keyboardActive: keyboardActive,
            scrollToID: scrollToID,
            didScrollToID: didScrollToID,
            confirmedSendReturn: confirmedSendReturn,
            currentNavigationGeneration: currentNavigationGeneration,
            trackedVisibilityRowID: trackedVisibilityRowID,
            onTrackedRowVisibilityChanged: onTrackedRowVisibilityChanged,
            onViewportHostReady: onViewportHostReady,
            reducedMotion: reducedMotion,
            estimatedHeight: estimatedHeight,
            onPrewarm: onPrewarm,
            onUserScrollStart: onUserScrollStart,
            onActiveRowsChanged: onActiveRowsChanged,
            onLayoutMetric: onLayoutMetric,
            metricClock: metricClock,
            onLayoutPass: onLayoutPass,
            rowContent: rowContent,
            colorScheme: context.environment.colorScheme,
            openURL: context.environment.openURL,
            openChatReadingPage: context.environment.openChatReadingPage
        )
        return scrollView
    }

    func updateNSView(_ scrollView: TranscriptScrollView, context: Context) {
        context.coordinator.loadOlder = loadOlder
        context.coordinator.apply(
            scope: scope,
            rows: rows,
            contentInset: contentInset,
            leadingInset: leadingInset,
            trailingInset: trailingInset,
            maxContentWidth: maxContentWidth,
            rowSpacing: rowSpacing,
            keyboardActive: keyboardActive,
            scrollToID: scrollToID,
            didScrollToID: didScrollToID,
            confirmedSendReturn: confirmedSendReturn,
            currentNavigationGeneration: currentNavigationGeneration,
            trackedVisibilityRowID: trackedVisibilityRowID,
            onTrackedRowVisibilityChanged: onTrackedRowVisibilityChanged,
            onViewportHostReady: onViewportHostReady,
            reducedMotion: reducedMotion,
            estimatedHeight: estimatedHeight,
            onPrewarm: onPrewarm,
            onUserScrollStart: onUserScrollStart,
            onActiveRowsChanged: onActiveRowsChanged,
            onLayoutMetric: onLayoutMetric,
            metricClock: metricClock,
            onLayoutPass: onLayoutPass,
            rowContent: rowContent,
            colorScheme: context.environment.colorScheme,
            openURL: context.environment.openURL,
            openChatReadingPage: context.environment.openChatReadingPage
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private typealias Cell = TranscriptCellView<Row, ChatTranscriptCellBody<RowContent>>

        private let controls: ChatTranscriptControls
        private var rowContent: (_ row: Row, _ hold: @escaping () -> Void) -> RowContent
        var loadOlder: (() -> Void)?
        private var requestedOlder = false
        private var didScrollToID: (Row.ID) -> Void
        private var currentNavigationGeneration: UInt64?
        private var lastHandledConfirmedSendID: UInt64?
        private var trackedVisibilityRowID: Row.ID?
        private var lastReportedTrackedVisibility: Bool?
        private var onTrackedRowVisibilityChanged: ((Bool) -> Void)?
        private var onViewportHostReady: ((NSView?) -> Void)?
        private var isReducedMotion = false
        private var estimatedHeight: ((Row, CGFloat) -> CGFloat)?
        private var onPrewarm: ((Row) -> Void)?
        private var onUserScrollStart: (() -> Void)?
        private var onActiveRowsChanged: ((_ visible: [(id: Row.ID, minY: CGFloat)], _ viewportHeight: CGFloat) -> Void)?
        private var onLayoutMetric: ((_ frameMs: Double, _ rowCount: Int, _ cachedHeights: Int) -> Void)?
        private var metricClock: () -> CFTimeInterval = { CACurrentMediaTime() }
        private var onLayoutPass: (() -> Void)?
        private var colorScheme: ColorScheme = .dark
        private var openURL: OpenURLAction = OpenURLAction { _ in .systemAction }
        private var openChatReadingPage: @MainActor (ChatReadingPage) -> Void = { _ in }
        private var keyboardActive = true

        private weak var scrollView: TranscriptScrollView?
        private weak var tableView: TranscriptTableView?

        private let tracker = ChatTailTracker()
        private enum ScrollAnimationMode: Equatable {
            case none
            case smoothFollow
            case explicitReturn(startOffset: CGFloat, startedAt: CFTimeInterval)
        }
        private var animationMode: ScrollAnimationMode = .none
        private var animationDisplayLink: CADisplayLink?
        private var animationDisplayLinkWatchdog: Task<Void, Never>?
        private var animationFallbackTimer: Timer?
        private var lastAnimationTimestamp: CFTimeInterval?
        private var discreteQuietTask: Task<Void, Never>?
        private var scope: ChatTranscriptScope?
        private var rows: [Row] = []
        private var contentInset: CGFloat = 16
        private var leadingInset: CGFloat = 16
        private var trailingInset: CGFloat = 16
        private var maxContentWidth: CGFloat? = nil
        private var rowSpacing: CGFloat = 12
        private var heightCache: [Row.ID: CGFloat] = [:]
        private var estimatedHeightCache: [Row.ID: CGFloat] = [:]
        private var estimatedWidth: CGFloat = 0
        private var prewarmedIDs: Set<Row.ID> = []
        private var premeasureCell: Cell?
        private var idlePremeasureTask: Task<Void, Never>?
        private var defaultRowHeight: CGFloat = ChatTranscriptLayoutConstants.estimatedRowHeight
        private var measuredWidth: CGFloat = 0
        private var measuredViewportHeight: CGFloat = 0
        private var pendingRealizedHeightRows = IndexSet()
        private var pendingLayoutHeightRows = IndexSet()
        private var asyncFlushScheduled = false

        private var hasPendingHeightRows: Bool {
            !pendingRealizedHeightRows.isEmpty || !pendingLayoutHeightRows.isEmpty
        }

        private func clearPendingHeightRows() {
            pendingRealizedHeightRows.removeAll()
            pendingLayoutHeightRows.removeAll()
        }

        private func takePendingHeightRows() -> IndexSet {
            let batch = pendingRealizedHeightRows.union(pendingLayoutHeightRows)
            clearPendingHeightRows()
            return batch
        }

        private var adjustingClip = false
        private var suppressingMidMutationLayoutPass = false
        private var isUpdatingCell = false
        private var isFlushingHeights = false
        private var needsInitialBottomAlignment = true
        private var needsInitialActiveRowsEmit = true
        private var lastHandledScrollToID: Row.ID?
        private var pendingScrollToID: Row.ID?

        init(
            controls: ChatTranscriptControls,
            rowContent: @escaping (_ row: Row, _ hold: @escaping () -> Void) -> RowContent,
            didScrollToID: @escaping (Row.ID) -> Void
        ) {
            self.controls = controls
            self.rowContent = rowContent
            self.didScrollToID = didScrollToID
        }

        deinit {
            idlePremeasureTask?.cancel()
            discreteQuietTask?.cancel()
            animationDisplayLinkWatchdog?.cancel()
            animationDisplayLink?.invalidate()
            animationFallbackTimer?.invalidate()
            NotificationCenter.default.removeObserver(self)
        }

        func teardown() {
            cancelIdlePremeasure()
            cancelDiscreteQuietAndGesture()
            cancelAnimation()
            onViewportHostReady?(nil)
            tableView?.onLayoutDidRun = nil
            tableView?.onDrawDidRun = nil
            premeasureCell = nil
        }

        private var backingScale: CGFloat {
            max(1.0, scrollView?.window?.backingScaleFactor ?? 1.0)
        }

        private var arrivalTolerancePt: CGFloat {
            ChatTailSmoothMotion.arrivalTolerancePt(backingScale: backingScale)
        }

        private var isTailMeasured: Bool {
            guard let last = rows.last else { return true }
            return heightCache[last.id] != nil
        }

        /// Cancels only the pending 80 ms quiet timer without discarding active discrete gesture
        /// `reattachEligible` state (used when rescheduling the timer across consecutive discrete ticks).
        private func cancelDiscreteQuietTimerOnly() {
            discreteQuietTask?.cancel()
            discreteQuietTask = nil
        }

        /// Cancels both the 80 ms quiet timer and discrete gesture state (used on explicit return,
        /// live scroll start, scrollbar drag start, scope reset, or teardown).
        private func cancelDiscreteQuietAndGesture() {
            cancelDiscreteQuietTimerOnly()
            tracker.cancelDiscreteUserGesture()
        }

        private func scheduleDiscreteQuietEnd() {
            cancelDiscreteQuietTimerOnly()
            discreteQuietTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(ChatTailFollowConfig.discreteGestureIdleMs)))
                guard !Task.isCancelled, let self, let scrollView = self.scrollView else { return }
                self.discreteQuietTask = nil
                if self.hasPendingHeightRows {
                    self.flushPendingHeights()
                }
                let needsCatchUp = self.tracker.endDiscreteUserScroll(
                    offset: scrollView.contentView.bounds.minY,
                    contentHeight: self.contentTotalHeight,
                    viewportHeight: scrollView.contentView.bounds.height,
                    tailMeasured: self.isTailMeasured
                )
                if needsCatchUp {
                    self.advanceFollowTowardTarget()
                } else {
                    self.refreshJumpControl()
                }
                self.emitActiveRowsSnapshot()
                self.updateTrackedRowVisibility()
                self.scheduleIdlePremeasure(initial: true)
            }
        }

        private func cancelAnimation() {
            animationDisplayLinkWatchdog?.cancel()
            animationDisplayLinkWatchdog = nil
            animationDisplayLink?.invalidate()
            animationDisplayLink = nil
            animationFallbackTimer?.invalidate()
            animationFallbackTimer = nil
            lastAnimationTimestamp = nil
            animationMode = .none
        }

        private func startAnimationDriverIfNeeded() {
            guard animationMode != .none,
                  animationDisplayLink == nil,
                  animationFallbackTimer == nil else { return }
            lastAnimationTimestamp = nil
            if let scrollView,
               let window = scrollView.window,
               window.screen != nil,
               window.occlusionState.contains(.visible) {
                let link = scrollView.displayLink(target: self, selector: #selector(handleAnimationDisplayLink(_:)))
                link.add(to: .main, forMode: .common)
                animationDisplayLink = link
                animationDisplayLinkWatchdog?.cancel()
                animationDisplayLinkWatchdog = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(40))
                    guard !Task.isCancelled, let self,
                          self.animationDisplayLink != nil,
                          self.lastAnimationTimestamp == nil else { return }
                    self.animationDisplayLink?.invalidate()
                    self.animationDisplayLink = nil
                    self.animationDisplayLinkWatchdog = nil
                    self.startAnimationFallbackTimer()
                }
            } else {
                startAnimationFallbackTimer()
            }
        }

        private func startAnimationFallbackTimer() {
            guard animationMode != .none, animationFallbackTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleAnimationFallbackTick()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            animationFallbackTimer = timer
        }

        @objc private func handleAnimationDisplayLink(_ link: CADisplayLink) {
            animationDisplayLinkWatchdog?.cancel()
            animationDisplayLinkWatchdog = nil
            let now = link.timestamp
            if let last = lastAnimationTimestamp, now <= last { return }
            let periodMs = max(1.0, (link.targetTimestamp - link.timestamp) * 1_000.0)
            let elapsedMs = lastAnimationTimestamp.map { max(0.0, (now - $0) * 1_000.0) } ?? periodMs
            lastAnimationTimestamp = now
            stepAnimationFrame(now: now, elapsedMs: elapsedMs)
        }

        private func handleAnimationFallbackTick() {
            let now = CACurrentMediaTime()
            let periodMs = 1_000.0 / 60.0
            let elapsedMs = lastAnimationTimestamp.map { max(0.0, (now - $0) * 1_000.0) } ?? periodMs
            lastAnimationTimestamp = now
            stepAnimationFrame(now: now, elapsedMs: elapsedMs)
        }

        private func stepAnimationFrame(now: CFTimeInterval, elapsedMs: Double) {
            guard tracker.following, !tracker.isUserInteracting,
                  let scrollView, let tableView, !rows.isEmpty else {
                cancelAnimation()
                return
            }
            let clip = scrollView.contentView
            guard clip.bounds.height > 0, currentContentWidth > 0 else {
                cancelAnimation()
                return
            }
            if hasPendingHeightRows {
                let batch = takePendingHeightRows().filteredIndexSet { $0 < rows.count }
                if !batch.isEmpty {
                    let aboveAnchor = hasRowStrictlyAboveViewport(in: batch) ? captureReadingAnchor() : nil
                    withAtomicAnchorTransaction {
                        tableView.noteHeightOfRows(withIndexesChanged: batch)
                        tableView.tile()
                        if let aboveAnchor { restoreAnchor(aboveAnchor) }
                    }
                }
            }

            let targetBottom = max(0, contentTotalHeight - clip.bounds.height)
            let currentY = clip.bounds.minY

            switch animationMode {
            case .none:
                cancelAnimation()
            case .smoothFollow:
                let (nextY, arrived) = ChatTailSmoothMotion.smoothFollowStep(
                    presentedOffset: currentY,
                    targetBottom: targetBottom,
                    elapsedMs: elapsedMs,
                    backingScale: backingScale,
                    reducedMotion: isReducedMotion
                )
                applyProgrammaticClipY(nextY)
                syncTrackerGeometry()
                if arrived {
                    cancelAnimation()
                    emitInitialActiveRowsIfNeeded()
                    emitActiveRowsSnapshot()
                    scheduleIdlePremeasure(initial: true)
                }
                self.onLayoutPass?()
            case .explicitReturn(let startOffset, let startedAt):
                if isReducedMotion {
                    cancelAnimation()
                    settleToLatest()
                    return
                }
                let totalElapsedMs = max(0.0, (now - startedAt) * 1_000.0)
                let (nextY, finished) = ChatTailSmoothMotion.explicitReturnOffset(
                    startOffset: startOffset,
                    targetBottom: targetBottom,
                    elapsedMs: totalElapsedMs
                )
                applyProgrammaticClipY(nextY)
                syncTrackerGeometry()
                if finished {
                    let updatedTarget = max(0, contentTotalHeight - clip.bounds.height)
                    if updatedTarget - clip.bounds.minY > arrivalTolerancePt {
                        animationMode = .smoothFollow
                    } else {
                        cancelAnimation()
                        emitActiveRowsSnapshot()
                        scheduleIdlePremeasure(initial: true)
                    }
                }
                self.onLayoutPass?()
            }
        }

        private func applyProgrammaticClipY(_ targetY: CGFloat) {
            guard let scrollView, let tableView else { return }
            let clip = scrollView.contentView
            let constrained = clip.constrainBoundsRect(
                NSRect(origin: NSPoint(x: clip.bounds.minX, y: targetY), size: clip.bounds.size)
            )
            if abs(constrained.origin.y - clip.bounds.minY) > 0.01 {
                withImmediateLayout {
                    clip.scroll(to: constrained.origin)
                    scrollView.reflectScrolledClipView(clip)
                    tableView.layoutSubtreeIfNeeded()
                }
            }
        }

        /// Starts or continues §5.8 smooth attached auto-follow (or pins immediately under Reduced Motion / initial open).
        private func advanceFollowTowardTarget() {
            guard tracker.following, !tracker.isUserInteracting,
                  let scrollView, !rows.isEmpty else { return }
            let clip = scrollView.contentView
            guard clip.bounds.height > 0, currentContentWidth > 0 else { return }
            if isReducedMotion || needsInitialBottomAlignment {
                cancelAnimation()
                settleToLatest()
                return
            }
            let targetBottom = max(0, contentTotalHeight - clip.bounds.height)
            let currentY = clip.bounds.minY
            if currentY > targetBottom + 0.01 {
                // Content shrank while attached: clamp cleanly to new bottom without bounce.
                cancelAnimation()
                applyProgrammaticClipY(targetBottom)
                syncTrackerGeometry()
                return
            }
            if targetBottom - currentY <= arrivalTolerancePt {
                if targetBottom - currentY > 0.01 {
                    applyProgrammaticClipY(targetBottom)
                    syncTrackerGeometry()
                }
                cancelAnimation()
                emitInitialActiveRowsIfNeeded()
                return
            }
            // Already smoothing or explicitly returning: update target seamlessly without restarting easing.
            if animationMode == .none {
                animationMode = .smoothFollow
            }
            startAnimationDriverIfNeeded()
        }

        private func updateTrackedRowVisibility() {
            guard let onTrackedRowVisibilityChanged else { return }
            guard let targetID = trackedVisibilityRowID,
                  let idx = rowIndex(for: targetID),
                  let scrollView, let tableView else {
                if lastReportedTrackedVisibility != true {
                    lastReportedTrackedVisibility = true
                    onTrackedRowVisibilityChanged(true)
                }
                return
            }
            let clip = scrollView.contentView.bounds
            guard clip.height > 0 else { return }
            let rect = tableView.rect(ofRow: idx)
            let visible = rect.maxY > clip.minY && rect.minY < clip.maxY
            if lastReportedTrackedVisibility != visible {
                lastReportedTrackedVisibility = visible
                onTrackedRowVisibilityChanged(visible)
            }
        }

        private func syncLayoutPassHooks() {
            guard let tableView else { return }
            if self.onLayoutPass != nil {
                tableView.onLayoutDidRun = { [weak self] in
                    guard let self, !self.suppressingMidMutationLayoutPass else { return }
                    self.onLayoutPass?()
                }
                tableView.onDrawDidRun = { [weak self] in
                    self?.onLayoutPass?()
                }
            } else {
                tableView.onLayoutDidRun = nil
                tableView.onDrawDidRun = nil
            }
        }

        private func cancelIdlePremeasure() {
            idlePremeasureTask?.cancel()
            idlePremeasureTask = nil
        }

        private func emitLayoutMetric(frameMs: Double) {
            guard let callback = onLayoutMetric else { return }
            let rowCount = rows.count
            let cachedHeights = heightCache.count
            Task { @MainActor in
                callback(frameMs, rowCount, cachedHeights)
            }
        }

        private func unmeasuredHeight(forRow row: Int) -> CGFloat {
            let item = rows[row]
            if let cached = estimatedHeightCache[item.id] {
                return cached
            }
            guard let estimator = estimatedHeight else {
                return defaultRowHeight
            }
            let width = currentContentWidth > 0 ? currentContentWidth : measuredWidth
            if estimatedHeightCache.isEmpty {
                estimatedWidth = width
            }
            let raw = estimator(item, width)
            let clamped = raw.isFinite ? max(1, ceil(raw)) : defaultRowHeight
            estimatedHeightCache[item.id] = clamped
            return clamped
        }

        private func currentKnownHeight(forRow row: Int) -> CGFloat {
            let id = rows[row].id
            if let measured = heightCache[id] {
                return measured
            }
            return unmeasuredHeight(forRow: row)
        }

        private var footerHeight: CGFloat { 28 + contentInset }

        private var currentContentWidth: CGFloat {
            guard let scrollView else { return 0 }
            let width = scrollView.contentSize.width > 0 ? scrollView.contentSize.width : (tableView?.bounds.width ?? 0)
            guard width > 0 else { return 0 }
            return ChatTranscriptHorizontalLayout.metrics(
                viewportWidth: width,
                leadingInset: leadingInset,
                trailingInset: trailingInset,
                maxContentWidth: maxContentWidth
            ).contentWidth
        }

        private var contentTotalHeight: CGFloat {
            guard let tableView, !rows.isEmpty else { return 0 }
            let footerRow = rows.count
            guard footerRow < tableView.numberOfRows else { return tableView.bounds.height }
            return tableView.rect(ofRow: footerRow).maxY
        }

        private func topInset(forRow row: Int) -> CGFloat {
            row == 0 ? contentInset : 0
        }

        private func bottomInset(forRow row: Int) -> CGFloat {
            row < rows.count - 1 ? rowSpacing : 0
        }

        private func rowIndex(for id: Row.ID) -> Int? {
            rows.firstIndex { $0.id == id }
        }

        private func makeCellBody(for row: Row, width: CGFloat) -> ChatTranscriptCellBody<RowContent> {
            ChatTranscriptCellBody(
                rowID: AnyHashable(row.id),
                width: width,
                colorScheme: colorScheme,
                openURL: openURL,
                // Reused hosting controllers keep the action pointed at the current workspace.
                openChatReadingPage: { [weak self] page in
                    guard let self, keyboardActive else { return }
                    openChatReadingPage(page)
                },
                content: rowContent(row) { [weak self] in self?.hold() }
            )
        }

        func attach(scrollView: TranscriptScrollView, tableView: TranscriptTableView) {
            self.scrollView = scrollView
            self.tableView = tableView

            scrollView.contentView.postsBoundsChangedNotifications = true
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(boundsDidChange(_:)), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
            center.addObserver(self, selector: #selector(willStartLiveScroll(_:)), name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
            center.addObserver(self, selector: #selector(didLiveScroll(_:)), name: NSScrollView.didLiveScrollNotification, object: scrollView)
            center.addObserver(self, selector: #selector(didEndLiveScroll(_:)), name: NSScrollView.didEndLiveScrollNotification, object: scrollView)

            scrollView.onLayoutWillRun = { [weak self] in self?.handleLayoutWillRun() }
            scrollView.onLayoutDidRun = { [weak self] in self?.handleLayoutDidRun() }
            scrollView.isBottomRubberBandOverscrolled = { [weak self] in
                guard let self, let scrollView = self.scrollView else { return false }
                let maxY = max(0, self.contentTotalHeight - scrollView.contentView.bounds.height)
                return scrollView.contentView.bounds.minY > maxY + 0.5
            }
            scrollView.onIntentionalUpwardInput = { [weak self] in
                guard let self else { return }
                self.cancelAnimation()
                self.cancelIdlePremeasure()
                if self.tracker.following {
                    self.tracker.noteIntentionalUpwardInput()
                    self.refreshJumpControl()
                }
                self.onUserScrollStart?()
            }
            scrollView.onDiscreteScrollWillMove = { [weak self] _ in
                guard let self else { return }
                self.cancelAnimation()
                self.cancelIdlePremeasure()
                self.cancelDiscreteQuietTimerOnly()
                self.onUserScrollStart?()
            }
            scrollView.onDiscreteScrollDidMove = { [weak self] direction in
                guard let self, let scrollView = self.scrollView else { return }
                self.tracker.recordDiscreteUserScroll(
                    direction: direction,
                    offset: scrollView.contentView.bounds.minY,
                    contentHeight: self.contentTotalHeight,
                    viewportHeight: scrollView.contentView.bounds.height,
                    tailMeasured: self.isTailMeasured
                )
                self.refreshJumpControl()
                self.emitActiveRowsSnapshot()
                self.updateTrackedRowVisibility()
                self.scheduleDiscreteQuietEnd()
            }
            if let scroller = scrollView.verticalScroller as? TranscriptVerticalScroller {
                scroller.onIntentionalUpwardInput = scrollView.onIntentionalUpwardInput
                scroller.onDiscreteScrollWillMove = scrollView.onDiscreteScrollWillMove
                scroller.onDiscreteScrollDidMove = scrollView.onDiscreteScrollDidMove
                scroller.onScrollbarDragWillStart = { [weak self] in
                    guard let self else { return }
                    self.cancelAnimation()
                    self.cancelIdlePremeasure()
                    self.cancelDiscreteQuietTimerOnly()
                    self.tracker.beginScrollbarDrag()
                    self.onUserScrollStart?()
                }
                scroller.onScrollbarDragDidEnd = { [weak self] in
                    guard let self, let scrollView = self.scrollView else { return }
                    if self.hasPendingHeightRows {
                        self.flushPendingHeights()
                    }
                    let needsCatchUp = self.tracker.endScrollbarDrag(
                        offset: scrollView.contentView.bounds.minY,
                        contentHeight: self.contentTotalHeight,
                        viewportHeight: scrollView.contentView.bounds.height,
                        tailMeasured: self.isTailMeasured
                    )
                    if needsCatchUp {
                        self.advanceFollowTowardTarget()
                    } else {
                        self.refreshJumpControl()
                    }
                    self.emitActiveRowsSnapshot()
                    self.updateTrackedRowVisibility()
                    self.scheduleIdlePremeasure(initial: true)
                }
            }
            controls.jumpAction = { [weak self] in self?.jumpToLatest() }
        }

        func apply(
            scope: ChatTranscriptScope,
            rows: [Row],
            contentInset: CGFloat,
            leadingInset: CGFloat,
            trailingInset: CGFloat,
            maxContentWidth: CGFloat?,
            rowSpacing: CGFloat,
            keyboardActive: Bool,
            scrollToID: Row.ID?,
            didScrollToID: @escaping (Row.ID) -> Void,
            confirmedSendReturn: ChatConfirmedSendReturn?,
            currentNavigationGeneration: UInt64?,
            trackedVisibilityRowID: Row.ID?,
            onTrackedRowVisibilityChanged: ((Bool) -> Void)?,
            onViewportHostReady: ((NSView?) -> Void)?,
            reducedMotion: Bool,
            estimatedHeight: ((Row, CGFloat) -> CGFloat)?,
            onPrewarm: ((Row) -> Void)?,
            onUserScrollStart: (() -> Void)?,
            onActiveRowsChanged: ((_ visible: [(id: Row.ID, minY: CGFloat)], _ viewportHeight: CGFloat) -> Void)?,
            onLayoutMetric: ((_ frameMs: Double, _ rowCount: Int, _ cachedHeights: Int) -> Void)?,
            metricClock: (() -> CFTimeInterval)?,
            onLayoutPass: (() -> Void)?,
            rowContent: @escaping (_ row: Row, _ hold: @escaping () -> Void) -> RowContent,
            colorScheme: ColorScheme,
            openURL: OpenURLAction,
            openChatReadingPage: @escaping @MainActor (ChatReadingPage) -> Void
        ) {
            let appearanceChanged = self.colorScheme != colorScheme
            let estimatorPresenceChanged = (self.estimatedHeight == nil) != (estimatedHeight == nil)
            let keyboardBecameActive = !self.keyboardActive && keyboardActive
            let reducedMotionEnabledNow = !self.isReducedMotion && reducedMotion
            self.rowContent = rowContent
            self.didScrollToID = didScrollToID
            self.currentNavigationGeneration = currentNavigationGeneration
            self.trackedVisibilityRowID = trackedVisibilityRowID
            self.onTrackedRowVisibilityChanged = onTrackedRowVisibilityChanged
            self.onViewportHostReady = onViewportHostReady
            self.isReducedMotion = reducedMotion
            self.estimatedHeight = estimatedHeight
            self.onPrewarm = onPrewarm
            self.onUserScrollStart = onUserScrollStart
            self.onActiveRowsChanged = onActiveRowsChanged
            self.onLayoutMetric = onLayoutMetric
            self.metricClock = metricClock ?? { CACurrentMediaTime() }
            self.onLayoutPass = onLayoutPass
            syncLayoutPassHooks()
            self.colorScheme = colorScheme
            self.openURL = openURL
            self.openChatReadingPage = openChatReadingPage
            tracker.setBackingScale(backingScale)
            if let scrollView {
                onViewportHostReady?(scrollView)
            }
            if self.keyboardActive && !keyboardActive {
                cancelIdlePremeasure()
                cancelAnimation()
                resignTranscriptResponder()
            }
            self.keyboardActive = keyboardActive

            // Spec §5.8 (F9): toggling Reduced Motion ON mid-animation pins immediately if Attached,
            // and leaves anchor completely untouched (0.0px) if Detached.
            if reducedMotionEnabledNow && animationMode != .none {
                cancelAnimation()
                if tracker.following && !tracker.isUserInteracting {
                    settleToLatest()
                }
            }

            let scopeChanged = self.scope != scope
            let oldContentInset = self.contentInset
            let metricsChanged = self.contentInset != contentInset
                || self.leadingInset != leadingInset
                || self.trailingInset != trailingInset
                || self.maxContentWidth != maxContentWidth
                || self.rowSpacing != rowSpacing

            if scopeChanged {
                self.contentInset = contentInset
                self.leadingInset = leadingInset
                self.trailingInset = trailingInset
                self.maxContentWidth = maxContentWidth
                self.rowSpacing = rowSpacing
                cancelIdlePremeasure()
                cancelDiscreteQuietAndGesture()
                cancelAnimation()
                premeasureCell = nil
                self.scope = scope
                tracker.reset(scope: scope)
                heightCache.removeAll(keepingCapacity: true)
                estimatedHeightCache.removeAll(keepingCapacity: true)
                estimatedWidth = 0
                measuredWidth = 0
                measuredViewportHeight = 0
                prewarmedIDs.removeAll(keepingCapacity: true)
                defaultRowHeight = ChatTranscriptLayoutConstants.estimatedRowHeight
                clearPendingHeightRows()
                lastHandledScrollToID = nil
                pendingScrollToID = nil
                lastReportedTrackedVisibility = nil
                self.rows = rows
                needsInitialBottomAlignment = true
                needsInitialActiveRowsEmit = true
                reloadTableAndSettle()
            } else if metricsChanged {
                let startTime: CFTimeInterval? = onLayoutMetric != nil ? self.metricClock() : nil
                cancelIdlePremeasure()
                premeasureCell = nil
                let shouldFollow = tracker.following && !tracker.isUserInteracting
                let previousLag: CGFloat = shouldFollow ? preResizeAttachedLag() : 0
                let survivingIDs = Set(rows.map(\.id))
                let anchor: (id: Row.ID, contentViewportY: CGFloat)? = shouldFollow
                    ? nil
                    : captureContentAnchorByID(
                        in: self.rows,
                        surviving: survivingIDs,
                        preferNonLeading: loadOlder != nil,
                        leadingTopInset: oldContentInset
                    )
                self.contentInset = contentInset
                self.leadingInset = leadingInset
                self.trailingInset = trailingInset
                self.maxContentWidth = maxContentWidth
                self.rowSpacing = rowSpacing
                heightCache.removeAll(keepingCapacity: true)
                estimatedHeightCache.removeAll(keepingCapacity: true)
                estimatedWidth = currentContentWidth
                prewarmedIDs.removeAll(keepingCapacity: true)
                clearPendingHeightRows()
                self.rows = rows
                if let scrollView, let tableView {
                    withImmediateLayout {
                        tableView.reloadData()
                    }
                    let hasViewport = scrollView.contentView.bounds.height > 0 && currentContentWidth > 0
                    if hasViewport {
                        measuredWidth = currentContentWidth
                        measuredViewportHeight = scrollView.contentView.bounds.height
                        if rows.isEmpty {
                            needsInitialBottomAlignment = false
                            syncTrackerGeometry()
                        } else if shouldFollow {
                            restoreAttachedGeometryPreservingLag(previousLag)
                        } else if let anchor, let newIndex = rowIndex(for: anchor.id) {
                            needsInitialBottomAlignment = false
                            withAtomicAnchorTransaction {
                                settleAnchor((
                                    row: newIndex,
                                    viewportY: anchor.contentViewportY - topInset(forRow: newIndex)
                                ))
                            }
                            syncTrackerGeometry()
                            self.onLayoutPass?()
                        } else {
                            needsInitialBottomAlignment = false
                            syncTrackerGeometry()
                        }
                        if !tracker.isUserInteracting {
                            scheduleIdlePremeasure(initial: true)
                        }
                    } else {
                        syncTrackerGeometry()
                    }
                }
                if let startTime {
                    emitLayoutMetric(frameMs: (self.metricClock() - startTime) * 1_000.0)
                }
            } else if self.rows != rows || appearanceChanged {
                if estimatorPresenceChanged {
                    estimatedHeightCache.removeAll(keepingCapacity: true)
                    estimatedWidth = currentContentWidth
                }
                applyRowUpdate(from: self.rows, to: rows, forceRefreshVisible: appearanceChanged)
            } else if estimatorPresenceChanged {
                cancelIdlePremeasure()
                estimatedHeightCache.removeAll(keepingCapacity: true)
                estimatedWidth = currentContentWidth
                if !rows.isEmpty {
                    let unmeasured = IndexSet(rows.indices.filter { heightCache[rows[$0].id] == nil })
                    if !unmeasured.isEmpty {
                        applyHeightChanges(unmeasured, preserveVisualAnchor: true, isFirstRealization: false)
                    }
                }
                scheduleIdlePremeasure(initial: true)
            } else if keyboardBecameActive {
                scheduleIdlePremeasure(initial: true)
            }

            if let scrollToID {
                if scrollToID != lastHandledScrollToID {
                    pendingScrollToID = scrollToID
                    performPendingScrollToIDIfReady()
                }
            } else {
                lastHandledScrollToID = nil
                pendingScrollToID = nil
            }

            // Spec §5.8 (F7-F8): generation- & scope-checked confirmed send return.
            if let sendReturn = confirmedSendReturn, sendReturn.id != lastHandledConfirmedSendID {
                lastHandledConfirmedSendID = sendReturn.id
                if let activeScope = self.scope,
                   tracker.applyConfirmedSendReturn(
                       sendReturn,
                       currentScope: activeScope,
                       externalNavigationGeneration: currentNavigationGeneration
                   ) {
                    startExplicitReturn()
                }
            }

            updateTrackedRowVisibility()
        }

        private func resignTranscriptResponder() {
            guard let scrollView, let window = scrollView.window,
                  let responder = window.firstResponder as? NSView else { return }
            let field = (responder as? NSTextView)?.delegate as? NSView
            if responder.isDescendant(of: scrollView) || field?.isDescendant(of: scrollView) == true {
                window.makeFirstResponder(nil)
            }
        }

        private func hold() {
            cancelAnimation()
            tracker.hold()
            refreshJumpControl()
        }

        private func jumpToLatest() {
            cancelDiscreteQuietAndGesture()
            tracker.jump()
            startExplicitReturn()
        }

        /// Spec §5.8 explicit return: 180 ms cubic ease-out for `0 < D <= min(320, V)` when tail is measured
        /// and Reduced Motion is OFF; single atomic jump otherwise.
        private func startExplicitReturn() {
            guard let scrollView, !rows.isEmpty else {
                cancelAnimation()
                settleToLatest()
                refreshJumpControl()
                return
            }
            let clip = scrollView.contentView
            guard clip.bounds.height > 0, currentContentWidth > 0 else {
                needsInitialBottomAlignment = true
                refreshJumpControl()
                return
            }
            let targetBottom = max(0, contentTotalHeight - clip.bounds.height)
            let distance = max(0, targetBottom - clip.bounds.minY)
            if ChatTailSmoothMotion.shouldAnimateExplicitReturn(
                distance: distance,
                viewportHeight: clip.bounds.height,
                tailMeasured: isTailMeasured,
                reducedMotion: isReducedMotion
            ) {
                cancelIdlePremeasure()
                animationMode = .explicitReturn(startOffset: clip.bounds.minY, startedAt: CACurrentMediaTime())
                startAnimationDriverIfNeeded()
                refreshJumpControl()
            } else {
                cancelAnimation()
                settleToLatest()
                refreshJumpControl()
                emitActiveRowsSnapshot()
            }
        }

        /// Preserves existing lag during pure viewport resize (if settled at bottom with lag <= tol, pins to bottom).
        private func restoreAttachedGeometryPreservingLag(_ previousLag: CGFloat) {
            guard let scrollView else { return }
            if isReducedMotion || needsInitialBottomAlignment || previousLag <= arrivalTolerancePt {
                settleToLatest()
                return
            }
            let newMax = max(0, contentTotalHeight - scrollView.contentView.bounds.height)
            let targetY = max(0, newMax - previousLag)
            applyProgrammaticClipY(targetY)
            syncTrackerGeometry()
            advanceFollowTowardTarget()
        }

        private func emitActiveRowsSnapshot() {
            guard let onActiveRowsChanged, let scrollView, let tableView, !rows.isEmpty else { return }
            let clip = scrollView.contentView.bounds
            guard clip.height > 0 else { return }
            let visibleRange = tableView.rows(in: clip)
            let start = visibleRange.location == NSNotFound ? 0 : max(0, visibleRange.location)
            let end = visibleRange.location == NSNotFound ? 0 : min(rows.count, visibleRange.location + visibleRange.length)
            var result: [(id: Row.ID, minY: CGFloat)] = []
            // Include rows up to the end of visible range so caller can resolve the last turn <= top third.
            let upper = min(rows.count, max(end, start))
            result.reserveCapacity(upper)
            for idx in 0..<upper {
                let rowMinY = tableView.rect(ofRow: idx).minY + topInset(forRow: idx) - clip.minY
                result.append((id: rows[idx].id, minY: rowMinY))
            }
            onActiveRowsChanged(result, clip.height)
        }

        private func refreshJumpControl() {
            controls.updateShowJump(tracker.offersJump)
        }

        private func syncTrackerGeometry() {
            guard let scrollView else { return }
            tracker.setBackingScale(backingScale)
            tracker.syncGeometry(
                offset: scrollView.contentView.bounds.minY,
                contentHeight: contentTotalHeight,
                viewportHeight: scrollView.contentView.bounds.height,
                tailMeasured: isTailMeasured
            )
            refreshJumpControl()
            updateTrackedRowVisibility()
        }

        private func reloadTableAndSettle() {
            guard let scrollView, let tableView else { return }
            let startTime: CFTimeInterval? = onLayoutMetric != nil ? metricClock() : nil
            withImmediateLayout {
                tableView.reloadData()
            }
            if scrollView.contentView.bounds.height > 0 && currentContentWidth > 0 {
                measuredWidth = currentContentWidth
                measuredViewportHeight = scrollView.contentView.bounds.height
                if !rows.isEmpty {
                    settleToLatest()
                    scheduleIdlePremeasure(initial: true)
                } else {
                    needsInitialBottomAlignment = false
                    syncTrackerGeometry()
                }
            } else {
                syncTrackerGeometry()
            }
            if let startTime {
                let elapsedMs = (metricClock() - startTime) * 1_000.0
                emitLayoutMetric(frameMs: elapsedMs)
            }
        }

        private func applyRowUpdate(from oldRows: [Row], to newRows: [Row], forceRefreshVisible: Bool) {
            guard scrollView != nil, let tableView else {
                rows = newRows
                return
            }

            cancelIdlePremeasure()
            let startTime: CFTimeInterval? = onLayoutMetric != nil ? metricClock() : nil
            defer {
                if let startTime {
                    let elapsedMs = (metricClock() - startTime) * 1_000.0
                    emitLayoutMetric(frameMs: elapsedMs)
                }
                if !tracker.isUserInteracting {
                    scheduleIdlePremeasure(initial: true)
                }
            }

            if oldRows.isEmpty || newRows.isEmpty {
                rows = newRows
                heightCache.removeAll(keepingCapacity: true)
                estimatedHeightCache.removeAll(keepingCapacity: true)
                estimatedWidth = currentContentWidth
                prewarmedIDs.removeAll(keepingCapacity: true)
                defaultRowHeight = ChatTranscriptLayoutConstants.estimatedRowHeight
                clearPendingHeightRows()
                withImmediateLayout {
                    tableView.reloadData()
                }
                if !newRows.isEmpty && tracker.following && !tracker.isUserInteracting {
                    settleToLatest()
                } else {
                    syncTrackerGeometry()
                }
                return
            }

            let contentWidth = currentContentWidth
            let sameIDs = oldRows.count == newRows.count && zip(oldRows, newRows).allSatisfy { $0.id == $1.id }
            if sameIDs {
                rows = newRows
                var changedHeights = IndexSet()
                for index in newRows.indices where forceRefreshVisible || oldRows[index] != newRows[index] {
                    if let cell = tableView.view(atColumn: 0, row: index, makeIfNecessary: false) as? Cell {
                        if updateCell(cell, forRow: index, contentWidth: contentWidth) {
                            changedHeights.insert(index)
                        }
                    } else {
                        let id = newRows[index].id
                        heightCache.removeValue(forKey: id)
                        estimatedHeightCache.removeValue(forKey: id)
                        prewarmedIDs.remove(id)
                    }
                }
                if !changedHeights.isEmpty {
                    applyHeightChanges(changedHeights, preserveVisualAnchor: true)
                } else {
                    syncTrackerGeometry()
                }
                return
            }

            let pureTailAppend = oldRows.count < newRows.count && zip(oldRows, newRows).allSatisfy { $0.id == $1.id }
            if pureTailAppend {
                let oldCount = oldRows.count
                rows = newRows
                var changedHeights = IndexSet()
                for index in 0..<oldCount {
                    let isFormerLast = index == oldCount - 1
                    let needsContentUpdate = forceRefreshVisible || oldRows[index] != newRows[index]
                    if let cell = tableView.view(atColumn: 0, row: index, makeIfNecessary: false) as? Cell {
                        if needsContentUpdate || isFormerLast {
                            let heightChanged = updateCell(cell, forRow: index, contentWidth: contentWidth)
                            if heightChanged || isFormerLast {
                                changedHeights.insert(index)
                            }
                        }
                    } else {
                        if needsContentUpdate {
                            let id = newRows[index].id
                            heightCache.removeValue(forKey: id)
                            estimatedHeightCache.removeValue(forKey: id)
                            prewarmedIDs.remove(id)
                        }
                        if isFormerLast { changedHeights.insert(index) }
                    }
                }

                let inserted = IndexSet(oldCount..<newRows.count)
                let shouldFollow = tracker.following && !tracker.isUserInteracting
                let immediatePin = shouldFollow && (isReducedMotion || needsInitialBottomAlignment)
                let restoreAboveViewport = !immediatePin && hasRowStrictlyAboveViewport(in: changedHeights)
                let anchor = restoreAboveViewport ? captureReadingAnchor() : nil
                withAtomicAnchorTransaction {
                    tableView.beginUpdates()
                    tableView.insertRows(at: inserted, withAnimation: [])
                    tableView.endUpdates()
                    if !changedHeights.isEmpty {
                        tableView.noteHeightOfRows(withIndexesChanged: changedHeights)
                    }
                    tableView.tile()
                    if immediatePin {
                        settleToLatestInCurrentTransaction()
                    } else if let anchor {
                        restoreAnchor(anchor)
                    }
                }
                syncTrackerGeometry()
                if shouldFollow {
                    if immediatePin {
                        emitInitialActiveRowsIfNeeded()
                    } else {
                        advanceFollowTowardTarget()
                    }
                }
                self.onLayoutPass?()
                return
            }

            if let headPrepend = ChatTranscriptRowDiff.detectHeadPrepend(oldRows: oldRows, newRows: newRows) {
                applyHeadPrepend(
                    headPrepend,
                    from: oldRows,
                    to: newRows,
                    contentWidth: contentWidth,
                    forceRefreshVisible: forceRefreshVisible
                )
                return
            }

            // General structural diff preserving live cells and their SwiftUI @State.
            // Anchor using content-top (removing row 0 promotes row 1 with +contentInset, compensated here).
            let survivingIDs = Set(newRows.map(\.id))
            let preferNonLeading = loadOlder != nil || (oldRows.first?.id == newRows.first?.id && newRows.count > oldRows.count)
            let anchor = captureContentAnchorByID(
                in: oldRows,
                surviving: survivingIDs,
                preferNonLeading: preferNonLeading,
                leadingTopInset: contentInset
            )
            let diff = newRows.map(\.id).difference(from: oldRows.map(\.id))
            var removals = IndexSet()
            var insertions = IndexSet()
            for change in diff {
                switch change {
                case .remove(let offset, _, _): removals.insert(offset)
                case .insert(let offset, _, _): insertions.insert(offset)
                }
            }
            let oldByID = Dictionary(oldRows.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            rows = newRows

            // Prune cached heights and prewarm state for removed rows.
            heightCache = heightCache.filter { survivingIDs.contains($0.key) }
            estimatedHeightCache = estimatedHeightCache.filter { survivingIDs.contains($0.key) }
            prewarmedIDs = prewarmedIDs.intersection(survivingIDs)
            clearPendingHeightRows()

            let shouldFollow = tracker.following && !tracker.isUserInteracting
            let immediatePin = shouldFollow && (isReducedMotion || needsInitialBottomAlignment)
            withAtomicAnchorTransaction {
                tableView.beginUpdates()
                if !removals.isEmpty { tableView.removeRows(at: removals, withAnimation: []) }
                if !insertions.isEmpty { tableView.insertRows(at: insertions, withAnimation: []) }
                tableView.endUpdates()

                var changedHeights = IndexSet()
                for index in newRows.indices {
                    let row = newRows[index]
                    let expectedTop = topInset(forRow: index)
                    let expectedBottom = bottomInset(forRow: index)
                    if let cell = tableView.view(atColumn: 0, row: index, makeIfNecessary: false) as? Cell {
                        let insetChanged = cell.topInset != expectedTop || cell.bottomInset != expectedBottom
                        let contentChanged = forceRefreshVisible || oldByID[row.id] != row
                        if contentChanged || insetChanged {
                            let heightChanged = updateCell(cell, forRow: index, contentWidth: contentWidth)
                            if heightChanged || insetChanged {
                                changedHeights.insert(index)
                            }
                        }
                    } else if oldByID[row.id] != row {
                        heightCache.removeValue(forKey: row.id)
                        estimatedHeightCache.removeValue(forKey: row.id)
                        prewarmedIDs.remove(row.id)
                    } else if index == 0 || index == newRows.count - 1 {
                        changedHeights.insert(index)
                    }
                }

                if !insertions.isEmpty {
                    changedHeights.formUnion(insertions)
                }

                if !changedHeights.isEmpty {
                    tableView.noteHeightOfRows(withIndexesChanged: changedHeights)
                    tableView.tile()
                }

                if immediatePin {
                    settleToLatestInCurrentTransaction()
                } else if let anchor, let newIndex = rowIndex(for: anchor.id) {
                    settleAnchor((row: newIndex, viewportY: anchor.contentViewportY - topInset(forRow: newIndex)))
                }
            }

            syncTrackerGeometry()
            if shouldFollow {
                if immediatePin {
                    emitInitialActiveRowsIfNeeded()
                } else {
                    advanceFollowTowardTarget()
                }
            }
            self.onLayoutPass?()
        }

        private func applyHeadPrepend(
            _ plan: ChatHeadPrependPlan,
            from oldRows: [Row],
            to newRows: [Row],
            contentWidth: CGFloat,
            forceRefreshVisible: Bool
        ) {
            guard let tableView else {
                rows = newRows
                return
            }

            let anchor = captureHeadPrependAnchor(for: plan, in: oldRows)
            rows = newRows
            clearPendingHeightRows()

            switch plan {
            case .pureHead, .afterPreservedLeading:
                break
            case .replacingRemovedLeading:
                let removedID = oldRows[0].id
                heightCache.removeValue(forKey: removedID)
                estimatedHeightCache.removeValue(forKey: removedID)
                prewarmedIDs.remove(removedID)
            }

            let shouldFollow = tracker.following && !tracker.isUserInteracting
            let insertedIndices: IndexSet
            switch plan {
            case .pureHead(let insertedCount):
                insertedIndices = IndexSet(0..<insertedCount)
            case .afterPreservedLeading(let insertedCount):
                insertedIndices = IndexSet(1..<(1 + insertedCount))
            case .replacingRemovedLeading(let insertedCount):
                insertedIndices = IndexSet(0..<insertedCount)
            }

            withAtomicAnchorTransaction {
                tableView.beginUpdates()
                switch plan {
                case .pureHead:
                    tableView.insertRows(at: insertedIndices, withAnimation: [])
                case .afterPreservedLeading:
                    tableView.insertRows(at: insertedIndices, withAnimation: [])
                case .replacingRemovedLeading:
                    tableView.removeRows(at: IndexSet(integer: 0), withAnimation: [])
                    tableView.insertRows(at: insertedIndices, withAnimation: [])
                }
                tableView.endUpdates()

                var changedHeights = insertedIndices

                @MainActor
                func inspectSurvivingRow(oldIndex: Int, newIndex: Int, forceInsetCheck: Bool) {
                    let row = newRows[newIndex]
                    let contentChanged = forceRefreshVisible || oldRows[oldIndex] != row
                    let expectedTop = topInset(forRow: newIndex)
                    let expectedBottom = bottomInset(forRow: newIndex)
                    if let cell = tableView.view(atColumn: 0, row: newIndex, makeIfNecessary: false) as? Cell {
                        let insetChanged = cell.topInset != expectedTop
                            || cell.bottomInset != expectedBottom
                            || cell.leadingInset != leadingInset
                            || cell.trailingInset != trailingInset
                            || cell.maxContentWidth != maxContentWidth
                        if contentChanged || insetChanged {
                            let heightChanged = updateCell(cell, forRow: newIndex, contentWidth: contentWidth)
                            if heightChanged || insetChanged {
                                changedHeights.insert(newIndex)
                            }
                        }
                    } else {
                        if contentChanged {
                            heightCache.removeValue(forKey: row.id)
                            estimatedHeightCache.removeValue(forKey: row.id)
                            prewarmedIDs.remove(row.id)
                        }
                        if forceInsetCheck {
                            changedHeights.insert(newIndex)
                        }
                    }
                }

                switch plan {
                case .pureHead(let insertedCount):
                    for oldIndex in 0..<oldRows.count {
                        let newIndex = oldIndex + insertedCount
                        inspectSurvivingRow(oldIndex: oldIndex, newIndex: newIndex, forceInsetCheck: oldIndex == 0)
                    }
                case .afterPreservedLeading(let insertedCount):
                    inspectSurvivingRow(oldIndex: 0, newIndex: 0, forceInsetCheck: oldRows.count == 1)
                    for oldIndex in 1..<oldRows.count {
                        let newIndex = oldIndex + insertedCount
                        inspectSurvivingRow(oldIndex: oldIndex, newIndex: newIndex, forceInsetCheck: false)
                    }
                case .replacingRemovedLeading(let insertedCount):
                    for oldIndex in 1..<oldRows.count {
                        let newIndex = oldIndex - 1 + insertedCount
                        inspectSurvivingRow(oldIndex: oldIndex, newIndex: newIndex, forceInsetCheck: newIndex == 0)
                    }
                }

                if !changedHeights.isEmpty {
                    tableView.noteHeightOfRows(withIndexesChanged: changedHeights)
                    tableView.tile()
                }

                if shouldFollow {
                    settleToLatestInCurrentTransaction()
                } else if let anchor {
                    settleAnchor(anchor)
                }
            }

            syncTrackerGeometry()
            if shouldFollow {
                emitInitialActiveRowsIfNeeded()
            }
            self.onLayoutPass?()
        }

        private func updateCell(
            _ cell: Cell,
            forRow index: Int,
            contentWidth: CGFloat
        ) -> Bool {
            let row = rows[index]
            let newTop = topInset(forRow: index)
            let newBottom = bottomInset(forRow: index)
            let insetChanged = cell.topInset != newTop
                || cell.bottomInset != newBottom
                || cell.leadingInset != leadingInset
                || cell.trailingInset != trailingInset
                || cell.maxContentWidth != maxContentWidth
            cell.topInset = newTop
            cell.bottomInset = newBottom
            cell.leadingInset = leadingInset
            cell.trailingInset = trailingInset
            cell.maxContentWidth = maxContentWidth
            cell.rowID = AnyHashable(row.id)
            cell.renderedRow = row
            cell.renderedWidth = contentWidth
            cell.renderedColorScheme = colorScheme
            if insetChanged { cell.needsLayout = true }

            let previous = currentKnownHeight(forRow: index)

            isUpdatingCell = true
            cell.hostingController.rootView = makeCellBody(for: row, width: contentWidth)
            isUpdatingCell = false

            guard contentWidth > 0 else {
                heightCache.removeValue(forKey: row.id)
                estimatedHeightCache.removeValue(forKey: row.id)
                return insetChanged
            }
            let measured = cell.measureContentHeight(forWidth: contentWidth)
            heightCache[row.id] = measured
            estimatedHeightCache.removeValue(forKey: row.id)
            return abs(measured - previous) > 0.5 || insetChanged
        }

        private func handleLayoutWillRun() {
            guard needsInitialBottomAlignment,
                  let scrollView, let tableView,
                  !rows.isEmpty,
                  scrollView.contentView.bounds.height > 0,
                  currentContentWidth > 0 else { return }

            // Pre-position the clip to the estimated bottom before AppKit materializes row 0.
            let total = contentTotalHeight
            let viewport = scrollView.contentView.bounds.height
            let targetY = max(0, total - viewport)
            let clip = scrollView.contentView
            let requested = NSRect(origin: NSPoint(x: clip.bounds.minX, y: targetY), size: clip.bounds.size)
            let constrained = clip.constrainBoundsRect(requested)
            if abs(constrained.origin.y - clip.bounds.minY) > 0.5 {
                withImmediateLayout {
                    clip.scroll(to: constrained.origin)
                    scrollView.reflectScrolledClipView(clip)
                }
            }
            _ = tableView
        }

        private func handleLayoutDidRun() {
            guard let scrollView, let tableView else { return }
            let viewportHeight = scrollView.contentView.bounds.height
            let contentWidth = currentContentWidth
            guard viewportHeight > 0, contentWidth > 0 else { return }

            let widthChanged = measuredWidth > 0 && abs(contentWidth - measuredWidth) > 0.5
            let heightChanged = measuredViewportHeight > 0 && abs(viewportHeight - measuredViewportHeight) > 0.5

            if widthChanged {
                let previousLag: CGFloat = (tracker.following && !tracker.isUserInteracting)
                    ? preResizeAttachedLag()
                    : 0
                measuredWidth = contentWidth
                measuredViewportHeight = viewportHeight
                handleWidthChange(to: contentWidth, previousLag: previousLag)
            } else {
                if measuredWidth == 0 {
                    measuredWidth = contentWidth
                    if !estimatedHeightCache.isEmpty && abs(estimatedWidth - contentWidth) > 0.5 {
                        estimatedHeightCache.removeAll(keepingCapacity: true)
                        estimatedWidth = contentWidth
                        let unmeasured = IndexSet(rows.indices.filter { heightCache[rows[$0].id] == nil })
                        if !unmeasured.isEmpty {
                            withImmediateLayout {
                                tableView.noteHeightOfRows(withIndexesChanged: unmeasured)
                            }
                        }
                    }
                }
                measuredViewportHeight = viewportHeight
                if heightChanged && !needsInitialBottomAlignment && !rows.isEmpty {
                    handleHeightChange()
                }
            }

            if needsInitialBottomAlignment {
                if !rows.isEmpty {
                    settleToLatest()
                    scheduleIdlePremeasure(initial: true)
                } else {
                    needsInitialBottomAlignment = false
                    syncTrackerGeometry()
                }
            } else if !suppressingMidMutationLayoutPass && hasPendingHeightRows {
                flushPendingHeights()
            }

            performPendingScrollToIDIfReady()
            if !suppressingMidMutationLayoutPass {
                self.onLayoutPass?()
            }
            _ = tableView
        }

        /// Computes the pre-resize attached lag from the last synced pre-resize geometry so a
        /// simultaneous width + height resize on a settled bottom never injects artificial lag.
        private func preResizeAttachedLag() -> CGFloat {
            guard tracker.lastViewportHeight > 0 else { return 0 }
            let previousMax = max(0, tracker.lastContentHeight - tracker.lastViewportHeight)
            return max(0, previousMax - tracker.lastOffset)
        }

        private func handleHeightChange() {
            guard scrollView != nil else { return }
            if tracker.following && !tracker.isUserInteracting {
                restoreAttachedGeometryPreservingLag(preResizeAttachedLag())
            } else {
                syncTrackerGeometry()
            }
        }

        private func handleWidthChange(to newWidth: CGFloat, previousLag: CGFloat) {
            cancelIdlePremeasure()
            guard let tableView, !rows.isEmpty else {
                heightCache.removeAll(keepingCapacity: true)
                estimatedHeightCache.removeAll(keepingCapacity: true)
                estimatedWidth = newWidth
                return
            }
            let startTime: CFTimeInterval? = onLayoutMetric != nil ? metricClock() : nil
            let shouldFollow = tracker.following && !tracker.isUserInteracting
            // Spec §5.8: detached width resize anchors the TOP reading row's content top (not the lowest row)
            // so wrapping growth in the top visible message expands downward with 0.0px reading-edge drift.
            let anchor: (id: Row.ID, contentViewportY: CGFloat)? = shouldFollow
                ? nil
                : captureContentAnchorByID(
                    in: rows,
                    surviving: Set(rows.map(\.id)),
                    preferNonLeading: loadOlder != nil,
                    leadingTopInset: contentInset
                )
            heightCache.removeAll(keepingCapacity: true)
            estimatedHeightCache.removeAll(keepingCapacity: true)
            estimatedWidth = newWidth
            clearPendingHeightRows()
            let visible = tableView.rows(in: tableView.visibleRect)
            if visible.length > 0 && visible.location != NSNotFound {
                for row in visible.location..<(visible.location + visible.length) where row < rows.count {
                    if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? Cell {
                        _ = updateCell(cell, forRow: row, contentWidth: newWidth)
                    }
                }
            }
            withAtomicAnchorTransaction {
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(0..<rows.count))
                tableView.tile()
                if !shouldFollow, let anchor, let newIndex = rowIndex(for: anchor.id) {
                    settleAnchor((row: newIndex, viewportY: anchor.contentViewportY - topInset(forRow: newIndex)))
                }
            }
            if shouldFollow {
                restoreAttachedGeometryPreservingLag(previousLag)
            } else {
                syncTrackerGeometry()
            }
            self.onLayoutPass?()
            if let startTime {
                let elapsedMs = (metricClock() - startTime) * 1_000.0
                emitLayoutMetric(frameMs: elapsedMs)
            }
            scheduleIdlePremeasure(initial: true)
        }

        private func performPendingScrollToIDIfReady() {
            guard keyboardActive, let targetID = pendingScrollToID,
                  let scrollView,
                  scrollView.contentView.bounds.height > 0,
                  currentContentWidth > 0 else { return }
            guard let targetIndex = rowIndex(for: targetID) else { return }
            pendingScrollToID = nil
            lastHandledScrollToID = targetID
            needsInitialBottomAlignment = false
            cancelAnimation()
            tracker.hold()
            scrollToRowBottom(targetIndex)
            let callback = didScrollToID
            Task { @MainActor in
                callback(targetID)
            }
        }

        private func scrollToRowBottom(_ targetRow: Int) {
            guard let scrollView, let tableView, targetRow < rows.count else { return }
            let clip = scrollView.contentView
            withImmediateLayout {
                for _ in 0..<4 {
                    if hasPendingHeightRows {
                        tableView.noteHeightOfRows(withIndexesChanged: takePendingHeightRows())
                    }
                    let rowRect = tableView.rect(ofRow: targetRow)
                    let contentMaxY = rowRect.maxY - bottomInset(forRow: targetRow)
                    let viewportHeight = clip.bounds.height
                    let maxY = max(0, contentTotalHeight - viewportHeight)
                    let targetY = max(0, min(maxY, contentMaxY - viewportHeight))
                    let constrained = clip.constrainBoundsRect(
                        NSRect(origin: NSPoint(x: clip.bounds.minX, y: targetY), size: clip.bounds.size)
                    )
                    if abs(constrained.origin.y - clip.bounds.minY) > 0.5 {
                        clip.scroll(to: constrained.origin)
                        scrollView.reflectScrolledClipView(clip)
                    }
                    tableView.layoutSubtreeIfNeeded()
                    let settledRect = tableView.rect(ofRow: targetRow)
                    let settledContentMaxY = settledRect.maxY - bottomInset(forRow: targetRow)
                    let settledMaxY = max(0, contentTotalHeight - clip.bounds.height)
                    let settledTargetY = max(0, min(settledMaxY, settledContentMaxY - clip.bounds.height))
                    if !hasPendingHeightRows && abs(clip.bounds.minY - settledTargetY) <= 0.5 {
                        break
                    }
                }
            }
            syncTrackerGeometry()
        }

        private func settleToLatest() {
            guard let scrollView, tableView != nil, !rows.isEmpty else {
                needsInitialBottomAlignment = false
                syncTrackerGeometry()
                return
            }
            guard scrollView.contentView.bounds.height > 0, currentContentWidth > 0 else { return }

            withAtomicAnchorTransaction {
                settleToLatestInCurrentTransaction()
            }
            syncTrackerGeometry()
            emitInitialActiveRowsIfNeeded()
        }

        private func emitInitialActiveRowsIfNeeded() {
            guard needsInitialActiveRowsEmit, !rows.isEmpty,
                  let scrollView, scrollView.contentView.bounds.height > 0 else { return }
            needsInitialActiveRowsEmit = false
            emitActiveRowsSnapshot()
        }

        private func settleToLatestInCurrentTransaction() {
            guard let scrollView, let tableView, !rows.isEmpty else {
                needsInitialBottomAlignment = false
                return
            }
            let clip = scrollView.contentView
            guard clip.bounds.height > 0, currentContentWidth > 0 else { return }

            let wasInitial = needsInitialBottomAlignment
            let tol = arrivalTolerancePt
            for _ in 0..<6 {
                if hasPendingHeightRows {
                    tableView.noteHeightOfRows(withIndexesChanged: takePendingHeightRows())
                }
                let viewportHeight = clip.bounds.height
                let targetY = max(0, contentTotalHeight - viewportHeight)
                let constrained = clip.constrainBoundsRect(
                    NSRect(origin: NSPoint(x: clip.bounds.minX, y: targetY), size: clip.bounds.size)
                )
                if abs(constrained.origin.y - clip.bounds.minY) > tol {
                    clip.scroll(to: constrained.origin)
                    scrollView.reflectScrolledClipView(clip)
                }
                tableView.layoutSubtreeIfNeeded()
                let settledTargetY = max(0, contentTotalHeight - clip.bounds.height)
                if !hasPendingHeightRows && abs(clip.bounds.minY - settledTargetY) <= tol {
                    break
                }
            }

            // Adapt unmeasured row estimate once on initial settle when no custom estimator
            // is provided, so tall transcripts do not instantiate wasted offscreen rows.
            if wasInitial && estimatedHeight == nil && !heightCache.isEmpty {
                let average = heightCache.values.reduce(0, +) / CGFloat(heightCache.count)
                let nextDefault = min(
                    ChatTranscriptLayoutConstants.maxAdaptiveRowHeight,
                    max(ChatTranscriptLayoutConstants.estimatedRowHeight, floor(average))
                )
                if abs(nextDefault - defaultRowHeight) > 4 {
                    defaultRowHeight = nextDefault
                    let unmeasured = IndexSet(rows.indices.filter { heightCache[rows[$0].id] == nil })
                    if !unmeasured.isEmpty {
                        tableView.noteHeightOfRows(withIndexesChanged: unmeasured)
                        let targetY = max(0, contentTotalHeight - clip.bounds.height)
                        let constrained = clip.constrainBoundsRect(
                            NSRect(origin: NSPoint(x: clip.bounds.minX, y: targetY), size: clip.bounds.size)
                        )
                        if abs(constrained.origin.y - clip.bounds.minY) > 0.5 {
                            clip.scroll(to: constrained.origin)
                            scrollView.reflectScrolledClipView(clip)
                        }
                        tableView.layoutSubtreeIfNeeded()
                    }
                }
            }
            needsInitialBottomAlignment = false
        }

        private func applyHeightChanges(
            _ changedRows: IndexSet,
            preserveVisualAnchor: Bool,
            isFirstRealization: Bool = false
        ) {
            guard let tableView, !changedRows.isEmpty else { return }
            if tracker.following && !tracker.isUserInteracting {
                if isReducedMotion || needsInitialBottomAlignment {
                    withAtomicAnchorTransaction {
                        tableView.noteHeightOfRows(withIndexesChanged: changedRows)
                        tableView.tile()
                        settleToLatestInCurrentTransaction()
                    }
                    syncTrackerGeometry()
                    emitInitialActiveRowsIfNeeded()
                    self.onLayoutPass?()
                    return
                }

                // Separate atomic measurement/anchor correction (for rows strictly above viewport,
                // e.g. idlePremeasure refining earlier estimates) from smooth 64 ms tail advancement!
                let anchor = hasRowStrictlyAboveViewport(in: changedRows) ? captureReadingAnchor() : nil
                withAtomicAnchorTransaction {
                    tableView.noteHeightOfRows(withIndexesChanged: changedRows)
                    tableView.tile()
                    if let anchor {
                        restoreAnchor(anchor)
                    }
                    // Clamp cleanly if content shrank so presented offset never floats past bottom.
                    if let scrollView {
                        let clip = scrollView.contentView
                        let newMax = max(0, contentTotalHeight - clip.bounds.height)
                        if clip.bounds.minY > newMax + 0.01 {
                            let constrained = clip.constrainBoundsRect(
                                NSRect(origin: NSPoint(x: clip.bounds.minX, y: newMax), size: clip.bounds.size)
                            )
                            clip.scroll(to: constrained.origin)
                            scrollView.reflectScrolledClipView(clip)
                        }
                    }
                }
                syncTrackerGeometry()
                advanceFollowTowardTarget()
                self.onLayoutPass?()
                return
            }

            let anchor: (row: Int, viewportY: CGFloat)?
            if !preserveVisualAnchor {
                anchor = nil
            } else if isFirstRealization {
                anchor = captureRealizationAnchor(excluding: changedRows)
            } else if hasRowStrictlyAboveViewport(in: changedRows) {
                anchor = captureReadingAnchor()
            } else {
                anchor = nil
            }
            withAtomicAnchorTransaction {
                tableView.noteHeightOfRows(withIndexesChanged: changedRows)
                tableView.tile()
                if let anchor {
                    restoreAnchor(anchor)
                }
            }
            syncTrackerGeometry()
            self.onLayoutPass?()
        }

        private func scheduleAsyncHeightFlush() {
            guard !asyncFlushScheduled else { return }
            asyncFlushScheduled = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.asyncFlushScheduled = false
                self.flushPendingHeights()
            }
        }

        private func flushPendingHeights() {
            guard !isFlushingHeights, hasPendingHeightRows, !rows.isEmpty else { return }
            let startTime: CFTimeInterval? = onLayoutMetric != nil ? metricClock() : nil
            isFlushingHeights = true
            defer { isFlushingHeights = false }

            let realized = pendingRealizedHeightRows.filteredIndexSet { $0 < rows.count }
            let layoutChanged = pendingLayoutHeightRows
                .filteredIndexSet { $0 < rows.count }
                .subtracting(realized)
            clearPendingHeightRows()

            if !realized.isEmpty {
                applyHeightChanges(
                    realized,
                    preserveVisualAnchor: true,
                    isFirstRealization: true
                )
            }
            if !layoutChanged.isEmpty {
                applyHeightChanges(
                    layoutChanged,
                    preserveVisualAnchor: true,
                    isFirstRealization: false
                )
            }

            if let startTime {
                let elapsedMs = (metricClock() - startTime) * 1_000.0
                emitLayoutMetric(frameMs: elapsedMs)
            }
            if !tracker.isLiveScrolling && idlePremeasureTask == nil {
                scheduleIdlePremeasure(initial: true)
            }
        }

        private func hasRowStrictlyAboveViewport(in indices: IndexSet) -> Bool {
            guard let scrollView, let tableView else { return false }
            let topY = scrollView.contentView.bounds.minY
            for index in indices where index < rows.count {
                if tableView.rect(ofRow: index).maxY <= topY + 0.5 {
                    return true
                }
            }
            return false
        }

        /// Anchors to the top-most visible row's top edge so rows strictly above compensate cleanly
        /// without letting a tall visible row's own downward growth drag the reading position down.
        private func captureReadingAnchor() -> (row: Int, viewportY: CGFloat)? {
            guard let scrollView, let tableView, !rows.isEmpty else { return nil }
            let visibleRect = scrollView.contentView.bounds
            let visible = tableView.rows(in: visibleRect)
            guard visible.length > 0 else { return nil }
            let lower = max(0, min(rows.count - 1, visible.location))
            return (row: lower, viewportY: tableView.rect(ofRow: lower).minY - visibleRect.minY)
        }

        /// Anchors to a stable row at or below newly realized rows so upward scrolling expands
        /// unmeasured rows above the user's current reading edge.
        private func captureRealizationAnchor(excluding changed: IndexSet) -> (row: Int, viewportY: CGFloat)? {
            guard let scrollView, let tableView, !rows.isEmpty else { return nil }
            let visibleRect = scrollView.contentView.bounds
            let visible = tableView.rows(in: visibleRect)
            guard visible.length > 0 else { return nil }
            let lower = max(0, visible.location)
            let upper = min(rows.count - 1, visible.location + visible.length - 1)
            guard lower <= upper else { return nil }

            // Prefer the lowest visible content row whose top edge is on screen and whose own height is not changing.
            for row in stride(from: upper, through: lower, by: -1) where !changed.contains(row) {
                let rect = tableView.rect(ofRow: row)
                if rect.minY >= visibleRect.minY - 0.5 {
                    return (row: row, viewportY: rect.minY - visibleRect.minY)
                }
            }
            // Fall back to any visible unchanged row, including a tall message spanning above the viewport top.
            for row in stride(from: upper, through: lower, by: -1) where !changed.contains(row) {
                let rect = tableView.rect(ofRow: row)
                return (row: row, viewportY: rect.minY - visibleRect.minY)
            }
            // If every visible row is newly realized for the first time, anchor to the row immediately below.
            if upper + 1 < rows.count && !changed.contains(upper + 1) {
                let rect = tableView.rect(ofRow: upper + 1)
                return (row: upper + 1, viewportY: rect.minY - visibleRect.minY)
            }
            let fallback = lower
            return (row: fallback, viewportY: tableView.rect(ofRow: fallback).minY - visibleRect.minY)
        }

        private func captureHeadPrependAnchor(
            for plan: ChatHeadPrependPlan,
            in oldRows: [Row]
        ) -> (row: Int, viewportY: CGFloat)? {
            guard let scrollView, let tableView, !oldRows.isEmpty else { return nil }
            let visibleRect = scrollView.contentView.bounds
            let visible = tableView.rows(in: visibleRect)
            guard visible.length > 0, visible.location != NSNotFound else { return nil }
            let lower = max(0, visible.location)
            let upper = min(oldRows.count - 1, visible.location + visible.length - 1)
            guard lower <= upper else { return nil }

            switch plan {
            case .pureHead(let insertedCount):
                if lower == 0 {
                    if upper >= 1 {
                        // Row 1 has topInset == 0 both before and after prepend, preserving exact pixel alignment
                        // for both old row 0's content and row 1.
                        return (
                            row: 1 + insertedCount,
                            viewportY: tableView.rect(ofRow: 1).minY - visibleRect.minY
                        )
                    }
                    // Compensate for row 0 losing its leading contentInset once rows prepend above it.
                    return (
                        row: insertedCount,
                        viewportY: tableView.rect(ofRow: 0).minY + topInset(forRow: 0) - visibleRect.minY
                    )
                }
                return (
                    row: lower + insertedCount,
                    viewportY: tableView.rect(ofRow: lower).minY - visibleRect.minY
                )
            case .afterPreservedLeading(let insertedCount):
                // Row 0 stays pinned (e.g. "Load older" button); anchor to the first visible message after it.
                if lower == 0 && upper > 0 {
                    return (
                        row: 1 + insertedCount,
                        viewportY: tableView.rect(ofRow: 1).minY - visibleRect.minY
                    )
                }
                let newRow = lower == 0 ? 0 : lower + insertedCount
                return (
                    row: newRow,
                    viewportY: tableView.rect(ofRow: lower).minY - visibleRect.minY
                )
            case .replacingRemovedLeading(let insertedCount):
                // Row 0 was removed; anchor to the first surviving visible row (>= 1).
                if lower == 0 {
                    guard upper >= 1 else { return nil }
                    return (
                        row: insertedCount,
                        viewportY: tableView.rect(ofRow: 1).minY - visibleRect.minY
                    )
                }
                return (
                    row: lower - 1 + insertedCount,
                    viewportY: tableView.rect(ofRow: lower).minY - visibleRect.minY
                )
            }
        }

        private func captureContentAnchorByID(
            in oldRows: [Row],
            surviving survivingIDs: Set<Row.ID>,
            preferNonLeading: Bool,
            leadingTopInset: CGFloat
        ) -> (id: Row.ID, contentViewportY: CGFloat)? {
            guard let scrollView, let tableView, !oldRows.isEmpty else { return nil }
            let visibleRect = scrollView.contentView.bounds
            let visible = tableView.rows(in: visibleRect)
            guard visible.length > 0 else { return nil }
            let lower = max(0, visible.location)
            let upper = min(oldRows.count - 1, visible.location + visible.length - 1)
            guard lower <= upper else { return nil }
            if preferNonLeading && lower == 0 && upper > 0 {
                for row in 1...upper where survivingIDs.contains(oldRows[row].id) {
                    let rowTopInset = row == 0 ? leadingTopInset : 0
                    return (id: oldRows[row].id, contentViewportY: tableView.rect(ofRow: row).minY + rowTopInset - visibleRect.minY)
                }
            }
            for row in lower...upper where survivingIDs.contains(oldRows[row].id) {
                let rowTopInset = row == 0 ? leadingTopInset : 0
                return (id: oldRows[row].id, contentViewportY: tableView.rect(ofRow: row).minY + rowTopInset - visibleRect.minY)
            }
            return nil
        }

        private func restoreAnchor(_ anchor: (row: Int, viewportY: CGFloat)) {
            guard let scrollView, let tableView, anchor.row < rows.count else { return }
            let clip = scrollView.contentView
            let newMinY = tableView.rect(ofRow: anchor.row).minY
            let targetY = newMinY - anchor.viewportY
            let constrained = clip.constrainBoundsRect(
                NSRect(origin: NSPoint(x: clip.bounds.minX, y: targetY), size: clip.bounds.size)
            )
            if abs(constrained.origin.y - clip.bounds.minY) > 0.01 {
                clip.scroll(to: constrained.origin)
                scrollView.reflectScrolledClipView(clip)
            }
        }

        private func settleAnchor(_ anchor: (row: Int, viewportY: CGFloat)) {
            guard let scrollView, let tableView, anchor.row < rows.count else { return }
            let clip = scrollView.contentView
            for _ in 0..<6 {
                if hasPendingHeightRows {
                    tableView.noteHeightOfRows(withIndexesChanged: takePendingHeightRows())
                    tableView.tile()
                }
                restoreAnchor(anchor)
                tableView.layoutSubtreeIfNeeded()
                let settledY = tableView.rect(ofRow: anchor.row).minY - clip.bounds.minY
                if !hasPendingHeightRows && abs(settledY - anchor.viewportY) <= 0.01 {
                    break
                }
            }
        }

        private func withAtomicAnchorTransaction(_ body: () -> Void) {
            withImmediateLayout {
                let previousSuppress = suppressingMidMutationLayoutPass
                suppressingMidMutationLayoutPass = true
                let clip = scrollView?.contentView
                let initialOrigin = clip?.bounds.origin
                let previousPostsBounds = clip?.postsBoundsChangedNotifications ?? false
                clip?.postsBoundsChangedNotifications = false

                body()

                clip?.postsBoundsChangedNotifications = previousPostsBounds
                suppressingMidMutationLayoutPass = previousSuppress
                if let clip, let initialOrigin, previousPostsBounds,
                   abs(clip.bounds.origin.y - initialOrigin.y) > 0.01
                    || abs(clip.bounds.origin.x - initialOrigin.x) > 0.01 {
                    NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clip)
                }
            }
        }

        private func withImmediateLayout(_ body: () -> Void) {
            let previous = adjustingClip
            adjustingClip = true
            defer { adjustingClip = previous }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                body()
            }
        }

        // MARK: - NSTableViewDataSource & NSTableViewDelegate

        func numberOfRows(in tableView: NSTableView) -> Int {
            rows.isEmpty ? 0 : rows.count + 1
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            false
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            if row >= rows.count { return footerHeight }
            let contentHeight = currentKnownHeight(forRow: row)
            return topInset(forRow: row) + contentHeight + bottomInset(forRow: row)
        }

        private func installLayoutObserver(on cell: Cell, rowID: Row.ID) {
            cell.hostingController.onViewDidLayout = { [weak self, weak cell] in
                guard let self, let cell,
                      !self.isUpdatingCell,
                      !self.isFlushingHeights,
                      !cell.isLayingOutHostedView else { return }
                guard cell.rowID == AnyHashable(rowID),
                      let currentIndex = self.rowIndex(for: rowID) else { return }
                let width = self.currentContentWidth
                guard width > 0 else { return }
                let nextHeight = cell.measureContentHeight(forWidth: width)
                let cached = self.currentKnownHeight(forRow: currentIndex)
                guard abs(nextHeight - cached) > 0.5 else { return }
                self.heightCache[rowID] = nextHeight
                self.estimatedHeightCache.removeValue(forKey: rowID)
                self.pendingLayoutHeightRows.insert(currentIndex)
                // Mark the scroll view dirty so AppKit's current layout pass runs `handleLayoutDidRun()`
                // -> `flushPendingHeights()` synchronously BEFORE painting, preventing 1-frame vertical
                // clipping whenever an active streaming bubble grows to a new line.
                self.scrollView?.needsLayout = true
                self.scheduleAsyncHeightFlush()
            }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            if row >= rows.count {
                if let reused = tableView.makeView(withIdentifier: ChatTranscriptLayoutConstants.footerCellID, owner: self) as? ChatTranscriptFooterView {
                    return reused
                }
                let footer = ChatTranscriptFooterView()
                footer.identifier = ChatTranscriptLayoutConstants.footerCellID
                footer.setAccessibilityElement(false)
                return footer
            }

            let contentWidth = currentContentWidth
            let item = rows[row]
            let expectedTop = topInset(forRow: row)
            let expectedBottom = bottomInset(forRow: row)

            let cell: Cell
            if let reused = tableView.makeView(withIdentifier: ChatTranscriptLayoutConstants.rowCellID, owner: self) as? Cell {
                cell = reused
                let insetChanged = cell.topInset != expectedTop
                    || cell.bottomInset != expectedBottom
                    || cell.leadingInset != leadingInset
                    || cell.trailingInset != trailingInset
                    || cell.maxContentWidth != maxContentWidth
                cell.topInset = expectedTop
                cell.bottomInset = expectedBottom
                cell.leadingInset = leadingInset
                cell.trailingInset = trailingInset
                cell.maxContentWidth = maxContentWidth
                if insetChanged { cell.needsLayout = true }

                let needsBodyUpdate = cell.renderedRow != item
                    || abs(cell.renderedWidth - contentWidth) > 0.5
                    || cell.renderedColorScheme != colorScheme
                cell.rowID = AnyHashable(item.id)
                cell.renderedRow = item
                cell.renderedWidth = contentWidth
                cell.renderedColorScheme = colorScheme
                if needsBodyUpdate {
                    isUpdatingCell = true
                    cell.hostingController.rootView = makeCellBody(for: item, width: contentWidth)
                    isUpdatingCell = false
                }
            } else {
                isUpdatingCell = true
                cell = Cell(rootView: makeCellBody(for: item, width: contentWidth))
                isUpdatingCell = false
                cell.identifier = ChatTranscriptLayoutConstants.rowCellID
                cell.topInset = expectedTop
                cell.bottomInset = expectedBottom
                cell.leadingInset = leadingInset
                cell.trailingInset = trailingInset
                cell.maxContentWidth = maxContentWidth
                cell.rowID = AnyHashable(item.id)
                cell.renderedRow = item
                cell.renderedWidth = contentWidth
                cell.renderedColorScheme = colorScheme
            }

            if contentWidth > 0 && heightCache[item.id] == nil {
                let previous = unmeasuredHeight(forRow: row)
                let measured = cell.measureContentHeight(forWidth: contentWidth)
                heightCache[item.id] = measured
                estimatedHeightCache.removeValue(forKey: item.id)
                if abs(measured - previous) > 0.5 {
                    pendingRealizedHeightRows.insert(row)
                    scheduleAsyncHeightFlush()
                }
            }

            installLayoutObserver(on: cell, rowID: item.id)
            return cell
        }

        // MARK: - Bounded Idle Premeasurement & Prewarm

        private var canRunIdlePremeasure: Bool {
            guard !tracker.isUserInteracting,
                  animationMode == .none,
                  !adjustingClip,
                  !isUpdatingCell,
                  !isFlushingHeights,
                  !needsInitialBottomAlignment,
                  !hasPendingHeightRows,
                  keyboardActive,
                  !rows.isEmpty,
                  let scrollView,
                  let window = scrollView.window,
                  window.isVisible,
                  currentContentWidth > 0 else {
                return false
            }
            return true
        }

        private func scheduleIdlePremeasure(initial: Bool) {
            cancelIdlePremeasure()
            guard !tracker.isUserInteracting,
                  animationMode == .none,
                  !needsInitialBottomAlignment,
                  keyboardActive,
                  !rows.isEmpty,
                  let scrollView,
                  scrollView.window?.isVisible == true,
                  currentContentWidth > 0 else {
                return
            }
            let delayMs = initial
                ? ChatTranscriptLayoutConstants.idlePremeasureInitialDelayMs
                : ChatTranscriptLayoutConstants.idlePremeasureBatchDelayMs
            idlePremeasureTask = Task(priority: .utility) { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self else { return }
                self.runIdlePremeasureStep()
            }
        }

        private func measureOffscreenHeight(for row: Row, contentWidth: CGFloat) -> CGFloat {
            let body = makeCellBody(for: row, width: contentWidth)
            let cell: Cell
            if let existing = premeasureCell {
                cell = existing
                isUpdatingCell = true
                cell.hostingController.rootView = body
                isUpdatingCell = false
            } else {
                isUpdatingCell = true
                cell = Cell(rootView: body)
                isUpdatingCell = false
                premeasureCell = cell
            }
            cell.rowID = AnyHashable(row.id)
            cell.renderedRow = row
            cell.renderedWidth = contentWidth
            cell.renderedColorScheme = colorScheme
            return cell.measureContentHeight(forWidth: contentWidth)
        }

        private func runIdlePremeasureStep() {
            idlePremeasureTask = nil
            guard canRunIdlePremeasure, let scrollView, let tableView else { return }

            let contentWidth = currentContentWidth
            guard contentWidth > 0 else { return }

            let visibleRange = tableView.rows(in: scrollView.documentVisibleRect)
            guard visibleRange.length > 0, visibleRange.location != NSNotFound else { return }
            let clampedLower = max(0, min(rows.count, visibleRange.location))
            let clampedUpper = max(clampedLower, min(rows.count, visibleRange.location + visibleRange.length))
            let visibleRows = clampedLower..<clampedUpper

            let candidates = IdlePremeasurePlanner.selectRows(
                visibleRows: visibleRows,
                totalRows: rows.count,
                isCached: { self.heightCache[self.rows[$0].id] != nil },
                budget: ChatTranscriptLayoutConstants.idlePremeasureMaxRowsPerBatch,
                maxAboveDistance: ChatTranscriptLayoutConstants.idlePremeasureMaxAboveDistance,
                maxBelowDistance: ChatTranscriptLayoutConstants.idlePremeasureMaxBelowDistance
            )
            guard !candidates.isEmpty else { return }

            let metricStartTime: CFTimeInterval? = onLayoutMetric != nil ? metricClock() : nil
            let startNs = DispatchTime.now().uptimeNanoseconds
            var changedHeights = IndexSet()
            var measuredAny = false

            for rowIndex in candidates {
                if measuredAny {
                    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
                    if elapsedMs >= ChatTranscriptLayoutConstants.idlePremeasureBudgetMs {
                        break
                    }
                }
                guard rowIndex < rows.count else { continue }
                let row = rows[rowIndex]
                guard heightCache[row.id] == nil else { continue }

                if let onPrewarm, prewarmedIDs.insert(row.id).inserted {
                    onPrewarm(row)
                }

                let previous = unmeasuredHeight(forRow: rowIndex)
                let measured = measureOffscreenHeight(for: row, contentWidth: contentWidth)
                heightCache[row.id] = measured
                estimatedHeightCache.removeValue(forKey: row.id)
                measuredAny = true

                if abs(measured - previous) > 0.5 {
                    changedHeights.insert(rowIndex)
                }
            }

            // Look ahead slightly to kick off background prewarming for the next idle batch.
            if let onPrewarm {
                let lookahead = IdlePremeasurePlanner.selectRows(
                    visibleRows: visibleRows,
                    totalRows: rows.count,
                    isCached: { self.heightCache[self.rows[$0].id] != nil },
                    budget: ChatTranscriptLayoutConstants.idlePremeasureLookaheadPrewarmCount,
                    maxAboveDistance: ChatTranscriptLayoutConstants.idlePremeasureMaxAboveDistance,
                    maxBelowDistance: ChatTranscriptLayoutConstants.idlePremeasureMaxBelowDistance
                )
                for rowIndex in lookahead where rowIndex < rows.count {
                    let row = rows[rowIndex]
                    if prewarmedIDs.insert(row.id).inserted {
                        onPrewarm(row)
                    }
                }
            }

            if !changedHeights.isEmpty {
                applyHeightChanges(changedHeights, preserveVisualAnchor: true, isFirstRealization: false)
            }

            if let metricStartTime {
                let elapsedMs = (metricClock() - metricStartTime) * 1_000.0
                emitLayoutMetric(frameMs: elapsedMs)
            }

            let remaining = IdlePremeasurePlanner.selectRows(
                visibleRows: visibleRows,
                totalRows: rows.count,
                isCached: { self.heightCache[self.rows[$0].id] != nil },
                budget: 1,
                maxAboveDistance: ChatTranscriptLayoutConstants.idlePremeasureMaxAboveDistance,
                maxBelowDistance: ChatTranscriptLayoutConstants.idlePremeasureMaxBelowDistance
            )
            if !remaining.isEmpty && canRunIdlePremeasure {
                scheduleIdlePremeasure(initial: false)
            }
        }

        // MARK: - Scroll Notifications

        @objc private func willStartLiveScroll(_ notification: Notification) {
            guard let scrollView else { return }
            cancelAnimation()
            cancelDiscreteQuietAndGesture()
            cancelIdlePremeasure()
            requestedOlder = false
            onUserScrollStart?()
            tracker.beginLiveScroll(
                offset: scrollView.contentView.bounds.minY,
                contentHeight: contentTotalHeight,
                viewportHeight: scrollView.contentView.bounds.height,
                tailMeasured: isTailMeasured
            )
            refreshJumpControl()
            updateTrackedRowVisibility()
        }

        @objc private func didLiveScroll(_ notification: Notification) {
            guard let scrollView else { return }
            cancelAnimation()
            cancelIdlePremeasure()
            onUserScrollStart?()
            let offset = scrollView.contentView.bounds.minY
            if let loadOlder, !requestedOlder, offset < tracker.lastOffset, offset <= 120 {
                requestedOlder = true
                tracker.hold()
                loadOlder()
            }
            tracker.didLiveScroll(
                offset: scrollView.contentView.bounds.minY,
                contentHeight: contentTotalHeight,
                viewportHeight: scrollView.contentView.bounds.height,
                tailMeasured: isTailMeasured
            )
            refreshJumpControl()
            emitActiveRowsSnapshot()
            updateTrackedRowVisibility()
        }

        @objc private func didEndLiveScroll(_ notification: Notification) {
            guard let scrollView else { return }
            if hasPendingHeightRows {
                flushPendingHeights()
            }
            let needsCatchUp = tracker.endLiveScroll(
                offset: scrollView.contentView.bounds.minY,
                contentHeight: contentTotalHeight,
                viewportHeight: scrollView.contentView.bounds.height,
                tailMeasured: isTailMeasured
            )
            if needsCatchUp {
                advanceFollowTowardTarget()
            } else {
                refreshJumpControl()
            }
            emitActiveRowsSnapshot()
            updateTrackedRowVisibility()
            scheduleIdlePremeasure(initial: true)
        }

        @objc private func boundsDidChange(_ notification: Notification) {
            guard !adjustingClip, !tracker.isLiveScrolling, let scrollView else { return }
            let previousState = tracker.state
            let previousOffset = tracker.lastOffset
            let nextOffset = scrollView.contentView.bounds.minY
            let contentH = contentTotalHeight
            let viewportH = scrollView.contentView.bounds.height
            let maxY = max(0, contentH - viewportH)
            let shrunk = contentH < tracker.lastContentHeight - 0.5 || viewportH > tracker.lastViewportHeight + 0.5
            if nextOffset < min(previousOffset, maxY) - 0.001 {
                cancelAnimation()
                onUserScrollStart?()
            } else if !shrunk && abs(nextOffset - previousOffset) > 0.001 {
                // Non-live downward manual scroll also advances navigation generation so stale send receipts yield.
                onUserScrollStart?()
            }
            tracker.didNonLiveBoundsChange(
                offset: nextOffset,
                contentHeight: contentH,
                viewportHeight: viewportH,
                tailMeasured: isTailMeasured,
                deferReattachUntilQuiet: true
            )
            if tracker.isDiscreteUserGestureActive && !tracker.isScrollbarDragging {
                scheduleDiscreteQuietEnd()
            } else if previousState == .attached && !tracker.following {
                cancelAnimation()
            }
            refreshJumpControl()
            updateTrackedRowVisibility()
            scheduleIdlePremeasure(initial: true)
        }
    }
}
