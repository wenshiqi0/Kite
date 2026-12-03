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
    private let heights: [CGFloat] = [577, 20, 20, 203, 395, 20, 20, 20, 20, 908, 20, 96, 20]

    var body: some View {
        ChatTranscriptViewport(scope: ChatTranscriptScope(host: "fixture", conversation: "gesture"), revision: model.revision,
                               request: model.request, didScrollToRequest: { model.deliveredRequest = $0 }, entries: rows) { item, _ in
            row(at: item.index)
        } trailing: { _ in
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

@MainActor
enum TableTrace {
    static var records: [String] = []
    static func record(_ text: String) {
        records.append("\(String(format: "%.6f", ProcessInfo.processInfo.systemUptime)) \(text)")
    }
}

@MainActor
private final class Gesture: NSObject {
    private(set) var started = false
    private(set) var scrolled = false
    private(set) var ended = false
    var isActive: Bool { started && !ended }

    init(scroll: NSScrollView) {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didStart(_:)), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        center.addObserver(self, selector: #selector(didScroll(_:)), name: NSScrollView.didLiveScrollNotification, object: scroll)
        center.addObserver(self, selector: #selector(didEnd(_:)), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
    }
    @objc private func didStart(_ notification: Notification) { started = true; TableTrace.record("fixture willStart") }
    @objc private func didScroll(_ notification: Notification) { scrolled = true; TableTrace.record("fixture didScroll") }
    @objc private func didEnd(_ notification: Notification) { ended = true; TableTrace.record("fixture didEnd") }
}

@main
struct StreamingTableProbe {
    private static let table = """
        | Scenario and viewport measurement | Native window activity | Expected transcript behavior | Observed rendered result |
        | --- | --- | --- | --- |
        | Initial long transcript | The native finished layout | The latest reply remains visible | Check the actual visible footer |
        """

    @MainActor
    static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        let count = args.first.flatMap(Int.init) ?? 3
        let compareCommitted = args.dropFirst().first == "committed"
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        for attempt in 1...max(1, count) {
            TableTrace.records = []
            let passed = try await run(app: app, compareCommitted: compareCommitted)
            print("attempt=\(attempt) mode=\(compareCommitted ? "committed" : "exact") passed=\(passed)")
            for record in TableTrace.records { print(record) }
        }
    }

    @MainActor
    private static func run(app: NSApplication, compareCommitted: Bool) async throws -> Bool {
        let model = ProbeModel()
        model.markdown = table
        let root = ProbeTranscript(rows: (0..<240).map(ProbeRow.init(index:)), model: model, showsStatus: false)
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
        let host = hosting.view
        guard try await wait(host, every: .milliseconds(10), { nativeView(NSScrollView.self, in: host)?.documentView != nil }),
              let scroll = nativeView(NSScrollView.self, in: host), let document = scroll.documentView else {
            TableTrace.record("missing native scroll view")
            return false
        }
        func reply() -> NSView? { nativeView(NSView.self, in: document, matching: { $0.identifier == ReplyProbe.identifier }) }
        func replyY() -> CGFloat? { reply().map { $0.convert($0.bounds, to: document).minY - scroll.documentVisibleRect.minY } }
        func footerGap() -> CGFloat? {
            nativeView(ChatTranscriptFooterView.self, in: document).map { $0.convert($0.bounds, to: document).maxY - scroll.documentVisibleRect.maxY }
        }
        func checkpoint(_ name: String) {
            TableTrace.record("sample \(name) clip=\(scroll.documentVisibleRect.minY)/\(document.bounds.height) replyY=\(String(describing: replyY())) replyHeight=\(String(describing: reply()?.bounds.height)) footerGap=\(String(describing: footerGap()))")
        }
        func atLatest() -> Bool { footerGap().map { abs($0) <= 2 } ?? false }
        guard try await wait(host, every: .milliseconds(10), {
            guard let reply = reply(), nativeView(NSScrollView.self, in: document)?.documentView != nil else { return false }
            return atLatest() && scroll.documentVisibleRect.intersects(reply.convert(reply.bounds, to: document))
        }) else { checkpoint("no-cold-tail"); return false }
        try await settle(host)
        checkpoint("initial")

        var passed = true
        func streamRow(_ index: Int, check: (CGFloat) -> Bool) async throws {
            guard let previousHeight = reply()?.bounds.height, let markdown = model.markdown else { passed = false; return }
            model.revision += 1
            model.markdown = markdown + "\n| Update \(index) | Deliver another part of the response | Observe the viewport during layout | The visible text grows in several wrapped lines |"
            var observedFrames = 0
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(8))
                host.layoutSubtreeIfNeeded()
                guard let height = reply()?.bounds.height, height > previousHeight else { continue }
                checkpoint("row\(index).\(observedFrames).immediate")
                if compareCommitted {
                    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
                    checkpoint("row\(index).\(observedFrames).committed")
                }
                if !check(height - previousHeight) { passed = false; TableTrace.record("assertion failed row=\(index) sample=\(observedFrames)") }
                observedFrames += 1
                if observedFrames == 4 { return }
            }
            passed = false
        }

        for index in 1...6 {
            guard let originalY = replyY() else { return false }
            var previousY = originalY
            try await streamRow(index) { growth in
                guard let actualY = replyY() else { return false }
                defer { previousY = actualY }
                let alignedY = originalY - growth
                guard actualY <= previousY + 2, actualY >= alignedY - 2 else { return false }
                return actualY >= originalY - 2 || (abs(actualY - alignedY) <= 2 && atLatest())
            }
            if !atLatest() { passed = false; checkpoint("row\(index).wrong-final-tail") }
        }

        let gesture = Gesture(scroll: scroll)
        try wheel(.began, in: scroll)
        if !gesture.started {
            try await settle(host)
            if !gesture.started { try wheel(.changed, vertical: -1, in: scroll) }
        }
        guard try await wait(host, every: .milliseconds(10), { gesture.isActive }), let latestY = replyY() else { return false }
        let readingY = latestY + 64
        try wheel(.changed, vertical: 64, in: scroll)
        guard try await wait(host, every: .milliseconds(20), {
            guard let y = replyY() else { return false }
            return gesture.scrolled && abs(y - readingY) <= 2 && !atLatest()
        }) else { checkpoint("no-reading-departure"); return false }
        checkpoint("reading")
        try wheel(.ended, in: scroll)
        guard try await wait(host, every: .milliseconds(10), { gesture.ended }) else { return false }

        for index in 7...10 {
            try await streamRow(index) { _ in
                guard let y = replyY() else { return false }
                return abs(y - readingY) <= 2 && !atLatest()
            }
        }
        return passed
    }

    @MainActor
    private static func wait(_ host: NSView, every interval: Duration, _ ready: () -> Bool) async throws -> Bool {
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if ready() { return true }
            try await Task.sleep(for: interval)
        }
        host.layoutSubtreeIfNeeded()
        return ready()
    }

    @MainActor
    private static func settle(_ host: NSView) async throws {
        try await Task.sleep(for: .milliseconds(32))
        host.layoutSubtreeIfNeeded()
    }

    @MainActor
    private static func wheel(_ phase: CGScrollPhase, vertical: Int32 = 0, in scroll: NSScrollView) throws {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: vertical, wheel2: 0, wheel3: 0) else { return }
        if let window = scroll.window, let primary = NSScreen.screens.first {
            let center = NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY)
            let location = window.convertPoint(toScreen: scroll.convert(center, to: nil))
            event.location = CGPoint(x: location.x, y: primary.frame.maxY - location.y)
        }
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        guard let nativeEvent = NSEvent(cgEvent: event) else { return }
        scroll.scrollWheel(with: nativeEvent)
    }
}
