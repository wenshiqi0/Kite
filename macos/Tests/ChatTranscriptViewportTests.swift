import AppKit
import QuartzCore
import SwiftUI
import XCTest
@testable import Kite

final class ChatTranscriptViewportTests: XCTestCase {
    @MainActor
    func testStreamingGrowthWaitsForTheLiveTranscriptGesture() async throws {
        let fixture = try await TranscriptScrollFixture.open()
        defer { fixture.window.close() }

        let firstGesture = try await fixture.beginLiveScroll()
        let originalReplyY = try XCTUnwrap(fixture.replyYInViewport)
        try await fixture.growReply(by: 94)
        try fixture.scroll(.changed)
        try await fixture.settle()
        XCTAssertTrue(firstGesture.isActive)
        XCTAssertEqual(try XCTUnwrap(fixture.replyYInViewport), originalReplyY, accuracy: 2)
        try await fixture.endLiveScroll(firstGesture)
        try await fixture.waitForLatest()

        let secondGesture = try await fixture.beginLiveScroll()
        let latestReplyY = try XCTUnwrap(fixture.replyYInViewport)
        try await fixture.growReply(by: 94)
        XCTAssertTrue(secondGesture.isActive)
        XCTAssertEqual(try XCTUnwrap(fixture.replyYInViewport), latestReplyY, accuracy: 2)

        let wheelDelta: Int32 = 64
        let readingY = latestReplyY + CGFloat(wheelDelta)
        try fixture.scroll(.changed, vertical: wheelDelta)
        let readingLayout = "Expected the wheel to leave the visible reply at its new reading position"
        try await waitForLayout(fixture.hosting, describing: "\(readingLayout). \(transcriptGeometry(in: fixture.scrollView))", every: .milliseconds(10)) {
            guard let replyY = fixture.replyYInViewport else { return false }
            return abs(replyY - readingY) <= 2 && !transcriptAtLatest(fixture.scrollView)
        }
        try await fixture.endLiveScroll(secondGesture)
        try await fixture.settle()
        XCTAssertEqual(try XCTUnwrap(fixture.replyYInViewport), readingY, accuracy: 2)
        XCTAssertFalse(transcriptAtLatest(fixture.scrollView))
    }

    @MainActor
    func testPreciseWheelDeltasDisableFollowUntilTheUserReturnsToLatest() async throws {
        let fixture = try await TranscriptScrollFixture.open()
        defer { fixture.window.close() }
        let latestOffset = fixture.offset

        try fixture.scroll(.began)
        for _ in 0..<8 {
            try fixture.scroll(.changed, vertical: 1)
            try await fixture.settle()
        }
        try fixture.scroll(.ended)
        try await fixture.settle()
        XCTAssertEqual(fixture.offset, latestOffset - 8, accuracy: 1)

        try await fixture.growReply(by: 94)
        XCTAssertEqual(fixture.offset, latestOffset - 8, accuracy: 1)

        try await fixture.scrollToLatest()
        try await fixture.growReply(by: 94)
        try await fixture.waitForLatest()
    }

    @MainActor
    func testHorizontalGestureInReplyDoesNotDetachTranscriptFromLatest() async throws {
        let fixture = try await TranscriptScrollFixture.open()
        defer { fixture.window.close() }
        let horizontal = try XCTUnwrap(fixture.horizontalScroll)
        try fixture.scroll(.began, horizontal: -16, in: horizontal)
        try await fixture.settle()
        try fixture.scroll(.changed, horizontal: -64, in: horizontal)
        try await fixture.settle()
        XCTAssertGreaterThan(horizontal.documentVisibleRect.minX, 0)

        try await fixture.growReply(by: 94)
        try fixture.scroll(.ended, in: horizontal)
        try await fixture.waitForLatest()
    }

    @MainActor
    func testClampingToTheBottomDuringLayoutDoesNotResumeFollowing() async throws {
        let fixture = try await TranscriptScrollFixture.open()
        defer { fixture.window.close() }

        try await fixture.resizeReply(by: 250)
        try await fixture.waitForLatest()
        let wheelDelta: Int32 = 120
        let readingY = try XCTUnwrap(fixture.replyYInViewport) + CGFloat(wheelDelta)
        try fixture.scroll(.began)
        try fixture.scroll(.changed, vertical: wheelDelta)
        try await waitForLayout(fixture.hosting, describing: "Expected the wheel to leave the latest reply. \(transcriptGeometry(in: fixture.scrollView))",
                                every: .milliseconds(10)) {
            guard let replyY = fixture.replyYInViewport else { return false }
            return abs(replyY - readingY) <= 2 && !transcriptAtLatest(fixture.scrollView)
        }
        try fixture.scroll(.ended)
        try await fixture.settle()
        XCTAssertEqual(try XCTUnwrap(fixture.replyYInViewport), readingY, accuracy: 2)
        let readingOffset = fixture.offset

        try await fixture.resizeReply(by: -250)
        try await waitForLayout(fixture.hosting, describing: "Expected AppKit to clamp to the resized document", every: .milliseconds(10)) {
            abs(fixture.document.bounds.maxY - fixture.scrollView.documentVisibleRect.maxY) <= 2
        }
        let clampedOffset = fixture.offset
        XCTAssertLessThan(clampedOffset, readingOffset)

        try await fixture.resizeReply(by: 250)
        XCTAssertEqual(fixture.offset, clampedOffset, accuracy: 1)
        XCTAssertFalse(transcriptAtLatest(fixture.scrollView))

        try await fixture.scrollToLatest()
        try await fixture.growReply(by: 94)
        try await fixture.waitForLatest()
    }

    @MainActor
    func testStreamingGrowthAlignsInSameLayoutPassWithoutClipBounce() async throws {
        // Spec §5.8: under Reduced Motion, attached streaming growth pins immediately in the same
        // layout pass with zero clip bounce; under normal motion, it advances monotonically along
        // the 64 ms smooth-follow curve without backward bounce or overshoot and settles <= 0.5 px.
        let reducedFixture = try await TranscriptScrollFixture.open(reducedMotionOverride: true)
        defer { reducedFixture.window.close() }

        var previousOffset = reducedFixture.offset
        for growth in [CGFloat(20), 32, 96, 144] {
            let previousDocumentHeight = reducedFixture.document.bounds.height
            let expectedDocumentHeight = previousDocumentHeight + growth
            reducedFixture.model.revision += 1
            reducedFixture.model.replyGrowth += growth

            for _ in 0..<250 {
                reducedFixture.window.layoutIfNeeded()
                reducedFixture.hosting.layoutSubtreeIfNeeded()
                XCTAssertTrue(
                    transcriptAtLatest(reducedFixture.scrollView),
                    "Expected same-frame tail alignment under Reduced Motion. \(transcriptGeometry(in: reducedFixture.scrollView))"
                )
                if reducedFixture.document.bounds.height >= expectedDocumentHeight - 1 { break }
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
            }
            XCTAssertGreaterThanOrEqual(
                reducedFixture.document.bounds.height,
                expectedDocumentHeight - 1,
                "Expected streaming growth to reach the table document. \(transcriptGeometry(in: reducedFixture.scrollView))"
            )
            let sameFrameOffset = reducedFixture.offset
            XCTAssertTrue(
                transcriptAtLatest(reducedFixture.scrollView),
                "Expected same-frame tail alignment under Reduced Motion. \(transcriptGeometry(in: reducedFixture.scrollView))"
            )
            XCTAssertEqual(sameFrameOffset, previousOffset + growth, accuracy: 2)
            try await reducedFixture.settle()
            XCTAssertEqual(reducedFixture.offset, sameFrameOffset, accuracy: 0.5)
            previousOffset = reducedFixture.offset
        }

        // Normal motion: verify monotonic smooth advancement, zero backward bounce, zero overshoot, and clean arrival.
        let smoothFixture = try await TranscriptScrollFixture.open(reducedMotionOverride: false)
        defer { smoothFixture.window.close() }
        var smoothPrev = smoothFixture.offset
        for growth in [CGFloat(24), 96, 180] {
            let expectedDoc = smoothFixture.document.bounds.height + growth
            let startOffset = smoothFixture.offset
            smoothFixture.model.revision += 1
            smoothFixture.model.replyGrowth += growth

            var lastSampled = startOffset
            for _ in 0..<180 {
                smoothFixture.window.layoutIfNeeded()
                smoothFixture.hosting.layoutSubtreeIfNeeded()
                let cur = smoothFixture.offset
                let maxOff = max(0, smoothFixture.document.bounds.height - smoothFixture.scrollView.contentView.bounds.height)
                XCTAssertGreaterThanOrEqual(cur, lastSampled - 0.5, "Smooth follow must advance monotonically without backward bounce")
                XCTAssertLessThanOrEqual(cur, maxOff + 0.5, "Smooth follow must never overshoot targetBottom")
                lastSampled = cur
                if smoothFixture.document.bounds.height >= expectedDoc - 1 && transcriptAtLatest(smoothFixture.scrollView) {
                    break
                }
                try await Task.sleep(for: .milliseconds(12))
            }
            XCTAssertTrue(
                transcriptAtLatest(smoothFixture.scrollView),
                "Smooth follow must settle within arrival tolerance. \(transcriptGeometry(in: smoothFixture.scrollView))"
            )
            XCTAssertEqual(smoothFixture.offset, smoothPrev + growth, accuracy: 2)
            smoothPrev = smoothFixture.offset
        }
    }

    @MainActor
    func testScrollbarDragUpDetachesFollowEvenWhileRealizingUnevenRows() async throws {
        let fixture = try await TranscriptScrollFixture.open()
        defer { fixture.window.close() }

        let draggedOffset = max(0, fixture.offset - 420)
        fixture.scrollView.contentView.scroll(to: NSPoint(x: 0, y: draggedOffset))
        fixture.scrollView.reflectScrolledClipView(fixture.scrollView.contentView)
        try await fixture.settle()

        let settledOffset = fixture.offset
        XCTAssertFalse(transcriptAtLatest(fixture.scrollView))

        fixture.model.revision += 1
        fixture.model.replyGrowth += 160
        try await fixture.settle()
        XCTAssertEqual(fixture.offset, settledOffset, accuracy: 2)
        XCTAssertFalse(transcriptAtLatest(fixture.scrollView))
    }

    @MainActor
    func testScrollingUpThroughUnevenUnmeasuredRowsPreservesVisibleRowAnchor() async throws {
        let fixture = try await TranscriptScrollFixture.open()
        defer { fixture.window.close() }

        let gesture = try await fixture.beginLiveScroll()
        var previousReplyY = try XCTUnwrap(fixture.replyYInViewport)
        for _ in 0..<6 {
            try fixture.scroll(.changed, vertical: 36)
            try await fixture.settle()
            if let replyY = fixture.replyYInViewport {
                XCTAssertEqual(replyY, previousReplyY + 36, accuracy: 4,
                               "Visible row must move smoothly by the wheel delta even as uneven rows above materialize")
                previousReplyY = replyY
            }
        }
        try await fixture.endLiveScroll(gesture)
        try await fixture.settle()
        XCTAssertFalse(transcriptAtLatest(fixture.scrollView))
    }

    @MainActor
    func testRubberBandOverscrollAtBottomDoesNotDetachFollow() async throws {
        let fixture = try await TranscriptScrollFixture.open()
        defer { fixture.window.close() }

        let gesture = try await fixture.beginLiveScroll()
        try fixture.scroll(.changed, vertical: -40)
        try await fixture.settle()
        try await fixture.endLiveScroll(gesture)
        try await fixture.settle()

        try await fixture.growReply(by: 94)
        try await fixture.waitForLatest()
    }

    @MainActor
    func testVerticalWheelOverHorizontalTableScrollsOuterTranscript() async throws {
        let fixture = try await TranscriptScrollFixture.open()
        defer { fixture.window.close() }

        try await fixture.resizeReply(by: 120)
        try await fixture.waitForLatest()

        let horizontal = try XCTUnwrap(fixture.horizontalScroll)
        let startOffset = fixture.offset

        // Pure vertical scroll delivered to the nested horizontal ScrollView must scroll the outer transcript.
        try fixture.scroll(.began, in: horizontal)
        try fixture.scroll(.changed, vertical: 64, horizontal: 0, in: horizontal)
        try await fixture.settle()
        try fixture.scroll(.ended, in: horizontal)
        try await fixture.settle()
        let afterPureVertical = fixture.offset
        XCTAssertLessThan(afterPureVertical, startOffset - 40)
        XCTAssertFalse(transcriptAtLatest(fixture.scrollView))
        XCTAssertEqual(horizontal.documentVisibleRect.minX, 0, accuracy: 1)

        // Slightly diagonal vertical scroll (typical trackpad jitter) must continue scrolling vertically.
        try fixture.scroll(.began, in: horizontal)
        try fixture.scroll(.changed, vertical: 48, horizontal: -3, in: horizontal)
        try await fixture.settle()
        try fixture.scroll(.ended, in: horizontal)
        try await fixture.settle()
        XCTAssertLessThan(fixture.offset, afterPureVertical - 30)
        XCTAssertEqual(horizontal.documentVisibleRect.minX, 0, accuracy: 1)

        // Genuine horizontal scroll on the nested ScrollView must still pan horizontally.
        try fixture.scroll(.began, horizontal: -16, in: horizontal)
        try await fixture.settle()
        try fixture.scroll(.changed, vertical: 0, horizontal: -64, in: horizontal)
        try await fixture.settle()
        try fixture.scroll(.ended, in: horizontal)
        try await fixture.settle()
        XCTAssertGreaterThan(horizontal.documentVisibleRect.minX, 0)
    }

    @MainActor
    func testScrollingUpAndDownNeverLeavesBlankRowHoles() async throws {
        let fixture = try await TranscriptScrollFixture.open()
        defer { fixture.window.close() }
        let tableView = try XCTUnwrap(fixture.document as? NSTableView)

        func assertVisibleRowsAttached(_ phase: String, step: Int) {
            let visible = tableView.rows(in: tableView.visibleRect)
            XCTAssertGreaterThan(visible.length, 0, "Expected visible rows during \(phase) step \(step)")
            for row in visible.location..<(visible.location + visible.length) where row < 240 {
                let rowView = tableView.rowView(atRow: row, makeIfNecessary: false)
                let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false)
                XCTAssertNotNil(rowView, "Missing NSTableRowView at \(phase) step \(step) row \(row)")
                XCTAssertNotNil(cell, "Missing cell view at \(phase) step \(step) row \(row)")
                XCTAssertTrue(cell?.superview === rowView, "Detached cell superview at \(phase) step \(step) row \(row)")
                XCTAssertEqual(cell?.isHidden, false, "Hidden cell at \(phase) step \(step) row \(row)")
                XCTAssertGreaterThanOrEqual(cell?.bounds.height ?? 0, 1, "Zero-height cell at \(phase) step \(step) row \(row)")
                let hosted = cell?.subviews.first
                XCTAssertNotNil(hosted, "Missing hosted content view at \(phase) step \(step) row \(row)")
                XCTAssertTrue(hosted?.superview === cell, "Detached hosted view at \(phase) step \(step) row \(row)")
                XCTAssertGreaterThanOrEqual(hosted?.bounds.height ?? 0, 1, "Zero-height hosted view at \(phase) step \(step) row \(row)")
            }
        }

        let upGesture = try await fixture.beginLiveScroll()
        for step in 0..<24 {
            try fixture.scroll(.changed, vertical: 48)
            try await fixture.settle()
            assertVisibleRowsAttached("up", step: step)
        }
        try await fixture.endLiveScroll(upGesture)
        try await fixture.settle()
        assertVisibleRowsAttached("up-end", step: 24)

        let downGesture = try await fixture.beginLiveScroll()
        for step in 0..<24 {
            try fixture.scroll(.changed, vertical: -48)
            try await fixture.settle()
            assertVisibleRowsAttached("down", step: step)
        }
        try await fixture.endLiveScroll(downGesture)
        try await fixture.settle()
        assertVisibleRowsAttached("down-end", step: 24)
    }

    func testNonLiveUpwardScrollDuringContentShrinkDetachesFollow() {
        let tracker = ChatTailTracker()
        tracker.reset(scope: ChatTranscriptScope(host: "h", conversation: "c"))
        tracker.syncGeometry(offset: 1_000, contentHeight: 1_500, viewportHeight: 500)
        XCTAssertTrue(tracker.following)

        // Clamping at bottom when content shrinks must keep following.
        tracker.didNonLiveBoundsChange(offset: 900, contentHeight: 1_400, viewportHeight: 500)
        XCTAssertTrue(tracker.following)

        // Scrolling upward away from bottom while content shrinks or viewport grows must detach follow.
        tracker.didNonLiveBoundsChange(offset: 700, contentHeight: 1_350, viewportHeight: 500)
        XCTAssertFalse(tracker.following)

        tracker.jump()
        tracker.syncGeometry(offset: 850, contentHeight: 1_350, viewportHeight: 500)
        tracker.didNonLiveBoundsChange(offset: 650, contentHeight: 1_350, viewportHeight: 544)
        XCTAssertFalse(tracker.following)
    }

    @MainActor
    func testNonLiveScrollUpThroughUnmeasuredRowsPreservesAnchorAndStaysDetached() async throws {
        let fixture = try await TranscriptScrollFixture.open()
        defer { fixture.window.close() }
        let tableView = try XCTUnwrap(fixture.document as? NSTableView)

        for _ in 0..<12 {
            let visible = tableView.rows(in: tableView.visibleRect)
            let anchorRow = min(239, visible.location + visible.length - 1)
            let beforeViewportY = tableView.rect(ofRow: anchorRow).minY - fixture.offset

            let step: CGFloat = 64
            let targetY = max(0, fixture.offset - step)
            fixture.scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            fixture.scrollView.reflectScrolledClipView(fixture.scrollView.contentView)
            try await fixture.settle()

            let afterViewportY = tableView.rect(ofRow: anchorRow).minY - fixture.offset
            // Stepping up by `step` moves the anchor row down by ~`step`; unmeasured rows above it
            // must not push it further downward beyond the user's scroll delta.
            XCTAssertEqual(afterViewportY, beforeViewportY + step, accuracy: 3,
                           "Unmeasured rows during non-live scroll must stay anchored. \(transcriptGeometry(in: fixture.scrollView))")
            XCTAssertFalse(transcriptAtLatest(fixture.scrollView))
        }

        // Subsequent tail growth must not pull the detached viewport back to the bottom.
        let detachedOffset = fixture.offset
        fixture.model.revision += 1
        fixture.model.replyGrowth += 180
        try await fixture.settle()
        XCTAssertEqual(fixture.offset, detachedOffset, accuracy: 2)
        XCTAssertFalse(transcriptAtLatest(fixture.scrollView))
    }

    @MainActor
    func testPrependingFinalOlderPagePreservesVisibleMessageAcrossUnmeasuredHeightFlush() async throws {
        let model = PaginatedTranscriptModel()
        let (hosting, window) = presentTranscriptFixture(PaginatedTranscript(model: model))
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected paginated transcript layout", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }
        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)

        // Scroll to the top so row 0 (.older) and row 1 (message 40) are visible.
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Task.sleep(for: .milliseconds(50))
        hosting.layoutSubtreeIfNeeded()

        let oldMessageIndex = 1 // row 0 is .older, row 1 is message 40
        let expectedViewportY = tableView.rect(ofRow: oldMessageIndex).minY - scrollView.documentVisibleRect.minY

        // Prepend the final page (messages 0..<40) with uneven tall/short unmeasured heights and remove .older.
        model.hasOlder = false
        model.firstMessage = 0
        try await Task.sleep(for: .milliseconds(120))
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        hosting.layoutSubtreeIfNeeded()

        let newMessageIndex = 40 // .older was removed, messages 0..<40 prepended before 40
        let afterViewportY = tableView.rect(ofRow: newMessageIndex).minY - scrollView.documentVisibleRect.minY
        XCTAssertEqual(afterViewportY, expectedViewportY, accuracy: 3,
                       "Removing .older and prepending unmeasured rows must keep message 40 anchored. \(transcriptGeometry(in: scrollView))")
        XCTAssertFalse(transcriptAtLatest(scrollView))
    }

    @MainActor
    func testStreamingTallReplyWithTrailingPhaseRowPreservesDetachedReadingPosition() async throws {
        let model = StreamingPhaseTranscriptModel()
        let (hosting, window) = presentTranscriptFixture(StreamingPhaseTranscript(model: model))
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected streaming transcript with trailing phase row", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }
        try await Task.sleep(for: .milliseconds(40))
        hosting.layoutSubtreeIfNeeded()
        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)
        let replyRowIndex = 4 // rows 0..3 are earlier messages, row 4 is tall reply, row 5 is trailing .phase

        // Scroll into the middle of the tall reply so the trailing .phase row is offscreen below.
        let replyRect = tableView.rect(ofRow: replyRowIndex)
        let middleOffset = replyRect.minY + 300
        XCTAssertGreaterThan(replyRect.maxY, middleOffset + scrollView.documentVisibleRect.height + 100)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: middleOffset))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Task.sleep(for: .milliseconds(60))
        hosting.layoutSubtreeIfNeeded()
        // Assert the relative reading position inside the tall reply (invariant to offscreen row height
        // re-estimation above row 4 on headless CI) and verify the trailing .phase row sits offscreen below.
        let settledReplyRect = tableView.rect(ofRow: replyRowIndex)
        let readingReplyViewportY = settledReplyRect.minY - scrollView.documentVisibleRect.minY
        XCTAssertEqual(readingReplyViewportY, -300, accuracy: 2,
                       "Scrolling into the middle of the tall reply must keep the reading position 300pt inside the reply")
        XCTAssertGreaterThan(settledReplyRect.maxY, scrollView.documentVisibleRect.maxY + 100)
        XCTAssertFalse(transcriptAtLatest(scrollView))

        // Direct streaming row growth must not anchor to the offscreen trailing .phase row.
        let beforeDirectHeight = tableView.rect(ofRow: replyRowIndex).height
        model.replyHeight += 120
        try await waitForLayout(hosting, describing: "Expected direct streaming growth to expand reply row by 120pt", every: .milliseconds(10)) {
            abs(tableView.rect(ofRow: replyRowIndex).height - (beforeDirectHeight + 120)) <= 1
        }
        try await Task.sleep(for: .milliseconds(32))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(tableView.rect(ofRow: replyRowIndex).minY - scrollView.documentVisibleRect.minY, readingReplyViewportY, accuracy: 1,
                       "Direct growth of a tall streaming reply must keep the reading position fixed when .phase is offscreen below")
        XCTAssertFalse(transcriptAtLatest(scrollView))

        // Async hosted layout growth inside the same row must also keep the reading position fixed.
        let beforeAsyncHeight = tableView.rect(ofRow: replyRowIndex).height
        model.asyncInnerExtraHeight += 140
        try await waitForLayout(hosting, describing: "Expected async inner layout growth to expand reply row by 140pt", every: .milliseconds(10)) {
            abs(tableView.rect(ofRow: replyRowIndex).height - (beforeAsyncHeight + 140)) <= 1
        }
        try await Task.sleep(for: .milliseconds(32))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(tableView.rect(ofRow: replyRowIndex).minY - scrollView.documentVisibleRect.minY, readingReplyViewportY, accuracy: 1,
                       "Async layout growth inside a tall streaming reply must keep the reading position fixed")
        XCTAssertFalse(transcriptAtLatest(scrollView))

        // Scroll to the lower part of the tall reply where both the tall reply and trailing .phase row are visible,
        // while staying detached from the bottom.
        let updatedReplyRect = tableView.rect(ofRow: replyRowIndex)
        let lowerOffset = max(updatedReplyRect.minY + 120, updatedReplyRect.maxY - scrollView.documentVisibleRect.height + 10)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: lowerOffset))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Task.sleep(for: .milliseconds(60))
        hosting.layoutSubtreeIfNeeded()
        let lowerReplyViewportY = tableView.rect(ofRow: replyRowIndex).minY - scrollView.documentVisibleRect.minY
        let visibleRange = tableView.rows(in: scrollView.documentVisibleRect)
        XCTAssertTrue(NSLocationInRange(replyRowIndex, visibleRange))
        XCTAssertTrue(NSLocationInRange(replyRowIndex + 1, visibleRange),
                      "Expected both the tall reply and trailing .phase row to be visible")
        XCTAssertFalse(transcriptAtLatest(scrollView))

        let beforeLowerHeight = tableView.rect(ofRow: replyRowIndex).height
        model.replyHeight += 120
        try await waitForLayout(hosting, describing: "Expected lower-part streaming growth to expand reply row by 120pt", every: .milliseconds(10)) {
            abs(tableView.rect(ofRow: replyRowIndex).height - (beforeLowerHeight + 120)) <= 1
        }
        try await Task.sleep(for: .milliseconds(32))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(tableView.rect(ofRow: replyRowIndex).minY - scrollView.documentVisibleRect.minY, lowerReplyViewportY, accuracy: 1,
                       "Streaming growth of a tall reply straddling the top edge must not follow a visible trailing .phase row")
        XCTAssertFalse(transcriptAtLatest(scrollView))
    }

    @MainActor
    func testHeadPrependKeepingAndRemovingOlderRowPreservesReadingAnchor() async throws {
        let model = PaginatedTranscriptModel()
        let (hosting, window) = presentTranscriptFixture(PaginatedTranscript(model: model))
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected paginated transcript layout", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }
        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)

        // Scroll to the top so row 0 (.older) and row 1 (message 40) are visible.
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Task.sleep(for: .milliseconds(50))
        hosting.layoutSubtreeIfNeeded()

        let expectedViewportY1 = tableView.rect(ofRow: 1).minY - scrollView.documentVisibleRect.minY

        // Form B1: Prepend an intermediate page (messages 20..<40) while keeping .older at index 0.
        model.firstMessage = 20
        try await waitForLayout(hosting, describing: "Expected intermediate older page prepend", every: .milliseconds(10)) {
            tableView.numberOfRows == 42 // .older + 40 messages + footer
        }
        try await Task.sleep(for: .milliseconds(80))
        hosting.layoutSubtreeIfNeeded()

        // Message 40 moved from index 1 to index 21 (row 0 is still .older, rows 1...20 are messages 20...39).
        let afterViewportY1 = tableView.rect(ofRow: 21).minY - scrollView.documentVisibleRect.minY
        XCTAssertEqual(afterViewportY1, expectedViewportY1, accuracy: 3,
                       "Keeping .older at index 0 while prepending older messages must keep message 40 anchored. \(transcriptGeometry(in: scrollView))")
        XCTAssertFalse(transcriptAtLatest(scrollView))

        // Scroll to the top again so row 0 (.older) and row 1 (message 20) are visible.
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Task.sleep(for: .milliseconds(50))
        hosting.layoutSubtreeIfNeeded()

        let expectedViewportY2 = tableView.rect(ofRow: 1).minY - scrollView.documentVisibleRect.minY

        // Form B2: Prepend final page (messages 0..<20) and remove .older from index 0.
        model.hasOlder = false
        model.firstMessage = 0
        try await waitForLayout(hosting, describing: "Expected final older page prepend", every: .milliseconds(10)) {
            tableView.numberOfRows == 61 // 60 messages + footer
        }
        try await Task.sleep(for: .milliseconds(80))
        hosting.layoutSubtreeIfNeeded()

        let afterViewportY2 = tableView.rect(ofRow: 20).minY - scrollView.documentVisibleRect.minY
        XCTAssertEqual(afterViewportY2, expectedViewportY2, accuracy: 3,
                       "Removing .older while prepending final page must keep message 20 anchored. \(transcriptGeometry(in: scrollView))")
        XCTAssertFalse(transcriptAtLatest(scrollView))
    }

    @MainActor
    func testPureHeadPrependWithoutOlderButtonPreservesReadingAnchor() async throws {
        let model = PaginatedTranscriptModel()
        model.hasOlder = false
        model.firstMessage = 30
        let (hosting, window) = presentTranscriptFixture(PaginatedTranscript(model: model))
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected pure head-prepend fixture layout", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }
        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)

        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Task.sleep(for: .milliseconds(50))
        hosting.layoutSubtreeIfNeeded()

        let expectedViewportY = tableView.rect(ofRow: 1).minY - scrollView.documentVisibleRect.minY

        // Form A: Pure prepend of messages 0..<30 directly at index 0.
        model.firstMessage = 0
        try await waitForLayout(hosting, describing: "Expected pure head prepend of 30 rows", every: .milliseconds(10)) {
            tableView.numberOfRows == 61 // 60 messages + footer
        }
        try await Task.sleep(for: .milliseconds(80))
        hosting.layoutSubtreeIfNeeded()

        let afterViewportY = tableView.rect(ofRow: 31).minY - scrollView.documentVisibleRect.minY
        XCTAssertEqual(afterViewportY, expectedViewportY, accuracy: 3,
                       "Pure head prepend must keep visible message 31 anchored. \(transcriptGeometry(in: scrollView))")
        XCTAssertFalse(transcriptAtLatest(scrollView))
    }

    @MainActor
    func testEstimatedHeightIsCachedAndAppliedToOffscreenRows() async throws {
        let model = EstimatedTranscriptModel()
        let recorder = ViewportTelemetryRecorder()
        let (hosting, window) = presentTranscriptFixture(
            EstimatedTranscript(model: model, recorder: recorder, uniformEstimate: nil)
        )
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected estimated transcript layout", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0
                && transcriptAtLatest(scroll) && !recorder.metrics.isEmpty
        }
        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)

        // Offscreen rows 0 (44pt + 16 topInset + 12 spacing = 72pt) and 1 (360pt + 12 spacing = 372pt)
        // must immediately use content-aware estimates rather than a uniform defaultRowHeight.
        XCTAssertEqual(tableView.rect(ofRow: 0).height, 72, accuracy: 2)
        XCTAssertEqual(tableView.rect(ofRow: 1).height, 372, accuracy: 2)

        let callsBeforeTailUpdate = (0..<10).map { recorder.estimateCalls[$0, default: 0] }
        XCTAssertTrue(callsBeforeTailUpdate.allSatisfy { $0 >= 1 }, "Expected offscreen rows to be estimated")

        // Mutating only the tail row must reuse cached estimates for untouched offscreen rows.
        let tailBefore = tableView.rect(ofRow: 119).height
        model.tailExtraHeight += 80
        try await waitForLayout(hosting, describing: "Expected tail row growth of 80pt", every: .milliseconds(10)) {
            abs(tableView.rect(ofRow: 119).height - (tailBefore + 80)) <= 1
        }
        try await Task.sleep(for: .milliseconds(40))
        hosting.layoutSubtreeIfNeeded()

        let callsAfterTailUpdate = (0..<10).map { recorder.estimateCalls[$0, default: 0] }
        XCTAssertEqual(callsAfterTailUpdate, callsBeforeTailUpdate,
                       "Untouched offscreen rows must hit estimatedHeightCache without re-running the estimator")
        let lastMetric = try XCTUnwrap(recorder.metrics.last)
        XCTAssertEqual(lastMetric.rowCount, 120)
        XCTAssertGreaterThan(lastMetric.cachedHeights, 0)
    }

    @MainActor
    func testIdlePremeasurementRunsWhenIdleAndIsSuppressedDuringLiveScroll() async throws {
        let model = EstimatedTranscriptModel()
        let recorder = ViewportTelemetryRecorder()
        // Provide a deliberately coarse estimate (100pt) while true heights alternate 44pt/360pt
        // so idle premeasurement exercises anchor-preserving height updates above the viewport.
        let (hosting, window) = presentTranscriptFixture(
            EstimatedTranscript(model: model, recorder: recorder, uniformEstimate: 100)
        )
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected idle premeasure fixture layout", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting),
                  let document = scroll.documentView else { return false }
            return document.bounds.height > 4_000 && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }
        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)

        // Phase 1: Start a live scroll gesture immediately and hold it past the idle debounce window.
        let gesture = TranscriptLiveScroll(in: scrollView)
        try scrollTranscript(scrollView, .began)
        if !gesture.started {
            try await Task.sleep(for: .milliseconds(20))
            hosting.layoutSubtreeIfNeeded()
            if !gesture.started { try scrollTranscript(scrollView, .changed, vertical: -1) }
        }
        try await waitForLayout(hosting, describing: "Expected AppKit live scroll to start", every: .milliseconds(10)) {
            gesture.isActive
        }
        try scrollTranscript(scrollView, .changed, vertical: 48)
        try await Task.sleep(for: .milliseconds(20))
        hosting.layoutSubtreeIfNeeded()

        let prewarmCountAtLiveScroll = recorder.prewarmedIDs.count
        // Hold the gesture past the 250ms idle debounce while mimicking a resting trackpad touch
        // (zero-delta .changed events keep the gesture alive with zero velocity before .ended).
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(120))
            try scrollTranscript(scrollView, .changed, vertical: 0)
            hosting.layoutSubtreeIfNeeded()
        }

        XCTAssertTrue(gesture.isActive)
        XCTAssertEqual(recorder.prewarmedIDs.count, prewarmCountAtLiveScroll,
                       "Idle premeasurement and prewarm must stay suppressed while live scrolling is active")

        // Phase 2: End live scroll, confirm detached, and verify idle premeasurement runs above viewport without jumping.
        try scrollTranscript(scrollView, .ended)
        try await waitForLayout(hosting, describing: "Expected AppKit live scroll to end", every: .milliseconds(10)) {
            gesture.ended
        }
        try await Task.sleep(for: .milliseconds(40))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertFalse(transcriptAtLatest(scrollView))

        let visible = tableView.rows(in: scrollView.documentVisibleRect)
        XCTAssertGreaterThan(visible.length, 0)
        let anchorRow = visible.location
        let anchorViewportY = tableView.rect(ofRow: anchorRow).minY - scrollView.documentVisibleRect.minY

        try await waitForLayout(
            hosting,
            describing: "Expected idle premeasurement to prewarm offscreen rows after scrolling stopped (prewarmed=\(recorder.prewarmedIDs))",
            every: .milliseconds(25)
        ) {
            recorder.prewarmedIDs.count >= prewarmCountAtLiveScroll + 4
        }
        hosting.layoutSubtreeIfNeeded()

        XCTAssertTrue(recorder.prewarmedIDs.contains { $0 < anchorRow },
                      "Idle premeasurement should prioritize unmeasured rows above the viewport")
        XCTAssertEqual(
            tableView.rect(ofRow: anchorRow).minY - scrollView.documentVisibleRect.minY,
            anchorViewportY,
            accuracy: 2,
            "Idle premeasurement above the viewport must preserve the visible reading anchor with zero jump"
        )
    }

    @MainActor
    func testSpacingChangeDoesNotResetDetachedFollowState() async throws {
        let model = MetricsToggleTranscriptModel()
        let (hosting, window) = presentTranscriptFixture(MetricsToggleTranscript(model: model))
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected metrics fixture to settle at bottom", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }
        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)

        // Detach by scrolling upward into history.
        let detachedOffset = max(0, scrollView.documentVisibleRect.minY - 600)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: detachedOffset))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Task.sleep(for: .milliseconds(60))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertFalse(transcriptAtLatest(scrollView))

        let visibleBefore = tableView.rows(in: scrollView.documentVisibleRect)
        XCTAssertGreaterThan(visibleBefore.length, 0)
        let anchorRow = visibleBefore.location
        let expectedViewportY = tableView.rect(ofRow: anchorRow).minY - scrollView.documentVisibleRect.minY

        // Mutate spacing & inset only (same conversation scope) — must NOT reset follow or snap to bottom.
        model.rowSpacing = 8
        model.contentInset = 12
        try await Task.sleep(for: .milliseconds(80))
        hosting.layoutSubtreeIfNeeded()

        XCTAssertFalse(transcriptAtLatest(scrollView), "Changing rowSpacing/contentInset must not re-enable tail following")
        let afterViewportY = tableView.rect(ofRow: anchorRow).minY - scrollView.documentVisibleRect.minY
        XCTAssertEqual(afterViewportY, expectedViewportY, accuracy: 2)

        // Subsequent tail growth must keep the reader detached.
        let offsetBeforeGrowth = scrollView.documentVisibleRect.minY
        model.tailExtraHeight += 140
        try await Task.sleep(for: .milliseconds(80))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertFalse(transcriptAtLatest(scrollView))
        XCTAssertEqual(scrollView.documentVisibleRect.minY, offsetBeforeGrowth, accuracy: 2)
    }

    @MainActor
    func testHeightOnlyViewportResizeFollowsAtTailAndPreservesDetachedAnchor() async throws {
        let model = MetricsToggleTranscriptModel()
        let (hosting, window) = presentTranscriptFixture(MetricsToggleTranscript(model: model))
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected height-resize fixture at bottom", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }
        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)
        let originalSize = window.contentLayoutRect.size

        // While following, shrinking ONLY window height must keep viewport pinned to the real tail.
        window.setContentSize(NSSize(width: originalSize.width, height: originalSize.height - 140))
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        try await waitForLayout(hosting, describing: "Expected height shrink while following to stay at latest", every: .milliseconds(10)) {
            transcriptAtLatest(scrollView)
        }

        // Growing ONLY window height while following must also stay pinned to the real tail.
        window.setContentSize(originalSize)
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        try await waitForLayout(hosting, describing: "Expected height growth while following to stay at latest", every: .milliseconds(10)) {
            transcriptAtLatest(scrollView)
        }

        // Detach by scrolling upward, then shrink & grow ONLY height: must stay detached at the same top anchor.
        let detachedOffset = max(0, scrollView.documentVisibleRect.minY - 500)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: detachedOffset))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Task.sleep(for: .milliseconds(60))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertFalse(transcriptAtLatest(scrollView))

        let visibleBefore = tableView.rows(in: scrollView.documentVisibleRect)
        let anchorRow = visibleBefore.location
        let expectedViewportY = tableView.rect(ofRow: anchorRow).minY - scrollView.documentVisibleRect.minY

        window.setContentSize(NSSize(width: originalSize.width, height: originalSize.height - 120))
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertFalse(transcriptAtLatest(scrollView))
        XCTAssertEqual(tableView.rect(ofRow: anchorRow).minY - scrollView.documentVisibleRect.minY, expectedViewportY, accuracy: 2)

        window.setContentSize(originalSize)
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertFalse(transcriptAtLatest(scrollView))
        XCTAssertEqual(tableView.rect(ofRow: anchorRow).minY - scrollView.documentVisibleRect.minY, expectedViewportY, accuracy: 2)
    }

    @MainActor
    func testDisabledLayoutMetricsPerformsZeroClockReadsAcrossUpdates() async throws {
        let model = MetricsToggleTranscriptModel()
        let clockProbe = MetricClockProbe()
        let (hosting, window) = presentTranscriptFixture(
            MetricsToggleTranscript(model: model, clockProbe: clockProbe)
        )
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected disabled-metric viewport layout", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }
        model.tailExtraHeight += 90
        try await Task.sleep(for: .milliseconds(60))
        hosting.layoutSubtreeIfNeeded()
        let originalSize = window.contentLayoutRect.size
        window.setContentSize(NSSize(width: originalSize.width - 40, height: originalSize.height))
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(clockProbe.clockCalls, 0, "Disabled onLayoutMetric must perform zero dedicated clock reads")
        XCTAssertEqual(clockProbe.callbacks, 0)

        // Enable metrics -> clock and callback must fire on updates.
        model.metricsEnabled = true
        model.tailExtraHeight += 90
        try await waitForLayout(hosting, describing: "Expected layout metric callback when enabled", every: .milliseconds(10)) {
            clockProbe.callbacks > 0 && clockProbe.clockCalls > 0
        }

        // Disable metrics again -> subsequent updates must add zero clock reads or callbacks.
        model.metricsEnabled = false
        try await Task.sleep(for: .milliseconds(40))
        hosting.layoutSubtreeIfNeeded()
        let callsAfterDisable = clockProbe.clockCalls
        let callbacksAfterDisable = clockProbe.callbacks
        model.tailExtraHeight += 90
        try await Task.sleep(for: .milliseconds(60))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(clockProbe.clockCalls, callsAfterDisable)
        XCTAssertEqual(clockProbe.callbacks, callbacksAfterDisable)
    }

    @MainActor
    func testOffscreenRowHeightChangesWhileFollowingCommitAtomicallyWithoutIntermediateShift() async throws {
        let model = AtomicFollowTranscriptModel()
        let (hosting, window) = presentTranscriptFixture(AtomicFollowTranscript(model: model))
        defer { window.close() }

        try await waitForLayout(hosting, describing: "Expected atomic follow transcript layout", every: .milliseconds(10)) {
            guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
            return scroll.documentView != nil && scroll.contentView.bounds.height > 0 && transcriptAtLatest(scroll)
        }
        try await Task.sleep(for: .milliseconds(50))
        hosting.layoutSubtreeIfNeeded()

        let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
        let tableView = try XCTUnwrap(scrollView.documentView as? NSTableView)
        let lastRow = tableView.numberOfRows - 1
        let baselineTailBottomY = tableView.rect(ofRow: lastRow).maxY - scrollView.documentVisibleRect.minY

        var maxIntermediateGapToBottom: CGFloat = 0
        var maxTailScreenYShift: CGFloat = 0
        let observer = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                let clip = scrollView.contentView.bounds
                let totalH = tableView.rect(ofRow: tableView.numberOfRows - 1).maxY
                let maxOff = max(0, totalH - clip.height)
                maxIntermediateGapToBottom = max(maxIntermediateGapToBottom, max(0, maxOff - clip.minY))
                let tailBottomY = tableView.rect(ofRow: tableView.numberOfRows - 1).maxY - clip.minY
                maxTailScreenYShift = max(maxTailScreenYShift, abs(tailBottomY - baselineTailBottomY))
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // Mutate offscreen rows above the viewport (simulating idlePremeasure refining earlier estimates):
        // atomic anchor correction must keep the visible bottom row locked with 0pt intermediate gap!
        for step in 0..<6 {
            model.offscreenExtraHeight += (step.isMultiple(of: 2) ? 64 : -40)
            try await Task.sleep(for: .milliseconds(30))
            hosting.layoutSubtreeIfNeeded()
            XCTAssertTrue(transcriptAtLatest(scrollView), "Must remain pinned at latest after atomic offscreen step \(step)")
        }

        XCTAssertLessThanOrEqual(
            maxIntermediateGapToBottom, 1.0,
            "Atomic offscreen height changes above viewport while following must never expose an intermediate gap to bottom (saw \(maxIntermediateGapToBottom)pt)"
        )
        XCTAssertLessThanOrEqual(
            maxTailScreenYShift, 1.0,
            "Visible tail bottom Y must stay visually locked during offscreen height changes while following (saw \(maxTailScreenYShift)pt)"
        )

        // Tail append under normal motion advances smoothly without overshoot and settles at latest.
        model.rowCount += 1
        try await waitForLayout(hosting, describing: "Expected smooth follow to reach appended tail row", every: .milliseconds(15)) {
            transcriptAtLatest(scrollView)
        }
    }
}

@MainActor @Observable
private final class AtomicFollowTranscriptModel {
    var offscreenExtraHeight: CGFloat = 0
    var rowCount: Int = 40
}

private struct AtomicFollowTranscript: View {
    let model: AtomicFollowTranscriptModel

    private struct Row: Identifiable, Equatable {
        let id: Int
        let height: CGFloat
    }

    var body: some View {
        let rows = (0..<model.rowCount).map { index in
            let extra: CGFloat = index < 5 ? model.offscreenExtraHeight : 0
            return Row(id: index, height: max(28, 60 + extra))
        }
        ChatTranscriptViewport(
            scope: ChatTranscriptScope(host: "fixture", conversation: "atomic-follow"),
            rows: rows
        ) { row, _ in
            Text("Atomic Row \(row.id)")
                .frame(maxWidth: .infinity, minHeight: row.height, maxHeight: row.height, alignment: .topLeading)
        }
    }
}

@MainActor @Observable
private final class MetricsToggleTranscriptModel {
    var contentInset: CGFloat = 16
    var rowSpacing: CGFloat = 12
    var tailExtraHeight: CGFloat = 0
    var metricsEnabled = false
}

@MainActor
private final class MetricClockProbe {
    var clockCalls = 0
    var callbacks = 0
}

private struct MetricsToggleTranscript: View {
    let model: MetricsToggleTranscriptModel
    var clockProbe: MetricClockProbe? = nil

    private struct Row: Identifiable, Equatable {
        let id: Int
        let height: CGFloat
    }

    private func makeMetricCallback() -> ((Double, Int, Int) -> Void)? {
        guard model.metricsEnabled else { return nil }
        return { _, _, _ in
            clockProbe?.callbacks += 1
        }
    }

    var body: some View {
        let rows = (0..<80).map { index in
            Row(id: index, height: (index.isMultiple(of: 2) ? 48 : 110) + (index == 79 ? model.tailExtraHeight : 0))
        }
        let metricCallback = makeMetricCallback()
        ChatTranscriptViewport(
            scope: ChatTranscriptScope(host: "fixture", conversation: "metrics-toggle"),
            rows: rows,
            contentInset: model.contentInset,
            rowSpacing: model.rowSpacing,
            onLayoutMetric: metricCallback,
            metricClock: {
                clockProbe?.clockCalls += 1
                return CACurrentMediaTime()
            },
            rowContent: { row, _ in
                Text("Row \(row.id)")
                    .frame(maxWidth: .infinity, minHeight: row.height, maxHeight: row.height, alignment: .topLeading)
            }
        )
    }
}

@MainActor @Observable
private final class StreamingPhaseTranscriptModel {
    var replyHeight: CGFloat = 1_600
    var asyncInnerExtraHeight: CGFloat = 0
}

private struct AsyncGrowingReplyView: View {
    let baseHeight: CGFloat
    let model: StreamingPhaseTranscriptModel

    var body: some View {
        Text("Streaming long reply")
            .frame(maxWidth: .infinity, minHeight: baseHeight + model.asyncInnerExtraHeight,
                   maxHeight: baseHeight + model.asyncInnerExtraHeight, alignment: .topLeading)
    }
}

private struct StreamingPhaseTranscript: View {
    let model: StreamingPhaseTranscriptModel

    private enum Row: Identifiable, Equatable {
        case earlier(Int, CGFloat)
        case reply(CGFloat)
        case phase

        var id: Int {
            switch self {
            case .earlier(let index, _): index
            case .reply: 100
            case .phase: 101
            }
        }
    }

    var body: some View {
        let rows: [Row] = [
            .earlier(0, 180),
            .earlier(1, 180),
            .earlier(2, 180),
            .earlier(3, 180),
            .reply(model.replyHeight),
            .phase,
        ]
        ChatTranscriptViewport(
            scope: ChatTranscriptScope(host: "fixture", conversation: "streaming-phase"),
            rows: rows
        ) { row, _ in
            switch row {
            case .earlier(let index, let height):
                Text("Earlier \(index)").frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .topLeading)
            case .reply(let height):
                AsyncGrowingReplyView(baseHeight: height, model: model)
            case .phase:
                Text("Responding...").frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .leading)
            }
        }
    }
}

@MainActor @Observable
private final class PaginatedTranscriptModel {
    var hasOlder = true
    var firstMessage = 40
}

private struct PaginatedTranscript: View {
    let model: PaginatedTranscriptModel
    private let heights: [CGFloat] = [420, 28, 310, 44, 620, 32, 180]

    private enum Row: Identifiable, Equatable {
        case older
        case message(Int, CGFloat)

        var id: Int {
            switch self {
            case .older: -1
            case .message(let index, _): index
            }
        }
    }

    var body: some View {
        var rows: [Row] = []
        if model.hasOlder { rows.append(.older) }
        for index in model.firstMessage..<60 {
            rows.append(.message(index, heights[index % heights.count]))
        }
        return ChatTranscriptViewport(
            scope: ChatTranscriptScope(host: "fixture", conversation: "paginated"),
            rows: rows,
            loadOlder: model.hasOlder ? {} : nil
        ) { row, _ in
            switch row {
            case .older:
                Text("Load older").frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32)
            case .message(let index, let height):
                Text("Message \(index)")
                    .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .topLeading)
            }
        }
    }
}

@MainActor
private struct TranscriptScrollFixture {
    let model: TranscriptScrollModel
    let hosting: NSView
    let window: NSWindow
    let scrollView: NSScrollView
    let document: NSView

    var offset: CGFloat { scrollView.documentVisibleRect.minY }
    var horizontalScroll: NSScrollView? { nativeView(NSScrollView.self, in: document) }
    var replyYInViewport: CGFloat? { replyView.map { $0.convert($0.bounds, to: document).minY - offset } }

    private var replyView: NSView? {
        nativeView(NSView.self, in: document) { $0.identifier == TranscriptScrollModel.replyProbe }
    }

    private var atLatest: Bool {
        document.bounds.height > 4_000 && transcriptAtLatest(scrollView)
    }

    private var geometry: String {
        let replyHeight = replyView?.bounds.height
        return "\(transcriptGeometry(in: scrollView)), reply height \(String(describing: replyHeight))"
    }

    static func open(reducedMotionOverride: Bool? = nil) async throws -> Self {
        let model = TranscriptScrollModel()
        let (hosting, window) = presentTranscriptFixture(UnevenTranscript(model: model, reducedMotionOverride: reducedMotionOverride))
        do {
            let clipLayout = "Expected the native transcript clip and document"
            try await waitForLayout(hosting, describing: "\(clipLayout). Hosted bounds \(hosting.bounds)", every: .milliseconds(10)) {
                guard let scroll = nativeView(NSScrollView.self, in: hosting) else { return false }
                return scroll.documentView != nil && scroll.contentView.bounds.height > 0
            }
            let scrollView = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting))
            let document = try XCTUnwrap(scrollView.documentView)
            XCTAssertTrue(document.isFlipped)
            let fixture = Self(model: model, hosting: hosting, window: window, scrollView: scrollView, document: document)
            let latestLayout = "Expected the latest reply's horizontal scroll view at the bottom"
            try await waitForLayout(hosting, describing: "\(latestLayout). \(fixture.geometry)", every: .milliseconds(10)) {
                guard fixture.atLatest, let horizontal = fixture.horizontalScroll,
                      horizontal.documentView != nil, let reply = fixture.replyView else { return false }
                return scrollView.documentVisibleRect.intersects(reply.convert(reply.bounds, to: document))
            }
            try await fixture.settle()
            return fixture
        } catch {
            window.close()
            throw error
        }
    }

    func scroll(_ phase: CGScrollPhase, vertical: Int32 = 0, horizontal: Int32 = 0, in target: NSScrollView? = nil) throws {
        try scrollTranscript(target ?? scrollView, phase, vertical: vertical, horizontal: horizontal)
    }

    func beginLiveScroll() async throws -> TranscriptLiveScroll {
        let gesture = TranscriptLiveScroll(in: scrollView)
        try scroll(.began)
        if !gesture.started {
            try await settle()
            if !gesture.started { try scroll(.changed, vertical: -1) }
        }
        try await waitForLayout(hosting, describing: "Expected AppKit to begin live scrolling. \(geometry)", every: .milliseconds(10)) {
            gesture.isActive
        }
        return gesture
    }

    func endLiveScroll(_ gesture: TranscriptLiveScroll) async throws {
        try scroll(.ended)
        try await waitForLayout(hosting, describing: "Expected AppKit to end live scrolling. \(geometry)", every: .milliseconds(10)) {
            gesture.ended
        }
    }

    func scrollToLatest() async throws {
        try scroll(.began)
        for _ in 0..<2 {
            if transcriptFooterBottom(in: scrollView) != nil { break }
            // The fixture's reply grows by less than one viewport while detached.
            let halfViewport = Int32((scrollView.documentVisibleRect.height / 2).rounded())
            try scroll(.changed, vertical: -halfViewport)
            try await settle()
        }
        let footer = try XCTUnwrap(transcriptFooterBottom(in: scrollView), "Expected the wheel to reveal the footer. \(geometry)")
        let distance = Int32((footer - scrollView.documentVisibleRect.maxY).rounded())
        try scroll(.changed, vertical: -distance)
        try await settle()
        try scroll(.ended)
        try await waitForLatest()
    }

    func growReply(by height: CGFloat) async throws {
        model.revision += 1
        try await resizeReply(by: height)
    }

    func resizeReply(by height: CGFloat) async throws {
        let previousDocumentHeight = document.bounds.height
        let expectedReplyHeight = try XCTUnwrap(replyView).bounds.height + height
        model.replyGrowth += height
        try await waitForLayout(hosting, describing: "Expected the reply to resize to \(expectedReplyHeight) points. \(geometry)",
                                every: .milliseconds(10)) {
            guard let replyHeight = replyView?.bounds.height else { return false }
            let documentGrowth = document.bounds.height - previousDocumentHeight
            let documentResized = height > 0 ? documentGrowth > 2 : documentGrowth < -2
            return abs(replyHeight - expectedReplyHeight) <= 1 && documentResized
        }
        try await settle()
    }

    func waitForLatest(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitForLayout(hosting, describing: "Expected the clip to reach the latest reply. \(geometry)",
                                every: .milliseconds(10), file: file, line: line) {
            atLatest
        }
    }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(32))
        hosting.layoutSubtreeIfNeeded()
    }
}

@MainActor
private final class TranscriptLiveScroll: NSObject {
    private(set) var started = false
    private(set) var ended = false
    var isActive: Bool { started && !ended }

    init(in scroll: NSScrollView) {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didStart(_:)), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        center.addObserver(self, selector: #selector(didEnd(_:)), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
    }

    @objc private func didStart(_ notification: Notification) { started = true }
    @objc private func didEnd(_ notification: Notification) { ended = true }
}

@MainActor @Observable
private final class TranscriptScrollModel {
    static let replyProbe = NSUserInterfaceItemIdentifier("transcript-reply-fixture")
    var replyGrowth: CGFloat = 0
    var revision: UInt64 = 1
}

private struct UnevenTranscript: View {
    let model: TranscriptScrollModel
    var reducedMotionOverride: Bool? = nil
    private let heights: [CGFloat] = [577, 20, 20, 203, 395, 20, 20, 20, 20, 908, 20, 96, 20]
    private let latest = 239

    private struct Row: Identifiable, Equatable {
        let id: Int
        let height: CGFloat
        let isLatest: Bool
    }

    var body: some View {
        let rows = (0...latest).map { index in
            Row(
                id: index,
                height: heights[index % heights.count] + (index == latest ? model.replyGrowth : 0),
                isLatest: index == latest
            )
        }
        ChatTranscriptViewport(
            scope: ChatTranscriptScope(host: "fixture", conversation: "gesture"),
            rows: rows,
            reducedMotionOverride: reducedMotionOverride
        ) { row, _ in
            Group {
                if row.isLatest {
                    ScrollView(.horizontal) {
                        Text("Wide content in the latest reply").frame(width: 800, alignment: .leading)
                    }.frame(height: 20)
                } else {
                    Text("Message \(row.id)")
                }
            }
            .frame(maxWidth: .infinity, minHeight: row.height, maxHeight: row.height, alignment: .topLeading)
            .background {
                if row.isLatest { TranscriptLayoutProbe(identifier: TranscriptScrollModel.replyProbe) }
            }
        }
    }
}

@MainActor @Observable
private final class EstimatedTranscriptModel {
    var tailExtraHeight: CGFloat = 0
}

@MainActor
private final class ViewportTelemetryRecorder {
    var estimateCalls: [Int: Int] = [:]
    var prewarmedIDs: [Int] = []
    var metrics: [(frameMs: Double, rowCount: Int, cachedHeights: Int)] = []
}

private struct EstimatedTranscript: View {
    let model: EstimatedTranscriptModel
    let recorder: ViewportTelemetryRecorder
    let uniformEstimate: CGFloat?

    private struct Row: Identifiable, Equatable {
        let id: Int
        let height: CGFloat
    }

    var body: some View {
        let rows = (0..<120).map { index in
            let base: CGFloat = index.isMultiple(of: 2) ? 44 : 360
            return Row(id: index, height: base + (index == 119 ? model.tailExtraHeight : 0))
        }
        ChatTranscriptViewport(
            scope: ChatTranscriptScope(host: "fixture", conversation: "estimated"),
            rows: rows,
            estimatedHeight: { row, _ in
                recorder.estimateCalls[row.id, default: 0] += 1
                return uniformEstimate ?? row.height
            },
            onPrewarm: { row in
                recorder.prewarmedIDs.append(row.id)
            },
            onLayoutMetric: { frameMs, rowCount, cachedHeights in
                recorder.metrics.append((frameMs: frameMs, rowCount: rowCount, cachedHeights: cachedHeights))
            },
            rowContent: { row, _ in
                Text("Estimated row \(row.id)")
                    .frame(maxWidth: .infinity, minHeight: row.height, maxHeight: row.height, alignment: .topLeading)
            }
        )
    }
}
