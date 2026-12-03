import AppKit
import Observation
import SwiftUI

// The viewport only passes these IDs through to ScrollViewProxy.
struct ProbeRow: Identifiable {
    struct ID: Hashable { let index: Int }
    let index: Int
    var id: ID { ID(index: index) }
}

typealias ChatRequestTarget = AnyHashable
func tr(_ key: String) -> String { key }

@MainActor @Observable
private final class ProbeModel {
    var request: ChatRequestTarget?
    var deliveredRequest: ChatRequestTarget?
    var replyGrowth: CGFloat = 0
    var markdown: String?
    var revision: UInt64 = 1
}

private struct ProbeTranscript: View {
    let rows: [ProbeRow]
    let model: ProbeModel
    let showsStatus: Bool
    let usesRange: Bool
    private let heights: [CGFloat] = [577, 20, 20, 203, 395, 20, 20, 20, 20, 908, 20, 96, 20]

    var body: some View {
        if usesRange {
            viewport { ForEach(0...(rows.count - 1), id: \.self) { index in row(at: index) } }
        } else {
            viewport { ForEach(rows) { item in row(at: item.index) } }
        }
    }

    private func viewport<Rows: View>(@ViewBuilder rows: () -> Rows) -> some View {
        let history = rows()
        return ChatTranscriptViewport(scope: ChatTranscriptScope(host: "fixture", conversation: "gesture"), revision: model.revision,
                               request: model.request, didScrollToRequest: { model.deliveredRequest = $0 }) { _ in
            history
            if showsStatus { Text("Responding").frame(height: 21) }
        }
    }

    private func row(at index: Int) -> some View {
        let latest = rows.count - 1
        let markdown = index == latest ? model.markdown : nil
        let height: CGFloat? = markdown == nil ? heights[index % heights.count] + (index == latest ? model.replyGrowth : 0) : nil
        return Group {
            if let markdown {
                ChatMarkdown(source: markdown, streaming: true)
            } else if index == latest {
                ScrollView(.horizontal) {
                    Text("Wide content in the latest reply").frame(width: 800, alignment: .leading)
                }.frame(height: 20)
            } else {
                Text("Message \(index)")
            }
        }
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .topLeading)
        .background { if index == latest { ReplyProbe() } }
    }
}

private struct ReplyProbe: NSViewRepresentable {
    static let identifier = NSUserInterfaceItemIdentifier("transcript-reply-fixture")
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.identifier = Self.identifier
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

@MainActor
private func nativeView<Native: NSView>(_ type: Native.Type, in view: NSView,
                                        matching: (Native) -> Bool = { _ in true }) -> Native? {
    if let match = view as? Native, matching(match) { return match }
    for child in view.subviews {
        if let match = nativeView(type, in: child, matching: matching) { return match }
    }
    return nil
}

@main
struct LastRowProbe {
    private enum Mode: String { case native, row, lateRow = "late-row" }
    private enum Identity: String { case range, identified }
    private enum Content: String { case plain, status, table }
    private static let table = """
        | Scenario and viewport measurement | Native window activity | Expected transcript behavior | Observed rendered result |
        | --- | --- | --- | --- |
        | Initial long transcript | The native finished layout | The latest reply remains visible | Check the actual visible footer |
        """

    @MainActor
    static func main() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let mode = arguments.first.flatMap(Mode.init(rawValue:)) ?? .native
        let count = arguments.count >= 2 ? Int(arguments[1]) ?? 6 : 6
        let identity = arguments.dropFirst(2).first.flatMap(Identity.init(rawValue:)) ?? .range
        let content = arguments.dropFirst(3).first.flatMap(Content.init(rawValue:)) ?? .plain
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        var passed = 0
        for attempt in 1...max(1, count) {
            if try await run(mode: mode, attempt: attempt, identity: identity, content: content, app: app) { passed += 1 }
        }
        print("mode=\(mode.rawValue) identity=\(identity.rawValue) content=\(content.rawValue) passed=\(passed)/\(max(1, count))")
    }

    @MainActor
    private static func run(mode: Mode, attempt: Int, identity: Identity, content: Content, app: NSApplication) async throws -> Bool {
        let model = ProbeModel()
        let rows = (0..<240).map(ProbeRow.init(index:))
        let destination = identity == .range ? AnyHashable(239) : AnyHashable(rows.last!.id)
        model.markdown = content == .table ? table : nil
        let root = ProbeTranscript(rows: rows, model: model, showsStatus: content == .status, usesRange: identity == .range)
        let hosting = NSHostingController(rootView: root.preferredColorScheme(.dark))
        hosting.sizingOptions = []
        let size = NSSize(width: 420, height: 340)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.contentViewController = hosting
        window.setContentSize(size)
        window.center()
        window.makeKeyAndOrderFront(nil)
        if !app.isActive { app.activate(ignoringOtherApps: true) }
        defer { window.close() }

        let ready = try await wait(hosting.view) { nativeView(NSScrollView.self, in: hosting.view)?.documentView != nil }
        guard ready, let scroll = nativeView(NSScrollView.self, in: hosting.view), let document = scroll.documentView else {
            print("attempt=\(attempt) no native scroll view")
            return false
        }
        func footerBottom() -> CGFloat? {
            nativeView(ChatTranscriptFooterView.self, in: document).map { $0.convert($0.bounds, to: document).maxY }
        }
        func footerVisible() -> Bool {
            guard let footer = footerBottom() else { return false }
            return abs(footer - scroll.documentVisibleRect.maxY) <= 2
        }
        func replyVisible() -> Bool {
            guard let probe = nativeView(NSView.self, in: document, matching: { $0.identifier == ReplyProbe.identifier }) else { return false }
            return scroll.documentVisibleRect.intersects(probe.convert(probe.bounds, to: document))
                && nativeView(NSScrollView.self, in: document)?.documentView != nil
        }
        func report(_ phase: String) {
            let visible = scroll.documentVisibleRect
            print("attempt=\(attempt) phase=\(phase) doc=\(document.bounds) visible=\(visible) footer=\(String(describing: footerBottom())) replyVisible=\(replyVisible()) key=\(window.isKeyWindow) active=\(app.isActive) delivered=\(model.deliveredRequest == destination)")
        }

        if mode != .row {
            _ = try await wait(hosting.view) { footerVisible() }
            report("native-end")
        }
        if mode != .native {
            model.request = destination
            _ = try await wait(hosting.view) { replyVisible() }
            report("requested-row")
            if replyVisible(), let footer = footerBottom() {
                let clip = scroll.contentView
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: footer - scroll.documentVisibleRect.height))
                scroll.reflectScrolledClipView(clip)
            }
        }
        let hasTail = try await wait(hosting.view) { footerVisible() && replyVisible() }
        report("final")
        return hasTail
    }

    @MainActor
    private static func wait(_ host: NSView, until ready: () -> Bool) async throws -> Bool {
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if ready() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return ready()
    }
}
