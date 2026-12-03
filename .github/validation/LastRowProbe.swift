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
    var appeared: Set<ProbeRow.ID> = []
}

private struct ProbeTranscript: View {
    let rows: [ProbeRow]
    let model: ProbeModel
    let showsStatus: Bool
    private let heights: [CGFloat] = [577, 20, 20, 203, 395, 20, 20, 20, 20, 908, 20, 96, 20]

    var body: some View {
        ChatTranscriptViewport(scope: ChatTranscriptScope(host: "fixture", conversation: "cold"), revision: 1,
                               request: model.request, didScrollToRequest: { model.deliveredRequest = $0 }) { _ in
            ForEach(rows) { row in
                let isLast = row.id == rows.last?.id
                let height = heights[row.index % heights.count]
                Group {
                    if isLast {
                        ScrollView(.horizontal) {
                            Text("Wide content in the latest reply").frame(width: 800, alignment: .leading)
                        }.frame(height: 20)
                    } else {
                        Text("Message \(row.index)")
                    }
                }
                .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .topLeading)
                .background { if isLast { ReplyProbe() } }
                .onAppear { model.appeared.insert(row.id) }
            }
            if showsStatus { Text("Responding").frame(height: 21) }
        }
    }
}

private struct ReplyProbe: NSViewRepresentable {
    final class Marker: NSView {}
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}
}

@MainActor
private func nativeView<Native: NSView>(_ type: Native.Type, in view: NSView) -> Native? {
    if let match = view as? Native { return match }
    for child in view.subviews {
        if let match = nativeView(type, in: child) { return match }
    }
    return nil
}

@main
struct LastRowProbe {
    private enum Mode: String { case native, row, lateRow = "late-row" }

    @MainActor
    static func main() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let mode = arguments.first.flatMap(Mode.init(rawValue:)) ?? .native
        let count = arguments.count >= 2 ? Int(arguments[1]) ?? 6 : 6
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        var passed = 0
        for attempt in 1...max(1, count) {
            if try await run(mode: mode, attempt: attempt, app: app) { passed += 1 }
        }
        print("mode=\(mode.rawValue) passed=\(passed)/\(max(1, count))")
    }

    @MainActor
    private static func run(mode: Mode, attempt: Int, app: NSApplication) async throws -> Bool {
        let model = ProbeModel()
        let rows = (0..<240).map(ProbeRow.init(index:))
        let destination = AnyHashable(rows.last!.id)
        let root = ProbeTranscript(rows: rows, model: model, showsStatus: attempt.isMultiple(of: 2))
        let hosting = NSHostingController(rootView: root.preferredColorScheme(.dark))
        hosting.sizingOptions = []
        let size = NSSize(width: 420, height: 340)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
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
            guard let probe = nativeView(ReplyProbe.Marker.self, in: document) else { return false }
            return scroll.documentVisibleRect.intersects(probe.convert(probe.bounds, to: document))
                && nativeView(NSScrollView.self, in: document)?.documentView != nil
        }
        func report(_ phase: String) {
            let visible = scroll.documentVisibleRect
            print("attempt=\(attempt) phase=\(phase) doc=\(document.bounds.height) y=\(visible.minY) h=\(visible.height) footer=\(String(describing: footerBottom())) replyVisible=\(replyVisible()) appeared=\(model.appeared.count) key=\(window.isKeyWindow) active=\(app.isActive) delivered=\(model.deliveredRequest == destination)")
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
        return hasTail && model.appeared.count < rows.count / 4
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
