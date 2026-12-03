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
    var footerBottom: CGFloat? = nil

    var atLatest: Bool {
        guard let footerBottom else { return false }
        let bottom = content.minY + footerBottom
        return bottom >= 0 && bottom <= viewportHeight + 2
    }

    var alignedWithLatest: Bool {
        guard let footerBottom, atLatest else { return false }
        return content.height <= viewportHeight + 2 || abs(content.minY + footerBottom - viewportHeight) <= 2
    }
}

final class ChatTailTracker {
    private(set) var following = true
    private var previous: ChatTailMeasurement?

    var offersJump: Bool { !following && previous?.atLatest == false }

    func record(_ next: ChatTailMeasurement, userScrolled: Bool = false, positioning: Bool = false) -> Bool {
        defer { previous = next }
        guard let previous, previous.scope == next.scope else {
            following = true
            return !next.atLatest
        }
        let footerMoved = previous.footerBottom != nil && next.footerBottom != nil && previous.footerBottom != next.footerBottom
        let layoutChanged = next.content.size != previous.content.size || next.viewportHeight != previous.viewportHeight || footerMoved
        if next.atLatest {
            // A changed clip origin can be a lazy layout correction or an AppKit clamp.
            if userScrolled { following = true }
            return false
        }
        let leftLatest = userScrolled || (!positioning && !layoutChanged && next.content.minY > previous.content.minY + 2)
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
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        content {
                            tail.hold()
                            nativeScroll.refresh(tail)
                        }
                    }
                    .id(scope)

                    ChatTranscriptFooter(scope: scope, nativeScroll: nativeScroll)
                        .frame(height: 28 + contentInset)
                        .accessibilityHidden(true)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView(axis: .vertical)) } action: { _ in
                            nativeScroll.observer?.reportAfterLayout()
                        }
                }
                .padding(.horizontal, contentInset).padding(.top, contentInset)
                .background(alignment: .topLeading) {
                    ChatClipViewObserver(scope: scope, revision: revision, nativeScroll: nativeScroll) { scroll, measurement, isLiveScrolling, userScrolled in
                        nativeScroll.observe(scroll, measurement: measurement, isLiveScrolling: isLiveScrolling)
                        let needsFollow = tail.record(measurement, userScrolled: userScrolled, positioning: nativeScroll.isPositioning)
                        if measurement.alignedWithLatest || !tail.following {
                            nativeScroll.cancel(in: scope)
                        } else if needsFollow || measurement.footerBottom != nil {
                            nativeScroll.requestFollow(in: scope)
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
                    nativeScroll.cancel(in: scope)
                    nativeScroll.requestFollow(in: scope)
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
    @ObservationIgnored private weak var scroll: NSScrollView?
    @ObservationIgnored weak var observer: ChatClipViewObserver.ObserverView?
    @ObservationIgnored weak var footer: ChatTranscriptFooterView?
    @ObservationIgnored private var measurement: ChatTailMeasurement?
    @ObservationIgnored private var isLiveScrolling = false
    @ObservationIgnored private var pendingFollow: ChatTranscriptScope?
    @ObservationIgnored private var attemptedLayouts: Set<FollowLayout> = []
    @ObservationIgnored private var lastAttempt: FollowLayout?
    @ObservationIgnored private var refreshScheduled = false
    private(set) var showJump = false

    var isPositioning: Bool { pendingFollow != nil && lastAttempt != nil && !isLiveScrolling }

    func observe(_ scroll: NSScrollView, measurement: ChatTailMeasurement, isLiveScrolling: Bool) {
        if let scope = self.measurement?.scope, scope != measurement.scope {
            cancel(in: scope)
        }
        if self.measurement?.revision != measurement.revision || (self.isLiveScrolling && !isLiveScrolling) {
            attemptedLayouts.removeAll(keepingCapacity: true)
        }
        self.scroll = scroll
        self.measurement = measurement
        self.isLiveScrolling = isLiveScrolling
    }

    func requestFollow(in scope: ChatTranscriptScope) { pendingFollow = scope }

    func refresh(_ tail: ChatTailTracker) {
        guard !refreshScheduled, nextFollow != nil || showJump != tail.offersJump else { return }
        refreshScheduled = true
        // Clip and document notifications can arrive together while AppKit is laying out.
        Task { @MainActor in
            refreshScheduled = false
            if tail.following, let (measurement, layout) = nextFollow, let scroll, let footerBottom = measurement.footerBottom {
                attemptedLayouts.insert(layout)
                lastAttempt = layout
                align(footerBottom, measurement: measurement, in: scroll)
            } else if !tail.following, let pendingFollow {
                cancel(in: pendingFollow)
            }
            if showJump != tail.offersJump { showJump = tail.offersJump }
        }
    }

    func cancel(in scope: ChatTranscriptScope) {
        guard pendingFollow == scope else { return }
        pendingFollow = nil
        attemptedLayouts.removeAll(keepingCapacity: true)
        lastAttempt = nil
    }

    private var nextFollow: (ChatTailMeasurement, FollowLayout)? {
        guard !isLiveScrolling, let measurement, measurement.footerBottom != nil,
              pendingFollow == measurement.scope else { return nil }
        let layout = FollowLayout(measurement)
        guard !attemptedLayouts.contains(layout) else { return nil }
        return (measurement, layout)
    }

    private func align(_ bottom: CGFloat, measurement: ChatTailMeasurement, in scroll: NSScrollView) {
        guard let document = scroll.documentView else { return }
        let offset = max(0, bottom - measurement.viewportHeight)
        let distance = offset + measurement.content.minY
        guard abs(distance) > 2 else { return }
        let clip = scroll.contentView
        let y = clip.bounds.minY + (document.isFlipped ? distance : -distance)
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    private struct FollowLayout: Hashable {
        let revision: UInt64
        let width: CGFloat
        let height: CGFloat
        let viewportHeight: CGFloat
        let footerBottom: CGFloat?

        init(_ measurement: ChatTailMeasurement) {
            revision = measurement.revision
            width = measurement.content.width
            height = measurement.content.height
            viewportHeight = measurement.viewportHeight
            footerBottom = measurement.footerBottom
        }
    }
}

final class ChatTranscriptFooterView: NSView {
    var scope: ChatTranscriptScope?
    var didMove: (() -> Void)?

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        didMove?()
    }
}

private struct ChatTranscriptFooter: NSViewRepresentable {
    let scope: ChatTranscriptScope
    let nativeScroll: ChatNativeScroll

    func makeNSView(context: Context) -> ChatTranscriptFooterView {
        let view = ChatTranscriptFooterView()
        register(view)
        return view
    }

    func updateNSView(_ view: ChatTranscriptFooterView, context: Context) {
        register(view)
    }

    private func register(_ view: ChatTranscriptFooterView) {
        view.scope = scope
        view.didMove = { [weak nativeScroll] in nativeScroll?.observer?.reportAfterLayout() }
        nativeScroll.footer = view
        nativeScroll.observer?.reportAfterLayout()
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
        private var reportScheduled = false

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
                    center.addObserver(self, selector: #selector(documentChanged(_:)), name: NSView.frameDidChangeNotification, object: document)
                    center.addObserver(self, selector: #selector(liveScrollStarted(_:)), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
                    center.addObserver(self, selector: #selector(liveScrollMoved(_:)), name: NSScrollView.didLiveScrollNotification, object: scroll)
                    center.addObserver(self, selector: #selector(liveScrollEnded(_:)), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
                }
            }
            reportAfterLayout()
        }

        @objc private func scrollChanged(_ notification: Notification) {
            report()
            reportAfterLayout()
        }

        @objc private func documentChanged(_ notification: Notification) { reportAfterLayout() }

        func reportAfterLayout() {
            guard !reportScheduled else { return }
            reportScheduled = true
            // The document frame can change before SwiftUI places the footer in that frame.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                reportScheduled = false
                report()
            }
        }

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

        private func report(userScrolled: Bool = false) {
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
