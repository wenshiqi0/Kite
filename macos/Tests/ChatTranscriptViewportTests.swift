import AppKit
import SwiftUI
import XCTest
@testable import Kite

final class ChatTranscriptViewportTests: XCTestCase {
    @MainActor
    func testFollowingLatestTracksEverySmallStreamingIncrement() async throws {
        let fixture = try await TranscriptScrollFixture.open(showsStatus: true)
        defer { fixture.window.close() }

        for update in 1...6 {
            try await fixture.checkFollowingGrowth(describing: "Streaming increment \(update)") {
                fixture.model.replyGrowth += 18
            }
        }
    }

    @MainActor
    func testStreamingMarkdownKeepsTheVisibleTailAndTheReadingAnchor() async throws {
        let source = """
        | Scenario and viewport measurement | Native window activity | Expected transcript behavior | Observed rendered result |
        | --- | --- | --- | --- |
        | Initial long transcript | The native finished layout | The latest reply remains visible | Check the actual visible footer |
        """
        let fixture = try await TranscriptScrollFixture.open(markdown: source)
        defer { fixture.window.close() }
        let table = try XCTUnwrap(fixture.horizontalScroll)
        let tableDocument = try XCTUnwrap(table.documentView)
        XCTAssertGreaterThan(tableDocument.bounds.width, table.documentVisibleRect.width)

        for index in 1...6 {
            try await fixture.checkFollowingGrowth(describing: "Markdown table row \(index)") {
                try fixture.appendTableRow(index)
            }
        }

        let gesture = try await fixture.beginLiveScroll()
        let readingY = try XCTUnwrap(fixture.replyYInViewport) + 64
        try fixture.scroll(.changed, vertical: 64)
        try await waitForLayout(fixture.hosting, describing: "Expected the wheel to enter the table's reading position") {
            guard let replyY = fixture.replyYInViewport else { return false }
            return gesture.scrolled && abs(replyY - readingY) <= 2 && !transcriptAtLatest(fixture.scrollView)
        }
        try await fixture.endLiveScroll(gesture)

        for index in 7...10 {
            try await fixture.sampleGrowth(updating: { try fixture.appendTableRow(index) }) { _ in
                XCTAssertEqual(try XCTUnwrap(fixture.replyYInViewport), readingY, accuracy: 2)
                XCTAssertFalse(transcriptAtLatest(fixture.scrollView))
            }
        }
    }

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
        let readingY = try XCTUnwrap(fixture.replyYInViewport) + 8

        try fixture.scroll(.began)
        for _ in 0..<8 {
            try fixture.scroll(.changed, vertical: 1)
            try await fixture.settle()
        }
        try fixture.scroll(.ended)
        try await fixture.settle()
        XCTAssertEqual(try XCTUnwrap(fixture.replyYInViewport), readingY, accuracy: 1)

        try await fixture.growReply(by: 94)
        XCTAssertEqual(try XCTUnwrap(fixture.replyYInViewport), readingY, accuracy: 1)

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

    static func open(markdown: String? = nil, showsStatus: Bool = false) async throws -> Self {
        let model = TranscriptScrollModel()
        model.markdown = markdown
        let (hosting, window) = presentTranscriptFixture(UnevenTranscript(model: model, showsStatus: showsStatus))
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

    func appendTableRow(_ index: Int) throws {
        model.markdown = try XCTUnwrap(model.markdown) + "\n| Update \(index) | Deliver another part of the response | Observe the viewport during layout | The visible text grows in several wrapped lines |"
    }

    func checkFollowingGrowth(describing update: String, updating: () throws -> Void) async throws {
        let originalY = try XCTUnwrap(replyYInViewport)
        var previousY = originalY
        try await sampleGrowth(updating: updating) { growth in
            let replyY = try XCTUnwrap(replyYInViewport)
            let alignedY = originalY - growth
            XCTAssertLessThanOrEqual(replyY, previousY + 2, "\(update) jumped backward")
            XCTAssertGreaterThanOrEqual(replyY, alignedY - 2, "\(update) jumped past the real tail")
            if replyY < originalY - 2 {
                XCTAssertEqual(replyY, alignedY, accuracy: 2, "\(update) moved to an intermediate position")
                XCTAssertTrue(transcriptAtLatest(scrollView), "\(update) hid the footer while moving. \(geometry)")
            }
            previousY = replyY
        }
        XCTAssertTrue(transcriptAtLatest(scrollView), "\(update) never reached the real footer. \(geometry)")
    }

    func sampleGrowth(updating: () throws -> Void, check: (CGFloat) throws -> Void) async throws {
        let previousHeight = try XCTUnwrap(replyView).bounds.height
        model.revision += 1
        try updating()
        var observedFrames = 0
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(8))
            hosting.layoutSubtreeIfNeeded()
            // SwiftUI can position the row before the native clip has reconciled that layout.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            guard let replyView else { continue }
            let growth = replyView.bounds.height - previousHeight
            guard growth > 0 else { continue }
            try check(growth)
            observedFrames += 1
            if observedFrames == 4 { return }
        }
        _ = try XCTUnwrap(observedFrames == 4 ? () : nil, "Expected the streamed table row to grow. \(geometry)")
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

@MainActor @Observable
private final class TranscriptScrollModel {
    static let replyProbe = NSUserInterfaceItemIdentifier("transcript-reply-fixture")
    var replyGrowth: CGFloat = 0
    var markdown: String?
    var revision: UInt64 = 1
}

private struct UnevenTranscript: View {
    let model: TranscriptScrollModel
    let showsStatus: Bool
    private let heights: [CGFloat] = [577, 20, 20, 203, 395, 20, 20, 20, 20, 908, 20, 96, 20]
    private let entries = (0..<240).map(TranscriptFixtureRow.init(id:))

    var body: some View {
        ChatTranscriptViewport(scope: ChatTranscriptScope(host: "fixture", conversation: "gesture"), revision: model.revision,
                               entries: entries) { entry, _ in
            let index = entry.id
            let latest = entries.last?.id == index
            let markdown = latest ? model.markdown : nil
            let height: CGFloat? = markdown == nil ? heights[index % heights.count] + (latest ? model.replyGrowth : 0) : nil
            Group {
                if let markdown {
                    ChatMarkdown(source: markdown, streaming: true)
                } else if latest {
                    ScrollView(.horizontal) {
                        Text("Wide content in the latest reply").frame(width: 800, alignment: .leading)
                    }.frame(height: 20)
                } else {
                    Text("Message \(index)")
                }
            }
            .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .topLeading)
            .background {
                if latest { TranscriptLayoutProbe(identifier: TranscriptScrollModel.replyProbe) }
            }
        } trailing: { _ in
            if showsStatus { Text("Responding").frame(height: 21) }
        }
    }
}
