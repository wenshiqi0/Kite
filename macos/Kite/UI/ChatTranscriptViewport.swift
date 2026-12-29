import AppKit
import Observation
import QuartzCore
import SwiftUI

struct ChatTranscriptScope: Hashable {
    let host: String?
    let conversation: String
}

/// Pure horizontal content-lane geometry shared between `ChatTranscriptViewport` and tests.
/// Enforces `docs/spec/client-interaction.md` §4.1 & §5.1 (independent leading/trailing insets + wide-window 820pt centering).
struct ChatTranscriptHorizontalLayout: Equatable, Sendable {
    let originX: CGFloat
    let contentWidth: CGFloat

    var contentMaxX: CGFloat { originX + contentWidth }

    static func metrics(
        viewportWidth: CGFloat,
        leadingInset: CGFloat,
        trailingInset: CGFloat,
        maxContentWidth: CGFloat? = nil
    ) -> ChatTranscriptHorizontalLayout {
        let available = max(1, viewportWidth - leadingInset - trailingInset)
        let width = maxContentWidth.map { min(available, $0) } ?? available
        let extra = max(0, available - width)
        let originX = leadingInset + floor(extra / 2)
        return ChatTranscriptHorizontalLayout(originX: originX, contentWidth: width)
    }
}

private struct ChatContentWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var chatContentWidth: CGFloat {
        get { self[ChatContentWidthKey.self] }
        set { self[ChatContentWidthKey.self] = newValue }
    }
}

final class ChatTranscriptFooterView: NSView {}

final class ChatTailTracker {
    private(set) var following = true
    private(set) var scope: ChatTranscriptScope?
    private(set) var lastOffset: CGFloat = 0
    private(set) var lastContentHeight: CGFloat = 0
    private(set) var lastViewportHeight: CGFloat = 0
    private(set) var isLiveScrolling = false
    private var liveLastOffset: CGFloat = 0

    var maxOffset: CGFloat { max(0, lastContentHeight - lastViewportHeight) }
    var isAtLatest: Bool { maxOffset <= 2 || lastOffset >= maxOffset - 2 }
    var offersJump: Bool { !following && !isAtLatest }

    func reset(scope: ChatTranscriptScope) {
        self.scope = scope
        following = true
        lastOffset = 0
        lastContentHeight = 0
        lastViewportHeight = 0
        isLiveScrolling = false
        liveLastOffset = 0
    }

    func hold() { following = false }
    func jump() { following = true }

    func syncGeometry(offset: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat) {
        lastOffset = offset
        lastContentHeight = contentHeight
        lastViewportHeight = viewportHeight
        if isLiveScrolling {
            liveLastOffset = offset
        }
    }

    func beginLiveScroll(offset: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat) {
        let previousOffset = lastOffset
        let maxY = max(0, contentHeight - viewportHeight)
        isLiveScrolling = true
        liveLastOffset = offset
        if offset < min(previousOffset, maxY) - 0.1 && offset < maxY - 0.5 {
            following = false
        } else if offset > previousOffset + 0.1 && offset >= maxY - 2 {
            following = true
        }
        syncGeometry(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
    }

    func didLiveScroll(offset: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat) {
        let maxY = max(0, contentHeight - viewportHeight)
        if offset < min(liveLastOffset, maxY) - 0.1 && offset < maxY - 0.5 {
            following = false
        } else if offset > liveLastOffset + 0.1 && offset >= maxY - 2 {
            following = true
        }
        liveLastOffset = offset
        syncGeometry(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
    }

    @discardableResult
    func endLiveScroll(offset: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat) -> Bool {
        isLiveScrolling = false
        syncGeometry(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
        return following && !isAtLatest
    }

    func didNonLiveBoundsChange(offset: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat) {
        let maxY = max(0, contentHeight - viewportHeight)
        let shrunk = contentHeight < lastContentHeight - 0.5 || viewportHeight > lastViewportHeight + 0.5
        if following && offset < maxY - 2 && offset < lastOffset - 0.5 {
            following = false
        } else if !following && !shrunk && maxY > 2 && offset >= maxY - 2 && offset > lastOffset + 0.5 {
            following = true
        }
        syncGeometry(offset: offset, contentHeight: contentHeight, viewportHeight: viewportHeight)
    }
}

struct ChatTranscriptViewport<Row: Identifiable & Equatable, RowContent: View>: View {
    let scope: ChatTranscriptScope
    let rows: [Row]
    var contentInset: CGFloat = 16
    var leadingInset: CGFloat? = nil
    var trailingInset: CGFloat? = nil
    var maxContentWidth: CGFloat? = nil
    var rowSpacing: CGFloat = 12
    var keyboardActive = true
    var loadOlder: (() -> Void)? = nil
    var scrollToID: Row.ID? = nil
    var didScrollToID: (Row.ID) -> Void = { _ in }
    var estimatedHeight: ((Row, CGFloat) -> CGFloat)? = nil
    var onPrewarm: ((Row) -> Void)? = nil
    var onUserScrollStart: (() -> Void)? = nil
    var onActiveRowsChanged: ((_ visible: [(id: Row.ID, minY: CGFloat)], _ viewportHeight: CGFloat) -> Void)? = nil
    let onLayoutMetric: ((_ frameMs: Double, _ rowCount: Int, _ cachedHeights: Int) -> Void)?
    let metricClock: (() -> CFTimeInterval)?
    let onLayoutPass: (() -> Void)?
    let rowContent: (_ row: Row, _ hold: @escaping () -> Void) -> RowContent

    @State private var controls = ChatTranscriptControls()

    init(
        scope: ChatTranscriptScope,
        rows: [Row],
        contentInset: CGFloat = 16,
        leadingInset: CGFloat? = nil,
        trailingInset: CGFloat? = nil,
        maxContentWidth: CGFloat? = nil,
        rowSpacing: CGFloat = 12,
        keyboardActive: Bool = true,
        loadOlder: (() -> Void)? = nil,
        scrollToID: Row.ID? = nil,
        didScrollToID: @escaping (Row.ID) -> Void = { _ in },
        estimatedHeight: ((Row, CGFloat) -> CGFloat)? = nil,
        onPrewarm: ((Row) -> Void)? = nil,
        onUserScrollStart: (() -> Void)? = nil,
        onActiveRowsChanged: ((_ visible: [(id: Row.ID, minY: CGFloat)], _ viewportHeight: CGFloat) -> Void)? = nil,
        onLayoutMetric: ((_ frameMs: Double, _ rowCount: Int, _ cachedHeights: Int) -> Void)? = nil,
        metricClock: (() -> CFTimeInterval)? = nil,
        onLayoutPass: (() -> Void)? = nil,
        @ViewBuilder rowContent: @escaping (_ row: Row, _ hold: @escaping () -> Void) -> RowContent
    ) {
        self.scope = scope
        self.rows = rows
        self.contentInset = contentInset
        self.leadingInset = leadingInset
        self.trailingInset = trailingInset
        self.maxContentWidth = maxContentWidth
        self.rowSpacing = rowSpacing
        self.keyboardActive = keyboardActive
        self.loadOlder = loadOlder
        self.scrollToID = scrollToID
        self.didScrollToID = didScrollToID
        self.estimatedHeight = estimatedHeight
        self.onPrewarm = onPrewarm
        self.onUserScrollStart = onUserScrollStart
        self.onActiveRowsChanged = onActiveRowsChanged
        self.onLayoutMetric = onLayoutMetric
        self.metricClock = metricClock
        self.onLayoutPass = onLayoutPass
        self.rowContent = rowContent
    }

    private var effectiveLeadingInset: CGFloat { leadingInset ?? contentInset }
    private var effectiveTrailingInset: CGFloat { trailingInset ?? contentInset }

    var body: some View {
        ChatTranscriptTableRepresentable(
            scope: scope,
            rows: rows,
            contentInset: contentInset,
            leadingInset: effectiveLeadingInset,
            trailingInset: effectiveTrailingInset,
            maxContentWidth: maxContentWidth,
            rowSpacing: rowSpacing,
            keyboardActive: keyboardActive,
            loadOlder: loadOlder,
            scrollToID: scrollToID,
            didScrollToID: didScrollToID,
            estimatedHeight: estimatedHeight,
            onPrewarm: onPrewarm,
            onUserScrollStart: onUserScrollStart,
            onActiveRowsChanged: onActiveRowsChanged,
            onLayoutMetric: onLayoutMetric,
            metricClock: metricClock,
            onLayoutPass: onLayoutPass,
            controls: controls,
            rowContent: rowContent
        )
        .overlay(alignment: .bottom) {
            ChatLatestButton(controls: controls)
                .padding(.leading, effectiveLeadingInset)
                .padding(.trailing, effectiveTrailingInset)
                .disabled(!keyboardActive)
        }
    }
}

@MainActor @Observable
private final class ChatTranscriptControls {
    private(set) var showJump = false
    @ObservationIgnored var jumpAction: (() -> Void)?
    @ObservationIgnored private var scheduled = false
    @ObservationIgnored private var pendingShowJump = false

    func updateShowJump(_ next: Bool) {
        pendingShowJump = next
        guard showJump != next, !scheduled else { return }
        scheduled = true
        Task { @MainActor in
            scheduled = false
            if showJump != pendingShowJump {
                showJump = pendingShowJump
            }
        }
    }
}

private struct ChatLatestButton: View {
    let controls: ChatTranscriptControls
    @State private var hovering = false

    var body: some View {
        if controls.showJump {
            Button {
                controls.jumpAction?()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(KitePalette.link)
                    Text(tr("latest"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KitePalette.text)
                }
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(hovering ? KitePalette.surfaceHover : KitePalette.surface, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(hovering ? KitePalette.outline : KitePalette.line, lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.32), radius: 10, x: 0, y: 4)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .onHover { hovering = $0 }
            .help(tr("latest")).accessibilityLabel(tr("latest"))
            .accessibilityIdentifier("chat-latest")
            .padding(.bottom, 12)
        }
    }
}

private struct ChatTranscriptCellBody<Content: View>: View {
    let rowID: AnyHashable
    let width: CGFloat
    let colorScheme: ColorScheme
    let openURL: OpenURLAction
    let openChatReadingPage: @MainActor (ChatReadingPage) -> Void
    let content: Content

    var body: some View {
        content
            .frame(width: width > 0 ? width : nil, alignment: .topLeading)
            .frame(maxWidth: width > 0 ? nil : .infinity, alignment: .topLeading)
            .id(rowID)
            .tint(KitePalette.link)
            .environment(\.chatContentWidth, width)
            .environment(\.colorScheme, colorScheme)
            .environment(\.openURL, openURL)
            .environment(\.openChatReadingPage, openChatReadingPage)
    }
}

private final class TranscriptTableView: NSTableView {
    override var acceptsFirstResponder: Bool { false }
    var onLayoutDidRun: (() -> Void)?
    var onDrawDidRun: (() -> Void)?

    override func layout() {
        super.layout()
        onLayoutDidRun?()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        onDrawDidRun?()
    }
}

private final class TranscriptScrollView: NSScrollView {
    override class var isCompatibleWithResponsiveScrolling: Bool { false }
    var onLayoutWillRun: (() -> Void)?
    var onLayoutDidRun: (() -> Void)?

    override func wantsForwardedScrollEvents(for axis: NSEvent.GestureAxis) -> Bool {
        axis == .vertical
    }

    override func layout() {
        if let table = documentView as? NSTableView,
           let column = table.tableColumns.first,
           contentSize.width > 0,
           abs(column.width - contentSize.width) > 0.5 {
            column.width = contentSize.width
        }
        onLayoutWillRun?()
        super.layout()
        onLayoutDidRun?()
    }
}

private final class TranscriptHostingController<Content: View>: NSHostingController<Content> {
    var onViewDidLayout: (() -> Void)?

    override func viewDidLayout() {
        super.viewDidLayout()
        onViewDidLayout?()
    }
}

private final class TranscriptCellView<Row: Equatable, Content: View>: NSTableCellView {
    let hostingController: TranscriptHostingController<Content>
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    var leadingInset: CGFloat = 16
    var trailingInset: CGFloat = 16
    var maxContentWidth: CGFloat? = nil
    var rowID: AnyHashable?
    var renderedRow: Row?
    var renderedWidth: CGFloat = 0
    var renderedColorScheme: ColorScheme?
    private(set) var isLayingOutHostedView = false

    override var isFlipped: Bool { true }

    init(rootView: Content) {
        hostingController = TranscriptHostingController(rootView: rootView)
        hostingController.sizingOptions = []
        super.init(frame: .zero)
        addSubview(hostingController.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let horizontal = ChatTranscriptHorizontalLayout.metrics(
            viewportWidth: bounds.width,
            leadingInset: leadingInset,
            trailingInset: trailingInset,
            maxContentWidth: maxContentWidth
        )
        let target = NSRect(
            x: horizontal.originX,
            y: topInset,
            width: horizontal.contentWidth,
            height: max(1, bounds.height - topInset - bottomInset)
        )
        if hostingController.view.frame != target {
            isLayingOutHostedView = true
            defer { isLayingOutHostedView = false }
            hostingController.view.frame = target
        }
    }

    func measureContentHeight(forWidth width: CGFloat) -> CGFloat {
        let measured = hostingController.sizeThatFits(
            in: CGSize(width: max(1, width), height: .greatestFiniteMagnitude)
        ).height
        return max(1, measured.isFinite ? ceil(measured) : ChatTranscriptLayoutConstants.estimatedRowHeight)
    }
}

private enum ChatTranscriptLayoutConstants {
    static let rowCellID = NSUserInterfaceItemIdentifier("ChatTranscriptRowCell")
    static let footerCellID = NSUserInterfaceItemIdentifier("ChatTranscriptFooterCell")
    static let estimatedRowHeight: CGFloat = 28
    static let maxAdaptiveRowHeight: CGFloat = 240
    static let idlePremeasureInitialDelayMs = 250
    static let idlePremeasureBatchDelayMs = 50
    static let idlePremeasureMaxRowsPerBatch = 4
    static let idlePremeasureLookaheadPrewarmCount = 4
    static let idlePremeasureBudgetMs: Double = 4.0
    static let idlePremeasureMaxAboveDistance = 48
    static let idlePremeasureMaxBelowDistance = 24
}

private struct ChatTranscriptTableRepresentable<Row: Identifiable & Equatable, RowContent: View>: NSViewRepresentable {
    let scope: ChatTranscriptScope
    let rows: [Row]
    let contentInset: CGFloat
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let maxContentWidth: CGFloat?
    let rowSpacing: CGFloat
    let keyboardActive: Bool
    let loadOlder: (() -> Void)?
    let scrollToID: Row.ID?
    let didScrollToID: (Row.ID) -> Void
    let estimatedHeight: ((Row, CGFloat) -> CGFloat)?
    let onPrewarm: ((Row) -> Void)?
    let onUserScrollStart: (() -> Void)?
    let onActiveRowsChanged: ((_ visible: [(id: Row.ID, minY: CGFloat)], _ viewportHeight: CGFloat) -> Void)?
    let onLayoutMetric: ((_ frameMs: Double, _ rowCount: Int, _ cachedHeights: Int) -> Void)?
    let metricClock: (() -> CFTimeInterval)?
    let onLayoutPass: (() -> Void)?
    let controls: ChatTranscriptControls
    let rowContent: (_ row: Row, _ hold: @escaping () -> Void) -> RowContent

    func makeCoordinator() -> Coordinator {
        Coordinator(controls: controls, rowContent: rowContent, didScrollToID: didScrollToID)
    }

    static func dismantleNSView(_ scrollView: TranscriptScrollView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    func makeNSView(context: Context) -> TranscriptScrollView {
        let scrollView = TranscriptScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerKnobStyle = .light
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none

        let tableView = TranscriptTableView()
        tableView.headerView = nil
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.focusRingType = .none
        tableView.intercellSpacing = .zero
        tableView.usesAutomaticRowHeights = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ChatTranscriptColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)

        let coordinator = context.coordinator
        tableView.dataSource = coordinator
        tableView.delegate = coordinator
        scrollView.documentView = tableView

        coordinator.loadOlder = loadOlder
        coordinator.attach(scrollView: scrollView, tableView: tableView)
        coordinator.apply(
            scope: scope,
            rows: rows,
            contentInset: contentInset,
            leadingInset: leadingInset,
            trailingInset: trailingInset,
            maxContentWidth: maxContentWidth,
            rowSpacing: rowSpacing,
            keyboardActive: keyboardActive,
            scrollToID: scrollToID,
            didScrollToID: didScrollToID,
            estimatedHeight: estimatedHeight,
            onPrewarm: onPrewarm,
            onUserScrollStart: onUserScrollStart,
            onActiveRowsChanged: onActiveRowsChanged,
            onLayoutMetric: onLayoutMetric,
            metricClock: metricClock,
            onLayoutPass: onLayoutPass,
            rowContent: rowContent,
            colorScheme: context.environment.colorScheme,
            openURL: context.environment.openURL,
            openChatReadingPage: context.environment.openChatReadingPage
        )
        return scrollView
    }

    func updateNSView(_ scrollView: TranscriptScrollView, context: Context) {
        context.coordinator.loadOlder = loadOlder
        context.coordinator.apply(
            scope: scope,
            rows: rows,
            contentInset: contentInset,
            leadingInset: leadingInset,
            trailingInset: trailingInset,
            maxContentWidth: maxContentWidth,
            rowSpacing: rowSpacing,
            keyboardActive: keyboardActive,
            scrollToID: scrollToID,
            didScrollToID: didScrollToID,
            estimatedHeight: estimatedHeight,
            onPrewarm: onPrewarm,
            onUserScrollStart: onUserScrollStart,
            onActiveRowsChanged: onActiveRowsChanged,
            onLayoutMetric: onLayoutMetric,
            metricClock: metricClock,
            onLayoutPass: onLayoutPass,
            rowContent: rowContent,
            colorScheme: context.environment.colorScheme,
            openURL: context.environment.openURL,
            openChatReadingPage: context.environment.openChatReadingPage
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private typealias Cell = TranscriptCellView<Row, ChatTranscriptCellBody<RowContent>>

        private let controls: ChatTranscriptControls
        private var rowContent: (_ row: Row, _ hold: @escaping () -> Void) -> RowContent
        var loadOlder: (() -> Void)?
        private var requestedOlder = false
        private var didScrollToID: (Row.ID) -> Void
        private var estimatedHeight: ((Row, CGFloat) -> CGFloat)?
        private var onPrewarm: ((Row) -> Void)?
        private var onUserScrollStart: (() -> Void)?
        private var onActiveRowsChanged: ((_ visible: [(id: Row.ID, minY: CGFloat)], _ viewportHeight: CGFloat) -> Void)?
        private var onLayoutMetric: ((_ frameMs: Double, _ rowCount: Int, _ cachedHeights: Int) -> Void)?
        private var metricClock: () -> CFTimeInterval = { CACurrentMediaTime() }
        private var onLayoutPass: (() -> Void)?
        private var colorScheme: ColorScheme = .dark
        private var openURL: OpenURLAction = OpenURLAction { _ in .systemAction }
        private var openChatReadingPage: @MainActor (ChatReadingPage) -> Void = { _ in }
        private var keyboardActive = true

        private weak var scrollView: TranscriptScrollView?
        private weak var tableView: TranscriptTableView?

        private let tracker = ChatTailTracker()
        private var scope: ChatTranscriptScope?
        private var rows: [Row] = []
        private var contentInset: CGFloat = 16
        private var leadingInset: CGFloat = 16
        private var trailingInset: CGFloat = 16
        private var maxContentWidth: CGFloat? = nil
        private var rowSpacing: CGFloat = 12
        private var heightCache: [Row.ID: CGFloat] = [:]
        private var estimatedHeightCache: [Row.ID: CGFloat] = [:]
        private var estimatedWidth: CGFloat = 0
        private var prewarmedIDs: Set<Row.ID> = []
        private var premeasureCell: Cell?
        private var idlePremeasureTask: Task<Void, Never>?
        private var defaultRowHeight: CGFloat = ChatTranscriptLayoutConstants.estimatedRowHeight
        private var measuredWidth: CGFloat = 0
        private var measuredViewportHeight: CGFloat = 0
        private var pendingRealizedHeightRows = IndexSet()
        private var pendingLayoutHeightRows = IndexSet()
        private var asyncFlushScheduled = false

        private var hasPendingHeightRows: Bool {
            !pendingRealizedHeightRows.isEmpty || !pendingLayoutHeightRows.isEmpty
        }

        private func clearPendingHeightRows() {
            pendingRealizedHeightRows.removeAll()
            pendingLayoutHeightRows.removeAll()
        }

        private func takePendingHeightRows() -> IndexSet {
            let batch = pendingRealizedHeightRows.union(pendingLayoutHeightRows)
            clearPendingHeightRows()
            return batch
        }

        private var adjustingClip = false
        private var suppressingMidMutationLayoutPass = false
        private var isUpdatingCell = false
        private var isFlushingHeights = false
        private var needsInitialBottomAlignment = true
        private var needsInitialActiveRowsEmit = true
        private var lastHandledScrollToID: Row.ID?
        private var pendingScrollToID: Row.ID?

        init(
            controls: ChatTranscriptControls,
            rowContent: @escaping (_ row: Row, _ hold: @escaping () -> Void) -> RowContent,
            didScrollToID: @escaping (Row.ID) -> Void
        ) {
            self.controls = controls
            self.rowContent = rowContent
            self.didScrollToID = didScrollToID
        }

        deinit {
            idlePremeasureTask?.cancel()
            NotificationCenter.default.removeObserver(self)
        }

        func teardown() {
            cancelIdlePremeasure()
            tableView?.onLayoutDidRun = nil
            tableView?.onDrawDidRun = nil
            premeasureCell = nil
        }

        private func syncLayoutPassHooks() {
            guard let tableView else { return }
            if self.onLayoutPass != nil {
                tableView.onLayoutDidRun = { [weak self] in
                    guard let self, !self.suppressingMidMutationLayoutPass else { return }
                    self.onLayoutPass?()
                }
                tableView.onDrawDidRun = { [weak self] in
                    self?.onLayoutPass?()
                }
            } else {
                tableView.onLayoutDidRun = nil
                tableView.onDrawDidRun = nil
            }
        }

        private func cancelIdlePremeasure() {
            idlePremeasureTask?.cancel()
            idlePremeasureTask = nil
        }

        private func emitLayoutMetric(frameMs: Double) {
            guard let callback = onLayoutMetric else { return }
            let rowCount = rows.count
            let cachedHeights = heightCache.count
            Task { @MainActor in
                callback(frameMs, rowCount, cachedHeights)
            }
        }

        private func unmeasuredHeight(forRow row: Int) -> CGFloat {
            let item = rows[row]
            if let cached = estimatedHeightCache[item.id] {
                return cached
            }
            guard let estimator = estimatedHeight else {
                return defaultRowHeight
            }
            let width = currentContentWidth > 0 ? currentContentWidth : measuredWidth
            if estimatedHeightCache.isEmpty {
                estimatedWidth = width
            }
            let raw = estimator(item, width)
            let clamped = raw.isFinite ? max(1, ceil(raw)) : defaultRowHeight
            estimatedHeightCache[item.id] = clamped
            return clamped
        }

        private func currentKnownHeight(forRow row: Int) -> CGFloat {
            let id = rows[row].id
            if let measured = heightCache[id] {
                return measured
            }
            return unmeasuredHeight(forRow: row)
        }

        private var footerHeight: CGFloat { 28 + contentInset }

        private var currentContentWidth: CGFloat {
            guard let scrollView else { return 0 }
            let width = scrollView.contentSize.width > 0 ? scrollView.contentSize.width : (tableView?.bounds.width ?? 0)
            guard width > 0 else { return 0 }
            return ChatTranscriptHorizontalLayout.metrics(
                viewportWidth: width,
                leadingInset: leadingInset,
                trailingInset: trailingInset,
                maxContentWidth: maxContentWidth
            ).contentWidth
        }

        private var contentTotalHeight: CGFloat {
            guard let tableView, !rows.isEmpty else { return 0 }
            let footerRow = rows.count
            guard footerRow < tableView.numberOfRows else { return tableView.bounds.height }
            return tableView.rect(ofRow: footerRow).maxY
        }

        private func topInset(forRow row: Int) -> CGFloat {
            row == 0 ? contentInset : 0
        }

        private func bottomInset(forRow row: Int) -> CGFloat {
            row < rows.count - 1 ? rowSpacing : 0
        }

        private func rowIndex(for id: Row.ID) -> Int? {
            rows.firstIndex { $0.id == id }
        }

        private func makeCellBody(for row: Row, width: CGFloat) -> ChatTranscriptCellBody<RowContent> {
            ChatTranscriptCellBody(
                rowID: AnyHashable(row.id),
                width: width,
                colorScheme: colorScheme,
                openURL: openURL,
                // Reused hosting controllers keep the action pointed at the current workspace.
                openChatReadingPage: { [weak self] page in
                    guard let self, keyboardActive else { return }
                    openChatReadingPage(page)
                },
                content: rowContent(row) { [weak self] in self?.hold() }
            )
        }

        func attach(scrollView: TranscriptScrollView, tableView: TranscriptTableView) {
            self.scrollView = scrollView
            self.tableView = tableView

            scrollView.contentView.postsBoundsChangedNotifications = true
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(boundsDidChange(_:)), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
            center.addObserver(self, selector: #selector(willStartLiveScroll(_:)), name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
            center.addObserver(self, selector: #selector(didLiveScroll(_:)), name: NSScrollView.didLiveScrollNotification, object: scrollView)
            center.addObserver(self, selector: #selector(didEndLiveScroll(_:)), name: NSScrollView.didEndLiveScrollNotification, object: scrollView)

            scrollView.onLayoutWillRun = { [weak self] in self?.handleLayoutWillRun() }
            scrollView.onLayoutDidRun = { [weak self] in self?.handleLayoutDidRun() }
            controls.jumpAction = { [weak self] in self?.jumpToLatest() }
        }

        func apply(
            scope: ChatTranscriptScope,
            rows: [Row],
            contentInset: CGFloat,
            leadingInset: CGFloat,
            trailingInset: CGFloat,
            maxContentWidth: CGFloat?,
            rowSpacing: CGFloat,
            keyboardActive: Bool,
            scrollToID: Row.ID?,
            didScrollToID: @escaping (Row.ID) -> Void,
            estimatedHeight: ((Row, CGFloat) -> CGFloat)?,
            onPrewarm: ((Row) -> Void)?,
            onUserScrollStart: (() -> Void)?,
            onActiveRowsChanged: ((_ visible: [(id: Row.ID, minY: CGFloat)], _ viewportHeight: CGFloat) -> Void)?,
            onLayoutMetric: ((_ frameMs: Double, _ rowCount: Int, _ cachedHeights: Int) -> Void)?,
            metricClock: (() -> CFTimeInterval)?,
            onLayoutPass: (() -> Void)?,
            rowContent: @escaping (_ row: Row, _ hold: @escaping () -> Void) -> RowContent,
            colorScheme: ColorScheme,
            openURL: OpenURLAction,
            openChatReadingPage: @escaping @MainActor (ChatReadingPage) -> Void
        ) {
            let appearanceChanged = self.colorScheme != colorScheme
            let estimatorPresenceChanged = (self.estimatedHeight == nil) != (estimatedHeight == nil)
            let keyboardBecameActive = !self.keyboardActive && keyboardActive
            self.rowContent = rowContent
            self.didScrollToID = didScrollToID
            self.estimatedHeight = estimatedHeight
            self.onPrewarm = onPrewarm
            self.onUserScrollStart = onUserScrollStart
            self.onActiveRowsChanged = onActiveRowsChanged
            self.onLayoutMetric = onLayoutMetric
            self.metricClock = metricClock ?? { CACurrentMediaTime() }
            self.onLayoutPass = onLayoutPass
            syncLayoutPassHooks()
            self.colorScheme = colorScheme
            self.openURL = openURL
            self.openChatReadingPage = openChatReadingPage
            if self.keyboardActive && !keyboardActive {
                cancelIdlePremeasure()
                resignTranscriptResponder()
            }
            self.keyboardActive = keyboardActive

            let scopeChanged = self.scope != scope
            let oldContentInset = self.contentInset
            let metricsChanged = self.contentInset != contentInset
                || self.leadingInset != leadingInset
                || self.trailingInset != trailingInset
                || self.maxContentWidth != maxContentWidth
                || self.rowSpacing != rowSpacing

            if scopeChanged {
                self.contentInset = contentInset
                self.leadingInset = leadingInset
                self.trailingInset = trailingInset
                self.maxContentWidth = maxContentWidth
                self.rowSpacing = rowSpacing
                cancelIdlePremeasure()
                premeasureCell = nil
                self.scope = scope
                tracker.reset(scope: scope)
                heightCache.removeAll(keepingCapacity: true)
                estimatedHeightCache.removeAll(keepingCapacity: true)
                estimatedWidth = 0
                measuredWidth = 0
                measuredViewportHeight = 0
                prewarmedIDs.removeAll(keepingCapacity: true)
                defaultRowHeight = ChatTranscriptLayoutConstants.estimatedRowHeight
                clearPendingHeightRows()
                lastHandledScrollToID = nil
                pendingScrollToID = nil
                self.rows = rows
                needsInitialBottomAlignment = true
                needsInitialActiveRowsEmit = true
                reloadTableAndSettle()
            } else if metricsChanged {
                let startTime: CFTimeInterval? = onLayoutMetric != nil ? self.metricClock() : nil
                cancelIdlePremeasure()
                premeasureCell = nil
                let shouldFollow = tracker.following && !tracker.isLiveScrolling
                let survivingIDs = Set(rows.map(\.id))
                let anchor: (id: Row.ID, contentViewportY: CGFloat)? = shouldFollow
                    ? nil
                    : captureContentAnchorByID(
                        in: self.rows,
                        surviving: survivingIDs,
                        preferNonLeading: loadOlder != nil,
                        leadingTopInset: oldContentInset
                    )
                self.contentInset = contentInset
                self.leadingInset = leadingInset
                self.trailingInset = trailingInset
                self.maxContentWidth = maxContentWidth
                self.rowSpacing = rowSpacing
                heightCache.removeAll(keepingCapacity: true)
                estimatedHeightCache.removeAll(keepingCapacity: true)
                estimatedWidth = currentContentWidth
                prewarmedIDs.removeAll(keepingCapacity: true)
                clearPendingHeightRows()
                self.rows = rows
                if let scrollView, let tableView {
                    withImmediateLayout {
                        tableView.reloadData()
                    }
                    let hasViewport = scrollView.contentView.bounds.height > 0 && currentContentWidth > 0
                    if hasViewport {
                        measuredWidth = currentContentWidth
                        measuredViewportHeight = scrollView.contentView.bounds.height
                        if rows.isEmpty {
                            needsInitialBottomAlignment = false
                            syncTrackerGeometry()
                        } else if shouldFollow {
                            settleToLatest()
                        } else if let anchor, let newIndex = rowIndex(for: anchor.id) {
                            needsInitialBottomAlignment = false
                            withAtomicAnchorTransaction {
                                settleAnchor((
                                    row: newIndex,
                                    viewportY: anchor.contentViewportY - topInset(forRow: newIndex)
                                ))
                            }
                            syncTrackerGeometry()
                            self.onLayoutPass?()
                        } else {
                            needsInitialBottomAlignment = false
                            syncTrackerGeometry()
                        }
                        if !tracker.isLiveScrolling {
                            scheduleIdlePremeasure(initial: true)
                        }
                    } else {
                        syncTrackerGeometry()
                    }
                }
                if let startTime {
                    emitLayoutMetric(frameMs: (self.metricClock() - startTime) * 1_000.0)
                }
            } else if self.rows != rows || appearanceChanged {
                if estimatorPresenceChanged {
                    estimatedHeightCache.removeAll(keepingCapacity: true)
                    estimatedWidth = currentContentWidth
                }
                applyRowUpdate(from: self.rows, to: rows, forceRefreshVisible: appearanceChanged)
            } else if estimatorPresenceChanged {
                cancelIdlePremeasure()
                estimatedHeightCache.removeAll(keepingCapacity: true)
                estimatedWidth = currentContentWidth
                if !rows.isEmpty {
                    let unmeasured = IndexSet(rows.indices.filter { heightCache[rows[$0].id] == nil })
                    if !unmeasured.isEmpty {
                        applyHeightChanges(unmeasured, preserveVisualAnchor: true, isFirstRealization: false)
                    }
                }
                scheduleIdlePremeasure(initial: true)
            } else if keyboardBecameActive {
                scheduleIdlePremeasure(initial: true)
            }

            if let scrollToID {
                if scrollToID != lastHandledScrollToID {
                    pendingScrollToID = scrollToID
                    performPendingScrollToIDIfReady()
                }
            } else {
                lastHandledScrollToID = nil
                pendingScrollToID = nil
            }
        }

        private func resignTranscriptResponder() {
            guard let scrollView, let window = scrollView.window,
                  let responder = window.firstResponder as? NSView else { return }
            let field = (responder as? NSTextView)?.delegate as? NSView
            if responder.isDescendant(of: scrollView) || field?.isDescendant(of: scrollView) == true {
                window.makeFirstResponder(nil)
            }
        }

        private func hold() {
            tracker.hold()
            refreshJumpControl()
        }

        private func jumpToLatest() {
            tracker.jump()
            settleToLatest()
            refreshJumpControl()
            emitActiveRowsSnapshot()
        }

        private func emitActiveRowsSnapshot() {
            guard let onActiveRowsChanged, let scrollView, let tableView, !rows.isEmpty else { return }
            let clip = scrollView.contentView.bounds
            guard clip.height > 0 else { return }
            let visibleRange = tableView.rows(in: clip)
            let start = visibleRange.location == NSNotFound ? 0 : max(0, visibleRange.location)
            let end = visibleRange.location == NSNotFound ? 0 : min(rows.count, visibleRange.location + visibleRange.length)
            var result: [(id: Row.ID, minY: CGFloat)] = []
            // Include rows up to the end of visible range so caller can resolve the last turn <= top third.
            let upper = min(rows.count, max(end, start))
            result.reserveCapacity(upper)
            for idx in 0..<upper {
                let rowMinY = tableView.rect(ofRow: idx).minY + topInset(forRow: idx) - clip.minY
                result.append((id: rows[idx].id, minY: rowMinY))
            }
            onActiveRowsChanged(result, clip.height)
        }

        private func refreshJumpControl() {
            controls.updateShowJump(tracker.offersJump)
        }

        private func syncTrackerGeometry() {
            guard let scrollView else { return }
            tracker.syncGeometry(
                offset: scrollView.contentView.bounds.minY,
                contentHeight: contentTotalHeight,
                viewportHeight: scrollView.contentView.bounds.height
            )
            refreshJumpControl()
        }

        private func reloadTableAndSettle() {
            guard let scrollView, let tableView else { return }
            let startTime: CFTimeInterval? = onLayoutMetric != nil ? metricClock() : nil
            withImmediateLayout {
                tableView.reloadData()
            }
            if scrollView.contentView.bounds.height > 0 && currentContentWidth > 0 {
                measuredWidth = currentContentWidth
                measuredViewportHeight = scrollView.contentView.bounds.height
                if !rows.isEmpty {
                    settleToLatest()
                    scheduleIdlePremeasure(initial: true)
                } else {
                    needsInitialBottomAlignment = false
                    syncTrackerGeometry()
                }
            } else {
                syncTrackerGeometry()
            }
            if let startTime {
                let elapsedMs = (metricClock() - startTime) * 1_000.0
                emitLayoutMetric(frameMs: elapsedMs)
            }
        }

        private func applyRowUpdate(from oldRows: [Row], to newRows: [Row], forceRefreshVisible: Bool) {
            guard scrollView != nil, let tableView else {
                rows = newRows
                return
            }

            cancelIdlePremeasure()
            let startTime: CFTimeInterval? = onLayoutMetric != nil ? metricClock() : nil
            defer {
                if let startTime {
                    let elapsedMs = (metricClock() - startTime) * 1_000.0
                    emitLayoutMetric(frameMs: elapsedMs)
                }
                if !tracker.isLiveScrolling {
                    scheduleIdlePremeasure(initial: true)
                }
            }

            if oldRows.isEmpty || newRows.isEmpty {
                rows = newRows
                heightCache.removeAll(keepingCapacity: true)
                estimatedHeightCache.removeAll(keepingCapacity: true)
                estimatedWidth = currentContentWidth
                prewarmedIDs.removeAll(keepingCapacity: true)
                defaultRowHeight = ChatTranscriptLayoutConstants.estimatedRowHeight
                clearPendingHeightRows()
                withImmediateLayout {
                    tableView.reloadData()
                }
                if !newRows.isEmpty && tracker.following && !tracker.isLiveScrolling {
                    settleToLatest()
                } else {
                    syncTrackerGeometry()
                }
                return
            }

            let contentWidth = currentContentWidth
            let sameIDs = oldRows.count == newRows.count && zip(oldRows, newRows).allSatisfy { $0.id == $1.id }
            if sameIDs {
                rows = newRows
                var changedHeights = IndexSet()
                for index in newRows.indices where forceRefreshVisible || oldRows[index] != newRows[index] {
                    if let cell = tableView.view(atColumn: 0, row: index, makeIfNecessary: false) as? Cell {
                        if updateCell(cell, forRow: index, contentWidth: contentWidth) {
                            changedHeights.insert(index)
                        }
                    } else {
                        let id = newRows[index].id
                        heightCache.removeValue(forKey: id)
                        estimatedHeightCache.removeValue(forKey: id)
                        prewarmedIDs.remove(id)
                    }
                }
                if !changedHeights.isEmpty {
                    applyHeightChanges(changedHeights, preserveVisualAnchor: true)
                } else {
                    syncTrackerGeometry()
                }
                return
            }

            let pureTailAppend = oldRows.count < newRows.count && zip(oldRows, newRows).allSatisfy { $0.id == $1.id }
            if pureTailAppend {
                let oldCount = oldRows.count
                rows = newRows
                var changedHeights = IndexSet()
                for index in 0..<oldCount {
                    let isFormerLast = index == oldCount - 1
                    let needsContentUpdate = forceRefreshVisible || oldRows[index] != newRows[index]
                    if let cell = tableView.view(atColumn: 0, row: index, makeIfNecessary: false) as? Cell {
                        if needsContentUpdate || isFormerLast {
                            let heightChanged = updateCell(cell, forRow: index, contentWidth: contentWidth)
                            if heightChanged || isFormerLast {
                                changedHeights.insert(index)
                            }
                        }
                    } else {
                        if needsContentUpdate {
                            let id = newRows[index].id
                            heightCache.removeValue(forKey: id)
                            estimatedHeightCache.removeValue(forKey: id)
                            prewarmedIDs.remove(id)
                        }
                        if isFormerLast { changedHeights.insert(index) }
                    }
                }

                let inserted = IndexSet(oldCount..<newRows.count)
                let shouldFollow = tracker.following && !tracker.isLiveScrolling
                let restoreAboveViewport = !shouldFollow && hasRowStrictlyAboveViewport(in: changedHeights)
                let anchor = restoreAboveViewport ? captureReadingAnchor() : nil
                withAtomicAnchorTransaction {
                    tableView.beginUpdates()
                    tableView.insertRows(at: inserted, withAnimation: [])
                    tableView.endUpdates()
                    if !changedHeights.isEmpty {
                        tableView.noteHeightOfRows(withIndexesChanged: changedHeights)
                    }
                    tableView.tile()
                    if shouldFollow {
                        settleToLatestInCurrentTransaction()
                    } else if let anchor {
                        restoreAnchor(anchor)
                    }
                }
                syncTrackerGeometry()
                if shouldFollow {
                    emitInitialActiveRowsIfNeeded()
                }
                self.onLayoutPass?()
                return
            }

            if let headPrepend = ChatTranscriptRowDiff.detectHeadPrepend(oldRows: oldRows, newRows: newRows) {
                applyHeadPrepend(
                    headPrepend,
                    from: oldRows,
                    to: newRows,
                    contentWidth: contentWidth,
                    forceRefreshVisible: forceRefreshVisible
                )
                return
            }

            // General structural diff preserving live cells and their SwiftUI @State.
            let survivingIDs = Set(newRows.map(\.id))
            let preferNonLeading = loadOlder != nil || (oldRows.first?.id == newRows.first?.id && newRows.count > oldRows.count)
            let anchor = captureAnchorByIDIfNeeded(in: oldRows, surviving: survivingIDs, preferNonLeading: preferNonLeading)
            let diff = newRows.map(\.id).difference(from: oldRows.map(\.id))
            var removals = IndexSet()
            var insertions = IndexSet()
            for change in diff {
                switch change {
                case .remove(let offset, _, _): removals.insert(offset)
                case .insert(let offset, _, _): insertions.insert(offset)
                }
            }
            let oldByID = Dictionary(oldRows.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            rows = newRows

            // Prune cached heights and prewarm state for removed rows.
            heightCache = heightCache.filter { survivingIDs.contains($0.key) }
            estimatedHeightCache = estimatedHeightCache.filter { survivingIDs.contains($0.key) }
            prewarmedIDs = prewarmedIDs.intersection(survivingIDs)
            clearPendingHeightRows()

            let shouldFollow = tracker.following && !tracker.isLiveScrolling
            withAtomicAnchorTransaction {
                tableView.beginUpdates()
                if !removals.isEmpty { tableView.removeRows(at: removals, withAnimation: []) }
                if !insertions.isEmpty { tableView.insertRows(at: insertions, withAnimation: []) }
                tableView.endUpdates()

                var changedHeights = IndexSet()
                for index in newRows.indices {
                    let row = newRows[index]
                    let expectedTop = topInset(forRow: index)
                    let expectedBottom = bottomInset(forRow: index)
                    if let cell = tableView.view(atColumn: 0, row: index, makeIfNecessary: false) as? Cell {
                        let insetChanged = cell.topInset != expectedTop || cell.bottomInset != expectedBottom
                        let contentChanged = forceRefreshVisible || oldByID[row.id] != row
                        if contentChanged || insetChanged {
                            let heightChanged = updateCell(cell, forRow: index, contentWidth: contentWidth)
                            if heightChanged || insetChanged {
                                changedHeights.insert(index)
                            }
                        }
                    } else if oldByID[row.id] != row {
                        heightCache.removeValue(forKey: row.id)
                        estimatedHeightCache.removeValue(forKey: row.id)
                        prewarmedIDs.remove(row.id)
                    } else if index == 0 || index == newRows.count - 1 {
                        changedHeights.insert(index)
                    }
                }

                if !insertions.isEmpty {
                    changedHeights.formUnion(insertions)
                }

                if !changedHeights.isEmpty {
                    tableView.noteHeightOfRows(withIndexesChanged: changedHeights)
                    tableView.tile()
                }

                if !shouldFollow, let anchor, let newIndex = rowIndex(for: anchor.id) {
                    settleAnchor((row: newIndex, viewportY: anchor.viewportY))
                }
            }

            if shouldFollow {
                settleToLatest()
            } else {
                syncTrackerGeometry()
            }
            self.onLayoutPass?()
        }

        private func applyHeadPrepend(
            _ plan: ChatHeadPrependPlan,
            from oldRows: [Row],
            to newRows: [Row],
            contentWidth: CGFloat,
            forceRefreshVisible: Bool
        ) {
            guard let tableView else {
                rows = newRows
                return
            }

            let anchor = captureHeadPrependAnchor(for: plan, in: oldRows)
            rows = newRows
            clearPendingHeightRows()

            switch plan {
            case .pureHead, .afterPreservedLeading:
                break
            case .replacingRemovedLeading:
                let removedID = oldRows[0].id
                heightCache.removeValue(forKey: removedID)
                estimatedHeightCache.removeValue(forKey: removedID)
                prewarmedIDs.remove(removedID)
            }

            let shouldFollow = tracker.following && !tracker.isLiveScrolling
            let insertedIndices: IndexSet
            switch plan {
            case .pureHead(let insertedCount):
                insertedIndices = IndexSet(0..<insertedCount)
            case .afterPreservedLeading(let insertedCount):
                insertedIndices = IndexSet(1..<(1 + insertedCount))
            case .replacingRemovedLeading(let insertedCount):
                insertedIndices = IndexSet(0..<insertedCount)
            }

            withAtomicAnchorTransaction {
                tableView.beginUpdates()
                switch plan {
                case .pureHead:
                    tableView.insertRows(at: insertedIndices, withAnimation: [])
                case .afterPreservedLeading:
                    tableView.insertRows(at: insertedIndices, withAnimation: [])
                case .replacingRemovedLeading:
                    tableView.removeRows(at: IndexSet(integer: 0), withAnimation: [])
                    tableView.insertRows(at: insertedIndices, withAnimation: [])
                }
                tableView.endUpdates()

                var changedHeights = insertedIndices

                @MainActor
                func inspectSurvivingRow(oldIndex: Int, newIndex: Int, forceInsetCheck: Bool) {
                    let row = newRows[newIndex]
                    let contentChanged = forceRefreshVisible || oldRows[oldIndex] != row
                    let expectedTop = topInset(forRow: newIndex)
                    let expectedBottom = bottomInset(forRow: newIndex)
                    if let cell = tableView.view(atColumn: 0, row: newIndex, makeIfNecessary: false) as? Cell {
                        let insetChanged = cell.topInset != expectedTop
                            || cell.bottomInset != expectedBottom
                            || cell.leadingInset != leadingInset
                            || cell.trailingInset != trailingInset
                            || cell.maxContentWidth != maxContentWidth
                        if contentChanged || insetChanged {
                            let heightChanged = updateCell(cell, forRow: newIndex, contentWidth: contentWidth)
                            if heightChanged || insetChanged {
                                changedHeights.insert(newIndex)
                            }
                        }
                    } else {
                        if contentChanged {
                            heightCache.removeValue(forKey: row.id)
                            estimatedHeightCache.removeValue(forKey: row.id)
                            prewarmedIDs.remove(row.id)
                        }
                        if forceInsetCheck {
                            changedHeights.insert(newIndex)
                        }
                    }
                }

                switch plan {
                case .pureHead(let insertedCount):
                    for oldIndex in 0..<oldRows.count {
                        let newIndex = oldIndex + insertedCount
                        inspectSurvivingRow(oldIndex: oldIndex, newIndex: newIndex, forceInsetCheck: oldIndex == 0)
                    }
                case .afterPreservedLeading(let insertedCount):
                    inspectSurvivingRow(oldIndex: 0, newIndex: 0, forceInsetCheck: oldRows.count == 1)
                    for oldIndex in 1..<oldRows.count {
                        let newIndex = oldIndex + insertedCount
                        inspectSurvivingRow(oldIndex: oldIndex, newIndex: newIndex, forceInsetCheck: false)
                    }
                case .replacingRemovedLeading(let insertedCount):
                    for oldIndex in 1..<oldRows.count {
                        let newIndex = oldIndex - 1 + insertedCount
                        inspectSurvivingRow(oldIndex: oldIndex, newIndex: newIndex, forceInsetCheck: newIndex == 0)
                    }
                }

                if !changedHeights.isEmpty {
                    tableView.noteHeightOfRows(withIndexesChanged: changedHeights)
                    tableView.tile()
                }

                if !shouldFollow, let anchor {
                    settleAnchor(anchor)
                }
            }

            if shouldFollow {
                settleToLatest()
            } else {
                syncTrackerGeometry()
            }
            self.onLayoutPass?()
        }

        private func updateCell(
            _ cell: Cell,
            forRow index: Int,
            contentWidth: CGFloat
        ) -> Bool {
            let row = rows[index]
            let newTop = topInset(forRow: index)
            let newBottom = bottomInset(forRow: index)
            let insetChanged = cell.topInset != newTop
                || cell.bottomInset != newBottom
                || cell.leadingInset != leadingInset
                || cell.trailingInset != trailingInset
                || cell.maxContentWidth != maxContentWidth
            cell.topInset = newTop
            cell.bottomInset = newBottom
            cell.leadingInset = leadingInset
            cell.trailingInset = trailingInset
            cell.maxContentWidth = maxContentWidth
            cell.rowID = AnyHashable(row.id)
            cell.renderedRow = row
            cell.renderedWidth = contentWidth
            cell.renderedColorScheme = colorScheme
            if insetChanged { cell.needsLayout = true }

            let previous = currentKnownHeight(forRow: index)

            isUpdatingCell = true
            cell.hostingController.rootView = makeCellBody(for: row, width: contentWidth)
            isUpdatingCell = false

            guard contentWidth > 0 else {
                heightCache.removeValue(forKey: row.id)
                estimatedHeightCache.removeValue(forKey: row.id)
                return insetChanged
            }
            let measured = cell.measureContentHeight(forWidth: contentWidth)
            heightCache[row.id] = measured
            estimatedHeightCache.removeValue(forKey: row.id)
            return abs(measured - previous) > 0.5 || insetChanged
        }

        private func handleLayoutWillRun() {
            guard needsInitialBottomAlignment,
                  let scrollView, let tableView,
                  !rows.isEmpty,
                  scrollView.contentView.bounds.height > 0,
                  currentContentWidth > 0 else { return }

            // Pre-position the clip to the estimated bottom before AppKit materializes row 0.
            let total = contentTotalHeight
            let viewport = scrollView.contentView.bounds.height
            let targetY = max(0, total - viewport)
            let clip = scrollView.contentView
            let requested = NSRect(origin: NSPoint(x: clip.bounds.minX, y: targetY), size: clip.bounds.size)
            let constrained = clip.constrainBoundsRect(requested)
            if abs(constrained.origin.y - clip.bounds.minY) > 0.5 {
                withImmediateLayout {
                    clip.scroll(to: constrained.origin)
                    scrollView.reflectScrolledClipView(clip)
                }
            }
            _ = tableView
        }

        private func handleLayoutDidRun() {
            guard let scrollView, let tableView else { return }
            let viewportHeight = scrollView.contentView.bounds.height
            let contentWidth = currentContentWidth
            guard viewportHeight > 0, contentWidth > 0 else { return }

            let widthChanged = measuredWidth > 0 && abs(contentWidth - measuredWidth) > 0.5
            let heightChanged = measuredViewportHeight > 0 && abs(viewportHeight - measuredViewportHeight) > 0.5

            if widthChanged {
                measuredWidth = contentWidth
                measuredViewportHeight = viewportHeight
                handleWidthChange(to: contentWidth)
            } else {
                if measuredWidth == 0 {
                    measuredWidth = contentWidth
                    if !estimatedHeightCache.isEmpty && abs(estimatedWidth - contentWidth) > 0.5 {
                        estimatedHeightCache.removeAll(keepingCapacity: true)
                        estimatedWidth = contentWidth
                        let unmeasured = IndexSet(rows.indices.filter { heightCache[rows[$0].id] == nil })
                        if !unmeasured.isEmpty {
                            withImmediateLayout {
                                tableView.noteHeightOfRows(withIndexesChanged: unmeasured)
                            }
                        }
                    }
                }
                measuredViewportHeight = viewportHeight
                if heightChanged && !needsInitialBottomAlignment && !rows.isEmpty {
                    handleHeightChange()
                }
            }

            if needsInitialBottomAlignment {
                if !rows.isEmpty {
                    settleToLatest()
                    scheduleIdlePremeasure(initial: true)
                } else {
                    needsInitialBottomAlignment = false
                    syncTrackerGeometry()
                }
            } else if !suppressingMidMutationLayoutPass && hasPendingHeightRows {
                flushPendingHeights()
            }

            performPendingScrollToIDIfReady()
            if !suppressingMidMutationLayoutPass {
                self.onLayoutPass?()
            }
            _ = tableView
        }

        private func handleHeightChange() {
            if tracker.following && !tracker.isLiveScrolling {
                settleToLatest()
            } else {
                syncTrackerGeometry()
            }
        }

        private func handleWidthChange(to newWidth: CGFloat) {
            cancelIdlePremeasure()
            guard let tableView, !rows.isEmpty else {
                heightCache.removeAll(keepingCapacity: true)
                estimatedHeightCache.removeAll(keepingCapacity: true)
                estimatedWidth = newWidth
                return
            }
            let startTime: CFTimeInterval? = onLayoutMetric != nil ? metricClock() : nil
            let shouldFollow = tracker.following && !tracker.isLiveScrolling
            let anchor = shouldFollow ? nil : captureRealizationAnchor(excluding: IndexSet())
            heightCache.removeAll(keepingCapacity: true)
            estimatedHeightCache.removeAll(keepingCapacity: true)
            estimatedWidth = newWidth
            clearPendingHeightRows()
            let visible = tableView.rows(in: tableView.visibleRect)
            if visible.length > 0 && visible.location != NSNotFound {
                for row in visible.location..<(visible.location + visible.length) where row < rows.count {
                    if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? Cell {
                        _ = updateCell(cell, forRow: row, contentWidth: newWidth)
                    }
                }
            }
            withAtomicAnchorTransaction {
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(0..<rows.count))
                tableView.tile()
                if !shouldFollow, let anchor {
                    settleAnchor(anchor)
                }
            }
            if shouldFollow {
                settleToLatest()
            } else {
                syncTrackerGeometry()
            }
            self.onLayoutPass?()
            if let startTime {
                let elapsedMs = (metricClock() - startTime) * 1_000.0
                emitLayoutMetric(frameMs: elapsedMs)
            }
            scheduleIdlePremeasure(initial: true)
        }

        private func performPendingScrollToIDIfReady() {
            guard keyboardActive, let targetID = pendingScrollToID,
                  let scrollView,
                  scrollView.contentView.bounds.height > 0,
                  currentContentWidth > 0 else { return }
            guard let targetIndex = rowIndex(for: targetID) else { return }
            pendingScrollToID = nil
            lastHandledScrollToID = targetID
            needsInitialBottomAlignment = false
            tracker.hold()
            scrollToRowBottom(targetIndex)
            let callback = didScrollToID
            Task { @MainActor in
                callback(targetID)
            }
        }

        private func scrollToRowBottom(_ targetRow: Int) {
            guard let scrollView, let tableView, targetRow < rows.count else { return }
            let clip = scrollView.contentView
            withImmediateLayout {
                for _ in 0..<4 {
                    if hasPendingHeightRows {
                        tableView.noteHeightOfRows(withIndexesChanged: takePendingHeightRows())
                    }
                    let rowRect = tableView.rect(ofRow: targetRow)
                    let contentMaxY = rowRect.maxY - bottomInset(forRow: targetRow)
                    let viewportHeight = clip.bounds.height
                    let maxY = max(0, contentTotalHeight - viewportHeight)
                    let targetY = max(0, min(maxY, contentMaxY - viewportHeight))
                    let constrained = clip.constrainBoundsRect(
                        NSRect(origin: NSPoint(x: clip.bounds.minX, y: targetY), size: clip.bounds.size)
                    )
                    if abs(constrained.origin.y - clip.bounds.minY) > 0.5 {
                        clip.scroll(to: constrained.origin)
                        scrollView.reflectScrolledClipView(clip)
                    }
                    tableView.layoutSubtreeIfNeeded()
                    let settledRect = tableView.rect(ofRow: targetRow)
                    let settledContentMaxY = settledRect.maxY - bottomInset(forRow: targetRow)
                    let settledMaxY = max(0, contentTotalHeight - clip.bounds.height)
                    let settledTargetY = max(0, min(settledMaxY, settledContentMaxY - clip.bounds.height))
                    if !hasPendingHeightRows && abs(clip.bounds.minY - settledTargetY) <= 0.5 {
                        break
                    }
                }
            }
            syncTrackerGeometry()
        }

        private func settleToLatest() {
            guard let scrollView, tableView != nil, !rows.isEmpty else {
                needsInitialBottomAlignment = false
                syncTrackerGeometry()
                return
            }
            guard scrollView.contentView.bounds.height > 0, currentContentWidth > 0 else { return }

            withAtomicAnchorTransaction {
                settleToLatestInCurrentTransaction()
            }
            syncTrackerGeometry()
            emitInitialActiveRowsIfNeeded()
        }

        private func emitInitialActiveRowsIfNeeded() {
            guard needsInitialActiveRowsEmit, !rows.isEmpty,
                  let scrollView, scrollView.contentView.bounds.height > 0 else { return }
            needsInitialActiveRowsEmit = false
            emitActiveRowsSnapshot()
        }

        private func settleToLatestInCurrentTransaction() {
            guard let scrollView, let tableView, !rows.isEmpty else {
                needsInitialBottomAlignment = false
                return
            }
            let clip = scrollView.contentView
            guard clip.bounds.height > 0, currentContentWidth > 0 else { return }

            let wasInitial = needsInitialBottomAlignment
            for _ in 0..<6 {
                if hasPendingHeightRows {
                    tableView.noteHeightOfRows(withIndexesChanged: takePendingHeightRows())
                }
                let viewportHeight = clip.bounds.height
                let targetY = max(0, contentTotalHeight - viewportHeight)
                let constrained = clip.constrainBoundsRect(
                    NSRect(origin: NSPoint(x: clip.bounds.minX, y: targetY), size: clip.bounds.size)
                )
                if abs(constrained.origin.y - clip.bounds.minY) > 0.5 {
                    clip.scroll(to: constrained.origin)
                    scrollView.reflectScrolledClipView(clip)
                }
                tableView.layoutSubtreeIfNeeded()
                let settledTargetY = max(0, contentTotalHeight - clip.bounds.height)
                if !hasPendingHeightRows && abs(clip.bounds.minY - settledTargetY) <= 0.5 {
                    break
                }
            }

            // Adapt unmeasured row estimate once on initial settle when no custom estimator
            // is provided, so tall transcripts do not instantiate wasted offscreen rows.
            if wasInitial && estimatedHeight == nil && !heightCache.isEmpty {
                let average = heightCache.values.reduce(0, +) / CGFloat(heightCache.count)
                let nextDefault = min(
                    ChatTranscriptLayoutConstants.maxAdaptiveRowHeight,
                    max(ChatTranscriptLayoutConstants.estimatedRowHeight, floor(average))
                )
                if abs(nextDefault - defaultRowHeight) > 4 {
                    defaultRowHeight = nextDefault
                    let unmeasured = IndexSet(rows.indices.filter { heightCache[rows[$0].id] == nil })
                    if !unmeasured.isEmpty {
                        tableView.noteHeightOfRows(withIndexesChanged: unmeasured)
                        let targetY = max(0, contentTotalHeight - clip.bounds.height)
                        let constrained = clip.constrainBoundsRect(
                            NSRect(origin: NSPoint(x: clip.bounds.minX, y: targetY), size: clip.bounds.size)
                        )
                        if abs(constrained.origin.y - clip.bounds.minY) > 0.5 {
                            clip.scroll(to: constrained.origin)
                            scrollView.reflectScrolledClipView(clip)
                        }
                        tableView.layoutSubtreeIfNeeded()
                    }
                }
            }
            needsInitialBottomAlignment = false
        }

        private func applyHeightChanges(
            _ changedRows: IndexSet,
            preserveVisualAnchor: Bool,
            isFirstRealization: Bool = false
        ) {
            guard let tableView, !changedRows.isEmpty else { return }
            if tracker.following && !tracker.isLiveScrolling {
                withAtomicAnchorTransaction {
                    tableView.noteHeightOfRows(withIndexesChanged: changedRows)
                    tableView.tile()
                    settleToLatestInCurrentTransaction()
                }
                syncTrackerGeometry()
                emitInitialActiveRowsIfNeeded()
                self.onLayoutPass?()
                return
            }

            let anchor: (row: Int, viewportY: CGFloat)?
            if !preserveVisualAnchor {
                anchor = nil
            } else if isFirstRealization {
                anchor = captureRealizationAnchor(excluding: changedRows)
            } else if hasRowStrictlyAboveViewport(in: changedRows) {
                anchor = captureReadingAnchor()
            } else {
                anchor = nil
            }
            withAtomicAnchorTransaction {
                tableView.noteHeightOfRows(withIndexesChanged: changedRows)
                tableView.tile()
                if let anchor {
                    restoreAnchor(anchor)
                }
            }
            syncTrackerGeometry()
            self.onLayoutPass?()
        }

        private func scheduleAsyncHeightFlush() {
            guard !asyncFlushScheduled else { return }
            asyncFlushScheduled = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.asyncFlushScheduled = false
                self.flushPendingHeights()
            }
        }

        private func flushPendingHeights() {
            guard !isFlushingHeights, hasPendingHeightRows, !rows.isEmpty else { return }
            let startTime: CFTimeInterval? = onLayoutMetric != nil ? metricClock() : nil
            isFlushingHeights = true
            defer { isFlushingHeights = false }

            let realized = pendingRealizedHeightRows.filteredIndexSet { $0 < rows.count }
            let layoutChanged = pendingLayoutHeightRows
                .filteredIndexSet { $0 < rows.count }
                .subtracting(realized)
            clearPendingHeightRows()

            if !realized.isEmpty {
                applyHeightChanges(
                    realized,
                    preserveVisualAnchor: true,
                    isFirstRealization: true
                )
            }
            if !layoutChanged.isEmpty {
                applyHeightChanges(
                    layoutChanged,
                    preserveVisualAnchor: true,
                    isFirstRealization: false
                )
            }

            if let startTime {
                let elapsedMs = (metricClock() - startTime) * 1_000.0
                emitLayoutMetric(frameMs: elapsedMs)
            }
            if !tracker.isLiveScrolling && idlePremeasureTask == nil {
                scheduleIdlePremeasure(initial: true)
            }
        }

        private func hasRowStrictlyAboveViewport(in indices: IndexSet) -> Bool {
            guard let scrollView, let tableView else { return false }
            let topY = scrollView.contentView.bounds.minY
            for index in indices where index < rows.count {
                if tableView.rect(ofRow: index).maxY <= topY + 0.5 {
                    return true
                }
            }
            return false
        }

        /// Anchors to the top-most visible row's top edge so rows strictly above compensate cleanly
        /// without letting a tall visible row's own downward growth drag the reading position down.
        private func captureReadingAnchor() -> (row: Int, viewportY: CGFloat)? {
            guard let scrollView, let tableView, !rows.isEmpty else { return nil }
            let visibleRect = scrollView.contentView.bounds
            let visible = tableView.rows(in: visibleRect)
            guard visible.length > 0 else { return nil }
            let lower = max(0, min(rows.count - 1, visible.location))
            return (row: lower, viewportY: tableView.rect(ofRow: lower).minY - visibleRect.minY)
        }

        /// Anchors to a stable row at or below newly realized rows so upward scrolling expands
        /// unmeasured rows above the user's current reading edge.
        private func captureRealizationAnchor(excluding changed: IndexSet) -> (row: Int, viewportY: CGFloat)? {
            guard let scrollView, let tableView, !rows.isEmpty else { return nil }
            let visibleRect = scrollView.contentView.bounds
            let visible = tableView.rows(in: visibleRect)
            guard visible.length > 0 else { return nil }
            let lower = max(0, visible.location)
            let upper = min(rows.count - 1, visible.location + visible.length - 1)
            guard lower <= upper else { return nil }

            // Prefer the lowest visible content row whose top edge is on screen and whose own height is not changing.
            for row in stride(from: upper, through: lower, by: -1) where !changed.contains(row) {
                let rect = tableView.rect(ofRow: row)
                if rect.minY >= visibleRect.minY - 0.5 {
                    return (row: row, viewportY: rect.minY - visibleRect.minY)
                }
            }
            // Fall back to any visible unchanged row, including a tall message spanning above the viewport top.
            for row in stride(from: upper, through: lower, by: -1) where !changed.contains(row) {
                let rect = tableView.rect(ofRow: row)
                return (row: row, viewportY: rect.minY - visibleRect.minY)
            }
            // If every visible row is newly realized for the first time, anchor to the row immediately below.
            if upper + 1 < rows.count && !changed.contains(upper + 1) {
                let rect = tableView.rect(ofRow: upper + 1)
                return (row: upper + 1, viewportY: rect.minY - visibleRect.minY)
            }
            let fallback = lower
            return (row: fallback, viewportY: tableView.rect(ofRow: fallback).minY - visibleRect.minY)
        }

        private func captureHeadPrependAnchor(
            for plan: ChatHeadPrependPlan,
            in oldRows: [Row]
        ) -> (row: Int, viewportY: CGFloat)? {
            guard let scrollView, let tableView, !oldRows.isEmpty else { return nil }
            let visibleRect = scrollView.contentView.bounds
            let visible = tableView.rows(in: visibleRect)
            guard visible.length > 0, visible.location != NSNotFound else { return nil }
            let lower = max(0, visible.location)
            let upper = min(oldRows.count - 1, visible.location + visible.length - 1)
            guard lower <= upper else { return nil }

            switch plan {
            case .pureHead(let insertedCount):
                if lower == 0 {
                    if upper >= 1 {
                        // Row 1 has topInset == 0 both before and after prepend, preserving exact pixel alignment
                        // for both old row 0's content and row 1.
                        return (
                            row: 1 + insertedCount,
                            viewportY: tableView.rect(ofRow: 1).minY - visibleRect.minY
                        )
                    }
                    // Compensate for row 0 losing its leading contentInset once rows prepend above it.
                    return (
                        row: insertedCount,
                        viewportY: tableView.rect(ofRow: 0).minY + topInset(forRow: 0) - visibleRect.minY
                    )
                }
                return (
                    row: lower + insertedCount,
                    viewportY: tableView.rect(ofRow: lower).minY - visibleRect.minY
                )
            case .afterPreservedLeading(let insertedCount):
                // Row 0 stays pinned (e.g. "Load older" button); anchor to the first visible message after it.
                if lower == 0 && upper > 0 {
                    return (
                        row: 1 + insertedCount,
                        viewportY: tableView.rect(ofRow: 1).minY - visibleRect.minY
                    )
                }
                let newRow = lower == 0 ? 0 : lower + insertedCount
                return (
                    row: newRow,
                    viewportY: tableView.rect(ofRow: lower).minY - visibleRect.minY
                )
            case .replacingRemovedLeading(let insertedCount):
                // Row 0 was removed; anchor to the first surviving visible row (>= 1).
                if lower == 0 {
                    guard upper >= 1 else { return nil }
                    return (
                        row: insertedCount,
                        viewportY: tableView.rect(ofRow: 1).minY - visibleRect.minY
                    )
                }
                return (
                    row: lower - 1 + insertedCount,
                    viewportY: tableView.rect(ofRow: lower).minY - visibleRect.minY
                )
            }
        }

        private func captureAnchorByIDIfNeeded(
            in oldRows: [Row],
            surviving survivingIDs: Set<Row.ID>,
            preferNonLeading: Bool
        ) -> (id: Row.ID, viewportY: CGFloat)? {
            guard let scrollView, let tableView, !oldRows.isEmpty else { return nil }
            let visibleRect = scrollView.contentView.bounds
            let visible = tableView.rows(in: visibleRect)
            guard visible.length > 0 else { return nil }
            let lower = max(0, visible.location)
            let upper = min(oldRows.count - 1, visible.location + visible.length - 1)
            guard lower <= upper else { return nil }
            // The load button stays at index zero while older messages prepend after it.
            if preferNonLeading && lower == 0 && upper > 0 {
                for row in 1...upper where survivingIDs.contains(oldRows[row].id) {
                    return (id: oldRows[row].id, viewportY: tableView.rect(ofRow: row).minY - visibleRect.minY)
                }
            }
            for row in lower...upper where survivingIDs.contains(oldRows[row].id) {
                return (id: oldRows[row].id, viewportY: tableView.rect(ofRow: row).minY - visibleRect.minY)
            }
            return nil
        }

        private func captureContentAnchorByID(
            in oldRows: [Row],
            surviving survivingIDs: Set<Row.ID>,
            preferNonLeading: Bool,
            leadingTopInset: CGFloat
        ) -> (id: Row.ID, contentViewportY: CGFloat)? {
            guard let scrollView, let tableView, !oldRows.isEmpty else { return nil }
            let visibleRect = scrollView.contentView.bounds
            let visible = tableView.rows(in: visibleRect)
            guard visible.length > 0 else { return nil }
            let lower = max(0, visible.location)
            let upper = min(oldRows.count - 1, visible.location + visible.length - 1)
            guard lower <= upper else { return nil }
            if preferNonLeading && lower == 0 && upper > 0 {
                for row in 1...upper where survivingIDs.contains(oldRows[row].id) {
                    let rowTopInset = row == 0 ? leadingTopInset : 0
                    return (id: oldRows[row].id, contentViewportY: tableView.rect(ofRow: row).minY + rowTopInset - visibleRect.minY)
                }
            }
            for row in lower...upper where survivingIDs.contains(oldRows[row].id) {
                let rowTopInset = row == 0 ? leadingTopInset : 0
                return (id: oldRows[row].id, contentViewportY: tableView.rect(ofRow: row).minY + rowTopInset - visibleRect.minY)
            }
            return nil
        }

        private func restoreAnchor(_ anchor: (row: Int, viewportY: CGFloat)) {
            guard let scrollView, let tableView, anchor.row < rows.count else { return }
            let clip = scrollView.contentView
            let newMinY = tableView.rect(ofRow: anchor.row).minY
            let targetY = newMinY - anchor.viewportY
            let constrained = clip.constrainBoundsRect(
                NSRect(origin: NSPoint(x: clip.bounds.minX, y: targetY), size: clip.bounds.size)
            )
            if abs(constrained.origin.y - clip.bounds.minY) > 0.01 {
                clip.scroll(to: constrained.origin)
                scrollView.reflectScrolledClipView(clip)
            }
        }

        private func settleAnchor(_ anchor: (row: Int, viewportY: CGFloat)) {
            guard let scrollView, let tableView, anchor.row < rows.count else { return }
            let clip = scrollView.contentView
            for _ in 0..<6 {
                if hasPendingHeightRows {
                    tableView.noteHeightOfRows(withIndexesChanged: takePendingHeightRows())
                    tableView.tile()
                }
                restoreAnchor(anchor)
                tableView.layoutSubtreeIfNeeded()
                let settledY = tableView.rect(ofRow: anchor.row).minY - clip.bounds.minY
                if !hasPendingHeightRows && abs(settledY - anchor.viewportY) <= 0.01 {
                    break
                }
            }
        }

        private func withAtomicAnchorTransaction(_ body: () -> Void) {
            withImmediateLayout {
                let previousSuppress = suppressingMidMutationLayoutPass
                suppressingMidMutationLayoutPass = true
                let clip = scrollView?.contentView
                let initialOrigin = clip?.bounds.origin
                let previousPostsBounds = clip?.postsBoundsChangedNotifications ?? false
                clip?.postsBoundsChangedNotifications = false

                body()

                clip?.postsBoundsChangedNotifications = previousPostsBounds
                suppressingMidMutationLayoutPass = previousSuppress
                if let clip, let initialOrigin, previousPostsBounds,
                   abs(clip.bounds.origin.y - initialOrigin.y) > 0.01
                    || abs(clip.bounds.origin.x - initialOrigin.x) > 0.01 {
                    NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clip)
                }
            }
        }

        private func withImmediateLayout(_ body: () -> Void) {
            let previous = adjustingClip
            adjustingClip = true
            defer { adjustingClip = previous }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                body()
            }
        }

        // MARK: - NSTableViewDataSource & NSTableViewDelegate

        func numberOfRows(in tableView: NSTableView) -> Int {
            rows.isEmpty ? 0 : rows.count + 1
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            false
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            if row >= rows.count { return footerHeight }
            let contentHeight = currentKnownHeight(forRow: row)
            return topInset(forRow: row) + contentHeight + bottomInset(forRow: row)
        }

        private func installLayoutObserver(on cell: Cell, rowID: Row.ID) {
            cell.hostingController.onViewDidLayout = { [weak self, weak cell] in
                guard let self, let cell,
                      !self.isUpdatingCell,
                      !self.isFlushingHeights,
                      !cell.isLayingOutHostedView else { return }
                guard cell.rowID == AnyHashable(rowID),
                      let currentIndex = self.rowIndex(for: rowID) else { return }
                let width = self.currentContentWidth
                guard width > 0 else { return }
                let nextHeight = cell.measureContentHeight(forWidth: width)
                let cached = self.currentKnownHeight(forRow: currentIndex)
                guard abs(nextHeight - cached) > 0.5 else { return }
                self.heightCache[rowID] = nextHeight
                self.estimatedHeightCache.removeValue(forKey: rowID)
                self.pendingLayoutHeightRows.insert(currentIndex)
                self.scheduleAsyncHeightFlush()
            }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            if row >= rows.count {
                if let reused = tableView.makeView(withIdentifier: ChatTranscriptLayoutConstants.footerCellID, owner: self) as? ChatTranscriptFooterView {
                    return reused
                }
                let footer = ChatTranscriptFooterView()
                footer.identifier = ChatTranscriptLayoutConstants.footerCellID
                footer.setAccessibilityElement(false)
                return footer
            }

            let contentWidth = currentContentWidth
            let item = rows[row]
            let expectedTop = topInset(forRow: row)
            let expectedBottom = bottomInset(forRow: row)

            let cell: Cell
            if let reused = tableView.makeView(withIdentifier: ChatTranscriptLayoutConstants.rowCellID, owner: self) as? Cell {
                cell = reused
                let insetChanged = cell.topInset != expectedTop
                    || cell.bottomInset != expectedBottom
                    || cell.leadingInset != leadingInset
                    || cell.trailingInset != trailingInset
                    || cell.maxContentWidth != maxContentWidth
                cell.topInset = expectedTop
                cell.bottomInset = expectedBottom
                cell.leadingInset = leadingInset
                cell.trailingInset = trailingInset
                cell.maxContentWidth = maxContentWidth
                if insetChanged { cell.needsLayout = true }

                let needsBodyUpdate = cell.renderedRow != item
                    || abs(cell.renderedWidth - contentWidth) > 0.5
                    || cell.renderedColorScheme != colorScheme
                cell.rowID = AnyHashable(item.id)
                cell.renderedRow = item
                cell.renderedWidth = contentWidth
                cell.renderedColorScheme = colorScheme
                if needsBodyUpdate {
                    isUpdatingCell = true
                    cell.hostingController.rootView = makeCellBody(for: item, width: contentWidth)
                    isUpdatingCell = false
                }
            } else {
                isUpdatingCell = true
                cell = Cell(rootView: makeCellBody(for: item, width: contentWidth))
                isUpdatingCell = false
                cell.identifier = ChatTranscriptLayoutConstants.rowCellID
                cell.topInset = expectedTop
                cell.bottomInset = expectedBottom
                cell.leadingInset = leadingInset
                cell.trailingInset = trailingInset
                cell.maxContentWidth = maxContentWidth
                cell.rowID = AnyHashable(item.id)
                cell.renderedRow = item
                cell.renderedWidth = contentWidth
                cell.renderedColorScheme = colorScheme
            }

            if contentWidth > 0 && heightCache[item.id] == nil {
                let previous = unmeasuredHeight(forRow: row)
                let measured = cell.measureContentHeight(forWidth: contentWidth)
                heightCache[item.id] = measured
                estimatedHeightCache.removeValue(forKey: item.id)
                if abs(measured - previous) > 0.5 {
                    pendingRealizedHeightRows.insert(row)
                    scheduleAsyncHeightFlush()
                }
            }

            installLayoutObserver(on: cell, rowID: item.id)
            return cell
        }

        // MARK: - Bounded Idle Premeasurement & Prewarm

        private var canRunIdlePremeasure: Bool {
            guard !tracker.isLiveScrolling,
                  !adjustingClip,
                  !isUpdatingCell,
                  !isFlushingHeights,
                  !needsInitialBottomAlignment,
                  !hasPendingHeightRows,
                  keyboardActive,
                  !rows.isEmpty,
                  let scrollView,
                  let window = scrollView.window,
                  window.isVisible,
                  currentContentWidth > 0 else {
                return false
            }
            return true
        }

        private func scheduleIdlePremeasure(initial: Bool) {
            cancelIdlePremeasure()
            guard !tracker.isLiveScrolling,
                  !needsInitialBottomAlignment,
                  keyboardActive,
                  !rows.isEmpty,
                  let scrollView,
                  scrollView.window?.isVisible == true,
                  currentContentWidth > 0 else {
                return
            }
            let delayMs = initial
                ? ChatTranscriptLayoutConstants.idlePremeasureInitialDelayMs
                : ChatTranscriptLayoutConstants.idlePremeasureBatchDelayMs
            idlePremeasureTask = Task(priority: .utility) { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self else { return }
                self.runIdlePremeasureStep()
            }
        }

        private func measureOffscreenHeight(for row: Row, contentWidth: CGFloat) -> CGFloat {
            let body = makeCellBody(for: row, width: contentWidth)
            let cell: Cell
            if let existing = premeasureCell {
                cell = existing
                isUpdatingCell = true
                cell.hostingController.rootView = body
                isUpdatingCell = false
            } else {
                isUpdatingCell = true
                cell = Cell(rootView: body)
                isUpdatingCell = false
                premeasureCell = cell
            }
            cell.rowID = AnyHashable(row.id)
            cell.renderedRow = row
            cell.renderedWidth = contentWidth
            cell.renderedColorScheme = colorScheme
            return cell.measureContentHeight(forWidth: contentWidth)
        }

        private func runIdlePremeasureStep() {
            idlePremeasureTask = nil
            guard canRunIdlePremeasure, let scrollView, let tableView else { return }

            let contentWidth = currentContentWidth
            guard contentWidth > 0 else { return }

            let visibleRange = tableView.rows(in: scrollView.documentVisibleRect)
            guard visibleRange.length > 0, visibleRange.location != NSNotFound else { return }
            let clampedLower = max(0, min(rows.count, visibleRange.location))
            let clampedUpper = max(clampedLower, min(rows.count, visibleRange.location + visibleRange.length))
            let visibleRows = clampedLower..<clampedUpper

            let candidates = IdlePremeasurePlanner.selectRows(
                visibleRows: visibleRows,
                totalRows: rows.count,
                isCached: { self.heightCache[self.rows[$0].id] != nil },
                budget: ChatTranscriptLayoutConstants.idlePremeasureMaxRowsPerBatch,
                maxAboveDistance: ChatTranscriptLayoutConstants.idlePremeasureMaxAboveDistance,
                maxBelowDistance: ChatTranscriptLayoutConstants.idlePremeasureMaxBelowDistance
            )
            guard !candidates.isEmpty else { return }

            let metricStartTime: CFTimeInterval? = onLayoutMetric != nil ? metricClock() : nil
            let startNs = DispatchTime.now().uptimeNanoseconds
            var changedHeights = IndexSet()
            var measuredAny = false

            for rowIndex in candidates {
                if measuredAny {
                    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
                    if elapsedMs >= ChatTranscriptLayoutConstants.idlePremeasureBudgetMs {
                        break
                    }
                }
                guard rowIndex < rows.count else { continue }
                let row = rows[rowIndex]
                guard heightCache[row.id] == nil else { continue }

                if let onPrewarm, prewarmedIDs.insert(row.id).inserted {
                    onPrewarm(row)
                }

                let previous = unmeasuredHeight(forRow: rowIndex)
                let measured = measureOffscreenHeight(for: row, contentWidth: contentWidth)
                heightCache[row.id] = measured
                estimatedHeightCache.removeValue(forKey: row.id)
                measuredAny = true

                if abs(measured - previous) > 0.5 {
                    changedHeights.insert(rowIndex)
                }
            }

            // Look ahead slightly to kick off background prewarming for the next idle batch.
            if let onPrewarm {
                let lookahead = IdlePremeasurePlanner.selectRows(
                    visibleRows: visibleRows,
                    totalRows: rows.count,
                    isCached: { self.heightCache[self.rows[$0].id] != nil },
                    budget: ChatTranscriptLayoutConstants.idlePremeasureLookaheadPrewarmCount,
                    maxAboveDistance: ChatTranscriptLayoutConstants.idlePremeasureMaxAboveDistance,
                    maxBelowDistance: ChatTranscriptLayoutConstants.idlePremeasureMaxBelowDistance
                )
                for rowIndex in lookahead where rowIndex < rows.count {
                    let row = rows[rowIndex]
                    if prewarmedIDs.insert(row.id).inserted {
                        onPrewarm(row)
                    }
                }
            }

            if !changedHeights.isEmpty {
                applyHeightChanges(changedHeights, preserveVisualAnchor: true, isFirstRealization: false)
            }

            if let metricStartTime {
                let elapsedMs = (metricClock() - metricStartTime) * 1_000.0
                emitLayoutMetric(frameMs: elapsedMs)
            }

            let remaining = IdlePremeasurePlanner.selectRows(
                visibleRows: visibleRows,
                totalRows: rows.count,
                isCached: { self.heightCache[self.rows[$0].id] != nil },
                budget: 1,
                maxAboveDistance: ChatTranscriptLayoutConstants.idlePremeasureMaxAboveDistance,
                maxBelowDistance: ChatTranscriptLayoutConstants.idlePremeasureMaxBelowDistance
            )
            if !remaining.isEmpty && canRunIdlePremeasure {
                scheduleIdlePremeasure(initial: false)
            }
        }

        // MARK: - Scroll Notifications

        @objc private func willStartLiveScroll(_ notification: Notification) {
            guard let scrollView else { return }
            cancelIdlePremeasure()
            requestedOlder = false
            onUserScrollStart?()
            tracker.beginLiveScroll(
                offset: scrollView.contentView.bounds.minY,
                contentHeight: contentTotalHeight,
                viewportHeight: scrollView.contentView.bounds.height
            )
            refreshJumpControl()
        }

        @objc private func didLiveScroll(_ notification: Notification) {
            guard let scrollView else { return }
            cancelIdlePremeasure()
            onUserScrollStart?()
            let offset = scrollView.contentView.bounds.minY
            if let loadOlder, !requestedOlder, offset < tracker.lastOffset, offset <= 120 {
                requestedOlder = true
                tracker.hold()
                loadOlder()
            }
            tracker.didLiveScroll(
                offset: scrollView.contentView.bounds.minY,
                contentHeight: contentTotalHeight,
                viewportHeight: scrollView.contentView.bounds.height
            )
            refreshJumpControl()
            emitActiveRowsSnapshot()
        }

        @objc private func didEndLiveScroll(_ notification: Notification) {
            guard let scrollView else { return }
            if hasPendingHeightRows {
                flushPendingHeights()
            }
            let needsCatchUp = tracker.endLiveScroll(
                offset: scrollView.contentView.bounds.minY,
                contentHeight: contentTotalHeight,
                viewportHeight: scrollView.contentView.bounds.height
            )
            if needsCatchUp {
                settleToLatest()
            } else {
                refreshJumpControl()
            }
            emitActiveRowsSnapshot()
            scheduleIdlePremeasure(initial: true)
        }

        @objc private func boundsDidChange(_ notification: Notification) {
            guard !adjustingClip, !tracker.isLiveScrolling, let scrollView else { return }
            tracker.didNonLiveBoundsChange(
                offset: scrollView.contentView.bounds.minY,
                contentHeight: contentTotalHeight,
                viewportHeight: scrollView.contentView.bounds.height
            )
            refreshJumpControl()
            scheduleIdlePremeasure(initial: true)
        }
    }
}
