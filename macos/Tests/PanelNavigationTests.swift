import SwiftUI
import XCTest
@testable import Kite

final class PanelNavigationTests: XCTestCase {
    private let studio = WorkspaceSessionKey(hostId: "studio", sessionId: "shared")
    private let mini = WorkspaceSessionKey(hostId: "mini", sessionId: "shared")
    private let offline = WorkspaceSessionKey(hostId: "offline", sessionId: "shared")

    func testKeyboardCursorFollowsACompositeSessionKeyThroughRefresh() {
        var cursor = PanelRowCursor<WorkspaceSessionKey>()
        let before = [studio, mini, offline]
        cursor.move(in: before, forward: true)
        cursor.move(in: before, forward: true)
        XCTAssertEqual(cursor.confirmedRow(in: before), mini)

        let reordered = [mini, offline, studio]
        cursor.reconcile(with: reordered)
        XCTAssertEqual(cursor.confirmedRow(in: reordered), mini)
        cursor.move(in: reordered, forward: true)
        XCTAssertEqual(cursor.confirmedRow(in: reordered), offline)

        let removed = [mini, studio]
        cursor.reconcile(with: removed)
        XCTAssertNil(cursor.confirmedRow(in: removed))
        cursor.move(in: removed, forward: false)
        XCTAssertEqual(cursor.confirmedRow(in: removed), studio)
    }

    @MainActor
    func testNativeSearchUsesTwoEscapesAndOpensOnlyTheConfirmedHost() async throws {
        let fixture = PanelKeyboardFixture(rows: [studio, mini, offline])
        let (window, view) = try await show(fixture, width: 320)
        defer { window.close() }
        try await waitUntil { self.searchField(in: view) != nil }
        let field = try XCTUnwrap(searchField(in: view))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === editor)
        editor.insertText("字幕", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await waitUntil { fixture.query == "字幕" }

        try key(.downArrow, code: 125, in: window, modifiers: .numericPad)
        try await waitUntil { fixture.hasResultsFocus }
        try key(.downArrow, code: 125, in: window, modifiers: .numericPad)
        try await waitUntil { fixture.cursorRow == self.mini }
        XCTAssertTrue(fixture.opened.isEmpty)

        fixture.rows = [offline, mini, studio]
        try await pause()
        try key(.return, code: 36, in: window)
        try await waitUntil { fixture.opened == [self.mini] }

        fixture.rows = [offline, studio]
        try await waitUntil { fixture.cursorRow == nil }
        try key(.return, code: 36, in: window)
        try await pause()
        XCTAssertEqual(fixture.opened, [mini])
        XCTAssertTrue(fixture.hasResultsFocus)

        try key(.escape, code: 53, in: window)
        try await waitUntil { !fixture.hasResultsFocus }
        try await waitUntil { field.currentEditor() != nil }
        XCTAssertEqual(fixture.query, "字幕")
        try key(.escape, code: 53, in: window)
        try await waitUntil { self.searchField(in: view) == nil }
        XCTAssertEqual(fixture.opened, [mini])
    }

    @MainActor
    func testNarrowFilterKeepsKeyboardFocusAndSelectionSeparate() async throws {
        let fixture = PanelKeyboardFixture(rows: [studio, mini, offline])
        let (window, view) = try await show(fixture, width: 224)
        defer { window.close() }
        try await waitUntil { self.searchField(in: view) != nil }
        let field = try XCTUnwrap(searchField(in: view))
        XCTAssertTrue(window.makeFirstResponder(field))
        try key(.tab, code: 48, in: window)
        try await pause()
        XCTAssertNil(field.currentEditor())

        try key(.end, code: 119, in: window)
        try await pause()
        XCTAssertEqual(fixture.filter, 0)
        XCTAssertEqual(view.bounds.width, 224, accuracy: 1)
        try attach(view, name: "panel-narrow-keyboard-filter")

        try key(.space, code: 49, in: window)
        try await waitUntil { fixture.filter == 3 }
        try key(.rightArrow, code: 124, in: window, modifiers: .numericPad)
        try key(.return, code: 36, in: window)
        try await waitUntil { fixture.filter == 0 }
        XCTAssertTrue(fixture.opened.isEmpty)
    }

    @MainActor
    private func show(_ fixture: PanelKeyboardFixture, width: CGFloat) async throws -> (NSWindow, NSView) {
        if !NSApp.isActive {
            let activating = expectation(forNotification: NSApplication.didBecomeActiveNotification, object: NSApp)
            NSApp.activate()
            await fulfillment(of: [activating], timeout: 3)
        }
        let size = NSSize(width: width, height: 250)
        let view = NSHostingView(rootView: PanelKeyboardFixtureView(fixture: fixture).frame(width: width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        let focusing = expectation(forNotification: NSWindow.didBecomeKeyNotification, object: window)
        window.makeKeyAndOrderFront(nil)
        await fulfillment(of: [focusing], timeout: 3)
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertTrue(NSApp.isActive && window.isKeyWindow)
        view.layoutSubtreeIfNeeded()
        return (window, view)
    }

    @MainActor
    private func searchField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.accessibilityIdentifier() == "workspace-session-search" { return field }
        return view.subviews.lazy.compactMap { self.searchField(in: $0) }.first
    }

    @MainActor
    private func key(
        _ key: KeyEquivalent, code: UInt16, in window: NSWindow, modifiers: NSEvent.ModifierFlags = []
    ) throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                characters: String(key.character), charactersIgnoringModifiers: String(key.character),
                isARepeat: false, keyCode: code
            ))
            window.sendEvent(event)
        }
    }

    private func pause() async throws { try await Task.sleep(for: .milliseconds(80)) }

    @MainActor
    private func waitUntil(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        for _ in 0..<20 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(condition(), "The native focus or interaction did not settle", file: file, line: line)
    }

    @MainActor
    private func attach(_ view: NSView, name: String) throws {
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let bytes = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/presentation")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try bytes.write(to: folder.appendingPathComponent("\(name).png"), options: .atomic)
        let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@Observable private final class PanelKeyboardFixture {
    var rows: [WorkspaceSessionKey]
    var opened: [WorkspaceSessionKey] = []
    var query = ""
    var filter = 0
    var hasResultsFocus = false
    var cursorRow: WorkspaceSessionKey?

    init(rows: [WorkspaceSessionKey]) { self.rows = rows }
}

private struct PanelKeyboardFixtureView: View {
    @Bindable var fixture: PanelKeyboardFixture
    @State private var showingSearch = true
    @State private var requestsFocus = false
    @State private var cursor = PanelRowCursor<WorkspaceSessionKey>()
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showingSearch {
                PanelSearchField(
                    text: $fixture.query, requestsFocus: requestsFocus, active: true,
                    onFocus: { requestsFocus = false },
                    onMoveToResults: {
                        cursor.start(at: fixture.rows.first)
                        focused = true
                        return true
                    },
                    onClose: { showingSearch = false }
                )
                .padding(6)
                .background(SessionIslandStyle.card, in: RoundedRectangle(cornerRadius: 7))
            }
            PanelFilterStrip(
                options: [
                    PanelFilterOption(id: 0, label: "Recent conversations", count: 3, identifier: "test-recent"),
                    PanelFilterOption(id: 1, label: "Active conversations", count: 2, identifier: "test-active"),
                    PanelFilterOption(id: 2, label: "In progress", count: 2, identifier: "test-running"),
                    PanelFilterOption(id: 3, label: "Awaiting a reply", count: 1, identifier: "test-pending")
                ],
                selection: fixture.filter,
                scrolls: true
            ) { fixture.filter = $0 }
            PanelResultList(
                rows: fixture.rows, cursor: $cursor, focus: $focused, allowsKeyboardFocus: true,
                canOpen: true, label: "Session results",
                open: { fixture.opened.append($0) },
                escape: {
                    focused = false
                    requestsFocus = true
                }
            ) { focusedRow in
                VStack(spacing: 7) {
                    ForEach(fixture.rows, id: \.self) { row in
                        Text(row.hostId)
                            .foregroundStyle(SessionIslandStyle.text)
                            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                            .padding(.horizontal, 10)
                            .modifier(PanelCardSurface(keyboardFocused: row == focusedRow))
                            .id(row)
                    }
                }
            }
        }
        .padding(10)
        .background(SessionIslandStyle.background)
        .preferredColorScheme(.dark)
        .onChange(of: focused) { _, hasFocus in fixture.hasResultsFocus = hasFocus }
        .onChange(of: cursor.row) { _, row in fixture.cursorRow = row }
    }
}
