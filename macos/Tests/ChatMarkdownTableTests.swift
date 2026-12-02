import SwiftUI
import XCTest
@testable import Kite

final class ChatMarkdownTableTests: XCTestCase {
    @MainActor
    func testLongTableCellUsesReadingWidthAndStaysReachableInNarrowerViewport() throws {
        let detail = String(repeating: "在测试窗口中核对页面状态和连接，确认合成数据可以完整显示。", count: 4)
        let source = """
        | 项目编号 | 现场复核 |
        | :--- | ---: |
        | `10509123` | **已验证。** \(detail) |
        """

        var fullSize = CGSize.zero
        try inspectTable(source, width: 358) { scroll, document in
            fullSize = document.bounds.size
            XCTAssertGreaterThan(fullSize.width, 320)
            XCTAssertLessThanOrEqual(fullSize.width, scroll.contentView.bounds.width + 1)
            XCTAssertLessThan(fullSize.height, 190)
        }

        try inspectTable(source, width: 328) { scroll, document in
            XCTAssertEqual(document.bounds.width, fullSize.width, accuracy: 1)
            XCTAssertEqual(document.bounds.height, fullSize.height, accuracy: 1)
            let trailingOffset = document.bounds.width - scroll.contentView.bounds.width
            XCTAssertGreaterThan(trailingOffset, 0)
            scroll.contentView.scroll(to: NSPoint(x: trailingOffset, y: 0))
            scroll.reflectScrolledClipView(scroll.contentView)
            XCTAssertEqual(scroll.documentVisibleRect.maxX, document.bounds.maxX, accuracy: 1)
        }
    }

    @MainActor
    private func inspectTable(
        _ source: String, width: CGFloat, inspect: (NSScrollView, NSView) -> Void
    ) throws {
        let hosting = NSHostingView(rootView: ChatMarkdown(source: source)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }

        hosting.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(tableScroll(in: hosting))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertEqual(scroll.contentView.bounds.width, width, accuracy: 1)
        inspect(scroll, document)
    }

    @MainActor
    private func tableScroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { self.tableScroll(in: $0) }.first
    }
}
