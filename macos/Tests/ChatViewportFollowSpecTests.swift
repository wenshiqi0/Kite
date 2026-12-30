import AppKit
import QuartzCore
import SwiftUI
import XCTest
@testable import Kite

/// Automated acceptance suite for `docs/spec/client-interaction.md` §5.8 (F1–F9):
/// detached zero-perception downward accumulation, canonical 24/48 follow-zone hysteresis,
/// 64 ms exponential smooth follow, explicit return, confirmed-send generation guard, and Reduced Motion.
final class ChatViewportFollowSpecTests: XCTestCase {
    // MARK: - F1: Zero-Threshold Immediate Upward Detach

    func testF1ZeroThresholdUpwardInputDetachesImmediatelyEvenInsideEnterZone() {
        let scope = ChatTranscriptScope(host: "h1", conversation: "f1")
        let tracker = ChatTailTracker()
        tracker.reset(scope: scope)
        tracker.syncGeometry(offset: 2_600, contentHeight: 3_000, viewportHeight: 400)
        XCTAssertEqual(tracker.state, .attached)
        let gen0 = tracker.navigationGeneration

        // Even 0.1pt upward inside D <= 24 immediately detaches on live scroll.
        tracker.beginLiveScroll(offset: 2_600, contentHeight: 3_000, viewportHeight: 400)
        tracker.didLiveScroll(offset: 2_599.9, contentHeight: 3_000, viewportHeight: 400)
        XCTAssertEqual(tracker.state, .detached, "0.1pt upward live scroll must detach immediately")
        XCTAssertFalse(tracker.following)
        XCTAssertGreaterThan(tracker.navigationGeneration, gen0)
        _ = tracker.endLiveScroll(offset: 2_599.9, contentHeight: 3_000, viewportHeight: 400)
        XCTAssertEqual(tracker.state, .detached)

        // Direct upward input interception (wheel / keyboard / scrollbar) detaches from exact bottom.
        tracker.jump()
        tracker.syncGeometry(offset: 2_600, contentHeight: 3_000, viewportHeight: 400)
        tracker.noteIntentionalUpwardInput()
        XCTAssertEqual(tracker.state, .detached)
        XCTAssertFalse(tracker.reattachEligible)

        // Non-live bounds change upward by 0.1pt detaches immediately.
        tracker.jump()
        tracker.syncGeometry(offset: 2_600, contentHeight: 3_000, viewportHeight: 400)
        tracker.didNonLiveBoundsChange(offset: 2_599.9, contentHeight: 3_000, viewportHeight: 400)
        XCTAssertEqual(tracker.state, .detached)

        // Discrete wheel / keyboard upward detaches immediately.
        tracker.jump()
        tracker.syncGeometry(offset: 2_600, contentHeight: 3_000, viewportHeight: 400)
        tracker.recordDiscreteUserScroll(direction: .towardEarlier, offset: 2_599.9, contentHeight: 3_000, viewportHeight: 400)
        XCTAssertEqual(tracker.state, .detached)
    }

    // MARK: - F2: Canonical 24/48 Directional Hysteresis Boundaries (23.99 / 24 / 24.01 / 48 / 48.01)

    func testF2DirectionalFollowZoneHysteresisExactBoundariesAndUnmeasuredTail() {
        let scope = ChatTranscriptScope(host: "h1", conversation: "f2")
        let contentH: CGFloat = 3_400
        let viewportH: CGFloat = 400
        let maxOff: CGFloat = 3_000 // D = maxOff - offset

        // Approaching only to D = 24.01 must NOT become eligible or reattach on release.
        do {
            let tracker = ChatTailTracker()
            tracker.reset(scope: scope)
            tracker.hold()
            tracker.syncGeometry(offset: 2_000, contentHeight: contentH, viewportHeight: viewportH)
            tracker.beginLiveScroll(offset: 2_000, contentHeight: contentH, viewportHeight: viewportH)
            tracker.didLiveScroll(offset: maxOff - 24.01, contentHeight: contentH, viewportHeight: viewportH)
            XCTAssertFalse(tracker.reattachEligible, "D = 24.01 must not enter follow zone")
            XCTAssertFalse(tracker.endLiveScroll(offset: maxOff - 24.01, contentHeight: contentH, viewportHeight: viewportH))
            XCTAssertEqual(tracker.state, .detached)
        }

        // Entering D = 24.00 and D = 23.99 becomes eligible; retreating to 24.01 and 48.00 preserves eligibility;
        // retreating to 48.01 clears eligibility!
        for enterD in [CGFloat(24.0), CGFloat(23.99)] {
            let tracker = ChatTailTracker()
            tracker.reset(scope: scope)
            tracker.hold()
            tracker.syncGeometry(offset: 2_000, contentHeight: contentH, viewportHeight: viewportH)

            tracker.beginLiveScroll(offset: 2_000, contentHeight: contentH, viewportHeight: viewportH)
            tracker.didLiveScroll(offset: maxOff - enterD, contentHeight: contentH, viewportHeight: viewportH)
            XCTAssertTrue(tracker.reattachEligible, "D = \(enterD) must mark reattachEligible")
            XCTAssertEqual(tracker.state, .detached, "Must wait until gesture end to reattach")

            // Retreat into hysteresis band (24, 48] at 24.01 and 48.0 -> eligibility preserved!
            tracker.didLiveScroll(offset: maxOff - 24.01, contentHeight: contentH, viewportHeight: viewportH)
            XCTAssertTrue(tracker.reattachEligible, "D = 24.01 inside hysteresis band must preserve eligibility")
            tracker.didLiveScroll(offset: maxOff - 48.0, contentHeight: contentH, viewportHeight: viewportH)
            XCTAssertTrue(tracker.reattachEligible, "D = 48.00 boundary must still preserve eligibility")

            // Releasing at D = 48.0 while eligible reattaches!
            let needsCatchUp = tracker.endLiveScroll(offset: maxOff - 48.0, contentHeight: contentH, viewportHeight: viewportH)
            XCTAssertEqual(tracker.state, .attached)
            XCTAssertTrue(needsCatchUp)

            // Separate gesture: enter D <= 24, then retreat to D = 48.01 -> clears eligibility -> stays detached!
            tracker.hold()
            tracker.syncGeometry(offset: 2_000, contentHeight: contentH, viewportHeight: viewportH)
            tracker.beginLiveScroll(offset: 2_000, contentHeight: contentH, viewportHeight: viewportH)
            tracker.didLiveScroll(offset: maxOff - enterD, contentHeight: contentH, viewportHeight: viewportH)
            XCTAssertTrue(tracker.reattachEligible)
            tracker.didLiveScroll(offset: maxOff - 48.01, contentHeight: contentH, viewportHeight: viewportH)
            XCTAssertFalse(tracker.reattachEligible, "D = 48.01 must leave follow hysteresis zone")
            XCTAssertFalse(tracker.endLiveScroll(offset: maxOff - 48.01, contentHeight: contentH, viewportHeight: viewportH))
            XCTAssertEqual(tracker.state, .detached)
        }

        // Unmeasured tail must be treated as unknown and never falsely reattach even if offset looks close to maxOff.
        do {
            let tracker = ChatTailTracker()
            tracker.reset(scope: scope)
            tracker.hold()
            tracker.syncGeometry(offset: 2_000, contentHeight: contentH, viewportHeight: viewportH, tailMeasured: false)
            tracker.beginLiveScroll(offset: 2_000, contentHeight: contentH, viewportHeight: viewportH, tailMeasured: false)
            tracker.didLiveScroll(offset: maxOff - 10, contentHeight: contentH, viewportHeight: viewportH, tailMeasured: false)
            XCTAssertNil(tracker.distanceToBottom)
            XCTAssertFalse(tracker.reattachEligible)
            XCTAssertFalse(tracker.endLiveScroll(offset: maxOff - 10, contentHeight: contentH, viewportHeight: viewportH, tailMeasured: false))
            XCTAssertEqual(tracker.state, .detached)
        }

        // Discrete scroll (mouse wheel / keyboard) follows identical 24/48 hysteresis and attaches on quiet end.
        do {
            let tracker = ChatTailTracker()
            tracker.reset(scope: scope)
            tracker.hold()
            tracker.syncGeometry(offset: 2_000, contentHeight: contentH, viewportHeight: viewportH)
            tracker.recordDiscreteUserScroll(direction: .towardLatest, offset: maxOff - 20, contentHeight: contentH, viewportHeight: viewportH)
            XCTAssertTrue(tracker.reattachEligible)
            XCTAssertEqual(tracker.state, .detached, "Discrete scroll must wait for 80 ms quiet end before attaching")
            let needsCatchUp = tracker.endDiscreteUserScroll(offset: maxOff - 20, contentHeight: contentH, viewportHeight: viewportH)
            XCTAssertEqual(tracker.state, .attached)
            XCTAssertTrue(needsCatchUp)

            // Clicking `回到最新` (`jump()`) during the 80 ms discrete quiet window must clear `isDiscreteUserGestureActive`!
            tracker.hold()
            tracker.recordDiscreteUserScroll(direction: .towardLatest, offset: maxOff - 120, contentHeight: contentH, viewportHeight: viewportH)
            XCTAssertTrue(tracker.isDiscreteUserGestureActive)
            tracker.jump()
            XCTAssertEqual(tracker.state, .attached)
            XCTAssertFalse(tracker.isDiscreteUserGestureActive, "jump() during discrete quiet window must not leave gesture stuck")
        }

        // Passive hysteresis: armed gesture moving D = 20 -> 55 (via passive growth) -> 35 MUST clear eligibility at 55
        // and stay Detached upon release at D = 35!
        do {
            let tracker = ChatTailTracker()
            tracker.reset(scope: scope)
            tracker.hold()
            tracker.syncGeometry(offset: 2_000, contentHeight: contentH, viewportHeight: viewportH)
            tracker.beginLiveScroll(offset: 2_000, contentHeight: contentH, viewportHeight: viewportH)
            tracker.didLiveScroll(offset: maxOff - 20, contentHeight: contentH, viewportHeight: viewportH)
            XCTAssertTrue(tracker.reattachEligible, "Armed at D = 20")

            // Passive content growth pushes D from 20 -> 55 (> 48)!
            tracker.syncGeometry(offset: maxOff - 20, contentHeight: contentH + 35, viewportHeight: viewportH)
            XCTAssertFalse(tracker.reattachEligible, "Passive growth past D > 48 must clear reattach eligibility")

            // Later moving into D = 35 (inside 24..48 without re-entering <= 24) must keep eligibility false!
            tracker.didLiveScroll(offset: maxOff, contentHeight: contentH + 35, viewportHeight: viewportH) // D = 35
            XCTAssertFalse(tracker.reattachEligible)
            XCTAssertFalse(tracker.endLiveScroll(offset: maxOff, contentHeight: contentH + 35, viewportHeight: viewportH))
            XCTAssertEqual(tracker.state, .detached)
        }
    }

    // MARK: - F3: Transient Non-Scrollability & Jump Pill Physical Pixel Visibility

    func testF3TransientNonScrollabilityPreservesDetachedStateAndOffersJumpRules() {
        let tracker = ChatTailTracker()
        tracker.reset(scope: ChatTranscriptScope(host: "h1", conversation: "f3"))
        tracker.setBackingScale(2.0) // 1 physical px = 0.5 pt
        tracker.hold()
        tracker.syncGeometry(offset: 500, contentHeight: 1_200, viewportHeight: 400)
        XCTAssertEqual(tracker.state, .detached)
        XCTAssertTrue(tracker.offersJump)

        // Content shrinks so H <= V (transiently non-scrollable, maxOffset == 0):
        // offersJump hides, but state MUST remain Detached!
        tracker.didNonLiveBoundsChange(offset: 0, contentHeight: 300, viewportHeight: 400)
        XCTAssertEqual(tracker.state, .detached)
        XCTAssertFalse(tracker.offersJump)

        // Content grows again while passive: MUST stay Detached and re-expose offersJump once >= 1px unseen below.
        tracker.syncGeometry(offset: 0, contentHeight: 400.4, viewportHeight: 400) // 0.4pt < 0.5pt (1px @ 2x)
        XCTAssertEqual(tracker.state, .detached)
        XCTAssertFalse(tracker.offersJump)

        tracker.syncGeometry(offset: 0, contentHeight: 400.6, viewportHeight: 400) // 0.6pt >= 0.5pt (1px @ 2x)
        XCTAssertEqual(tracker.state, .detached)
        XCTAssertTrue(tracker.offersJump)

        // Transient invalid viewport measurement (height == 0) preserves previous offersJump visibility.
        tracker.syncGeometry(offset: 0, contentHeight: 400.6, viewportHeight: 0)
        XCTAssertTrue(tracker.offersJump)
        XCTAssertEqual(tracker.state, .detached)

        // Unmeasured tail (`!tailMeasured`) must preserve previous `offersJump` visibility (NOT flip false -> true
        // from estimated geometry!).
        let unmeasuredTracker = ChatTailTracker()
        unmeasuredTracker.reset(scope: ChatTranscriptScope(host: "h1", conversation: "f3-unmeasured"))
        unmeasuredTracker.setBackingScale(2.0)
        unmeasuredTracker.hold()
        unmeasuredTracker.syncGeometry(offset: 0, contentHeight: 300, viewportHeight: 400, tailMeasured: true)
        XCTAssertFalse(unmeasuredTracker.offersJump)
        unmeasuredTracker.syncGeometry(offset: 0, contentHeight: 1_200, viewportHeight: 400, tailMeasured: false)
        XCTAssertFalse(unmeasuredTracker.offersJump, "Unmeasured tail must preserve prior false visibility instead of flipping on estimates")
        unmeasuredTracker.syncGeometry(offset: 0, contentHeight: 1_200, viewportHeight: 400, tailMeasured: true)
        XCTAssertTrue(unmeasuredTracker.offersJump, "Once tail is measured with unseen content below, offersJump becomes true")
    }

    // MARK: - F2b: Real Mounted Production 80 ms Discrete Timer, Timer Restart & Scrollbar Pre-Movement Detach

    @MainActor
    func testF2MountedDiscrete80msTimerRestartAndScrollbarPreMovementDetach() async throws {
        // 1. Mounted discrete wheel into D <= 24: must stay Detached before 80 ms, survive a second discrete
        //    tick restarting the 80 ms timer without losing `reattachEligible`, and reattach after 80 ms quiet!
        let model = DetachedDriftModel()
        model.reducedMotion = false
        let (hosting, window) = presentTranscriptFixture(DetachedDriftTranscript(model: model))
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected F2b initial layout", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }
        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)

        func currentMaxY() -> CGFloat {
            let total = tableView.rect(ofRow: tableView.numberOfRows - 1).maxY
            return max(0, total - scrollView.contentView.bounds.height)
        }

        // Scroll up well into detached region (D ≈ 120) and wait for quiet.
        let detachedStart = max(0, currentMaxY() - 120)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: detachedStart))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Task.sleep(for: .milliseconds(120))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertFalse(transcriptAtLatest(scrollView))

        // Scroll downward into D = 20 (inside the <= 24 enter zone), triggering the production
        // `boundsDidChange` -> `didNonLiveBoundsChange(..., deferReattachUntilQuiet: true)` -> 80 ms timer!
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, currentMaxY() - 20)))
        scrollView.reflectScrolledClipView(scrollView.contentView)

        // At 25 ms (< 80 ms): must still be Detached (not yet snapped to bottom).
        // Send a REAL discrete downward scrollWheel event (empty phase & momentumPhase) to exercise
        // `onDiscreteScrollWillMove` -> `cancelDiscreteQuietTimerOnly()` -> `onDiscreteScrollDidMove`
        // -> `scheduleDiscreteQuietEnd()`. Previously restarting the timer wiped `reattachEligible`!
        try await Task.sleep(for: .milliseconds(25))
        let distanceBeforeQuiet = currentMaxY() - scrollView.contentView.bounds.minY
        XCTAssertGreaterThan(distanceBeforeQuiet, 10.0, "Must not snap to bottom before the 80 ms quiet timeout expires")
        if let wheel2 = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -2, wheel2: 0, wheel3: 0) {
            if let primaryScreen = NSScreen.screens.first {
                let center = NSPoint(x: scrollView.bounds.midX, y: scrollView.bounds.midY)
                let loc = window.convertPoint(toScreen: scrollView.convert(center, to: nil))
                wheel2.location = CGPoint(x: loc.x, y: primaryScreen.frame.maxY - loc.y)
            }
            if let nsWheel2 = NSEvent(cgEvent: wheel2) {
                scrollView.scrollWheel(with: nsWheel2)
            }
        }
        // Also step downward slightly via non-live scroll to D = 16 (restarting the 80 ms timer again)
        // and confirm still Detached 30 ms later (< 80 ms since last event).
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, currentMaxY() - 16)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertGreaterThan(currentMaxY() - scrollView.contentView.bounds.minY, 8.0,
                             "Timer restart must delay reattach by a fresh 80 ms quiet window")

        // After the 80 ms quiet window + smooth catch-up, viewport MUST reattach and settle to latest!
        try await waitForLayout(hosting, describing: "Expected discrete scroll into D <= 24 to reattach after 80 ms quiet", every: .milliseconds(20)) {
            transcriptAtLatest(scrollView)
        }
        XCTAssertTrue(transcriptAtLatest(scrollView))

        // Confirm Attached state genuinely follows subsequent tail growth!
        model.rows.append(DetachedDriftRow(id: 87_001, height: 120, text: "Growth after discrete reattach"))
        try await waitForLayout(hosting, describing: "Expected reattached viewport to follow new tail row", every: .milliseconds(20)) {
            transcriptAtLatest(scrollView)
        }

        // 2. Scrollbar thumb upward drag / track click pre-movement detach:
        //    Force legacy visible scroller so `.knob` & `.knobSlot` rects are populated even headless,
        //    then verify upward `.knobSlot` click detaches BEFORE movement so tail growth stays Detached!
        scrollView.scrollerStyle = .legacy
        scrollView.autohidesScrollers = false
        scrollView.layoutSubtreeIfNeeded()
        let scroller = try XCTUnwrap(scrollView.verticalScroller)
        let knobRect = scroller.rect(for: .knob)
        XCTAssertFalse(knobRect.isEmpty, "Legacy vertical scroller must expose knob geometry")
        XCTAssertGreaterThan(knobRect.minY, 4, "Settled bottom knob must sit below top of track")
        let abovePointInScroller = NSPoint(x: scroller.bounds.midX, y: max(2, knobRect.minY * 0.5))
        let windowPoint = scroller.convert(abovePointInScroller, to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: windowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: windowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        ))
        XCTAssertTrue(
            [NSScroller.Part.decrementPage, .knobSlot].contains(scroller.testPart(windowPoint)),
            "testPart must use window coordinates to recognize track above knob (got \(scroller.testPart(windowPoint)))"
        )
        NSApp.postEvent(up, atStart: true)
        scroller.mouseDown(with: click)
        let offsetAfterTrackClick = scrollView.contentView.bounds.minY
        model.rows.append(DetachedDriftRow(id: 88_001, height: 140, text: "Growth after track click"))
        try await Task.sleep(for: .milliseconds(80))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(scrollView.contentView.bounds.minY, offsetAfterTrackClick, accuracy: 1.0,
                       "Upward scrollbar track click must detach so new tail content does not pull viewport down")
        XCTAssertFalse(transcriptAtLatest(scrollView))

        // 3. Re-attach and verify ZERO-THRESHOLD upward thumb drag (even 0.00001 floatValue decrease < 0.0001)
        //    detaches BEFORE clipView moves!
        model.confirmedSendReturn = ChatConfirmedSendReturn(
            id: 99,
            host: "fixture",
            conversation: "f4-drift",
            destinationGeneration: 1,
            navigationGeneration: model.navigationGeneration
        )
        try await waitForLayout(hosting, describing: "Expected F2b re-attach before knob drag test", every: .milliseconds(15)) {
            transcriptAtLatest(scrollView)
        }
        scrollView.layoutSubtreeIfNeeded()
        let freshKnobRect = scroller.rect(for: .knob)
        let knobCenterWindow = scroller.convert(NSPoint(x: freshKnobRect.midX, y: freshKnobRect.midY), to: nil)
        XCTAssertEqual(scroller.testPart(knobCenterWindow), .knob)
        let dragUpWindow = NSPoint(x: knobCenterWindow.x, y: knobCenterWindow.y + 1.0) // non-flipped window Y up = upward drag!
        let knobDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: knobCenterWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 10,
            clickCount: 1,
            pressure: 1
        ))
        let knobDrag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: dragUpWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.005,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 11,
            clickCount: 1,
            pressure: 1
        ))
        let knobUp = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: dragUpWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 12,
            clickCount: 1,
            pressure: 0
        ))
        NSApp.postEvent(knobUp, atStart: true)
        NSApp.postEvent(knobDrag, atStart: true)
        scroller.mouseDown(with: knobDown)
        let offsetAfterKnobDrag = scrollView.contentView.bounds.minY
        model.rows.append(DetachedDriftRow(id: 88_002, height: 140, text: "Growth after upward knob drag"))
        try await Task.sleep(for: .milliseconds(80))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(scrollView.contentView.bounds.minY, offsetAfterKnobDrag, accuracy: 1.0,
                       "Tiny upward scrollbar thumb drag must detach immediately with zero threshold")
        XCTAssertFalse(transcriptAtLatest(scrollView))
    }

    // MARK: - F4b: Simultaneous Width + Height Resize While Attached Settled at Bottom

    @MainActor
    func testF4SimultaneousWidthAndHeightResizeWhileAttachedKeepsSettledBottomWithoutArtificialLag() async throws {
        let model = DetachedDriftModel()
        model.reducedMotion = false
        let (hosting, window) = presentTranscriptFixture(DetachedDriftTranscript(model: model))
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected F4b initial settled layout", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }
        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        XCTAssertTrue(transcriptAtLatest(scrollView))

        // Shrink BOTH width and height simultaneously in one atomic resize (e.g. corner drag).
        // Previously `handleWidthChange` computed `previousLag` using the NEW shrunk viewport height,
        // injecting ~110pt of artificial lag onto a settled bottom!
        let origSize = window.contentLayoutRect.size
        window.setContentSize(NSSize(width: origSize.width - 90, height: origSize.height - 110))
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()

        XCTAssertTrue(
            transcriptAtLatest(scrollView),
            "Simultaneous width+height resize of a settled Attached viewport must stay pinned at bottom with 0 artificial lag"
        )

        // Restore original size simultaneously too and confirm still pinned.
        window.setContentSize(origSize)
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(transcriptAtLatest(scrollView))
    }

    // MARK: - F4: Detached Zero-Perception Downward Accumulation (0.0 px Drift)

    @MainActor
    func testF4DetachedZeroDriftAcrossStreaming100BubblesToolsPrependsAndResize() async throws {
        let model = DetachedDriftModel()
        let (hosting, window) = presentTranscriptFixture(DetachedDriftTranscript(model: model))
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected detached drift fixture initial layout", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }
        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)

        // Scroll up to middle row and detach; lock anchorID to the actual top visible reading row!
        let targetMidY = max(0, tableView.rect(ofRow: 12).minY)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetMidY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Task.sleep(for: .milliseconds(120))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertFalse(transcriptAtLatest(scrollView))

        let visibleAtDetach = tableView.rows(in: scrollView.contentView.bounds)
        let topVisibleIdx = max(0, visibleAtDetach.location)
        let anchorID = model.rows[topVisibleIdx].id
        func currentAnchorViewportY() -> CGFloat? {
            guard let idx = model.rows.firstIndex(where: { $0.id == anchorID }) else { return nil }
            let inset: CGFloat = idx == 0 ? 16 : 0
            return tableView.rect(ofRow: idx).minY + inset - scrollView.contentView.bounds.minY
        }
        let baselineY = try XCTUnwrap(currentAnchorViewportY())

        var maxDriftPx: CGFloat = 0
        var sampledFrames = 0
        let scale = max(1.0, window.backingScaleFactor)
        model.onLayoutPass = {
            guard let y = currentAnchorViewportY() else { return }
            sampledFrames += 1
            maxDriftPx = max(maxDriftPx, abs(y - baselineY) * scale)
        }
        defer { model.onLayoutPass = nil }

        // 1. Continuous streaming growth on tail bubble (20 increments).
        for step in 0..<20 {
            model.rows[model.rows.count - 1].height += 18
            model.rows[model.rows.count - 1].text = "Streaming step \(step)"
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(8))
        }

        // 2. Append 100 new bubbles below the viewport (in batches mimicking live turns & tool cards).
        for batch in 0..<20 {
            for k in 0..<5 {
                let id = 10_000 + batch * 5 + k
                model.rows.append(DetachedDriftRow(id: id, height: k.isMultiple(of: 2) ? 68 : 112, text: "Bubble \(id)"))
            }
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(8))
        }

        // 3. Tool-group update below viewport.
        let toolRowIdx = model.rows.count - 2
        model.rows[toolRowIdx].height += 54
        model.rows[toolRowIdx].text = "Tool expanded"
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(16))

        // 4. 10 head prepends above viewport (with uneven row heights).
        for prependBatch in 0..<10 {
            let prepended = (0..<3).map { k in
                let id = -(prependBatch * 10 + k + 1)
                return DetachedDriftRow(id: id, height: [48, 136, 84][k], text: "Older \(id)")
            }
            model.rows.insert(contentsOf: prepended, at: 0)
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }

        // 5. Viewport height AND width resize (wrapping variable-height top reading message must anchor top content edge with 0.0px drift!).
        let origSize = window.contentLayoutRect.size
        window.setContentSize(NSSize(width: origSize.width, height: origSize.height - 80))
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(25))
        window.setContentSize(NSSize(width: origSize.width - 70, height: origSize.height - 80))
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(25))
        window.setContentSize(origSize)
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(25))

        // 6. Removing row 0 without inserting replacements promotes row 1 to row 0 (+16pt contentInset):
        // Position row 1 at viewportY = +8 (so clip.minY = row1.minY - 8 > 0); after row 0 removal,
        // row 1 becomes row 0 with +16pt topInset -> clip.minY moves to 16 - 8 = +8 (unclamped!),
        // keeping row 1's content top at exact 0.0px drift!
        model.onLayoutPass = nil
        let row1Before = model.rows[1].id
        let row1OriginBefore = tableView.rect(ofRow: 1).minY
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, row1OriginBefore - 8)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Task.sleep(for: .milliseconds(40))
        hosting.layoutSubtreeIfNeeded()
        let row1ContentTopBefore = tableView.rect(ofRow: 1).minY - scrollView.contentView.bounds.minY
        model.rows.removeFirst()
        try await Task.sleep(for: .milliseconds(40))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(model.rows[0].id, row1Before)
        let row0ContentTopAfter = (tableView.rect(ofRow: 0).minY + 16) - scrollView.contentView.bounds.minY
        XCTAssertEqual(row0ContentTopAfter, row1ContentTopBefore, accuracy: 0.5,
                       "Promoting row 1 to row 0 when row 0 is removed must compensate the 16pt top content inset")

        XCTAssertGreaterThan(sampledFrames, 10)
        XCTAssertEqual(maxDriftPx, 0, accuracy: 0.01, "Detached anchor drifted by \(maxDriftPx)px across \(sampledFrames) frames")
        XCTAssertFalse(transcriptAtLatest(scrollView))
    }

    // MARK: - F5: Attached 64 ms Exponential Smooth-Follow Formula (24 / 96 / 320 / 2,000)

    func testF5SmoothFollowCurveMonotonicZeroOvershootAndConvergesAcrossGrowthSizes() {
        for scale in [CGFloat(1.0), CGFloat(2.0)] {
            let tol = ChatTailSmoothMotion.arrivalTolerancePt(backingScale: scale)
            for growth in [CGFloat(24), 96, 320, 2_000] {
                var offset: CGFloat = 1_000
                let target = offset + growth
                var frames = 0
                var arrived = false
                var sawIntermediate = false

                while !arrived && frames < 600 {
                    let prev = offset
                    let step = ChatTailSmoothMotion.smoothFollowStep(
                        presentedOffset: offset,
                        targetBottom: target,
                        elapsedMs: 16.6667,
                        backingScale: scale,
                        reducedMotion: false
                    )
                    offset = step.nextOffset
                    arrived = step.arrived
                    frames += 1

                    XCTAssertGreaterThan(offset, prev, "Must advance strictly monotonically before arrival")
                    XCTAssertLessThanOrEqual(offset, target, "Must never overshoot targetBottom")
                    let maxAllowedAdvance = ChatTailFollowConfig.maxSmoothStepError
                        * CGFloat(1.0 - exp(-16.6667 / ChatTailFollowConfig.smoothTimeConstantMs))
                    XCTAssertLessThanOrEqual(offset - prev, maxAllowedAdvance + 0.001, "Single frame step must respect min(e, 96) cap")
                    if !arrived { sawIntermediate = true }
                }

                XCTAssertTrue(arrived, "Growth \(growth) @ \(scale)x must converge")
                XCTAssertTrue(sawIntermediate, "Growth \(growth) must animate smoothly rather than teleporting")
                XCTAssertEqual(offset, target, accuracy: tol)
            }
        }

        // Verify dt clamp at 33.33 ms on dropped frames (100 ms hitch produces identical step to 33.33 ms).
        let clamped = ChatTailSmoothMotion.smoothFollowStep(presentedOffset: 0, targetBottom: 200, elapsedMs: 100.0)
        let exactCap = ChatTailSmoothMotion.smoothFollowStep(presentedOffset: 0, targetBottom: 200, elapsedMs: 1_000.0 / 30.0)
        XCTAssertEqual(clamped.nextOffset, exactCap.nextOffset, accuracy: 0.0001)
    }

    // MARK: - F6: Mid-Animation Cancel on Intentional Upward Input

    @MainActor
    func testF6MidAnimationCancelStopsSmoothFollowAtCurrentDisplayedPosition() async throws {
        let model = DetachedDriftModel()
        model.reducedMotion = false
        let (hosting, window) = presentTranscriptFixture(DetachedDriftTranscript(model: model))
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected F6 initial layout", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }
        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))

        // Trigger large tail growth (2,000pt) so smooth 64 ms chase is actively mid-flight.
        let startOffset = scrollView.contentView.bounds.minY
        for k in 0..<25 {
            model.rows.append(DetachedDriftRow(id: 50_000 + k, height: 80, text: "Burst \(k)"))
        }
        try await waitForLayout(hosting, describing: "Expected smooth follow to start advancing mid-flight", every: .milliseconds(15)) {
            scrollView.contentView.bounds.minY > startOffset + 10
        }
        let midFlightOffset = scrollView.contentView.bounds.minY
        XCTAssertGreaterThan(midFlightOffset, startOffset + 10)
        XCTAssertFalse(transcriptAtLatest(scrollView), "Should still be mid-flight during 2000pt smooth chase")

        // User sends a REAL pre-movement upward keyboard event (Up Arrow keyDown, keyCode 126) directly to
        // TranscriptScrollView mid-flight -> MUST cancel smooth follow immediately before movement!
        let upKeyEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{F700}",
            charactersIgnoringModifiers: "\u{F700}",
            isARepeat: false,
            keyCode: 126
        ))
        scrollView.keyDown(with: upKeyEvent)
        let offsetAfterKeyCancel = scrollView.contentView.bounds.minY
        try await Task.sleep(for: .milliseconds(180))
        hosting.layoutSubtreeIfNeeded()

        XCTAssertEqual(scrollView.contentView.bounds.minY, offsetAfterKeyCancel, accuracy: 1.0,
                       "Smooth follow must remain cancelled immediately after real upward keyDown input (start=\(startOffset), mid=\(midFlightOffset))")
        XCTAssertFalse(transcriptAtLatest(scrollView))

        // Re-attach cleanly (`回到最新` via confirmed send return) BEFORE testing upward scrollWheel cancel,
        // so the wheel cancel genuinely interrupts a live mid-flight smooth chase (not an already-detached viewport)!
        model.confirmedSendReturn = ChatConfirmedSendReturn(
            id: 1,
            host: "fixture",
            conversation: "f4-drift",
            destinationGeneration: 1,
            navigationGeneration: model.navigationGeneration
        )
        try await waitForLayout(hosting, describing: "Expected F6 re-attach before wheel cancel", every: .milliseconds(15)) {
            transcriptAtLatest(scrollView)
        }
        XCTAssertTrue(transcriptAtLatest(scrollView))

        // Trigger a second large tail burst (2,000pt) so smooth 64 ms chase is actively mid-flight again!
        let secondStartOffset = scrollView.contentView.bounds.minY
        for k in 0..<25 {
            model.rows.append(DetachedDriftRow(id: 55_000 + k, height: 80, text: "Second burst \(k)"))
        }
        try await waitForLayout(hosting, describing: "Expected second smooth follow mid-flight before wheel cancel", every: .milliseconds(15)) {
            scrollView.contentView.bounds.minY > secondStartOffset + 10
        }
        XCTAssertFalse(transcriptAtLatest(scrollView), "Second smooth chase must be actively mid-flight before wheel cancel")

        // Dispatch a real pre-movement upward scrollWheel event (even tiny 1-pixel upward delta) mid-flight ->
        // MUST immediately cancel smooth follow at current displayed position!
        if let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 1, wheel2: 0, wheel3: 0),
           let nsWheel = NSEvent(cgEvent: wheel) {
            scrollView.scrollWheel(with: nsWheel)
        }
        let afterWheelOffset = scrollView.contentView.bounds.minY
        try await Task.sleep(for: .milliseconds(180))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(scrollView.contentView.bounds.minY, afterWheelOffset, accuracy: 1.0,
                       "Smooth follow must stop immediately after real upward scrollWheel mid-flight")
        XCTAssertFalse(transcriptAtLatest(scrollView))
    }

    // MARK: - F7 & F8: Explicit Return Curve & Confirmed Send Generation Guard

    func testF7ExplicitReturnCurveAndThresholds() {
        // Distance <= min(320, V) with measured tail and normal motion animates over 180 ms cubic ease-out.
        XCTAssertTrue(ChatTailSmoothMotion.shouldAnimateExplicitReturn(distance: 280, viewportHeight: 500, tailMeasured: true, reducedMotion: false))
        XCTAssertTrue(ChatTailSmoothMotion.shouldAnimateExplicitReturn(distance: 320, viewportHeight: 500, tailMeasured: true, reducedMotion: false))
        XCTAssertFalse(ChatTailSmoothMotion.shouldAnimateExplicitReturn(distance: 321, viewportHeight: 500, tailMeasured: true, reducedMotion: false))
        XCTAssertFalse(ChatTailSmoothMotion.shouldAnimateExplicitReturn(distance: 260, viewportHeight: 240, tailMeasured: true, reducedMotion: false))
        XCTAssertFalse(ChatTailSmoothMotion.shouldAnimateExplicitReturn(distance: 100, viewportHeight: 500, tailMeasured: false, reducedMotion: false))
        XCTAssertFalse(ChatTailSmoothMotion.shouldAnimateExplicitReturn(distance: 100, viewportHeight: 500, tailMeasured: true, reducedMotion: true))

        // Verify 1 - (1 - t)^3 curve at t = 0, 0.5, 1.0.
        let s0 = ChatTailSmoothMotion.explicitReturnOffset(startOffset: 100, targetBottom: 300, elapsedMs: 0)
        XCTAssertEqual(s0.offset, 100, accuracy: 0.001)
        XCTAssertFalse(s0.finished)

        let sHalf = ChatTailSmoothMotion.explicitReturnOffset(startOffset: 100, targetBottom: 300, elapsedMs: 90)
        XCTAssertEqual(sHalf.offset, 100 + 200 * 0.875, accuracy: 0.001) // 1 - 0.5^3 = 0.875
        XCTAssertFalse(sHalf.finished)

        let sEnd = ChatTailSmoothMotion.explicitReturnOffset(startOffset: 100, targetBottom: 300, elapsedMs: 180)
        XCTAssertEqual(sEnd.offset, 300, accuracy: 0.001)
        XCTAssertTrue(sEnd.finished)
    }

    @MainActor
    func testF8ConfirmedSendReturnGuardIgnoresSendingFailureManualNavAndScopeSwitch() async throws {
        // 1. Direct tracker guard checks.
        let scopeA = ChatTranscriptScope(host: "h1", conversation: "conv-a")
        let scopeB = ChatTranscriptScope(host: "h1", conversation: "conv-b")
        let tracker = ChatTailTracker()
        tracker.reset(scope: scopeA)
        tracker.hold()
        let genWhenSent = tracker.navigationGeneration

        // Stale scope rejected.
        let wrongScopeIntent = ChatConfirmedSendReturn(id: 1, host: "h1", conversation: "conv-b", destinationGeneration: 1, navigationGeneration: genWhenSent)
        XCTAssertFalse(tracker.applyConfirmedSendReturn(wrongScopeIntent, currentScope: scopeA))
        XCTAssertEqual(tracker.state, .detached)

        // Newer manual navigation invalidates in-flight send receipt.
        tracker.noteIntentionalUpwardInput()
        let staleNavIntent = ChatConfirmedSendReturn(id: 2, host: "h1", conversation: "conv-a", destinationGeneration: 1, navigationGeneration: genWhenSent)
        XCTAssertFalse(tracker.applyConfirmedSendReturn(staleNavIntent, currentScope: scopeA))
        XCTAssertEqual(tracker.state, .detached)

        // Matching scope + generation reattaches.
        let validIntent = ChatConfirmedSendReturn(id: 3, host: "h1", conversation: "conv-a", destinationGeneration: 1, navigationGeneration: tracker.navigationGeneration)
        XCTAssertTrue(tracker.applyConfirmedSendReturn(validIntent, currentScope: scopeA))
        XCTAssertEqual(tracker.state, .attached)
        XCTAssertFalse(tracker.applyConfirmedSendReturn(validIntent, currentScope: scopeB))

        // 2. End-to-end ClientModel.send(for:) confirmation semantics.
        let core = SendGuardFixtureCore()
        let model = ClientModel(core: core)
        model.accept(try core.snapshot())
        let target = model.destination

        // 2a. Failed send must NOT emit confirmedSendReturn.
        core.shouldFailNextSend = true
        model.draft = "Will fail"
        let failTask = try XCTUnwrap(model.send(for: target))
        XCTAssertNil(model.confirmedSendReturn, "Must not emit return merely on sending=true")
        await failTask.value
        XCTAssertNil(model.confirmedSendReturn, "Failed send must not emit confirmedSendReturn")

        // 2b. Manual navigation while send is in flight must suppress confirmedSendReturn!
        core.shouldFailNextSend = false
        core.sendDelayMs = 80
        model.draft = "Delayed while user scrolls"
        let navTask = try XCTUnwrap(model.send(for: target))
        XCTAssertNil(model.confirmedSendReturn)
        model.noteTranscriptManualNavigation()
        await navTask.value
        XCTAssertNil(model.confirmedSendReturn, "Delayed receipt after manual navigation must be discarded")

        // 2c. Clean confirmed send emits confirmedSendReturn matching scope & generation.
        core.sendDelayMs = 10
        model.draft = "Clean send"
        let expectedNavGen = model.transcriptNavigationGeneration
        let okTask = try XCTUnwrap(model.send(for: target))
        XCTAssertNil(model.confirmedSendReturn, "Must wait until core.promptAgent confirms")
        await okTask.value
        let receipt = try XCTUnwrap(model.confirmedSendReturn)
        XCTAssertEqual(receipt.host, target.host)
        XCTAssertEqual(receipt.conversation, target.conversation)
        XCTAssertEqual(receipt.navigationGeneration, expectedNavGen)
    }

    // MARK: - F9: Reduced Motion Mid-Animation Toggle

    @MainActor
    func testF9ReducedMotionTogglePinsAttachedImmediatelyAndKeepsDetachedAnchorUnchanged() async throws {
        // Attached case: toggling Reduced Motion ON mid-animation pins immediately to bottom.
        do {
            let model = DetachedDriftModel()
            model.reducedMotion = false
            let (hosting, window) = presentTranscriptFixture(DetachedDriftTranscript(model: model))
            defer { window.close() }

            try await waitForLayout(hosting, describing: "Expected F9 attached layout", every: .milliseconds(10)) {
                guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
                return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
            }
            let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))

            for k in 0..<25 {
                model.rows.append(DetachedDriftRow(id: 60_000 + k, height: 80, text: "RM burst \(k)"))
            }
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            hosting.layoutSubtreeIfNeeded()
            XCTAssertFalse(transcriptAtLatest(scrollView), "Should still be smoothing mid-animation")

            // Flip Reduced Motion ON -> must immediately pin to bottom!
            model.reducedMotion = true
            try await Task.sleep(for: .milliseconds(40))
            hosting.layoutSubtreeIfNeeded()
            XCTAssertTrue(transcriptAtLatest(scrollView), "Enabling Reduced Motion mid-animation must pin Attached viewport immediately")
        }

        // Detached case: toggling Reduced Motion ON must leave detached anchor 0.0 px unchanged!
        do {
            let model = DetachedDriftModel()
            model.reducedMotion = false
            let (hosting, window) = presentTranscriptFixture(DetachedDriftTranscript(model: model))
            defer { window.close() }

            try await waitForLayout(hosting, describing: "Expected F9 detached layout", every: .milliseconds(10)) {
                guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
                return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
            }
            let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
            let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)

            let detachedY = max(0, tableView.rect(ofRow: 10).minY - 40)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: detachedY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            try await Task.sleep(for: .milliseconds(100))
            hosting.layoutSubtreeIfNeeded()
            let anchorBefore = tableView.rect(ofRow: 10).minY - scrollView.contentView.bounds.minY

            model.reducedMotion = true
            model.rows.append(DetachedDriftRow(id: 70_001, height: 120, text: "New below"))
            try await Task.sleep(for: .milliseconds(50))
            hosting.layoutSubtreeIfNeeded()

            let anchorAfter = tableView.rect(ofRow: 10).minY - scrollView.contentView.bounds.minY
            XCTAssertEqual(anchorAfter, anchorBefore, accuracy: 0.01, "Reduced Motion toggle must leave Detached anchor at 0.0px drift")
            XCTAssertFalse(transcriptAtLatest(scrollView))
        }
    }
}

// MARK: - Test Fixtures

private struct DetachedDriftRow: Identifiable, Equatable {
    let id: Int
    var height: CGFloat
    var text: String
}

@MainActor @Observable
private final class DetachedDriftModel {
    var rows: [DetachedDriftRow] = (0..<30).map { i in
        DetachedDriftRow(id: i, height: i.isMultiple(of: 2) ? 64 : 108, text: "Initial \(i)")
    }
    var reducedMotion = false
    var confirmedSendReturn: ChatConfirmedSendReturn? = nil
    var navigationGeneration: UInt64 = 0
    @ObservationIgnored var onLayoutPass: (() -> Void)?
}

private struct DetachedDriftTranscript: View {
    let model: DetachedDriftModel

    var body: some View {
        ChatTranscriptViewport(
            scope: ChatTranscriptScope(host: "fixture", conversation: "f4-drift"),
            rows: model.rows,
            confirmedSendReturn: model.confirmedSendReturn,
            currentNavigationGeneration: model.navigationGeneration,
            reducedMotionOverride: model.reducedMotion,
            onLayoutPass: { model.onLayoutPass?() }
        ) { row, _ in
            VStack(alignment: .leading, spacing: 4) {
                Text("\(row.text) — variable-height wrapping content that reflows vertically when viewport width changes across narrow and wide layouts.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: row.height, alignment: .topLeading)
        }
    }
}

private final class SendGuardFixtureCore: KiteCore, @unchecked Sendable {
    var shouldFailNextSend = false
    var sendDelayMs: UInt64 = 0
    private var state: CoreSnapshot

    init() {
        let host = HostRecord(id: "h1", host: "wen-mini", port: 22, username: "u",
                              terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        let session = SessionInfo(id: "s1", provider: "codex", title: "Send Guard", preview: "",
                                  cwd: "/tmp", archived: false, updatedMs: 1, agentId: "a1",
                                  status: "idle", recorded: true, subagents: [], subagentsError: false)
        let provider = ProviderInfo(id: "codex", managedChat: true, models: true, attachments: true,
                                    skills: true, usage: false, pause: false, terminal: false, release: false)
        var base = try! KiteCore(secretStore: SendGuardSecrets(), observer: SendGuardObserver()).snapshot()
        base.initialized = true
        base.revision = 1
        base.hosts = [host]
        base.hostConnections = [
            HostConnectionInfo(hostId: host.id, connection: .connected, terminalBackend: .herdrCore,
                               resources: nil, sessions: [session], selectedSession: session.id,
                               providers: [provider], sessionSort: .recentActivity)
        ]
        base.selectedHost = host.id
        base.selectedSession = session.id
        base.selectedAgent = "a1"
        base.connection = .connected
        base.conversationContext = "h1/s1"
        base.conversationAvailable = true
        base.sessions = [session]
        base.providers = [provider]
        base.agents = [
            AgentInfo(id: "a1", name: nil, agent: "codex", title: nil, status: "idle",
                      paneId: "p1", cwd: "/tmp", canPause: false, launchPending: false, managedReady: true)
        ]
        base.composer.ready = true
        self.state = base
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError() }
    override func snapshot() throws -> CoreSnapshot { state }
    override func notifications() -> [AgentNoticeInfo] { [] }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}
    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        ConversationDeltaInfo(context: context, revision: max(1, revision), reset: false, edits: [])
    }
    override func promptAgent(hostId: String, agentId: String, text: String) async throws {
        if sendDelayMs > 0 {
            try await Task.sleep(for: .milliseconds(Int(sendDelayMs)))
        }
        if shouldFailNextSend {
            throw KiteError.Connection(details: "Simulated send failure")
        }
    }
}

private final class SendGuardSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {}
}

private final class SendGuardObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}
