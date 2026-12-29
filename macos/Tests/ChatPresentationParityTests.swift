import AppKit
import SwiftUI
import XCTest
@testable import Kite

final class ChatPresentationParityTests: XCTestCase {
    func testExpandedTableUsesParsedColumnsAndCopiesEveryRow() throws {
        let markdown = """
        | Work | Result | Time | Evidence |
        | :--- | :---: | ---: | :--- |
        | `x \u{1F469}\u{200D}\u{1F4BB}` | **passed** | 72ms | [trace](kite-attachment:0) |
        | release \\| validation | complete | 88ms | |
        """
        let table = try parsedTable(markdown)
        XCTAssertTrue(table.needsViewer)
        XCTAssertEqual(table.copyText, "Work\tResult\tTime\tEvidence\nx 👩‍💻\tpassed\t72ms\ttrace\nrelease | validation\tcomplete\t88ms\t")
        let firstRow = try XCTUnwrap(table.bodyRows.first)
        XCTAssertEqual(table.cells(in: firstRow)[3]?.runs.first?.link, URL(string: "kite-attachment:0"))
        XCTAssertEqual(table.columns[2].alignment, .right)
        XCTAssertFalse(try parsedTable("| Work | Status |\n| --- | --- |\n| Build | Pass |").needsViewer)
        XCTAssertTrue(try parsedTable("| Work |\n| --- |\n" + (0..<11).map { "| Row \($0) |" }.joined(separator: "\n")).needsViewer)
        XCTAssertFalse(ChatMarkdownTableData.pinsFirstColumn(widths: [160, 176, 160], viewport: 320))
        XCTAssertTrue(ChatMarkdownTableData.pinsFirstColumn(widths: [96, 176, 160], viewport: 320))
        XCTAssertFalse(ChatMarkdownTableData.pinsFirstColumn(widths: [96, 100], viewport: 320))
    }

    @MainActor
    func testTableViewerScrollsBothAxesAndRendersPreviewAndFullView() async throws {
        let columns = "| Check | Status | Source | Build output | File | Notes | Follow-up | Evidence |"
        let divider = "| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |"
        let rows = (0..<36).map { index in
            "| Run \(index) | Verified | Build diagnostics | Each row wraps to show relevant output | workspace-kite-\(index).json | Native layout record | Recheck before tagging | Fixture artifact \(index) |"
        }
        let markdown = ([columns, divider] + rows).joined(separator: "\n")
        let model = ClientModel()
        let preview = VStack(alignment: .leading, spacing: 14) {
            MessageRow(model: model, message: item("prompt", role: .user, source: "请列出验证结果。"))
            MessageRow(model: model, message: item("response", role: .assistant, source: """
                ## 本地验证

                表格保留每项检查的完整输出与证据。

                \(markdown)
                """))
        }
        .padding(16)
        .frame(width: 440, height: 300, alignment: .top)
        .background(Color(nsColor: .textBackgroundColor))
        let (previewHost, previewWindow) = fixture(preview, size: CGSize(width: 440, height: 300))
        defer { previewWindow.contentView = nil }
        previewHost.layoutSubtreeIfNeeded()
        try savePNG(previewHost, as: "chat-rich-table-preview")

        let table = try parsedTable(markdown)
        let (viewer, viewerWindow) = fixture(WorkspaceDetailPage(title: chatExtra("table_title"), onBack: {}) {
            ChatMarkdownTableViewer(table: table)
        }, size: CGSize(width: 780, height: 540))
        defer { viewerWindow.contentView = nil }
        func mainScroll() -> NSScrollView? {
            descendants(of: viewer, matching: NSScrollView.self).first { scroll in
                guard let size = scroll.documentView?.bounds.size else { return false }
                return size.width > scroll.contentView.bounds.width + 1 && size.height > scroll.contentView.bounds.height + 1
            }
        }
        try await waitForLayout(viewer) { mainScroll() != nil }
        let scroll = try XCTUnwrap(mainScroll())
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertTrue(ChatMarkdownTableData.pinsFirstColumn(widths: table.viewerWidths, viewport: scroll.contentView.bounds.width))
        try savePNG(viewer, as: "chat-rich-table-viewer")
        let x = min(138, document.bounds.width - scroll.contentView.bounds.width)
        scroll.contentView.scroll(to: CGPoint(x: x, y: 76))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitForLayout(viewer) { scroll.documentVisibleRect.minX > 0 && scroll.documentVisibleRect.minY > 0 }
        XCTAssertEqual(scroll.documentVisibleRect.minX, x, accuracy: 2)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 76, accuracy: 2)
        try await Task.sleep(for: .milliseconds(40))
        viewer.layoutSubtreeIfNeeded()
        try savePNG(viewer, as: "chat-rich-table-scrolled")
    }

    @MainActor
    func testToolActionAndFailureSurfaceKeepLiteralOutput() throws {
        let name = "desktop_screenshot"
        let output = "[error] **literal**\r\n" + String(repeating: "👩‍💻", count: 1140) + "\n"
        let failed = ToolInfo(label: name, summary: "Capture display 2", name: "kite__desktop_screenshot",
                              arguments: "{\"display\":2}\r\n", output: output, complete: true, failed: true, computer: true)
        let pending = ToolInfo(label: "MCP", summary: "MCP", name: "list_tools", arguments: "\t", output: "",
                               complete: false, failed: false, computer: false)
        var success = pending
        success.complete = true
        success.output = "Published"
        let failedCall = ChatToolCall(id: "capture", tool: failed)
        let successCall = ChatToolCall(id: "publish", tool: success)
        var group = ChatWorkGroup(anchor: "capture", calls: [failedCall, successCall])
        XCTAssertEqual(group.currentChatTool, failed)
        group.calls.insert(ChatToolCall(id: "list", tool: pending), at: 0)
        XCTAssertEqual(group.currentChatTool, pending)
        XCTAssertEqual(failed.chatActionLabel, chatExtra("tool_desktop_screenshot"))
        XCTAssertEqual(failed.chatActionSummary, "Capture display 2")
        XCTAssertEqual(failed.chatActivityTitle, "Capture display 2")
        let shell = ToolInfo(label: "test", summary: "", name: "exec_command",
                             arguments: "cargo test --secret", output: "", complete: false, failed: false, computer: false)
        XCTAssertEqual(shell.chatActivityTitle, chatExtra("tool_action_test"))
        let unknown = ToolInfo(label: "unrecognized", summary: "", name: "Run echo private",
                               arguments: "private", output: "", complete: true, failed: false, computer: false)
        XCTAssertEqual(unknown.chatActivityTitle, chatExtra("tool_action_generic"))
        XCTAssertNil(pending.chatActionSummary)
        XCTAssertEqual(chatToolLiteralChunks(output).joined(), output)

        let detail = WorkspaceDetailPage(title: failedCall.tool.chatActionLabel, onBack: {}) {
            ChatToolDetails { failedCall.tool }
        }
        let (host, window) = fixture(detail, size: CGSize(width: 408, height: 452))
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try savePNG(host, as: "chat-tool-failure-details")
    }

    @MainActor
    func testGeneratedImageAndSelectedTextRenderAsWorkspacePages() async throws {
        let gradient = try XCTUnwrap(CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [NSColor(srgbRed: 0.08, green: 0.18, blue: 0.32, alpha: 1).cgColor,
                     NSColor(srgbRed: 0.19, green: 0.67, blue: 0.63, alpha: 1).cgColor] as CFArray,
            locations: [0, 1]
        ))
        let context = try XCTUnwrap(CGContext(data: nil, width: 960, height: 540, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.drawLinearGradient(gradient, start: CGPoint(x: 480, y: 540), end: CGPoint(x: 480, y: 0), options: [])
        context.setFillColor(NSColor(srgbRed: 0.85, green: 0.96, blue: 0.91, alpha: 1).cgColor)
        context.fillEllipse(in: CGRect(x: 623, y: 295, width: 113, height: 113))
        context.beginPath()
        context.addLines(between: [.zero, CGPoint(x: 0, y: 158), CGPoint(x: 261, y: 298), CGPoint(x: 438, y: 172),
                                   CGPoint(x: 675, y: 238), CGPoint(x: 960, y: 147), CGPoint(x: 960, y: 0)])
        context.closePath()
        context.setFillColor(NSColor(srgbRed: 0.08, green: 0.23, blue: 0.31, alpha: 1).cgColor)
        context.fillPath()
        let image = try XCTUnwrap(context.makeImage())
        let bytes = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let core = ChatAttachmentCoreFixture(generated: bytes)
        let base = try KiteCore(secretStore: ChatParitySecrets(), observer: ChatParityObserver())
        var snapshot = try base.snapshot()
        snapshot.selectedHost = "fixture-host"
        snapshot.conversationContext = "fixture-conversation"
        let model = ClientModel(core: core)
        model.accept(snapshot)
        let file = AttachmentInfo(id: String(repeating: "a", count: 64), name: "夜色预览.png", mime: "image/png",
                                  size: UInt64(bytes.count), generatedImage: true)
        let page = ChatAttachmentPreview.page(model: model, file: file, target: model.destination)
        XCTAssertEqual(page.title, file.name)
        let width = try XCTUnwrap(page.preferredWidth)
        let (imageHost, imageWindow) = fixture(WorkspaceDetailPage(title: page.title, onBack: {}) {
            page.content
        }, size: CGSize(width: width, height: 520))
        defer { imageWindow.contentView = nil }
        try await waitForLayout(imageHost) { !self.descendants(of: imageHost, matching: NSScrollView.self).isEmpty }
        XCTAssertTrue(imageWindow.sheets.isEmpty)
        try savePNG(imageHost, as: "chat-image-reading-page")

        let sample = """
        本地检查报告

        检查内容包含代码复制、图像查看和表格滚动。
        可以通过鼠标选择任意一段，或直接复制全文。

        run --mode fixture --format json
        """
        let (textHost, textWindow) = fixture(WorkspaceDetailPage(title: tr("chat_select_text"), onBack: {}) {
            ChatTextSelectionView(text: sample)
        }, size: CGSize(width: 468, height: 440))
        defer { textWindow.contentView = nil }
        try await waitForLayout(textHost) {
            self.descendants(of: textHost, matching: NSTextView.self).contains { $0.string == sample }
        }
        XCTAssertTrue(textWindow.sheets.isEmpty)
        try savePNG(textHost, as: "chat-text-reading-page")
    }

    @MainActor
    func testDesktopChatLoadsOriginalImagesBeforeOpeningAndReusesThem() async throws {
        let core = ChatAttachmentCoreFixture()
        let base = try KiteCore(secretStore: ChatParitySecrets(), observer: ChatParityObserver())
        var snapshot = try base.snapshot()
        snapshot.selectedHost = "fixture-host"
        snapshot.conversationContext = "fixture-conversation"
        let model = ClientModel(core: core)
        model.accept(snapshot)
        let image = AttachmentInfo(id: String(repeating: "a", count: 64), name: "generated.png", mime: "image/png", size: 1,
                                   generatedImage: true)
        let upload = AttachmentInfo(id: String(repeating: "b", count: 32), name: "uploaded.png", mime: "image/png", size: 1,
                                    generatedImage: false)
        let video = AttachmentInfo(id: String(repeating: "c", count: 32), name: "clip.mp4", mime: "video/mp4", size: 1,
                                   generatedImage: false)
        let content = ChatAttachmentContent(model: model, files: [image, upload, video], context: snapshot.conversationContext)
        let (host, window) = fixture(content, size: CGSize(width: 400, height: 360))
        defer { window.contentView = nil }
        try await waitForLayout(host) { core.generatedCalls > 0 && core.attachmentCalls > 0 }
        XCTAssertEqual(core.thumbnailCalls, 0)

        // Opening either image reuses the bytes downloaded by the desktop grid.
        let generated = try await model.loadChatAttachment(context: snapshot.conversationContext, file: image)
        let uploaded = try await model.loadChatAttachment(context: snapshot.conversationContext, file: upload)
        XCTAssertEqual(generated, Data([1]))
        XCTAssertEqual(uploaded, Data([2]))
        XCTAssertEqual(core.generatedCalls, 1)
        XCTAssertEqual(core.attachmentCalls, 1)
        do {
            _ = try await model.loadChatAttachment(context: "old-conversation", file: image)
            XCTFail("An attachment from a different conversation should be canceled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    @MainActor
    func testLoadChatAttachmentCachesCoalescesAndRetriesAfterFailure() async throws {
        let core = ChatAttachmentCoreFixture(delayNanoseconds: 40_000_000, failAttachmentOnce: true)
        let base = try KiteCore(secretStore: ChatParitySecrets(), observer: ChatParityObserver())
        var snapshot = try base.snapshot()
        snapshot.selectedHost = "fixture-host"
        snapshot.conversationContext = "fixture-conversation"
        let model = ClientModel(core: core)
        model.accept(snapshot)
        let id = String(repeating: "b", count: 32)

        // First attempt fails and must not poison the cache.
        do {
            _ = try await model.loadChatAttachment(context: snapshot.conversationContext, id: id)
            XCTFail("Expected transient attachment failure")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
        XCTAssertEqual(core.attachmentCalls, 1)

        // Concurrent retries coalesce into a single core request.
        async let first = model.loadChatAttachment(context: snapshot.conversationContext, id: id)
        async let second = model.loadChatAttachment(context: snapshot.conversationContext, id: id)
        let (a, b) = try await (first, second)
        XCTAssertEqual(a, Data([2]))
        XCTAssertEqual(b, Data([2]))
        XCTAssertEqual(core.attachmentCalls, 2)

        // Subsequent reads hit the in-memory cache without another core request.
        let cached = try await model.loadChatAttachment(context: snapshot.conversationContext, id: id)
        XCTAssertEqual(cached, Data([2]))
        XCTAssertEqual(core.attachmentCalls, 2)
    }

    private func parsedTable(_ source: String) throws -> ChatMarkdownTableData {
        let document = ChatMarkdownDocument(source: source, allowsAttachmentLinks: true)
        let block = try XCTUnwrap(document.blocks.first { if case .table = $0.kind { true } else { false } })
        guard case .table(let columns) = block.kind else { throw CocoaError(.fileReadCorruptFile) }
        return ChatMarkdownTableData(columns: columns, rows: block.children)
    }

    private func item(_ id: String, role: ItemRole, source: String) -> ItemInfo {
        ItemInfo(id: id, role: role, blocks: [.text(text: source)], intermediate: false, origin: nil)
    }

    @MainActor
    private func fixture<Content: View>(_ content: Content, size: CGSize) -> (NSView, NSWindow) {
        let hosting = NSHostingView(rootView: content.background(Color(nsColor: .windowBackgroundColor)).preferredColorScheme(.dark))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = hosting
        return (hosting, window)
    }

    @MainActor
    private func descendants<T: NSView>(of view: NSView, matching: T.Type) -> [T] {
        let matchingView = (view as? T).map { [$0] } ?? []
        return matchingView + view.subviews.flatMap { descendants(of: $0, matching: matching) }
    }

    @MainActor
    private func savePNG(_ view: NSView, as name: String) throws {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/presentation", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("\(name).png"), options: .atomic)
    }
}

private final class ChatAttachmentCoreFixture: KiteCore, @unchecked Sendable {
    private let lock = NSLock()
    private let generated: Data
    private let delayNanoseconds: UInt64
    private var failAttachmentOnce: Bool
    private var attachmentCallCount = 0
    private var generatedCallCount = 0
    private var thumbnailCallCount = 0

    init(generated: Data = Data([1]), delayNanoseconds: UInt64 = 0, failAttachmentOnce: Bool = false) {
        self.generated = generated
        self.delayNanoseconds = delayNanoseconds
        self.failAttachmentOnce = failAttachmentOnce
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("The attachment fixture uses a handle-less Core") }

    var attachmentCalls: Int { lock.withLock { attachmentCallCount } }
    var generatedCalls: Int { lock.withLock { generatedCallCount } }
    var thumbnailCalls: Int { lock.withLock { thumbnailCallCount } }

    override func chatThumbnail(context: String, id: String) async throws -> Data {
        XCTAssertEqual(context, "fixture-conversation")
        lock.withLock { thumbnailCallCount += 1 }
        return Data([3])
    }

    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        ConversationDeltaInfo(context: context, revision: revision, reset: false, edits: [])
    }

    override func chatImage(context: String, id: String) async throws -> Data {
        XCTAssertEqual(context, "fixture-conversation")
        XCTAssertEqual(id, String(repeating: "a", count: 64))
        lock.withLock { generatedCallCount += 1 }
        return generated
    }

    override func chatAttachment(context: String, id: String) async throws -> Data {
        XCTAssertEqual(context, "fixture-conversation")
        XCTAssertEqual(id, String(repeating: "b", count: 32))
        let shouldFail = lock.withLock { () -> Bool in
            attachmentCallCount += 1
            if failAttachmentOnce {
                failAttachmentOnce = false
                return true
            }
            return false
        }
        if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
        if shouldFail {
            throw NSError(domain: "KiteTest", code: 1)
        }
        return Data([2])
    }
}

private final class ChatParitySecrets: SecretStore {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws { throw SecretStoreError.Failure(details: "The fixture creates no identity") }
}

private final class ChatParityObserver: CoreObserver {
    func stateChanged(snapshot: CoreSnapshot) {}
}
