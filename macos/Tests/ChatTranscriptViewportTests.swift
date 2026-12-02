import AppKit
import SwiftUI
import XCTest
@testable import Kite

final class ChatTranscriptViewportTests: XCTestCase {
    @MainActor
    func testStreamingGrowthWaitsForTheLiveTranscriptGesture() async throws {
        let fixture = try await TranscriptScrollFixture.open()
        defer { fixture.window.contentView = nil }
        let originalOffset = fixture.offset

        try fixture.scroll(.began)
        try await fixture.growReply(by: 94)
        try fixture.scroll(.changed)
        try await fixture.settle()
        XCTAssertEqual(fixture.offset, originalOffset, accuracy: 1)
        try fixture.scroll(.ended)
        try await fixture.waitForLatest()

        let latestOffset = fixture.offset
        try fixture.scroll(.began)
        try await fixture.growReply(by: 94)
        try fixture.scroll(.changed, vertical: 64)
        try await fixture.settle()
        try fixture.scroll(.ended)
        try await fixture.settle()
        XCTAssertEqual(fixture.offset, latestOffset - 64, accuracy: 2)
    }

    @MainActor
    func testPreciseWheelDeltasDisableFollowUntilTheUserReturnsToLatest() async throws {
        let fixture = try await TranscriptScrollFixture.open()
        defer { fixture.window.contentView = nil }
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

        let distance = Int32((fixture.document.bounds.maxY - fixture.scrollView.documentVisibleRect.maxY).rounded())
        try fixture.scroll(.began)
        try fixture.scroll(.changed, vertical: -distance)
        try await fixture.settle()
        try fixture.scroll(.ended)
        try await fixture.waitForLatest()
        try await fixture.growReply(by: 94)
        try await fixture.waitForLatest()
    }

    @MainActor
    func testHorizontalGestureInReplyDoesNotDetachTranscriptFromLatest() async throws {
        let fixture = try await TranscriptScrollFixture.open()
        defer { fixture.window.contentView = nil }
        let horizontal = try XCTUnwrap(TranscriptScrollFixture.nativeScrollView(in: fixture.document))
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
        defer { fixture.window.contentView = nil }

        try await fixture.resizeReply(by: 250)
        try await fixture.waitForLatest()
        let latestOffset = fixture.offset
        let clip = fixture.scrollView.contentView
        let readingOffset = latestOffset - 120
        clip.scroll(to: NSPoint(x: 0, y: readingOffset))
        fixture.scrollView.reflectScrolledClipView(clip)
        try await fixture.settle()
        XCTAssertEqual(fixture.offset, readingOffset, accuracy: 1)

        try await fixture.resizeReply(by: -250)
        try await fixture.waitForLatest()
        let clampedOffset = fixture.offset
        XCTAssertLessThan(clampedOffset, readingOffset)

        try await fixture.resizeReply(by: 250)
        XCTAssertEqual(fixture.offset, clampedOffset, accuracy: 1)

        clip.scroll(to: NSPoint(x: 0, y: latestOffset))
        fixture.scrollView.reflectScrolledClipView(clip)
        try await fixture.waitForLatest()
        try await fixture.growReply(by: 94)
        try await fixture.waitForLatest()
    }
}

@MainActor
private struct TranscriptScrollFixture {
    let model: TranscriptScrollModel
    let hosting: NSHostingView<UnevenTranscript>
    let window: NSWindow
    let scrollView: NSScrollView
    let document: NSView

    var offset: CGFloat { scrollView.documentVisibleRect.minY }

    static func open() async throws -> Self {
        _ = NSApplication.shared
        let model = TranscriptScrollModel()
        let hosting = NSHostingView(rootView: UnevenTranscript(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 340),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        try await waitForLayout(hosting) { nativeScrollView(in: hosting)?.documentView != nil }
        let scrollView = try XCTUnwrap(nativeScrollView(in: hosting))
        let document = try XCTUnwrap(scrollView.documentView)
        let fixture = Self(model: model, hosting: hosting, window: window, scrollView: scrollView, document: document)
        try await fixture.waitForLatest()
        try await fixture.settle()
        return fixture
    }

    static func nativeScrollView(in view: NSView) -> NSScrollView? {
        if let scrollView = view as? NSScrollView { return scrollView }
        return view.subviews.lazy.compactMap { nativeScrollView(in: $0) }.first
    }

    func scroll(_ phase: CGScrollPhase, vertical: Int32 = 0, horizontal: Int32 = 0, in target: NSScrollView? = nil) throws {
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                          wheel1: vertical, wheel2: horizontal, wheel3: 0))
        wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        (target ?? scrollView).scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
    }

    func growReply(by height: CGFloat) async throws {
        model.revision += 1
        try await resizeReply(by: height)
    }

    func resizeReply(by height: CGFloat) async throws {
        let previousHeight = document.bounds.height
        model.replyGrowth += height
        try await Self.waitForLayout(hosting) { abs(document.bounds.height - previousHeight) > 2 }
        try await settle()
    }

    func waitForLatest() async throws {
        try await Self.waitForLayout(hosting) {
            document.bounds.height > 4_000 && document.bounds.maxY - scrollView.documentVisibleRect.maxY <= 2
        }
    }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(32))
        hosting.layoutSubtreeIfNeeded()
    }

    private static func waitForLayout(_ hosting: NSView, matching ready: () -> Bool) async throws {
        for _ in 0..<100 {
            hosting.layoutSubtreeIfNeeded()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Transcript did not reach the expected geometry")
    }
}

@MainActor @Observable
private final class TranscriptScrollModel {
    var replyGrowth: CGFloat = 0
    var revision: UInt64 = 1
}

private struct UnevenTranscript: View {
    let model: TranscriptScrollModel
    private let heights: [CGFloat] = [577, 20, 20, 203, 395, 20, 20, 20, 20, 908, 20, 96, 20]
    private let latest = 239

    var body: some View {
        ChatTranscriptViewport(scope: ChatTranscriptScope(host: "fixture", conversation: "gesture"), revision: model.revision) { _ in
            ForEach(0...latest, id: \.self) { index in
                let height = heights[index % heights.count] + (index == latest ? model.replyGrowth : 0)
                Group {
                    if index == latest {
                        ScrollView(.horizontal) {
                            Text("Wide content in the latest reply").frame(width: 800, alignment: .leading)
                        }.frame(height: 20)
                    } else {
                        Text("Message \(index)")
                    }
                }
                .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .topLeading)
            }
        }
    }
}
