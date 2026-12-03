import SwiftUI

struct ChatTranscriptScope: Hashable {
    let host: String?
    let conversation: String
}

private struct ChatTranscriptEnd: Hashable {
    let scope: ChatTranscriptScope
}

struct ChatTailMeasurement: Equatable {
    let scope: ChatTranscriptScope
    let revision: UInt64
    let content: CGRect
    let viewportHeight: CGFloat
    var footerBottom: CGFloat? = nil

    var atLatest: Bool {
        guard let footerBottom else { return content.maxY <= viewportHeight + 2 }
        let bottom = content.minY + footerBottom
        return bottom >= 0 && bottom <= viewportHeight + 2
    }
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
        let footerMoved = previous.footerBottom != nil && next.footerBottom != nil && previous.footerBottom != next.footerBottom
        let layoutChanged = next.content.size != previous.content.size || next.viewportHeight != previous.viewportHeight || footerMoved
        if next.atLatest {
            // AppKit can clamp the clip to the bottom when the document or viewport changes size.
            let movedToLatest = !previous.atLatest && next.content.minY < previous.content.minY && !layoutChanged
            if userScrolled || movedToLatest { following = true }
            return false
        }
        let leftLatest = userScrolled || (!layoutChanged && next.content.minY > previous.content.minY + 2)
        if following && !leftLatest {
            let tailChanged = previous.revision != next.revision || previous.footerBottom != next.footerBottom
            if layoutChanged || tailChanged { return true }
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
            let scrollToLatest: (ChatTranscriptScope) -> Void = { scope in
                proxy.scrollTo(ChatTranscriptEnd(scope: scope), anchor: .bottom)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    content {
                        tail.hold()
                        nativeScroll.refresh(tail, scrollToLatest: scrollToLatest)
                    }
                    ChatTranscriptFooter(scope: scope, nativeScroll: nativeScroll)
                        .frame(height: 28 + contentInset)
                        .accessibilityHidden(true)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView(axis: .vertical)) } action: { _ in
                            nativeScroll.observer?.report()
                        }
                        .id(ChatTranscriptEnd(scope: scope))
                }
                .id(scope)
                .padding(.horizontal, contentInset).padding(.top, contentInset)
                .background(alignment: .topLeading) {
                    ChatClipViewObserver(scope: scope, revision: revision, nativeScroll: nativeScroll) { scroll, measurement, isLiveScrolling, userScrolled in
                        nativeScroll.scroll = scroll
                        nativeScroll.scope = scope
                        nativeScroll.isLiveScrolling = isLiveScrolling
                        if tail.record(measurement, userScrolled: userScrolled) {
                            nativeScroll.pendingFollow = scope
                        } else if measurement.atLatest || !tail.following {
                            nativeScroll.cancel(in: scope)
                        }
                        nativeScroll.refresh(tail, scrollToLatest: scrollToLatest)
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
                    nativeScroll.refresh(tail, scrollToLatest: scrollToLatest)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                ChatLatestButton(scroll: nativeScroll) {
                    tail.jump()
                    nativeScroll.pendingFollow = scope
                    nativeScroll.refresh(tail, scrollToLatest: scrollToLatest)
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
    @ObservationIgnored weak var observer: ChatClipViewObserver.ObserverView?
    @ObservationIgnored weak var footer: ChatTranscriptFooterView?
    @ObservationIgnored var scope: ChatTranscriptScope? {
        didSet {
            if oldValue != scope { pendingFollow = nil }
        }
    }
    @ObservationIgnored var isLiveScrolling = false
    @ObservationIgnored var pendingFollow: ChatTranscriptScope?
    @ObservationIgnored private var refreshScheduled = false
    private(set) var showJump = false

    func refresh(_ tail: ChatTailTracker, scrollToLatest: @escaping (ChatTranscriptScope) -> Void) {
        guard !refreshScheduled, (pendingFollow != nil && !isLiveScrolling) || showJump != tail.offersJump else { return }
        refreshScheduled = true
        // Clip and document notifications can arrive together while AppKit is laying out.
        Task { @MainActor in
            refreshScheduled = false
            guard let scope else { return }
            if !tail.following { cancel(in: scope) }
            else if !isLiveScrolling, pendingFollow == scope, scroll?.documentView != nil {
                pendingFollow = nil
                // SwiftUI resolves the tail view as the lazy stack refines its estimated height.
                scrollToLatest(scope)
            }
            if showJump != tail.offersJump { showJump = tail.offersJump }
        }
    }

    func cancel(in scope: ChatTranscriptScope) {
        if pendingFollow == scope { pendingFollow = nil }
    }
}

final class ChatTranscriptFooterView: NSView {
    var scope: ChatTranscriptScope?
}

private struct ChatTranscriptFooter: NSViewRepresentable {
    let scope: ChatTranscriptScope
    let nativeScroll: ChatNativeScroll

    func makeNSView(context: Context) -> ChatTranscriptFooterView { ChatTranscriptFooterView() }

    func updateNSView(_ view: ChatTranscriptFooterView, context: Context) {
        view.scope = scope
        nativeScroll.footer = view
    }
}

private struct ChatClipViewObserver: NSViewRepresentable {
    let scope: ChatTranscriptScope
    let revision: UInt64
    let nativeScroll: ChatNativeScroll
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
        nativeScroll.observer = view
        view.nativeScroll = nativeScroll
        view.scope = scope
        view.revision = revision
        view.moved = moved
    }

    final class ObserverView: NSView {
        var moved: ((NSScrollView, ChatTailMeasurement, Bool, Bool) -> Void)?
        weak var nativeScroll: ChatNativeScroll?
        var scope: ChatTranscriptScope?
        var revision: UInt64 = 0
        private weak var scroll: NSScrollView?
        private weak var clip: NSClipView?
        private weak var document: NSView?
        private var isLiveScrolling = false
        private var liveOffset: CGFloat?
        private var pendingUserArrival: ChatTailMeasurement?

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
                liveOffset = nil
                pendingUserArrival = nil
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
            liveOffset = nil
            pendingUserArrival = nil
            report()
        }

        @objc private func liveScrollMoved(_ notification: Notification) { report(userScrolled: true) }

        @objc private func liveScrollEnded(_ notification: Notification) {
            isLiveScrolling = false
            report()
        }

        func report(userScrolled: Bool = false) {
            guard let scope, let scroll, let clip, let document, clip.bounds.height > 0 else { return }
            let visible = clip.documentVisibleRect
            let bounds = document.bounds
            let offset = document.isFlipped ? visible.minY - bounds.minY : bounds.maxY - visible.maxY
            var footerBottom: CGFloat?
            if let footer = nativeScroll?.footer, footer.scope == scope,
               !footer.bounds.isEmpty, footer.isDescendant(of: document) {
                let frame = footer.convert(footer.bounds, to: document)
                footerBottom = document.isFlipped ? frame.maxY - bounds.minY : bounds.maxY - frame.minY
            }
            let measurement = ChatTailMeasurement(scope: scope, revision: revision,
                                                  content: CGRect(x: 0, y: -offset, width: bounds.width, height: bounds.height),
                                                  viewportHeight: clip.bounds.height, footerBottom: footerBottom)
            let userInitiated = applyLiveScroll(to: measurement, offset: offset, userScrolled: userScrolled)
            moved?(scroll, measurement, isLiveScrolling, userInitiated)
        }

        private func applyLiveScroll(to measurement: ChatTailMeasurement, offset: CGFloat, userScrolled: Bool) -> Bool {
            defer {
                if !isLiveScrolling {
                    liveOffset = nil
                    pendingUserArrival = nil
                }
            }
            if isLiveScrolling, liveOffset == nil { liveOffset = offset }
            if userScrolled {
                // The wheel can reveal the tail before SwiftUI mounts its footer.
                let towardLatest = offset > (liveOffset ?? offset)
                pendingUserArrival = towardLatest && measurement.footerBottom == nil ? measurement : nil
                liveOffset = offset
                return true
            }
            guard measurement.atLatest, let footerBottom = measurement.footerBottom, let arrival = pendingUserArrival else { return false }
            pendingUserArrival = nil
            return arrival.scope == measurement.scope && arrival.revision == measurement.revision
                && arrival.content.width == measurement.content.width && arrival.viewportHeight == measurement.viewportHeight
                && footerBottom <= arrival.viewportHeight - arrival.content.minY + 2
        }
    }
}
