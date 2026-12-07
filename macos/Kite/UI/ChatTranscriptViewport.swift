import AppKit
import Observation
import SwiftUI

struct ChatTranscriptScope: Hashable {
    let host: String?
    let conversation: String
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
        if following && !shrunk && offset < maxY - 2 && offset < lastOffset - 0.5 {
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
    var rowSpacing: CGFloat = 12
    var scrollToID: Row.ID? = nil
    var didScrollToID: (Row.ID) -> Void = { _ in }
    @ViewBuilder let rowContent: (_ row: Row, _ hold: @escaping () -> Void) -> RowContent

    @State private var controls = ChatTranscriptControls()

    var body: some View {
        ChatTranscriptTableRepresentable(
            scope: scope,
            rows: rows,
            contentInset: contentInset,
            rowSpacing: rowSpacing,
            scrollToID: scrollToID,
            didScrollToID: didScrollToID,
            controls: controls,
            rowContent: rowContent
        )
        .overlay(alignment: .bottomTrailing) {
            ChatLatestButton(controls: controls)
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

    var body: some View {
        if controls.showJump {
            Button {
                controls.jumpAction?()
            } label: {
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

private struct ChatTranscriptCellBody<Content: View>: View {
    let rowID: AnyHashable
    let width: CGFloat
    let colorScheme: ColorScheme
    let openURL: OpenURLAction
    let content: Content

    var body: some View {
        content
            .frame(width: width > 0 ? width : nil, alignment: .topLeading)
            .frame(maxWidth: width > 0 ? nil : .infinity, alignment: .topLeading)
            .id(rowID)
            .tint(Color(red: 0.25, green: 0.78, blue: 0.77))
            .environment(\.colorScheme, colorScheme)
            .environment(\.openURL, openURL)
    }
}

private final class TranscriptTableView: NSTableView {
    override var acceptsFirstResponder: Bool { false }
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

private final class TranscriptCellView<Content: View>: NSTableCellView {
    let hostingController: TranscriptHostingController<Content>
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    var horizontalInset: CGFloat = 16
    var rowID: AnyHashable?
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
        let target = NSRect(
            x: horizontalInset,
            y: topInset,
            width: max(1, bounds.width - 2 * horizontalInset),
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
    static let footerCellID = NSUserInterfaceItemIdentifier("ChatTranscriptFooterCell")
    static let estimatedRowHeight: CGFloat = 28
    static let maxWarmCells = 24
    static let maxSpareCells = 16
    static let maxAdaptiveRowHeight: CGFloat = 240
}

private struct ChatTranscriptTableRepresentable<Row: Identifiable & Equatable, RowContent: View>: NSViewRepresentable {
    let scope: ChatTranscriptScope
    let rows: [Row]
    let contentInset: CGFloat
    let rowSpacing: CGFloat
    let scrollToID: Row.ID?
    let didScrollToID: (Row.ID) -> Void
    let controls: ChatTranscriptControls
    let rowContent: (_ row: Row, _ hold: @escaping () -> Void) -> RowContent

    func makeCoordinator() -> Coordinator {
        Coordinator(controls: controls, rowContent: rowContent, didScrollToID: didScrollToID)
    }

    func makeNSView(context: Context) -> TranscriptScrollView {
        let scrollView = TranscriptScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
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

        coordinator.attach(scrollView: scrollView, tableView: tableView)
        coordinator.apply(
            scope: scope,
            rows: rows,
            contentInset: contentInset,
            rowSpacing: rowSpacing,
            scrollToID: scrollToID,
            didScrollToID: didScrollToID,
            rowContent: rowContent,
            colorScheme: context.environment.colorScheme,
            openURL: context.environment.openURL
        )
        return scrollView
    }

    func updateNSView(_ scrollView: TranscriptScrollView, context: Context) {
        context.coordinator.apply(
            scope: scope,
            rows: rows,
            contentInset: contentInset,
            rowSpacing: rowSpacing,
            scrollToID: scrollToID,
            didScrollToID: didScrollToID,
            rowContent: rowContent,
            colorScheme: context.environment.colorScheme,
            openURL: context.environment.openURL
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private typealias Cell = TranscriptCellView<ChatTranscriptCellBody<RowContent>>

        private let controls: ChatTranscriptControls
        private var rowContent: (_ row: Row, _ hold: @escaping () -> Void) -> RowContent
        private var didScrollToID: (Row.ID) -> Void
        private var colorScheme: ColorScheme = .dark
        private var openURL: OpenURLAction = OpenURLAction { _ in .systemAction }

        private weak var scrollView: TranscriptScrollView?
        private weak var tableView: TranscriptTableView?

        private let tracker = ChatTailTracker()
        private var scope: ChatTranscriptScope?
        private var rows: [Row] = []
        private var contentInset: CGFloat = 16
        private var rowSpacing: CGFloat = 12
        private var heightCache: [Row.ID: CGFloat] = [:]
        private var defaultRowHeight: CGFloat = ChatTranscriptLayoutConstants.estimatedRowHeight
        private var measuredWidth: CGFloat = 0
        private var pendingHeightRows = IndexSet()
        private var pendingHeightFromDataDiff = false
        private var asyncFlushScheduled = false

        private var warmCells: [Row.ID: (cell: Cell, row: Row)] = [:]
        private var warmOrder: [Row.ID] = []
        private var spareCells: [Cell] = []

        private var adjustingClip = false
        private var isUpdatingCell = false
        private var isFlushingHeights = false
        private var isResettingTable = false
        private var needsInitialBottomAlignment = true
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
            NotificationCenter.default.removeObserver(self)
        }

        private var footerHeight: CGFloat { 28 + contentInset }

        private var currentContentWidth: CGFloat {
            guard let scrollView else { return 0 }
            let width = scrollView.contentSize.width > 0 ? scrollView.contentSize.width : (tableView?.bounds.width ?? 0)
            return max(0, width - 2 * contentInset)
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
            rowSpacing: CGFloat,
            scrollToID: Row.ID?,
            didScrollToID: @escaping (Row.ID) -> Void,
            rowContent: @escaping (_ row: Row, _ hold: @escaping () -> Void) -> RowContent,
            colorScheme: ColorScheme,
            openURL: OpenURLAction
        ) {
            let appearanceChanged = self.colorScheme != colorScheme
            self.rowContent = rowContent
            self.didScrollToID = didScrollToID
            self.colorScheme = colorScheme
            self.openURL = openURL

            let scopeChanged = self.scope != scope
            let metricsChanged = self.contentInset != contentInset || self.rowSpacing != rowSpacing
            self.contentInset = contentInset
            self.rowSpacing = rowSpacing

            if scopeChanged || metricsChanged {
                self.scope = scope
                tracker.reset(scope: scope)
                heightCache.removeAll(keepingCapacity: true)
                defaultRowHeight = ChatTranscriptLayoutConstants.estimatedRowHeight
                drainWarmCellsToSpares()
                pendingHeightRows.removeAll()
                pendingHeightFromDataDiff = false
                lastHandledScrollToID = nil
                pendingScrollToID = nil
                self.rows = rows
                needsInitialBottomAlignment = true
                reloadTableAndSettle()
            } else if self.rows != rows || appearanceChanged {
                applyRowUpdate(from: self.rows, to: rows, forceRefreshVisible: appearanceChanged)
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

        private func hold() {
            tracker.hold()
            refreshJumpControl()
        }

        private func jumpToLatest() {
            tracker.jump()
            settleToLatest()
            refreshJumpControl()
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

        private func storeSpareCell(_ cell: Cell) {
            cell.hostingController.onViewDidLayout = nil
            if spareCells.count < ChatTranscriptLayoutConstants.maxSpareCells {
                spareCells.append(cell)
            }
        }

        private func drainWarmCellsToSpares() {
            guard !warmCells.isEmpty else { return }
            for id in warmOrder {
                if let entry = warmCells.removeValue(forKey: id) {
                    storeSpareCell(entry.cell)
                }
            }
            for entry in warmCells.values {
                storeSpareCell(entry.cell)
            }
            warmCells.removeAll(keepingCapacity: true)
            warmOrder.removeAll(keepingCapacity: true)
        }

        private func evictWarmCell(for id: Row.ID) {
            if let entry = warmCells.removeValue(forKey: id) {
                warmOrder.removeAll { $0 == id }
                storeSpareCell(entry.cell)
            }
        }

        private func reloadTableAndSettle() {
            guard let scrollView, let tableView else { return }
            drainWarmCellsToSpares()
            withImmediateLayout {
                isResettingTable = true
                defer { isResettingTable = false }
                tableView.reloadData()
            }
            if scrollView.contentView.bounds.height > 0 && currentContentWidth > 0 {
                measuredWidth = currentContentWidth
                if !rows.isEmpty {
                    settleToLatest()
                } else {
                    needsInitialBottomAlignment = false
                    syncTrackerGeometry()
                }
            } else {
                syncTrackerGeometry()
            }
        }

        private func applyRowUpdate(from oldRows: [Row], to newRows: [Row], forceRefreshVisible: Bool) {
            guard let scrollView, let tableView else {
                rows = newRows
                return
            }

            if forceRefreshVisible {
                drainWarmCellsToSpares()
            }

            if oldRows.isEmpty || newRows.isEmpty {
                rows = newRows
                heightCache.removeAll(keepingCapacity: true)
                defaultRowHeight = ChatTranscriptLayoutConstants.estimatedRowHeight
                drainWarmCellsToSpares()
                pendingHeightRows.removeAll()
                pendingHeightFromDataDiff = false
                withImmediateLayout {
                    isResettingTable = true
                    defer { isResettingTable = false }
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
                        evictWarmCell(for: id)
                        heightCache.removeValue(forKey: id)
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
                            evictWarmCell(for: id)
                            heightCache.removeValue(forKey: id)
                        }
                        if isFormerLast { changedHeights.insert(index) }
                    }
                }

                let inserted = IndexSet(oldCount..<newRows.count)
                let anchor = captureAnchorIfNeeded(excluding: changedHeights)
                withImmediateLayout {
                    tableView.beginUpdates()
                    tableView.insertRows(at: inserted, withAnimation: [])
                    tableView.endUpdates()
                    if !changedHeights.isEmpty {
                        tableView.noteHeightOfRows(withIndexesChanged: changedHeights)
                    }
                }

                if tracker.following && !tracker.isLiveScrolling {
                    settleToLatest()
                } else {
                    if let anchor, hasRowAboveViewport(in: changedHeights) {
                        restoreAnchor(anchor)
                    }
                    syncTrackerGeometry()
                }
                return
            }

            // General structural diff preserving live cells and their SwiftUI @State.
            let anchor = captureAnchorByIDIfNeeded(in: oldRows)
            let diff = newRows.map(\.id).difference(from: oldRows.map(\.id))
            var removals = IndexSet()
            var insertions = IndexSet()
            for change in diff {
                switch change {
                case .remove(let offset, _, _): removals.insert(offset)
                case .insert(let offset, _, _): insertions.insert(offset)
                }
            }
            let oldByID = Dictionary(uniqueKeysWithValues: oldRows.map { ($0.id, $0) })
            rows = newRows

            // Prune heights and warm cells for removed rows.
            let survivingIDs = Set(newRows.map(\.id))
            heightCache = heightCache.filter { survivingIDs.contains($0.key) }
            for id in Array(warmCells.keys) where !survivingIDs.contains(id) {
                evictWarmCell(for: id)
            }
            pendingHeightRows.removeAll()

            withImmediateLayout {
                tableView.beginUpdates()
                if !removals.isEmpty { tableView.removeRows(at: removals, withAnimation: []) }
                if !insertions.isEmpty { tableView.insertRows(at: insertions, withAnimation: []) }
                tableView.endUpdates()
            }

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
                    evictWarmCell(for: row.id)
                    heightCache.removeValue(forKey: row.id)
                } else if index == 0 || index == newRows.count - 1 {
                    changedHeights.insert(index)
                }
            }

            if !changedHeights.isEmpty {
                withImmediateLayout {
                    tableView.noteHeightOfRows(withIndexesChanged: changedHeights)
                }
            }

            if tracker.following && !tracker.isLiveScrolling {
                settleToLatest()
            } else {
                if let anchor, let newIndex = rowIndex(for: anchor.id) {
                    restoreAnchor((row: newIndex, viewportY: anchor.viewportY))
                }
                syncTrackerGeometry()
            }
        }

        private func updateCell(
            _ cell: Cell,
            forRow index: Int,
            contentWidth: CGFloat
        ) -> Bool {
            let row = rows[index]
            let newTop = topInset(forRow: index)
            let newBottom = bottomInset(forRow: index)
            let insetChanged = cell.topInset != newTop || cell.bottomInset != newBottom || cell.horizontalInset != contentInset
            cell.topInset = newTop
            cell.bottomInset = newBottom
            cell.horizontalInset = contentInset
            cell.rowID = AnyHashable(row.id)
            cell.renderedWidth = contentWidth
            cell.renderedColorScheme = colorScheme
            if insetChanged { cell.needsLayout = true }

            isUpdatingCell = true
            cell.hostingController.rootView = makeCellBody(for: row, width: contentWidth)
            isUpdatingCell = false

            guard contentWidth > 0 else { return insetChanged }
            let measured = cell.measureContentHeight(forWidth: contentWidth)
            let previous = heightCache[row.id] ?? defaultRowHeight
            heightCache[row.id] = measured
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

            if measuredWidth > 0 && abs(contentWidth - measuredWidth) > 0.5 {
                measuredWidth = contentWidth
                handleWidthChange(to: contentWidth)
            } else if measuredWidth == 0 {
                measuredWidth = contentWidth
            }

            if needsInitialBottomAlignment {
                if !rows.isEmpty {
                    settleToLatest()
                } else {
                    needsInitialBottomAlignment = false
                    syncTrackerGeometry()
                }
            } else if !pendingHeightRows.isEmpty {
                flushPendingHeights()
            }

            performPendingScrollToIDIfReady()
            _ = tableView
        }

        private func handleWidthChange(to newWidth: CGFloat) {
            drainWarmCellsToSpares()
            guard let tableView, !rows.isEmpty else {
                heightCache.removeAll(keepingCapacity: true)
                return
            }
            let anchor = captureAnchorIfNeeded(excluding: IndexSet())
            heightCache.removeAll(keepingCapacity: true)
            pendingHeightRows.removeAll()
            let visible = tableView.rows(in: tableView.visibleRect)
            if visible.length > 0 {
                for row in visible.location..<(visible.location + visible.length) where row < rows.count {
                    if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? Cell {
                        _ = updateCell(cell, forRow: row, contentWidth: newWidth)
                    }
                }
            }
            withImmediateLayout {
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(0..<rows.count))
            }
            if tracker.following && !tracker.isLiveScrolling {
                settleToLatest()
            } else if let anchor {
                restoreAnchor(anchor)
                syncTrackerGeometry()
            } else {
                syncTrackerGeometry()
            }
        }

        private func performPendingScrollToIDIfReady() {
            guard let targetID = pendingScrollToID,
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
                    if !pendingHeightRows.isEmpty {
                        let batch = pendingHeightRows
                        pendingHeightRows.removeAll()
                        pendingHeightFromDataDiff = false
                        tableView.noteHeightOfRows(withIndexesChanged: batch)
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
                    if pendingHeightRows.isEmpty && abs(clip.bounds.minY - settledTargetY) <= 0.5 {
                        break
                    }
                }
            }
            syncTrackerGeometry()
        }

        private func settleToLatest() {
            guard let scrollView, let tableView, !rows.isEmpty else {
                needsInitialBottomAlignment = false
                syncTrackerGeometry()
                return
            }
            let clip = scrollView.contentView
            guard clip.bounds.height > 0, currentContentWidth > 0 else { return }

            let wasInitial = needsInitialBottomAlignment
            withImmediateLayout {
                for _ in 0..<6 {
                    if !pendingHeightRows.isEmpty {
                        let batch = pendingHeightRows
                        pendingHeightRows.removeAll()
                        pendingHeightFromDataDiff = false
                        tableView.noteHeightOfRows(withIndexesChanged: batch)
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
                    if pendingHeightRows.isEmpty && abs(clip.bounds.minY - settledTargetY) <= 0.5 {
                        break
                    }
                }

                // Adapt unmeasured row estimate once on initial settle so tall transcripts
                // do not instantiate multiple wasted offscreen rows per scroll frame.
                if wasInitial && !heightCache.isEmpty {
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
            }
            needsInitialBottomAlignment = false
            syncTrackerGeometry()
        }

        private func applyHeightChanges(
            _ changedRows: IndexSet,
            preserveVisualAnchor: Bool,
            anchorToBottomVisible: Bool = false
        ) {
            guard let tableView, !changedRows.isEmpty else { return }
            if tracker.following && !tracker.isLiveScrolling {
                withImmediateLayout {
                    tableView.noteHeightOfRows(withIndexesChanged: changedRows)
                }
                settleToLatest()
                return
            }

            let anchor = (preserveVisualAnchor && (anchorToBottomVisible || hasRowAboveViewport(in: changedRows)))
                ? captureAnchorIfNeeded(excluding: changedRows)
                : nil
            withImmediateLayout {
                tableView.noteHeightOfRows(withIndexesChanged: changedRows)
                if let anchor {
                    restoreAnchor(anchor)
                }
            }
            syncTrackerGeometry()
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
            guard !isFlushingHeights, !pendingHeightRows.isEmpty, !rows.isEmpty else { return }
            isFlushingHeights = true
            defer { isFlushingHeights = false }

            let batch = pendingHeightRows.filteredIndexSet { $0 < rows.count }
            let fromDataDiff = pendingHeightFromDataDiff
            pendingHeightRows.removeAll()
            pendingHeightFromDataDiff = false
            guard !batch.isEmpty else { return }

            let shouldAnchor = tracker.isLiveScrolling || fromDataDiff
            applyHeightChanges(
                batch,
                preserveVisualAnchor: shouldAnchor,
                anchorToBottomVisible: tracker.isLiveScrolling && !fromDataDiff
            )
        }

        private func hasRowAboveViewport(in indices: IndexSet) -> Bool {
            guard let scrollView, let tableView else { return false }
            let topY = scrollView.contentView.bounds.minY
            for index in indices where index < rows.count {
                if tableView.rect(ofRow: index).minY < topY - 0.5 {
                    return true
                }
            }
            return false
        }

        private func captureAnchorIfNeeded(excluding changed: IndexSet) -> (row: Int, viewportY: CGFloat)? {
            guard let scrollView, let tableView, !rows.isEmpty else { return nil }
            let visibleRect = scrollView.contentView.bounds
            let visible = tableView.rows(in: visibleRect)
            guard visible.length > 0 else { return nil }
            let lower = max(0, visible.location)
            let upper = min(rows.count - 1, visible.location + visible.length - 1)
            guard lower <= upper else { return nil }

            // Prefer the lowest visible content row whose own height is not changing.
            for row in stride(from: upper, through: lower, by: -1) where !changed.contains(row) {
                let rect = tableView.rect(ofRow: row)
                if rect.minY >= visibleRect.minY - 0.5 {
                    return (row: row, viewportY: rect.minY - visibleRect.minY)
                }
            }
            let fallback = lower
            return (row: fallback, viewportY: tableView.rect(ofRow: fallback).minY - visibleRect.minY)
        }

        private func captureAnchorByIDIfNeeded(in oldRows: [Row]) -> (id: Row.ID, viewportY: CGFloat)? {
            guard let scrollView, let tableView, !oldRows.isEmpty else { return nil }
            let visibleRect = scrollView.contentView.bounds
            let visible = tableView.rows(in: visibleRect)
            guard visible.length > 0 else { return nil }
            let lower = max(0, visible.location)
            let upper = min(oldRows.count - 1, visible.location + visible.length - 1)
            guard lower <= upper else { return nil }
            let row = lower
            return (id: oldRows[row].id, viewportY: tableView.rect(ofRow: row).minY - visibleRect.minY)
        }

        private func restoreAnchor(_ anchor: (row: Int, viewportY: CGFloat)) {
            guard let scrollView, let tableView, anchor.row < rows.count else { return }
            let clip = scrollView.contentView
            let newMinY = tableView.rect(ofRow: anchor.row).minY
            let targetY = newMinY - anchor.viewportY
            let constrained = clip.constrainBoundsRect(
                NSRect(origin: NSPoint(x: clip.bounds.minX, y: targetY), size: clip.bounds.size)
            )
            if abs(constrained.origin.y - clip.bounds.minY) > 0.5 {
                clip.scroll(to: constrained.origin)
                scrollView.reflectScrolledClipView(clip)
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
            let contentHeight = heightCache[rows[row].id] ?? defaultRowHeight
            return topInset(forRow: row) + contentHeight + bottomInset(forRow: row)
        }

        func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
            guard rowView.numberOfColumns > 0, let cell = rowView.view(atColumn: 0) as? Cell else { return }
            cell.hostingController.onViewDidLayout = nil
            if cell.superview === rowView {
                cell.removeFromSuperview()
            }
            if !isResettingTable,
               row >= 0,
               let id = cell.rowID as? Row.ID,
               let index = rowIndex(for: id) {
                warmCells[id] = (cell: cell, row: rows[index])
                warmOrder.removeAll { $0 == id }
                warmOrder.append(id)
                if warmOrder.count > ChatTranscriptLayoutConstants.maxWarmCells {
                    let evictedID = warmOrder.removeFirst()
                    if let evicted = warmCells.removeValue(forKey: evictedID) {
                        storeSpareCell(evicted.cell)
                    }
                }
            } else {
                storeSpareCell(cell)
            }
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
                let cached = self.heightCache[rowID] ?? self.defaultRowHeight
                guard abs(nextHeight - cached) > 0.5 else { return }
                self.heightCache[rowID] = nextHeight
                self.pendingHeightRows.insert(currentIndex)
                self.pendingHeightFromDataDiff = true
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

            if let cached = warmCells.removeValue(forKey: item.id) {
                warmOrder.removeAll { $0 == item.id }
                let cell = cached.cell
                let sameContent = cached.row == item
                    && abs(cell.renderedWidth - contentWidth) <= 0.5
                    && cell.renderedColorScheme == colorScheme
                let sameInsets = cell.topInset == expectedTop
                    && cell.bottomInset == expectedBottom
                    && cell.horizontalInset == contentInset
                if sameContent && sameInsets {
                    installLayoutObserver(on: cell, rowID: item.id)
                    return cell
                }
                cell.topInset = expectedTop
                cell.bottomInset = expectedBottom
                cell.horizontalInset = contentInset
                cell.rowID = AnyHashable(item.id)
                if !sameInsets { cell.needsLayout = true }
                if !sameContent {
                    cell.renderedWidth = contentWidth
                    cell.renderedColorScheme = colorScheme
                    isUpdatingCell = true
                    cell.hostingController.rootView = makeCellBody(for: item, width: contentWidth)
                    isUpdatingCell = false
                }
                if contentWidth > 0 && heightCache[item.id] == nil {
                    let measured = cell.measureContentHeight(forWidth: contentWidth)
                    heightCache[item.id] = measured
                    if abs(measured - defaultRowHeight) > 0.5 {
                        pendingHeightRows.insert(row)
                        scheduleAsyncHeightFlush()
                    }
                }
                installLayoutObserver(on: cell, rowID: item.id)
                return cell
            }

            let cell: Cell
            if let reused = spareCells.popLast() {
                cell = reused
                cell.topInset = expectedTop
                cell.bottomInset = expectedBottom
                cell.horizontalInset = contentInset
                cell.rowID = AnyHashable(item.id)
                cell.renderedWidth = contentWidth
                cell.renderedColorScheme = colorScheme
                cell.needsLayout = true
                isUpdatingCell = true
                cell.hostingController.rootView = makeCellBody(for: item, width: contentWidth)
                isUpdatingCell = false
            } else {
                isUpdatingCell = true
                cell = Cell(rootView: makeCellBody(for: item, width: contentWidth))
                isUpdatingCell = false
                cell.identifier = nil
                cell.topInset = expectedTop
                cell.bottomInset = expectedBottom
                cell.horizontalInset = contentInset
                cell.rowID = AnyHashable(item.id)
                cell.renderedWidth = contentWidth
                cell.renderedColorScheme = colorScheme
            }

            if contentWidth > 0 && heightCache[item.id] == nil {
                let measured = cell.measureContentHeight(forWidth: contentWidth)
                heightCache[item.id] = measured
                if abs(measured - defaultRowHeight) > 0.5 {
                    pendingHeightRows.insert(row)
                    scheduleAsyncHeightFlush()
                }
            }

            installLayoutObserver(on: cell, rowID: item.id)
            return cell
        }

        // MARK: - Scroll Notifications

        @objc private func willStartLiveScroll(_ notification: Notification) {
            guard let scrollView else { return }
            tracker.beginLiveScroll(
                offset: scrollView.contentView.bounds.minY,
                contentHeight: contentTotalHeight,
                viewportHeight: scrollView.contentView.bounds.height
            )
            refreshJumpControl()
        }

        @objc private func didLiveScroll(_ notification: Notification) {
            guard let scrollView else { return }
            tracker.didLiveScroll(
                offset: scrollView.contentView.bounds.minY,
                contentHeight: contentTotalHeight,
                viewportHeight: scrollView.contentView.bounds.height
            )
            refreshJumpControl()
        }

        @objc private func didEndLiveScroll(_ notification: Notification) {
            guard let scrollView else { return }
            if !pendingHeightRows.isEmpty {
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
        }

        @objc private func boundsDidChange(_ notification: Notification) {
            guard !adjustingClip, !tracker.isLiveScrolling, let scrollView else { return }
            tracker.didNonLiveBoundsChange(
                offset: scrollView.contentView.bounds.minY,
                contentHeight: contentTotalHeight,
                viewportHeight: scrollView.contentView.bounds.height
            )
            refreshJumpControl()
        }
    }
}
