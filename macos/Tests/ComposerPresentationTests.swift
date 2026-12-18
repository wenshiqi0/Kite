import AppKit
import SwiftUI
import XCTest
@testable import Kite

final class ComposerPresentationTests: XCTestCase {
    @MainActor
    func testDraftMeasurementUsesWrappedLinesAndBoundsVeryLongDrafts() {
        let scroll = ComposerScrollView(frame: .zero)
        XCTAssertEqual(scroll.draftHeight(for: "", width: 380), 54)
        XCTAssertEqual(scroll.draftHeight(for: "一行草稿", width: 380), 54)

        let wrappedText = String(repeating: "需要在编辑区域自动换行。", count: 6)
        XCTAssertGreaterThan(scroll.draftHeight(for: wrappedText, width: 148), scroll.draftHeight(for: wrappedText, width: 400))
        let fourLines = "第一行\n第二行\n第三行\n第四行"
        XCTAssertGreaterThan(scroll.draftHeight(for: fourLines + "\n", width: 380), scroll.draftHeight(for: fourLines, width: 380))
        XCTAssertEqual(scroll.draftHeight(for: String(repeating: "下一行\n", count: 100), width: 380), ComposerScrollView.maximumEditorHeight)
    }

    @MainActor
    func testMultilineComposerKeepsTheFocusedEditorDuringIMEAndScrolling() async throws {
        let model = ClientModel()
        let (host, window) = presentTranscriptFixture(ChatComposer(model: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .background(Color(nsColor: .windowBackgroundColor)))
        window.setContentSize(NSSize(width: 420, height: 176))
        defer { window.close() }

        try await waitForLayout(host) { self.editor(in: host) != nil }
        let editor = try XCTUnwrap(self.editor(in: host))
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        XCTAssertEqual(scroll.frame.height, 54, accuracy: 0.5)
        XCTAssertTrue(window.makeFirstResponder(editor))

        let cursor = NSRange(location: NSNotFound, length: 0)
        let draft = "第一行核对输入状态\n第二行核对上下文\n第三行保留未发草稿\n第四行检查键盘焦点\n第五行补充说明："
        editor.insertText(draft, replacementRange: cursor)
        try await waitForLayout(host) { scroll.frame.height > 54 }
        XCTAssertLessThan(scroll.frame.height, ComposerScrollView.maximumEditorHeight)
        XCTAssertEqual(model.draft, draft)
        XCTAssertTrue(window.firstResponder === editor)

        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: cursor)
        let marked = editor.markedRange()
        let selection = editor.selectedRange()
        window.setContentSize(NSSize(width: 392, height: 176))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(model.draft, draft)
        XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertEqual(editor.markedRange(), marked)
        editor.insertText("中", replacementRange: cursor)
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(model.draft, draft + "中")
        XCTAssertTrue(editor.undoManager?.canUndo == true)
        try savePNG(host)

        model.draft = String(repeating: "需要内部滚动的草稿段落\n", count: 28)
        try await waitForLayout(host) {
            scroll.frame.height >= ComposerScrollView.maximumEditorHeight - 0.5 && editor.frame.height > scroll.contentSize.height
        }
        editor.scrollRangeToVisible(NSRange(location: (editor.string as NSString).length, length: 0))
        XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 0)
        XCTAssertTrue(window.firstResponder === editor)

        model.draft = ""
        try await waitForLayout(host) { editor.string.isEmpty && abs(scroll.frame.height - 54) < 0.5 }
        XCTAssertTrue(self.editor(in: host) === editor)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.frame.height, scroll.contentSize.height, accuracy: 1)
    }

    @MainActor
    func testReadingDetailsReleasesComposerAndRetainsItsDraftAndSelection() async throws {
        let state = ComposerReadingFixture()
        let (host, window) = presentTranscriptFixture(ComposerReadingFixtureView(state: state))
        defer { window.close() }
        try await waitForLayout(host) { window.isKeyWindow && self.editor(in: host) != nil }
        let editor = try XCTUnwrap(self.editor(in: host))
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.insertText("保留这条草稿 👩🏻‍💻", replacementRange: NSRange(location: NSNotFound, length: 0))
        let selection = (editor.string as NSString).range(of: "草稿")
        editor.setSelectedRange(selection)
        let commandReturn = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36
        ))
        XCTAssertTrue(editor.performKeyEquivalent(with: commandReturn))
        XCTAssertEqual(state.submissions, 1)

        state.showingDetails = true
        try await waitForLayout(host) { !editor.keyboardActive && window.firstResponder !== editor }
        XCTAssertFalse(editor.acceptsFirstResponder)
        // AppKit can successfully fall back to the window when the requested view declines focus.
        _ = window.makeFirstResponder(editor)
        XCTAssertFalse(window.firstResponder === editor)
        XCTAssertFalse(editor.performKeyEquivalent(with: commandReturn))
        XCTAssertEqual(state.submissions, 1)
        XCTAssertTrue(window.sheets.isEmpty)

        func backButton() -> NSButton? {
            nativeView(NSButton.self, in: host) { $0.accessibilityIdentifier() == "workspace-page-back" }
        }
        try await waitForLayout(host) { backButton() != nil }
        let back = try XCTUnwrap(backButton())
        back.performClick(nil)
        try await waitForLayout(host) { editor.keyboardActive && !state.showingDetails }
        XCTAssertTrue(self.editor(in: host) === editor)
        XCTAssertEqual(state.draft, "保留这条草稿 👩🏻‍💻")
        XCTAssertEqual(editor.string, state.draft)
        XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertTrue(editor.performKeyEquivalent(with: commandReturn))
        XCTAssertEqual(state.submissions, 2)
    }

    @MainActor
    private func editor(in view: NSView) -> ComposerTextView? {
        if let editor = view as? ComposerTextView { return editor }
        return view.subviews.lazy.compactMap { self.editor(in: $0) }.first
    }

    @MainActor
    private func savePNG(_ view: NSView) throws {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/presentation", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appendingPathComponent("chat-composer-multiline.png"), options: .atomic)
    }
}

@MainActor @Observable
private final class ComposerReadingFixture {
    var showingDetails = false
    var draft = ""
    var submissions = 0
}

private struct ComposerReadingFixtureView: View {
    let state: ComposerReadingFixture

    var body: some View {
        ComposerEditor(text: state.draft, onEdit: { state.draft = $0 }, onSubmit: { state.submissions += 1 },
                       keyboardActive: !state.showingDetails)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .opacity(state.showingDetails ? 0 : 1)
            .allowsHitTesting(!state.showingDetails)
            .overlay {
                if state.showingDetails {
                    WorkspaceDetailPage(title: tr("chat_select_text"), onBack: { state.showingDetails = false }) {
                        ChatTextSelectionView(text: "这是一段离线测试文本。")
                    }
                }
            }
    }
}
