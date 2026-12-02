import SwiftUI

struct ChatTranscriptScope: Hashable {
    let host: String?
    let conversation: String
}

struct ChatTailMeasurement: Equatable {
    let scope: ChatTranscriptScope
    let revision: UInt64
    let content: CGRect
    let viewportHeight: CGFloat

    var atLatest: Bool { content.maxY <= viewportHeight + 2 }
}

final class ChatTailTracker {
    private(set) var following = true
    private var previous: ChatTailMeasurement?

    var offersJump: Bool { !following && previous?.atLatest == false }

    func record(_ next: ChatTailMeasurement, userScrolled: Bool = false) -> Bool {
        defer { previous = next }
        guard let previous, previous.scope == next.scope else {
            following = true
            return !next.atLatest
        }
        if next.atLatest {
            // AppKit can clamp the clip to the bottom when the document or viewport changes size.
            let movedToLatest = !previous.atLatest && next.content.minY < previous.content.minY
                && next.content.size == previous.content.size && next.viewportHeight == previous.viewportHeight
            if userScrolled || movedToLatest { following = true }
            return false
        }
        let leftLatest = userScrolled || next.content.minY > previous.content.minY + 2
        if following && !leftLatest {
            let contentChanged = previous.revision != next.revision || previous.content.height != next.content.height
            if contentChanged || previous.viewportHeight != next.viewportHeight { return true }
        }
        if leftLatest { following = false }
        return false
    }

    func hold() { following = false }
    func jump() { following = true }
}

struct ChatTranscriptViewport<Content: View>: View {
    let scope: ChatTranscriptScope
    let revision: UInt64
    var contentInset: CGFloat = 16
    var request: ChatRequestTarget?
    var didScrollToRequest: (ChatRequestTarget) -> Void = { _ in }
    @ViewBuilder let content: (_ hold: @escaping () -> Void) -> Content
    @State private var tail = ChatTailTracker()
    @State private var nativeScroll = ChatNativeScroll()

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        content {
                            tail.hold()
                            nativeScroll.refresh(tail)
                        }
                    }.id(scope)
                    Color.clear.frame(height: 28 + contentInset)
                }
                .padding(.horizontal, contentInset).padding(.top, contentInset)
                .background(alignment: .topLeading) {
                    ChatClipViewObserver(scope: scope, revision: revision) { scroll, measurement, isLiveScrolling, userScrolled in
                        nativeScroll.scroll = scroll
                        nativeScroll.scope = scope
                        nativeScroll.isLiveScrolling = isLiveScrolling
                        if tail.record(measurement, userScrolled: userScrolled) {
                            nativeScroll.latest = (scope, measurement.content.height)
                        } else if measurement.atLatest || !tail.following {
                            nativeScroll.cancel(in: scope)
                        }
                        nativeScroll.refresh(tail)
                    }
                    .frame(width: 1, height: 1).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .onChange(of: request) { _, request in
                if let request {
                    tail.hold()
                    nativeScroll.cancel(in: scope)
                    proxy.scrollTo(request, anchor: .bottom)
                    didScrollToRequest(request)
                    nativeScroll.refresh(tail)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                ChatLatestButton(scroll: nativeScroll) {
                    tail.jump()
                    nativeScroll.latest = (scope, 0)
                    nativeScroll.refresh(tail)
                }
            }
        }
    }
}

private struct ChatLatestButton: View {
    let scroll: ChatNativeScroll
    let jump: () -> Void

    var body: some View {
        if scroll.showJump {
            Button(action: jump) {
                Image(systemName: "arrow.down")
                    .font(.callout.weight(.semibold)).foregroundStyle(Color.primary)
                    .frame(width: 34, height: 34)
                    .background(Color(nsColor: .controlBackgroundColor), in: Circle())
                    .overlay { Circle().strokeBorder(Color.primary.opacity(0.24)).allowsHitTesting(false) }
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(tr("latest")).accessibilityLabel(tr("latest"))
            .accessibilityIdentifier("chat-latest")
            .padding(.trailing, 14).padding(.bottom, 12)
        }
    }
}

@MainActor @Observable
private final class ChatNativeScroll {
    @ObservationIgnored weak var scroll: NSScrollView?
    @ObservationIgnored var scope: ChatTranscriptScope?
    @ObservationIgnored var isLiveScrolling = false
    @ObservationIgnored var latest: (scope: ChatTranscriptScope, height: CGFloat)?
    @ObservationIgnored private var refreshScheduled = false
    private(set) var showJump = false

    func refresh(_ tail: ChatTailTracker) {
        guard !refreshScheduled, (latest != nil && !isLiveScrolling) || showJump != tail.offersJump else { return }
        refreshScheduled = true
        // Clip and document notifications can arrive together while AppKit is laying out.
        Task { @MainActor in
            refreshScheduled = false
            guard let scope else { return }
            if !tail.following { cancel(in: scope) }
            else if !isLiveScrolling { followIfReady(in: scope) }
            if showJump != tail.offersJump { showJump = tail.offersJump }
        }
    }

    func cancel(in scope: ChatTranscriptScope) {
        if latest?.scope == scope { latest = nil }
    }

    private func followIfReady(in scope: ChatTranscriptScope) {
        guard let latest, latest.scope == scope, let scroll, let document = scroll.documentView,
              document.bounds.height >= latest.height - 2 else { return }
        self.latest = nil
        let clip = scroll.contentView
        let y = document.isFlipped
            ? max(document.bounds.minY, document.bounds.maxY - clip.bounds.height)
            : document.bounds.minY
        if abs(clip.bounds.minY - y) <= 2 { return }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scroll.reflectScrolledClipView(clip)
    }
}

private struct ChatClipViewObserver: NSViewRepresentable {
    let scope: ChatTranscriptScope
    let revision: UInt64
    let moved: (NSScrollView, ChatTailMeasurement, Bool, Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        configure(view)
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        configure(view)
        view.connect()
    }

    private func configure(_ view: ObserverView) {
        view.moved = { scroll, content, height, isLiveScrolling, userScrolled in
            let measurement = ChatTailMeasurement(scope: scope, revision: revision, content: content, viewportHeight: height)
            moved(scroll, measurement, isLiveScrolling, userScrolled)
        }
    }

    final class ObserverView: NSView {
        var moved: ((NSScrollView, CGRect, CGFloat, Bool, Bool) -> Void)?
        private weak var scroll: NSScrollView?
        private weak var clip: NSClipView?
        private weak var document: NSView?
        private var isLiveScrolling = false

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            connect()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            connect()
        }

        func connect() {
            let nextScroll = enclosingScrollView
            let nextClip = nextScroll?.contentView
            let nextDocument = nextScroll?.documentView
            if nextScroll !== scroll || nextClip !== clip || nextDocument !== document {
                let center = NotificationCenter.default
                center.removeObserver(self)
                scroll = nextScroll
                clip = nextClip
                document = nextDocument
                isLiveScrolling = false
                if let scroll, let clip, let document {
                    clip.postsBoundsChangedNotifications = true
                    document.postsFrameChangedNotifications = true
                    center.addObserver(self, selector: #selector(scrollChanged(_:)), name: NSView.boundsDidChangeNotification, object: clip)
                    center.addObserver(self, selector: #selector(scrollChanged(_:)), name: NSView.frameDidChangeNotification, object: document)
                    center.addObserver(self, selector: #selector(liveScrollStarted(_:)), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
                    center.addObserver(self, selector: #selector(liveScrollMoved(_:)), name: NSScrollView.didLiveScrollNotification, object: scroll)
                    center.addObserver(self, selector: #selector(liveScrollEnded(_:)), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
                }
            }
            report()
        }

        @objc private func scrollChanged(_ notification: Notification) { report() }

        @objc private func liveScrollStarted(_ notification: Notification) {
            isLiveScrolling = true
            report()
        }

        @objc private func liveScrollMoved(_ notification: Notification) { report(userScrolled: true) }

        @objc private func liveScrollEnded(_ notification: Notification) {
            isLiveScrolling = false
            report()
        }

        private func report(userScrolled: Bool = false) {
            guard let scroll, let clip, let document, clip.bounds.height > 0 else { return }
            let visible = clip.documentVisibleRect
            let bounds = document.bounds
            let offset = document.isFlipped ? visible.minY - bounds.minY : bounds.maxY - visible.maxY
            moved?(scroll, CGRect(x: 0, y: -offset, width: bounds.width, height: bounds.height),
                   clip.bounds.height, isLiveScrolling, userScrolled)
        }
    }
}
