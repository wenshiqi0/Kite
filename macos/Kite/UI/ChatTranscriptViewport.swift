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

    func record(_ next: ChatTailMeasurement, userScrolled: Bool = false, movedTowardHistory: Bool = false) -> Bool {
        if previous?.scope != next.scope {
            following = true
        } else if userScrolled {
            // Only AppKit's user-scroll event changes intent. Lazy layout can move the clip in either direction.
            following = next.atLatest && !movedTowardHistory
        }
        previous = next
        return following && !next.alignedWithLatest
    }

    func hold() { following = false }
    func jump() { following = true }
}

struct ChatTranscriptViewport<Entry: Identifiable, Row: View, Trailing: View>: View {
    let scope: ChatTranscriptScope
    let revision: UInt64
    var contentInset: CGFloat = 16
    var request: ChatRequestTarget?
    var didScrollToRequest: (ChatRequestTarget) -> Void = { _ in }
    var didCancelScrollToRequest: (ChatRequestTarget) -> Void = { _ in }
    let entries: [Entry]
    @ViewBuilder let row: (_ entry: Entry, _ hold: @escaping () -> Void) -> Row
    @ViewBuilder let trailing: (_ hold: @escaping () -> Void) -> Trailing
    @State private var tail = ChatTailTracker()
    @State private var nativeScroll = ChatNativeScroll()
    @State private var tailBoundary: TailBoundary?

    private struct TailBoundary: Equatable {
        let scope: ChatTranscriptScope
        let firstEntry: Entry.ID
    }

    private var tailStart: Int {
        // Keep the recent rows together on ordinary appends and limit eager layout in a long-running chat.
        let boundedSuffix = entries.suffix(8)
        if let tailBoundary, tailBoundary.scope == scope,
           let previous = boundedSuffix.firstIndex(where: { $0.id == tailBoundary.firstEntry }) {
            return previous
        }
        return entries.suffix(4).startIndex
    }

    var body: some View {
        let firstEager = tailStart
        let boundary = entries.indices.contains(firstEager) ? TailBoundary(scope: scope, firstEntry: entries[firstEager].id) : nil
        let cardRequest = request.map { ChatCardRequest(scope: scope, target: $0) }
        let hold = {
            tail.hold()
            nativeScroll.captureReadingPosition()
            nativeScroll.refresh(tail)
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if firstEager > 0 {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(entries[..<firstEager]) { row($0, hold) }
                    }
                    .id(scope)
                }

                VStack(alignment: .leading, spacing: 12) {
                    ForEach(entries[firstEager...]) { entry in
                        row(entry, hold).background {
                            ChatTranscriptReadingProbe(scope: scope, id: AnyHashable(entry.id), nativeScroll: nativeScroll)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    trailing(hold)
                        .environment(\.chatRequestScroll, ChatRequestScrollContext(scope: scope, scroll: nativeScroll))

                    ChatTranscriptFooter(scope: scope, nativeScroll: nativeScroll)
                        .frame(height: 28 + contentInset)
                        .accessibilityHidden(true)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView(axis: .vertical)) } action: { _ in
                            nativeScroll.observer?.reportAfterLayout()
                        }
                }
                .id(scope)
            }
            .padding(.horizontal, contentInset).padding(.top, contentInset)
            .background(alignment: .topLeading) {
                ChatClipViewObserver(scope: scope, revision: revision, nativeScroll: nativeScroll) { scroll, observation in
                    let measurement = observation.measurement
                    nativeScroll.observe(scroll, measurement: measurement, isLiveScrolling: observation.isLiveScrolling)
                    nativeScroll.updateCardRequest(cardRequest)
                    let needsFollow = tail.record(measurement, userScrolled: observation.userScrolled,
                                                  movedTowardHistory: observation.movedTowardHistory)
                    if nativeScroll.hasCardRequest(in: scope) {
                        tail.hold()
                        nativeScroll.cancel(in: scope)
                        if observation.event == .userMoved, let cancelled = nativeScroll.cancelCardRequest(in: scope) {
                            nativeScroll.captureReadingPosition()
                            didCancelScrollToRequest(cancelled)
                        } else if let revealed = nativeScroll.revealCard(after: observation) {
                            didScrollToRequest(revealed)
                        }
                    } else {
                        if needsFollow { nativeScroll.requestFollow(in: scope) }
                        else { nativeScroll.cancel(in: scope) }
                        nativeScroll.preserveReadingPosition(after: observation, following: tail.following)
                    }
                    nativeScroll.refresh(tail, afterLayout: observation.event == .layout)
                }
                .frame(width: 1, height: 1).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .onChange(of: boundary, initial: true) { _, next in tailBoundary = next }
        .onChange(of: cardRequest, initial: true) { _, next in
            nativeScroll.updateCardRequest(next)
            if next != nil { tail.hold() }
            nativeScroll.observer?.reportAfterLayout()
        }
        .overlay(alignment: .bottomTrailing) {
            ChatLatestButton(scroll: nativeScroll) {
                if let cancelled = nativeScroll.cancelCardRequest(in: scope) {
                    didCancelScrollToRequest(cancelled)
                }
                tail.jump()
                nativeScroll.clearReadingPosition()
                nativeScroll.cancel(in: scope)
                nativeScroll.requestFollow(in: scope)
                nativeScroll.refresh(tail)
            }
        }
    }
}

private struct ChatCardRequest: Equatable {
    let scope: ChatTranscriptScope
    let target: ChatRequestTarget
}

private struct ChatScrollObservation {
    enum Event { case clipChanged, layout, liveStarted, userMoved, liveEnded }

    let measurement: ChatTailMeasurement
    let event: Event
    let isLiveScrolling: Bool
    let userScrolled: Bool
    let movedTowardHistory: Bool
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
    @ObservationIgnored private var readingProbes: [AnyHashable: WeakReadingProbe] = [:]
    @ObservationIgnored private var readingPosition: [ReadingRow] = []
    @ObservationIgnored private var declaredCardRequest: ChatCardRequest?
    @ObservationIgnored private var pendingCardRequest: ChatCardRequest?
    @ObservationIgnored private var refreshScheduled = false
    private(set) var showJump = false

    func observe(_ scroll: NSScrollView, measurement: ChatTailMeasurement, isLiveScrolling: Bool) {
        if let scope = self.measurement?.scope, scope != measurement.scope {
            cancel(in: scope)
            clearReadingPosition()
        }
        if self.measurement?.revision != measurement.revision || (self.isLiveScrolling && !isLiveScrolling) {
            attemptedLayouts.removeAll(keepingCapacity: true)
        }
        self.scroll = scroll
        self.measurement = measurement
        self.isLiveScrolling = isLiveScrolling
    }

    func requestFollow(in scope: ChatTranscriptScope) { pendingFollow = scope }

    func updateCardRequest(_ request: ChatCardRequest?) {
        guard declaredCardRequest != request else { return }
        declaredCardRequest = request
        pendingCardRequest = request
        if let request {
            clearReadingPosition()
            cancel(in: request.scope)
        }
    }

    func hasCardRequest(in scope: ChatTranscriptScope) -> Bool { pendingCardRequest?.scope == scope }

    func cancelCardRequest(in scope: ChatTranscriptScope) -> ChatRequestTarget? {
        guard let request = pendingCardRequest, request.scope == scope else { return nil }
        pendingCardRequest = nil
        return request.target
    }

    func revealCard(after observation: ChatScrollObservation) -> ChatRequestTarget? {
        let measurement = observation.measurement
        guard observation.event == .layout, !observation.isLiveScrolling,
              let request = pendingCardRequest, request.scope == measurement.scope,
              let scroll, let document = scroll.documentView else { return nil }
        let id = AnyHashable(request.target)
        guard let card = measuredRows(in: document, measurement: measurement).first(where: { $0.id == id }) else { return nil }
        let bottom = card.bottom - measurement.content.minY
        let targetOffset = max(0, bottom - measurement.viewportHeight)
        if abs(targetOffset + measurement.content.minY) > 2 {
            align(bottom, measurement: measurement, in: scroll)
            return nil
        }
        pendingCardRequest = nil
        captureReadingPosition(preferring: id)
        return request.target
    }

    func refresh(_ tail: ChatTailTracker, afterLayout: Bool = false) {
        guard nextFollow != nil || showJump != tail.offersJump else { return }
        if afterLayout {
            reconcile(tail)
            return
        }
        guard !refreshScheduled else { return }
        refreshScheduled = true
        // Clip and document notifications can arrive together while AppKit is laying out.
        Task { @MainActor in
            refreshScheduled = false
            reconcile(tail)
        }
    }

    private func reconcile(_ tail: ChatTailTracker) {
        if tail.following, let (measurement, layout) = nextFollow, let scroll, let footerBottom = measurement.footerBottom {
            attemptedLayouts.insert(layout)
            align(footerBottom, measurement: measurement, in: scroll)
        } else if !tail.following, let pendingFollow {
            cancel(in: pendingFollow)
        }
        if showJump != tail.offersJump { showJump = tail.offersJump }
    }

    func cancel(in scope: ChatTranscriptScope) {
        guard pendingFollow == scope else { return }
        pendingFollow = nil
        attemptedLayouts.removeAll(keepingCapacity: true)
    }

    func register(_ probe: ChatTranscriptReadingProbe.ProbeView) {
        guard let id = probe.identity else { return }
        readingProbes[id] = WeakReadingProbe(view: probe)
        observer?.reportAfterLayout()
    }

    func unregister(_ probe: ChatTranscriptReadingProbe.ProbeView) {
        guard let id = probe.identity, readingProbes[id]?.view === probe else { return }
        readingProbes.removeValue(forKey: id)
    }

    func clearReadingPosition() { readingPosition.removeAll(keepingCapacity: true) }

    func captureReadingPosition(preferring id: AnyHashable? = nil) {
        guard let scroll, let document = scroll.documentView, let measurement else { return }
        let viewport = measurement.viewportHeight
        readingPosition = measuredRows(in: document, measurement: measurement)
            .filter { $0.bottom > 0 && $0.top < viewport }
            .sorted { $0.top < $1.top }
        if let id, let preferred = readingPosition.firstIndex(where: { $0.id == id }), preferred != 0 {
            let anchor = readingPosition.remove(at: preferred)
            readingPosition.insert(anchor, at: 0)
        }
    }

    func preserveReadingPosition(after observation: ChatScrollObservation, following: Bool) {
        guard observation.isLiveScrolling || !following else {
            clearReadingPosition()
            return
        }
        if observation.event == .liveStarted || observation.event == .userMoved || readingPosition.isEmpty {
            captureReadingPosition()
            return
        }
        guard observation.event == .layout, let scroll, let document = scroll.documentView else { return }
        let rows = measuredRows(in: document, measurement: observation.measurement)
        guard let anchor = readingPosition.first(where: { anchor in rows.contains { $0.id == anchor.id } }),
              let current = rows.first(where: { $0.id == anchor.id }) else {
            captureReadingPosition()
            return
        }
        let distance = current.top - anchor.top
        guard abs(distance) > 2 else { return }
        let clip = scroll.contentView
        let y = clip.bounds.minY + (document.isFlipped ? distance : -distance)
        let requested = NSRect(origin: NSPoint(x: clip.bounds.minX, y: y), size: clip.bounds.size)
        guard abs(clip.constrainBoundsRect(requested).origin.y - y) <= 2 else {
            // The original reading coordinate can disappear when AppKit clamps a shrinking document.
            captureReadingPosition()
            return
        }
        clip.scroll(to: requested.origin)
        scroll.reflectScrolledClipView(clip)
    }

    private func measuredRows(in document: NSView, measurement: ChatTailMeasurement) -> [ReadingRow] {
        readingProbes.compactMap { id, probe in
            guard let view = probe.view, view.scope == measurement.scope,
                  !view.bounds.isEmpty, view.isDescendant(of: document) else { return nil }
            let frame = view.convert(view.bounds, to: document)
            let bounds = document.bounds
            let top = document.isFlipped ? frame.minY - bounds.minY : bounds.maxY - frame.maxY
            return ReadingRow(id: id, top: top + measurement.content.minY,
                              bottom: top + measurement.content.minY + frame.height)
        }
    }

    private struct WeakReadingProbe {
        weak var view: ChatTranscriptReadingProbe.ProbeView?
    }

    private struct ReadingRow {
        let id: AnyHashable
        let top: CGFloat
        let bottom: CGFloat
    }

    private var nextFollow: (ChatTailMeasurement, FollowLayout)? {
        guard !isLiveScrolling, let measurement, measurement.footerBottom != nil,
              pendingFollow == measurement.scope, !hasCardRequest(in: measurement.scope) else { return nil }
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

private struct ChatRequestScrollContext {
    let scope: ChatTranscriptScope
    let scroll: ChatNativeScroll
}

private struct ChatRequestScrollKey: EnvironmentKey {
    static let defaultValue: ChatRequestScrollContext? = nil
}

private extension EnvironmentValues {
    var chatRequestScroll: ChatRequestScrollContext? {
        get { self[ChatRequestScrollKey.self] }
        set { self[ChatRequestScrollKey.self] = newValue }
    }
}

extension View {
    func chatRequestScrollTarget(_ target: ChatRequestTarget) -> some View {
        modifier(ChatRequestScrollMarker(target: target))
    }
}

private struct ChatRequestScrollMarker: ViewModifier {
    let target: ChatRequestTarget
    @Environment(\.chatRequestScroll) private var context

    func body(content: Content) -> some View {
        content.background {
            if let context {
                ChatTranscriptReadingProbe(scope: context.scope, id: AnyHashable(target), nativeScroll: context.scroll)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

private struct ChatTranscriptReadingProbe: NSViewRepresentable {
    let scope: ChatTranscriptScope
    let id: AnyHashable
    let nativeScroll: ChatNativeScroll

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.scope = scope
        view.identity = id
        view.nativeScroll = nativeScroll
        nativeScroll.register(view)
    }

    static func dismantleNSView(_ view: ProbeView, coordinator: Void) {
        view.nativeScroll?.unregister(view)
    }

    final class ProbeView: NSView {
        var scope: ChatTranscriptScope?
        var identity: AnyHashable?
        weak var nativeScroll: ChatNativeScroll?

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            nativeScroll?.observer?.reportAfterLayout()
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
    let moved: (NSScrollView, ChatScrollObservation) -> Void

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
        var moved: ((NSScrollView, ChatScrollObservation) -> Void)?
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
                report(event: .layout)
            }
        }

        @objc private func liveScrollStarted(_ notification: Notification) {
            isLiveScrolling = true
            liveOffset = nil
            pendingUserArrival = nil
            report(event: .liveStarted)
        }

        @objc private func liveScrollMoved(_ notification: Notification) { report(event: .userMoved) }

        @objc private func liveScrollEnded(_ notification: Notification) {
            isLiveScrolling = false
            report(event: .liveEnded)
        }

        private func report(event: ChatScrollObservation.Event = .clipChanged) {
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
            let userMoved = event == .userMoved
            let movedTowardHistory = userMoved && offset < (liveOffset ?? offset)
            let userInitiated = applyLiveScroll(to: measurement, offset: offset, userScrolled: userMoved)
            moved?(scroll, ChatScrollObservation(measurement: measurement, event: event, isLiveScrolling: isLiveScrolling,
                                                userScrolled: userInitiated, movedTowardHistory: movedTowardHistory))
            if event == .layout && isLiveScrolling {
                let corrected = clip.documentVisibleRect
                liveOffset = document.isFlipped ? corrected.minY - bounds.minY : bounds.maxY - corrected.maxY
            }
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
