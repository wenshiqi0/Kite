import AppKit
import SwiftUI

struct Destination: Hashable {
    let host: String?
    let agent: String?
    let conversation: String
}

struct ChatRequestTarget: Hashable {
    let destination: Destination
    let request: String
}

func tr(_ key: String) -> String { key }

private struct Row: Identifiable { let id: Int }

@MainActor
private final class Transcript: ObservableObject {
    static let scope = ChatTranscriptScope(host: "fixture", conversation: "question")
    static let target = ChatRequestTarget(destination: Destination(host: "fixture", agent: "agent", conversation: "question"), request: "question")
    @Published var count = 100
    @Published var request: ChatRequestTarget?
    var onReveal: ((ChatRequestTarget) -> Void)?
}

private struct TranscriptView: View {
    @ObservedObject var model: Transcript

    var body: some View {
        ChatTranscriptViewport(scope: Transcript.scope, revision: UInt64(model.count), request: model.request,
                               didScrollToRequest: { target in
                                   model.onReveal?(target)
                                   if model.request == target { model.request = nil }
                               }, entries: (0..<model.count).map(Row.init(id:))) { entry, _ in
            Text("Message \(entry.id)").frame(maxWidth: .infinity, alignment: .leading).frame(height: 28)
        } trailing: { _ in
            VStack(alignment: .leading, spacing: 10) {
                Label("Question", systemImage: "questionmark.bubble")
                Text("How should we continue?")
                Button("Use this option") {}
                Button("Answer") {}
            }
            .frame(maxWidth: .infinity, minHeight: 114, alignment: .topLeading)
            .padding(12)
            .background(QuestionProbe())
            .chatRequestScrollTarget(Transcript.target)

            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Responding").font(.caption)
            }
            .frame(height: 48)
        }
    }
}

private struct QuestionProbe: NSViewRepresentable {
    static let identifier = NSUserInterfaceItemIdentifier("question-position-probe")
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
struct QuestionPositionProbe {
    @MainActor
    static func main() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let repetitions = max(1, arguments.first.flatMap(Int.init) ?? 6)
        let useBorderless = arguments.dropFirst().first == "borderless"
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        var aligned = 0
        var retained = 0
        var acknowledgedAtTarget = 0
        for attempt in 1...repetitions {
            let result = try await run(attempt: attempt, app: app, useBorderless: useBorderless)
            aligned += result.aligned ? 1 : 0
            retained += result.retained ? 1 : 0
            acknowledgedAtTarget += result.acknowledgedAtTarget ? 1 : 0
        }
        print("style=\(useBorderless ? "borderless" : "workspace") aligned=\(aligned)/\(repetitions) retained=\(retained)/\(repetitions) acknowledgedAtTarget=\(acknowledgedAtTarget)/\(repetitions)")
    }

    @MainActor
    private static func run(attempt: Int, app: NSApplication, useBorderless: Bool) async throws
        -> (aligned: Bool, retained: Bool, acknowledgedAtTarget: Bool) {
        let model = Transcript()
        let size = NSSize(width: 420, height: 340)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: useBorderless ? [.borderless] : [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        let host: NSView
        if useBorderless {
            let hosting = NSHostingView(rootView: TranscriptView(model: model))
            hosting.sizingOptions = []
            window.ignoresMouseEvents = true
            window.contentView = hosting
            window.orderBack(nil)
            host = hosting
        } else {
            let hosting = NSHostingController(rootView: TranscriptView(model: model).preferredColorScheme(.dark))
            hosting.sizingOptions = []
            window.collectionBehavior.insert(.moveToActiveSpace)
            window.contentViewController = hosting
            window.setContentSize(size)
            window.center()
            window.makeKeyAndOrderFront(nil)
            if !app.isActive { app.activate(ignoringOtherApps: true) }
            host = hosting.view
        }
        defer { window.close() }
        guard try await wait(host, { nativeView(NSScrollView.self, in: host)?.documentView != nil }),
              let scroll = nativeView(NSScrollView.self, in: host), let document = scroll.documentView else {
            print("attempt=\(attempt) missing native scroll")
            return (false, false, false)
        }
        func bottomInViewport() -> CGFloat? {
            let probe = nativeView(NSView.self, in: document, matching: { $0.identifier == QuestionProbe.identifier })
            return probe.map { $0.convert($0.bounds, to: document).maxY - scroll.documentVisibleRect.minY }
        }
        func atLatest() -> Bool {
            guard let footer = nativeView(ChatTranscriptFooterView.self, in: document) else { return false }
            return abs(footer.convert(footer.bounds, to: document).maxY - scroll.documentVisibleRect.maxY) <= 2
        }
        func atQuestion() -> Bool {
            guard let bottom = bottomInViewport() else { return false }
            return abs(bottom - scroll.documentVisibleRect.height) <= 2
        }
        func report(_ phase: String) {
            print("attempt=\(attempt) phase=\(phase) doc=\(document.bounds) clip=\(scroll.documentVisibleRect) cardBottom=\(String(describing: bottomInViewport())) atQuestion=\(atQuestion()) key=\(window.isKeyWindow) active=\(app.isActive)")
        }

        guard try await wait(host, { atLatest() && bottomInViewport() != nil }) else {
            report("no-initial-latest")
            return (false, false, false)
        }
        let priorHeight = document.bounds.height
        model.count += 8
        guard try await wait(host, { document.bounds.height >= priorHeight + 280 && atLatest() }) else {
            report("no-growth-latest")
            return (false, false, false)
        }
        report("initial")
        var acknowledgements = 0
        var acknowledgedAtTarget = false
        model.onReveal = { _ in
            acknowledgements += 1
            acknowledgedAtTarget = atQuestion()
            report("acknowledged")
        }
        model.request = Transcript.target
        let aligned = try await wait(host) { atQuestion() && acknowledgements == 1 }
        report("requested")
        let readingY = bottomInViewport()
        let documentHeight = document.bounds.height
        model.count += 4
        let grew = try await wait(host) { document.bounds.height >= documentHeight + 120 }
        var retained = grew
        for _ in 0..<4 {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
            if let previous = readingY, let now = bottomInViewport() { retained = retained && abs(previous - now) <= 2 }
            else { retained = false }
        }
        report("appended")
        return (aligned, aligned && retained && acknowledgements == 1, acknowledgedAtTarget)
    }

    @MainActor
    private static func wait(_ host: NSView, _ ready: () -> Bool) async throws -> Bool {
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if ready() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        host.layoutSubtreeIfNeeded()
        return ready()
    }
}
