import SwiftUI

struct ChatPane: View {
    @Bindable var model: ClientModel
    var openDesktop: (() -> Void)?
    var keyboardActive = true
    var isConversationVisible = true
    var findRequestTrigger: UInt64 = 0
    var turnListRequestTrigger: UInt64 = 0
    var resourceWarning: ChatResourceWarning? = nil
    var onTurnRailStateChange: ((_ railShown: Bool, _ hasTurns: Bool) -> Void)? = nil
    @State private var skillMenu = ComposerSkillMenuState()
    @State private var findController = ChatFindController()
    @State private var previewController = ChatTurnPreviewController()
    @State private var showingTurnsSheet = false
    @State private var lastFindRequestTrigger: UInt64 = 0
    @State private var lastTurnListRequestTrigger: UInt64 = 0
    @Environment(\.kiteMotion) private var motion

    static func responsePhaseLabel(
        phase: ResponsePhase,
        activeTool: ToolActivityInfo?,
        turnIntent: String?,
        delegatedChild: Bool
    ) -> String {
        switch phase {
        case .sending: return tr("phase_sending")
        case .thinking: return tr("phase_thinking")
        case .tool:
            if let activeTool, !activeTool.hidden {
                return activeTool.chatLiveTitle
            }
            if let intent = turnIntent?.trimmingCharacters(in: .whitespacesAndNewlines), !intent.isEmpty {
                return intent
            }
            return tr("phase_tool")
        case .responding: return tr("phase_responding")
        case .waiting: return tr(delegatedChild ? "phase_waiting_parent" : "phase_waiting")
        default: return ""
        }
    }

    var body: some View {
        let target = model.destination
        let scope = ChatTranscriptScope(host: target.host, conversation: target.conversation)
        let skillMenuOpen = keyboardActive && skillMenu.isOpen(canUseSkills: model.canChooseSkills)
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                ChatTranscriptSection(
                    model: model,
                    findController: findController,
                    previewController: previewController,
                    showingTurnsSheet: $showingTurnsSheet,
                    openDesktop: openDesktop,
                    keyboardActive: keyboardActive,
                    isConversationVisible: isConversationVisible,
                    resourceWarning: resourceWarning,
                    onTurnRailStateChange: onTurnRailStateChange
                )
                if skillMenuOpen {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { skillMenu.dismiss() }
                        .zIndex(9)
                    SkillSlashMenuView(model: model, target: target, state: skillMenu)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 6)
                        .zIndex(10)
                }
            }
            Rectangle()
                .fill(KitePalette.line)
                .frame(height: 1)
            ChatComposer(model: model, keyboardActive: keyboardActive, skillMenu: skillMenu)
                .background(KitePalette.surface)
        }
        .foregroundStyle(KitePalette.text)
        .background(KitePalette.background)
        .onChange(of: scope) { _, _ in
            skillMenu.reset(draft: model.draft)
            previewController.dismissImmediately()
            showingTurnsSheet = false
        }
        .onChange(of: model.draft) { _, nextDraft in
            if skillMenu.activeText != nextDraft {
                skillMenu.syncExternalDraft(nextDraft)
            }
        }
        .onChange(of: keyboardActive) { _, active in
            if !active {
                skillMenu.close()
                previewController.dismissImmediately()
                showingTurnsSheet = false
            }
        }
        .onChange(of: findRequestTrigger) { _, trigger in
            guard trigger != lastFindRequestTrigger else { return }
            lastFindRequestTrigger = trigger
            previewController.dismissImmediately()
            showingTurnsSheet = false
            withAnimation(motion.micro) {
                findController.open()
            }
        }
        .onChange(of: turnListRequestTrigger) { _, trigger in
            guard trigger != lastTurnListRequestTrigger else { return }
            lastTurnListRequestTrigger = trigger
            previewController.dismissImmediately()
            showingTurnsSheet = true
        }
        .onChange(of: skillMenuOpen) { _, open in
            guard open, let skills = model.snapshot?.composer.skills else { return }
            if (!skills.loaded || !skills.details.isEmpty) && !skills.loading {
                model.refreshSkills(for: target)
            }
        }
        .onExitCommand(perform: keyboardActive && (previewController.isOpen || showingTurnsSheet || skillMenuOpen || findController.isPresented) ? {
            if previewController.isOpen {
                previewController.dismissImmediately()
            } else if showingTurnsSheet {
                showingTurnsSheet = false
            } else if skillMenuOpen {
                skillMenu.dismiss()
            } else if findController.isPresented {
                withAnimation(motion.micro) {
                    findController.dismiss()
                }
            }
        } : nil)
    }

    func retryInteriorGapHistory() {
        model.command { try await $0.retryHistory() }
    }

    static func computeRowIDs(pane: ChatPaneState, entries: [ChatEntry]) -> [ChatTranscriptSection.Row.ID] {
        ChatTranscriptSection.computeRowIDs(pane: pane, entries: entries)
    }
}

struct ChatTranscriptSection: View {
    let model: ClientModel
    @Bindable var findController: ChatFindController
    @Bindable var previewController: ChatTurnPreviewController
    @Binding var showingTurnsSheet: Bool
    var openDesktop: (() -> Void)?
    let keyboardActive: Bool
    let isConversationVisible: Bool
    var resourceWarning: ChatResourceWarning? = nil
    var onTurnRailStateChange: ((_ railShown: Bool, _ hasTurns: Bool) -> Void)? = nil

    @Environment(\.kiteMotion) private var motion
    @State private var turnStops: [ChatTurnStop] = []
    @State private var indexedTimelineVersion: ChatTimelineVersion?
    @State private var bookmarkedIDs: Set<ChatEntry.ID> = []
    @State private var localScrollToID: Row.ID?
    @State private var activeTurnID: ChatEntry.ID?
    @State private var railVisibility = ChatTurnRailVisibility()
    @State private var tickMidYs: [ChatEntry.ID: CGFloat] = [:]
    @State private var perfMonitor = ChatPerformanceMonitor()
    @State private var revealController = ChatStreamingRevealController()

    enum Row: Identifiable, Equatable {
        case empty(waiting: Bool, loading: Bool)
        case entry(ChatEntry, occurrence: Int, context: String?, turnIntent: String?, streaming: Bool, canOpenDesktop: Bool)
        case olderHistory(loading: Bool)
        case interiorGap(loading: Bool)
        case retryHistory
        case approval(ApprovalInfo, target: Destination)
        case question(QuestionInfo, target: Destination)
        case failure(String)
        case phase(ResponsePhase, label: String)

        enum ID: Hashable {
            case empty
            case entry(ChatEntry.ID, occurrence: Int = 0)
            case olderHistory
            case interiorGap
            case retryHistory
            case request(ChatRequestTarget)
            case failure
            case phase
        }

        var id: ID {
            switch self {
            case .empty: .empty
            case .entry(let entry, let occurrence, _, _, _, _): .entry(entry.id, occurrence: occurrence)
            case .olderHistory: .olderHistory
            case .interiorGap: .interiorGap
            case .retryHistory: .retryHistory
            case .approval(let approval, let target): .request(ChatRequestTarget(destination: target, request: approval.id))
            case .question(let question, let target): .request(ChatRequestTarget(destination: target, request: question.id))
            case .failure: .failure
            case .phase: .phase
            }
        }
    }

    var body: some View {
        let pane = model.chatPaneState
        let destination = pane.destination
        let scope = ChatTranscriptScope(host: destination.host, conversation: destination.conversation)
        let bookmarkContext = ChatTurnBookmarkStore.conversationKey(conversationContext: destination.conversation)
        let context = destination.conversation.isEmpty ? nil : destination.conversation
        let entries = model.chatEntries
        let rows = buildRows(pane: pane, destination: destination, context: context, entries: entries)
        let effectiveScrollToID: Row.ID? = model.questionReopenTarget.map { Row.ID.request($0) } ?? localScrollToID

        VStack(spacing: 0) {
            findBarSection(pane: pane, destination: destination)
            viewportSection(
                pane: pane,
                destination: destination,
                scope: scope,
                bookmarkContext: bookmarkContext,
                entries: entries,
                rows: rows,
                effectiveScrollToID: effectiveScrollToID
            )
        }
        .onChange(of: scope, initial: true) { oldScope, newScope in
            handleScopeChange(oldScope: oldScope, newScope: newScope)
            revealController.ingest(
                scope: newScope,
                entries: model.chatEntries,
                streamingMessageID: model.chatPaneState.streamingMessageID,
                reducedMotion: motion.reduceMotion
            )
        }
        .onChange(of: keyboardActive) { _, active in
            if !active {
                findController.reset()
                localScrollToID = nil
            }
        }
        .onChange(of: model.questionReopenTarget) { _, target in
            if target != nil {
                model.noteTranscriptManualNavigation()
                findController.noteManualNavigation()
                localScrollToID = nil
            }
        }
        .onChange(of: model.timelineVersion, initial: true) { _, nextVersion in
            handleTimelineVersionChange(nextVersion)
            revealController.ingest(
                scope: scope,
                entries: model.chatEntries,
                streamingMessageID: model.chatPaneState.streamingMessageID,
                reducedMotion: motion.reduceMotion
            )
        }
        .onChange(of: pane.streamingMessageID, initial: true) { _, streamingID in
            revealController.ingest(
                scope: scope,
                entries: model.chatEntries,
                streamingMessageID: streamingID,
                reducedMotion: motion.reduceMotion
            )
        }
        .onChange(of: motion.reduceMotion, initial: true) { _, reduced in
            revealController.setReducedMotion(reduced)
        }
        .onChange(of: isConversationVisible, initial: true) { _, visible in
            revealController.setContainerVisible(visible)
        }
        .onAppear {
            revealController.setContainerVisible(isConversationVisible)
        }
        .onChange(of: pane.historyLoading) { wasLoading, isLoading in
            handleHistoryLoadingChange(wasLoading: wasLoading, isLoading: isLoading)
        }
        .onChange(of: pane.historyFailed) { _, failed in
            if failed {
                findController.cancelLoadOlderContinue()
            }
        }
        .onChange(of: model.connected) { _, connected in
            if !connected {
                findController.cancelLoadOlderContinue()
            }
        }
        .onDisappear {
            findController.cancelSearch()
            findController.cancelLoadOlderContinue()
            perfMonitor.stop()
            revealController.detach()
        }
    }

    @MainActor
    private func navigateToEntry(_ entryID: ChatEntry.ID) {
        model.noteTranscriptManualNavigation()
        localScrollToID = .entry(entryID)
        if let ownerTurn = ChatTurnIndex.turnID(containing: entryID, in: model.chatEntries, stops: turnStops) {
            activeTurnID = ownerTurn
        }
    }

    @MainActor
    private func triggerLoadOlder(pane: ChatPaneState, destination: Destination) {
        model.noteTranscriptManualNavigation()
        findController.cancelLoadOlderContinue()
        guard pane.hasOlderHistory, !pane.historyLoading else { return }
        model.command { try await $0.loadOlderHistory(context: destination.conversation) }
    }

    @MainActor
    private func triggerLoadOlderAndContinue(pane: ChatPaneState, destination: Destination) {
        guard pane.hasOlderHistory, !pane.historyLoading else { return }
        let targetContext = destination.conversation
        let baseVersion = model.timelineVersion
        guard let intent = findController.beginLoadOlderAndContinue(
            context: targetContext,
            baseVersion: baseVersion
        ) else { return }
        Task { @MainActor in
            let succeeded = await model.loadOlderHistory(context: targetContext)
            guard findController.continueIntent?.requestGeneration == intent.requestGeneration else {
                return
            }
            if !succeeded {
                findController.finishLoadOlder(
                    requestGeneration: intent.requestGeneration,
                    outcome: model.connected ? .failed : .disconnected
                )
                return
            }
            let change = model.timelineChange(since: intent.baseVersion)
            if !change.prepended.isEmpty {
                findController.scheduleSearch(
                    in: model.chatEntries,
                    debounceNanoseconds: 0,
                    preserveSelection: true,
                    mode: .passive,
                    timelineChange: change,
                    onNavigate: navigateToEntry
                )
            } else if !model.chatPaneState.historyLoading {
                findController.noteLoadOlderStatusCompleted(
                    requestGeneration: intent.requestGeneration,
                    currentChange: change
                )
            }
        }
    }

    @MainActor
    private func handleScopeChange(oldScope: ChatTranscriptScope, newScope: ChatTranscriptScope) {
        if oldScope != newScope {
            findController.reset(clearOptions: true)
            indexedTimelineVersion = nil
            localScrollToID = nil
            activeTurnID = nil
        }
        let contextKey = ChatTurnBookmarkStore.conversationKey(conversationContext: newScope.conversation)
        bookmarkedIDs = ChatTurnBookmarkStore.shared.bookmarks(for: contextKey, legacyHost: newScope.host)
    }

    @MainActor
    private func handleTimelineVersionChange(_ nextVersion: ChatTimelineVersion) {
        let change = model.timelineChange(since: indexedTimelineVersion)
        let latestEntries = model.chatEntries
        let update = ChatTurnIndex.applyUpdate(
            turnStops,
            from: indexedTimelineVersion,
            change: change,
            entries: latestEntries
        )
        indexedTimelineVersion = nextVersion
        if turnStops != update.stops {
            turnStops = update.stops
        }
        if let activeTurnID, !update.stops.contains(where: { $0.id == activeTurnID }) {
            self.activeTurnID = nil
        }
        if change.reset {
            findController.handleTimelineReset()
        }
        if findController.isPresented && !findController.trimmedQuery.isEmpty {
            let searchChange = findController.pendingContinueBaseVersion.map {
                model.timelineChange(since: $0)
            } ?? change
            findController.scheduleSearch(
                in: latestEntries,
                debounceNanoseconds: 0,
                preserveSelection: true,
                mode: .passive,
                timelineChange: searchChange,
                onNavigate: navigateToEntry
            )
        }
    }

    @MainActor
    private func handleHistoryLoadingChange(wasLoading: Bool, isLoading: Bool) {
        guard wasLoading, !isLoading, let intent = findController.continueIntent else { return }
        let change = model.timelineChange(since: intent.baseVersion)
        if change.reset || change.to.context != intent.context {
            findController.cancelLoadOlderContinue()
        } else if change.prepended.isEmpty {
            findController.noteLoadOlderStatusCompleted(
                requestGeneration: intent.requestGeneration,
                currentChange: change
            )
        }
    }

    @MainActor
    @ViewBuilder
    private func findBarSection(pane: ChatPaneState, destination: Destination) -> some View {
        if findController.isPresented {
            ChatFindBar(
                controller: findController,
                keyboardActive: keyboardActive,
                hasOlderHistory: pane.hasOlderHistory,
                historyLoading: pane.historyLoading,
                onScheduleSearch: { debounce in
                    findController.scheduleSearch(
                        in: model.chatEntries,
                        debounceNanoseconds: debounce ? 120_000_000 : 0,
                        preserveSelection: false,
                        mode: .userInitiated,
                        onNavigate: navigateToEntry
                    )
                },
                onNavigate: navigateToEntry,
                onLoadOlderAndContinue: {
                    triggerLoadOlderAndContinue(pane: pane, destination: destination)
                },
                onClose: {
                    withAnimation(motion.micro) {
                        findController.dismiss()
                    }
                }
            )
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    @MainActor
    private func viewportSection(
        pane: ChatPaneState,
        destination: Destination,
        scope: ChatTranscriptScope,
        bookmarkContext: String,
        entries: [ChatEntry],
        rows: [Row],
        effectiveScrollToID: Row.ID?
    ) -> some View {
        let loadOlderAction: () -> Void = {
            triggerLoadOlder(pane: pane, destination: destination)
        }
        let layoutMetricHandler = makeLayoutMetricHandler()

        return GeometryReader { proxy in
            let viewportSize = proxy.size
            let railShown = ChatTurnRailVisibility.shouldDisplay(
                stopCount: turnStops.count,
                viewportSize: viewportSize,
                currentlyShown: railVisibility.isShown
            )
            let availableRailHeight = max(0, viewportSize.height - ChatTurnRailVisibility.defaultVerticalChromeInset)
            let visibleRailStops = railShown
                ? ChatTurnRail.sampledStops(
                    from: turnStops,
                    activeStopID: activeTurnID,
                    bookmarkedIDs: bookmarkedIDs,
                    availableHeight: availableRailHeight
                )
                : []

            ChatTranscriptViewport(
                scope: scope,
                rows: rows,
                contentInset: ChatTurnRailVisibility.contentLeadingInset,
                leadingInset: ChatTurnRailVisibility.contentLeadingInset,
                trailingInset: ChatTurnRailVisibility.trailingContentInset(railShown: railShown),
                maxContentWidth: ChatTurnRailVisibility.maxContentWidth,
                rowSpacing: 8,
                keyboardActive: keyboardActive,
                loadOlder: pane.hasOlderHistory ? loadOlderAction : nil,
                scrollToID: effectiveScrollToID,
                didScrollToID: { id in
                    if case .request(let target) = id {
                        model.clearQuestionReopen(for: target)
                    } else if localScrollToID == id {
                        localScrollToID = nil
                    }
                },
                confirmedSendReturn: model.confirmedSendReturn,
                currentNavigationGeneration: model.transcriptNavigationGeneration,
                trackedVisibilityRowID: pane.streamingMessageID.map { .entry(.message($0)) },
                onTrackedRowVisibilityChanged: { visible in
                    revealController.setStreamingRowVisible(visible)
                },
                onViewportHostReady: { hostView in
                    revealController.attach(to: hostView)
                },
                estimatedHeight: { row, contentWidth in
                    estimateRowHeight(row, contentWidth: contentWidth)
                },
                onPrewarm: { row in
                    prewarmRow(row)
                },
                onUserScrollStart: {
                    previewController.dismissImmediately()
                    model.noteTranscriptManualNavigation()
                },
                onActiveRowsChanged: { visibleRows, viewportHeight in
                    let entryMinYs: [(id: ChatEntry.ID, minY: CGFloat)] = visibleRows.compactMap { row in
                        guard case .entry(let entryID, _) = row.id else { return nil }
                        return (id: entryID, minY: row.minY)
                    }
                    if let resolved = ChatTurnIndex.activeTurnID(
                        rowMinYs: entryMinYs,
                        stops: turnStops,
                        viewportHeight: viewportHeight
                    ), activeTurnID != resolved {
                        DispatchQueue.main.async {
                            if activeTurnID != resolved {
                                activeTurnID = resolved
                            }
                        }
                    }
                },
                onLayoutMetric: layoutMetricHandler,
                metricClock: nil,
                onLayoutPass: nil,
                rowContent: { row, hold in
                    viewportRowView(row: row, hold: hold, loadOlder: loadOlderAction)
                }
            )
            .frame(width: viewportSize.width, height: viewportSize.height)
            .environment(\.chatPerformanceMonitor, perfMonitor)
            .overlay(alignment: .top) {
                resourceWarning
                    .padding(.horizontal, railShown ? ChatTurnRailVisibility.contentTrailingInsetWhenShown : 12)
                    .padding(.top, 4)
            }
            .overlay(alignment: .topTrailing) {
                // Developer-only opt-in HUD (⌥⌘P); zero persistent user controls float over transcript (§5.3).
                ChatPerformanceHUD(monitor: perfMonitor, rowCount: rows.count)
                    .padding(.top, 8)
                    .padding(.trailing, railShown ? ChatTurnRailVisibility.contentTrailingInsetWhenShown : 14)
            }
            .background {
                keyboardShortcuts(rowCount: rows.count)
            }
            .overlay(alignment: .trailing) {
                if railShown {
                    ChatTurnRail(
                        stops: turnStops,
                        activeStopID: activeTurnID,
                        bookmarkedIDs: bookmarkedIDs,
                        availableHeight: availableRailHeight,
                        previewController: previewController,
                        onSelect: { stopID in
                            selectTurnStop(stopID)
                        },
                        onToggleBookmark: { stopID in
                            toggleBookmark(stopID, bookmarkContext: bookmarkContext, destination: destination)
                        }
                    )
                    .frame(maxHeight: .infinity, alignment: .center)
                    .padding(.trailing, ChatTurnRailVisibility.railTrailingInset)
                    .padding(.top, ChatTurnRailVisibility.topChromeInset)
                    .padding(.bottom, ChatTurnRailVisibility.bottomChromeInset)
                }
            }
            .overlay(alignment: .topLeading) {
                if railShown {
                    ChatTurnPreviewOverlay(
                        stops: turnStops,
                        visibleStops: visibleRailStops,
                        bookmarkedIDs: bookmarkedIDs,
                        viewportSize: viewportSize,
                        availableHeight: availableRailHeight,
                        tickMidYs: tickMidYs,
                        controller: previewController,
                        onSelect: { stopID in
                            selectTurnStop(stopID)
                        },
                        onToggleBookmark: { stopID in
                            toggleBookmark(stopID, bookmarkContext: bookmarkContext, destination: destination)
                        }
                    )
                }
            }
            .overlay {
                if showingTurnsSheet {
                    turnsSheetOverlay(bookmarkContext: bookmarkContext, destination: destination)
                }
            }
            .coordinateSpace(name: ChatTurnRail.coordinateSpaceName)
            .onPreferenceChange(ChatTurnTickMidYPreference.self) { next in
                if !Self.tickMidYsMatch(tickMidYs, next) {
                    tickMidYs = next
                }
            }
            .onChange(of: viewportSize, initial: true) { _, nextSize in
                syncRailVisibility(stopCount: turnStops.count, viewportSize: nextSize)
            }
            .onChange(of: turnStops.count, initial: true) { _, count in
                syncRailVisibility(stopCount: count, viewportSize: viewportSize)
            }
        }
    }

    private static func tickMidYsMatch(
        _ lhs: [ChatEntry.ID: CGFloat],
        _ rhs: [ChatEntry.ID: CGFloat]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (key, value) in lhs {
            guard let other = rhs[key], abs(value - other) < 0.5 else { return false }
        }
        return true
    }

    @MainActor
    private func syncRailVisibility(stopCount: Int, viewportSize: CGSize) {
        let wasShown = railVisibility.isShown
        var next = railVisibility
        let shown = next.update(stopCount: stopCount, viewportSize: viewportSize)
        if next != railVisibility {
            // Immediate atomic reflow without animating width (§4.1).
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                railVisibility = next
            }
        }
        if wasShown && !shown {
            previewController.dismissImmediately()
            previewController.setRailHovered(false)
        }
        onTurnRailStateChange?(shown, stopCount > 0)
    }

    @MainActor
    private func selectTurnStop(_ stopID: ChatEntry.ID) {
        previewController.dismissImmediately()
        model.noteTranscriptManualNavigation()
        findController.noteManualNavigation()
        activeTurnID = stopID
        localScrollToID = .entry(stopID)
    }

    @MainActor
    private func stepTurn(delta: Int) {
        guard !turnStops.isEmpty else { return }
        let currentIdx = activeTurnID.flatMap { id in turnStops.firstIndex(where: { $0.id == id }) }
            ?? (delta < 0 ? turnStops.count - 1 : 0)
        let targetIdx = max(0, min(turnStops.count - 1, currentIdx + delta))
        selectTurnStop(turnStops[targetIdx].id)
    }

    @MainActor
    private func toggleBookmark(_ stopID: ChatEntry.ID, bookmarkContext: String, destination: Destination) {
        guard !bookmarkContext.isEmpty else { return }
        ChatTurnBookmarkStore.shared.toggle(
            stopID,
            in: bookmarkContext,
            legacyHost: destination.host
        )
        bookmarkedIDs = ChatTurnBookmarkStore.shared.bookmarks(
            for: bookmarkContext,
            legacyHost: destination.host
        )
    }

    @MainActor
    private func turnsSheetOverlay(bookmarkContext: String, destination: Destination) -> some View {
        ZStack {
            Color.black.opacity(0.35)
                .contentShape(Rectangle())
                .onTapGesture { showingTurnsSheet = false }
            ChatTurnsAndBookmarksView(
                stops: turnStops,
                activeStopID: activeTurnID,
                bookmarkedIDs: bookmarkedIDs,
                onSelect: { stopID in selectTurnStop(stopID) },
                onToggleBookmark: { stopID in
                    toggleBookmark(stopID, bookmarkContext: bookmarkContext, destination: destination)
                },
                onClose: { showingTurnsSheet = false }
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(KitePalette.outline, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.45), radius: 18, x: 0, y: 8)
            .padding(16)
        }
    }

    @MainActor
    private func makeLayoutMetricHandler() -> ((Double, Int, Int) -> Void)? {
        guard perfMonitor.enabled else { return nil }
        return { frameMs, rowCount, cachedHeights in
            perfMonitor.recordLayoutSample(
                durationMs: frameMs,
                rowCount: rowCount,
                cachedHeights: cachedHeights
            )
        }
    }

    private func streamingMessageID(for entry: ChatEntry, streaming: Bool) -> String? {
        guard streaming, case .message(let item) = entry else { return nil }
        return item.id
    }

    @MainActor
    @ViewBuilder
    private func viewportRowView(
        row: Row,
        hold: @escaping () -> Void,
        loadOlder: @escaping () -> Void
    ) -> some View {
        switch row {
        case .empty(let waiting, let loading):
            VStack(spacing: 10) {
                if loading { ProgressView().controlSize(.small).tint(KitePalette.running) }
                Text(tr(waiting ? "history_waiting" : "chat_no_messages"))
                    .font(.callout).foregroundStyle(KitePalette.muted)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 24)
        case .entry(let entry, _, let entryContext, let entryTurnIntent, let streaming, let canOpenDesktop):
            let streamID = streamingMessageID(for: entry, streaming: streaming)
            ChatEntryRow(
                model: model,
                entry: entry,
                context: entryContext,
                turnIntent: entryTurnIntent,
                streamingID: streamID,
                revealController: streamID != nil ? revealController : nil,
                inspect: {
                    if let streamID {
                        revealController.flushCurrentSnapshot(messageID: streamID)
                    }
                    model.noteTranscriptManualNavigation()
                    hold()
                },
                beginSelectionInspect: {
                    if let streamID {
                        revealController.beginInspection(messageID: streamID)
                    }
                    model.noteTranscriptManualNavigation()
                    hold()
                },
                endSelectionInspect: {
                    if let streamID {
                        revealController.endInspection(messageID: streamID)
                    }
                },
                openDesktop: canOpenDesktop ? openDesktop : nil
            )
        case .olderHistory(let loading):
            Button(tr("load_older_history")) { hold(); loadOlder() }
                .buttonStyle(KiteSecondaryButtonStyle())
                .disabled(loading)
        case .interiorGap(let loading):
            HStack(spacing: 10) {
                Rectangle()
                    .fill(KitePalette.line)
                    .frame(height: 1)
                Button {
                    hold()
                    model.command { try await $0.retryHistory() }
                } label: {
                    HStack(spacing: 6) {
                        if loading {
                            ProgressView().controlSize(.mini).tint(KitePalette.running)
                        }
                        Text(tr("history_interior_gap_retry"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(loading ? KitePalette.muted : KitePalette.link)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .disabled(loading)
                .accessibilityIdentifier("chat-interior-gap-retry")
                Rectangle()
                    .fill(KitePalette.line)
                    .frame(height: 1)
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
        case .retryHistory:
            Button(tr("retry_history")) { model.command { try await $0.retryHistory() } }
                .buttonStyle(KiteSecondaryButtonStyle())
        case .approval(let approval, let target):
            ApprovalCard(model: model, approval: approval, target: target)
        case .question(let question, let target):
            QuestionCard(model: model, question: question, target: target)
        case .failure(let details):
            ChatTurnFailure(details: details)
        case .phase(let phase, let label):
            HStack(spacing: 8) {
                if phase != .waiting { ProgressView().controlSize(.small).tint(KitePalette.running) }
                Text(verbatim: label)
                    .font(.caption)
                    .foregroundStyle(phase == .waiting ? KitePalette.warning : KitePalette.running)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    @MainActor
    private func keyboardShortcuts(rowCount: Int) -> some View {
        ZStack {
            // ⇧⌘F opens or refocuses the find bar (§5.3 & §5.4).
            if !findController.isPresented {
                Button("") {
                    previewController.dismissImmediately()
                    withAnimation(motion.micro) {
                        findController.open()
                    }
                }
                .labelsHidden()
                .buttonStyle(.plain)
                .focusable(false)
                .allowsHitTesting(false)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
                .keyboardShortcut(keyboardActive ? KeyboardShortcut("f", modifiers: [.command, .shift]) : nil)
            }
            // ⌥⌘↑ / ⌥⌘↓ jump to previous/next turn (§4.6).
            Button("") { stepTurn(delta: -1) }
                .labelsHidden()
                .buttonStyle(.plain)
                .focusable(false)
                .allowsHitTesting(false)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
                .keyboardShortcut(keyboardActive ? KeyboardShortcut(.upArrow, modifiers: [.command, .option]) : nil)
            Button("") { stepTurn(delta: 1) }
                .labelsHidden()
                .buttonStyle(.plain)
                .focusable(false)
                .allowsHitTesting(false)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
                .keyboardShortcut(keyboardActive ? KeyboardShortcut(.downArrow, modifiers: [.command, .option]) : nil)
            // ⌥⌘P developer performance HUD (§3.4 & §5.3).
            Button("") {
                perfMonitor.toggle()
                if perfMonitor.enabled {
                    perfMonitor.updateCounts(rowCount: rowCount)
                }
            }
            .labelsHidden()
            .buttonStyle(.plain)
            .focusable(false)
            .allowsHitTesting(false)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .keyboardShortcut(keyboardActive ? KeyboardShortcut("p", modifiers: [.command, .option]) : nil)
        }
    }

    private func estimateRowHeight(_ row: Row, contentWidth: CGFloat) -> CGFloat {
        switch row {
        case .entry(let entry, _, _, _, let streaming, _):
            if streaming, case .message(let item) = entry {
                let displayed = revealController.currentDisplayedMessageSnapshot(for: item, streaming: true)
                return ChatRowHeightEstimator.estimateEntryHeight(.message(displayed), contentWidth: contentWidth)
            }
            return ChatRowHeightEstimator.estimateEntryHeight(entry, contentWidth: contentWidth)
        case .olderHistory, .interiorGap, .retryHistory:
            return ChatRowHeightEstimator.olderHistoryButtonHeight
        case .empty:
            return ChatRowHeightEstimator.emptyStateHeight
        case .approval:
            return ChatRowHeightEstimator.approvalCardDefaultHeight
        case .question:
            return ChatRowHeightEstimator.questionCardDefaultHeight
        case .failure(let details):
            return ChatRowHeightEstimator.estimateFailureHeight(details, contentWidth: contentWidth)
        case .phase:
            return ChatRowHeightEstimator.phaseRowHeight
        }
    }

    private func prewarmRow(_ row: Row) {
        guard case .entry(.message(let item), _, _, _, let streaming, _) = row,
              !streaming,
              !item.isGlobalChatInstructions,
              item.role != .error,
              item.role != .tool,
              !item.isChatSkillContextOnly else { return }
        var sources: [(source: String, allowsAttachmentLinks: Bool)] = []
        for run in chatItemRuns(item.blocks) {
            if case .prose(let markdown, let files) = run.content,
               !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                sources.append((source: markdown, allowsAttachmentLinks: !files.isEmpty))
            }
        }
        guard !sources.isEmpty else { return }
        Task.detached(priority: .utility) {
            ChatMarkdownDocument.prewarm(sources: sources)
        }
    }

    static func computeRowIDs(pane: ChatPaneState, entries: [ChatEntry]) -> [Row.ID] {
        var ids: [Row.ID] = []
        if pane.hasOlderHistory { ids.append(.olderHistory) }
        let hasVisibleEntries = entries.contains { entry in
            switch entry {
            case .message: true
            case .work(let group): group.hasVisibleCalls
            }
        }
        if !hasVisibleEntries, pane.approval == nil, pane.question == nil, !pane.interiorGapFailed {
            ids.append(.empty)
        }
        var seen: [ChatEntry.ID: Int] = [:]
        var itemOffset = 0
        var insertedInteriorGap = false
        for entry in entries {
            if pane.interiorGapFailed, !insertedInteriorGap, let gapIndex = pane.interiorGapIndex, itemOffset >= gapIndex {
                ids.append(.interiorGap)
                insertedInteriorGap = true
            }
            switch entry {
            case .message:
                itemOffset += 1
                let occ = seen[entry.id, default: 0]
                seen[entry.id] = occ + 1
                ids.append(.entry(entry.id, occurrence: occ))
            case .work(let group):
                itemOffset += group.calls.count
                guard group.hasVisibleCalls else { continue }
                let occ = seen[entry.id, default: 0]
                seen[entry.id] = occ + 1
                ids.append(.entry(entry.id, occurrence: occ))
            }
        }
        if pane.interiorGapFailed && !insertedInteriorGap {
            ids.append(.interiorGap)
        }
        if pane.historyFailed && !pane.interiorGapFailed {
            ids.append(.retryHistory)
        }
        return ids
    }

    private func buildRows(
        pane: ChatPaneState,
        destination: Destination,
        context: String?,
        entries: [ChatEntry]
    ) -> [Row] {
        var rows: [Row] = []
        rows.reserveCapacity(entries.count + 6)
        if pane.hasOlderHistory { rows.append(.olderHistory(loading: pane.historyLoading)) }
        let hasVisibleEntries = entries.contains { entry in
            switch entry {
            case .message: true
            case .work(let group): group.hasVisibleCalls
            }
        }
        if !hasVisibleEntries, pane.approval == nil, pane.question == nil, !pane.interiorGapFailed {
            rows.append(.empty(waiting: pane.historyWaiting, loading: pane.historyLoading))
        }
        let allowDesktop = pane.canOpenDesktop && openDesktop != nil
        let lastVisibleWorkIndex: Int? = pane.responsePhase.isInProgress
            ? entries.lastIndex(where: { if case .work(let g) = $0 { return g.hasVisibleCalls }; return false })
            : nil
        var seenEntryIDs: [ChatEntry.ID: Int] = [:]
        seenEntryIDs.reserveCapacity(entries.count)
        var itemOffset = 0
        var insertedInteriorGap = false

        for (index, entry) in entries.enumerated() {
            if pane.interiorGapFailed,
               !insertedInteriorGap,
               let gapIndex = pane.interiorGapIndex,
               itemOffset >= gapIndex {
                rows.append(.interiorGap(loading: pane.historyLoading))
                insertedInteriorGap = true
            }
            switch entry {
            case .message(let item):
                itemOffset += 1
                let occurrence = seenEntryIDs[entry.id, default: 0]
                seenEntryIDs[entry.id] = occurrence + 1
                let entryStreaming = item.id == pane.streamingMessageID
                let entryDesktop = allowDesktop && item.blocks.contains { block in
                    if case .tool(let tool) = block { return !tool.hidden && tool.computer }
                    return false
                }
                rows.append(.entry(entry, occurrence: occurrence, context: context, turnIntent: nil,
                                   streaming: entryStreaming, canOpenDesktop: entryDesktop))
            case .work(let group):
                itemOffset += group.calls.count
                guard group.hasVisibleCalls else { continue }
                let occurrence = seenEntryIDs[entry.id, default: 0]
                seenEntryIDs[entry.id] = occurrence + 1
                let entryDesktop = allowDesktop && group.calls.contains { !$0.tool.hidden && $0.tool.computer }
                let entryTurnIntent = (index == lastVisibleWorkIndex) ? pane.turnIntent : nil
                rows.append(.entry(entry, occurrence: occurrence, context: context, turnIntent: entryTurnIntent,
                                   streaming: false, canOpenDesktop: entryDesktop))
            }
        }
        if pane.interiorGapFailed && !insertedInteriorGap {
            rows.append(.interiorGap(loading: pane.historyLoading))
        }
        if pane.historyFailed && !pane.interiorGapFailed {
            rows.append(.retryHistory)
        }
        if let approval = pane.approval {
            rows.append(.approval(approval, target: destination))
        }
        if let question = pane.question {
            rows.append(.question(question, target: destination))
        }
        if pane.responsePhase != .idle {
            if pane.responsePhase == .failed {
                rows.append(.failure(pane.failureDetails))
            } else {
                let label = ChatPane.responsePhaseLabel(
                    phase: pane.responsePhase,
                    activeTool: pane.activeTool,
                    turnIntent: pane.turnIntent,
                    delegatedChild: model.selectedSession?.delegatedChild == true
                )
                rows.append(.phase(pane.responsePhase, label: label))
            }
        }
        return rows
    }
}

private struct KiteWarningCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content
            .padding(.leading, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(KitePalette.surface)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(KitePalette.warning)
                    .frame(width: 3)
                    .allowsHitTesting(false)
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(KitePalette.warningBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

struct ApprovalCard: View {
    let model: ClientModel
    let approval: ApprovalInfo
    let target: Destination

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(tr("approval_required"), systemImage: "hand.raised")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(KitePalette.warning)
                Spacer()
                if model.chatAction == .approving {
                    ProgressView().controlSize(.small).tint(KitePalette.running)
                }
            }
            ViewThatFits(in: .vertical) {
                details.fixedSize(horizontal: false, vertical: true)
                ScrollView { details }
            }.frame(maxHeight: 240)
            if approval.id.hasPrefix("rpc-") {
                Text(tr("chat_approval_once_hint")).font(.caption).foregroundStyle(KitePalette.muted)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { choices }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) { choices }
            }.disabled(!model.canRespond(to: approval, for: target))
        }
        .padding(16)
        .modifier(KiteWarningCardModifier())
    }

    private var details: some View {
        let commandShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            if let operation = approval.operation {
                Text(operationLabel(operation))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(KitePalette.text)
            }
            if approval.command == nil && (approval.operation == nil || approval.details.isEmpty) && !approval.prompt.isEmpty {
                Text(approval.prompt)
                    .font(.callout)
                    .foregroundStyle(KitePalette.text)
                    .chatTextActions { approval.prompt }
            } else if let explanation = approval.explanation, !explanation.isEmpty {
                ChatMarkdown(source: explanation)
            }
            if let command = approval.command, !command.isEmpty {
                Text(command)
                    .font(.callout.monospaced())
                    .foregroundStyle(KitePalette.text)
                    .chatTextActions { command }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(KitePalette.toolSurface, in: commandShape)
                    .overlay {
                        commandShape.strokeBorder(KitePalette.line, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
            }
            if let cwd = approval.workingDirectory, !cwd.isEmpty { detail(tr("chat_approval_directory"), value: cwd) }
            ForEach(Array(approval.details.enumerated()), id: \.offset) { _, argument in
                detail(argument.name, value: argument.value)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detail(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(KitePalette.muted)
            Text(value).font(.callout.monospaced()).foregroundStyle(KitePalette.text)
                .chatTextActions { value }
        }
    }

    private enum ApprovalChoiceRole {
        case primary, destructive, secondary
    }

    private var choices: some View {
        ForEach(Array(approval.choices.enumerated()), id: \.offset) { index, choice in
            choiceButton(choice, index: index, role: choiceRole(at: index))
        }
    }

    @ViewBuilder
    private func choiceButton(_ choice: ApprovalChoice, index: Int, role: ApprovalChoiceRole) -> some View {
        let button = Button {
            model.respond(to: approval, choice: index, for: target)
        } label: {
            Text(choiceLabel(choice.label)).fixedSize(horizontal: false, vertical: true)
        }
        switch role {
        case .primary:
            button.buttonStyle(KitePrimaryButtonStyle())
                .accessibilityIdentifier("chat-approval-choice-\(index)")
        case .destructive:
            button.buttonStyle(KiteDestructiveButtonStyle())
                .accessibilityIdentifier("chat-approval-choice-\(index)")
        case .secondary:
            button.buttonStyle(KiteSecondaryButtonStyle())
                .accessibilityIdentifier("chat-approval-choice-\(index)")
        }
    }

    private func choiceRole(at index: Int) -> ApprovalChoiceRole {
        let normalized = approval.choices[index].label
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if normalized == "no"
            || normalized.contains("deny")
            || normalized.contains("reject")
            || normalized.contains("decline")
            || normalized.contains("拒绝") {
            return .destructive
        }
        let isPrimaryAllow = normalized == "yes"
            || normalized == "allow"
            || normalized == "approve"
            || normalized == "allow once"
            || normalized == "允许"
            || normalized == "允许一次"
            || normalized == "批准"
        if isPrimaryAllow {
            return .primary
        }
        let isAnyAllow = normalized.contains("allow")
            || normalized.contains("approve")
            || normalized.contains("允许")
            || normalized.contains("批准")
        if isAnyAllow {
            let hasEarlierAllow = approval.choices[..<index].contains { prior in
                let text = prior.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return text == "yes" || text.contains("allow") || text.contains("approve")
                    || text.contains("允许") || text.contains("批准")
            }
            return hasEarlierAllow ? .secondary : .primary
        }
        return .secondary
    }

    private func choiceLabel(_ label: String) -> String {
        switch label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "yes": return tr(approval.id.hasPrefix("rpc-") ? "chat_approval_allow_once" : "chat_approval_allow")
        case "no": return tr("chat_approval_deny")
        default: return label
        }
    }

    private func operationLabel(_ operation: String) -> String {
        switch operation.lowercased() {
        case "bash", "shell", "terminal": return tr("chat_approval_run_command")
        case "read": return tr("chat_approval_read_file")
        case "create", "write": return tr("chat_approval_write_file")
        case "edit": return tr("chat_approval_edit_file")
        case "remove", "delete": return tr("chat_approval_delete_file")
        case "agent": return tr("chat_approval_delegate")
        default: return operation
        }
    }
}

struct QuestionCard: View {
    let model: ClientModel
    let question: QuestionInfo
    let target: Destination
    @FocusState private var editingAnswer: Bool

    private var request: ChatRequestTarget { ChatRequestTarget(destination: target, request: question.id) }

    var body: some View {
        let draft = model.questionDraft(for: request)
        if !question.fields.isEmpty {
            let last = question.fields.count - 1
            let page = min(draft.page, last)
            let field = question.fields[page]
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(tr("question_required"), systemImage: "questionmark.bubble")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(KitePalette.warning)
                    Spacer()
                    if draft.expanded {
                        if last > 0 {
                            Text(String(format: tr("chat_question_progress"), page + 1, question.fields.count))
                                .font(.caption).monospacedDigit().foregroundStyle(KitePalette.muted)
                        }
                        Button(tr("chat_answer_later")) {
                            editingAnswer = false
                            model.dismissQuestion(request)
                        }
                        .buttonStyle(.link)
                        .foregroundStyle(KitePalette.link)
                        .accessibilityIdentifier("chat-answer-later")
                    } else {
                        Button(tr("chat_go_answer")) { model.reopenQuestion(request) }
                            .buttonStyle(.link)
                            .foregroundStyle(KitePalette.link)
                    }
                }
                if draft.expanded {
                    Text(tr(question.blocking ? "chat_question_blocking_hint" : "chat_question_async_hint"))
                        .font(.caption).foregroundStyle(KitePalette.muted)
                    ViewThatFits(in: .vertical) {
                        answerField(field, draft: draft).fixedSize(horizontal: false, vertical: true)
                        ScrollView { answerField(field, draft: draft) }
                    }.frame(maxHeight: 220).id(field.id)
                        .disabled(!model.canAnswer(request))
                    HStack(spacing: 8) {
                        if page > 0 {
                            Button(tr("chat_question_previous")) {
                                editingAnswer = false
                                model.editQuestion(request) { $0.page = page - 1 }
                            }
                            .buttonStyle(KiteSecondaryButtonStyle())
                            .disabled(!model.canAnswer(request))
                        }
                        Spacer()
                        if model.chatAction == .answering {
                            ProgressView().controlSize(.small).tint(KitePalette.running)
                        }
                        let fieldsToCheck = page == last ? question.fields : [field]
                        Button(tr(page == last ? "submit_answer" : "chat_question_next")) {
                            editingAnswer = false
                            if page == last { model.answerQuestion(question, for: request) }
                            else { model.editQuestion(request) { $0.page = page + 1 } }
                        }
                        .buttonStyle(KitePrimaryButtonStyle())
                        .disabled(!model.canAnswer(request) || fieldsToCheck.contains { draft.value(for: $0).isEmpty })
                        .accessibilityIdentifier(page == last ? "chat-submit-answer" : "chat-next-question")
                    }
                }
            }
            .padding(14)
            .modifier(KiteWarningCardModifier())
        }
    }

    private func answerField(_ field: QuestionFieldInfo, draft: ChatQuestionDraft) -> some View {
        let answer = draft.answers[field.id] ?? ChatQuestionAnswerDraft()
        let optionShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let secretShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            if !field.header.isEmpty { Text(field.header).font(.caption).foregroundStyle(KitePalette.muted) }
            ChatMarkdown(source: field.text)
            ForEach(Array(field.options.enumerated()), id: \.offset) { _, option in
                let selected = answer.selected.contains(option.label)
                Button {
                    model.editQuestion(request) {
                        $0.answers[field.id, default: ChatQuestionAnswerDraft()].select(option.label, multiSelect: field.multiSelect)
                    }
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: selectionSymbol(selected, multiSelect: field.multiSelect))
                            .foregroundStyle(selected ? KitePalette.link : KitePalette.muted)
                        VStack(alignment: .leading, spacing: 3) {
                            ChatMarkdownLabel(source: option.label)
                                .foregroundStyle(KitePalette.text)
                            if !option.description.isEmpty {
                                ChatMarkdownLabel(source: option.description)
                                    .font(.caption)
                                    .foregroundStyle(KitePalette.muted)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.padding(8).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .background(selected ? KitePalette.selected : KitePalette.field, in: optionShape)
                .overlay {
                    optionShape.strokeBorder(selected ? KitePalette.focus : KitePalette.line, lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            if field.options.isEmpty || field.allowOther {
                let value = Binding(
                    get: { model.questionDraft(for: request).answers[field.id]?.custom ?? "" },
                    set: { input in
                        model.editQuestion(request) {
                            $0.answers[field.id, default: ChatQuestionAnswerDraft()].setCustom(input, multiSelect: field.multiSelect)
                        }
                    }
                )
                let title = tr(field.options.isEmpty ? "answer" : "chat_question_custom")
                if field.secret {
                    SecureField(title, text: value)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundStyle(KitePalette.text)
                        .focused($editingAnswer)
                        .focusEffectDisabled()
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .frame(minHeight: 28)
                        .background(KitePalette.field, in: secretShape)
                        .overlay {
                            secretShape.strokeBorder(
                                editingAnswer ? KitePalette.focus : KitePalette.outline,
                                lineWidth: editingAnswer ? 1.5 : 1
                            ).allowsHitTesting(false)
                        }
                } else {
                    TextField(title, text: value, axis: .vertical)
                        .lineLimit(1...4)
                        .focused($editingAnswer)
                        .textFieldStyle(KiteTextFieldStyle(focused: editingAnswer))
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func selectionSymbol(_ selected: Bool, multiSelect: Bool) -> String {
        if multiSelect { return selected ? "checkmark.square.fill" : "square" }
        return selected ? "largecircle.fill.circle" : "circle"
    }
}

private func usageWindowLabel(_ minutes: UInt64?) -> String {
    guard let minutes else { return tr("usage_window") }
    if minutes > 0 && minutes % 1440 == 0 { return String(format: tr("usage_days"), minutes / 1440) }
    if minutes > 0 && minutes % 60 == 0 { return String(format: tr("usage_hours"), minutes / 60) }
    return String(format: tr("usage_minutes"), minutes)
}

private func primaryUsageBucket(_ buckets: [UsageBucketInfo], model: String) -> UsageBucketInfo? {
    if let codex = buckets.first(where: { $0.id == "codex" }) { return codex }
    let lower = model.lowercased()
    if !lower.isEmpty {
        if lower.contains("argon"), let match = buckets.first(where: { $0.id.lowercased().contains("argon") || ($0.name?.lowercased().contains("argon") == true) }) {
            return match
        }
        if lower.contains("claude") || lower.contains("gpt"), let match = buckets.first(where: { $0.id == "3p" || ($0.name?.lowercased().contains("claude") == true) || ($0.name?.lowercased().contains("gpt") == true) }) {
            return match
        }
        if lower.contains("gemini") || lower.contains("orchestrator"), let match = buckets.first(where: { $0.id == "gemini" || (($0.name?.lowercased().contains("gemini") == true) && !($0.name?.lowercased().contains("argon") == true)) }) {
            return match
        }
    }
    return buckets.first
}

func usageSummary(_ usage: AccountUsageInfo, model: String) -> String {
    if usage.status == .notLoaded { return usage.loading ? tr("usage_loading") : "" }
    if usage.status == .failed || usage.stale { return tr("usage_stale_summary") }
    if usage.status == .unavailable { return tr("usage_not_provided") }
    if let bucket = primaryUsageBucket(usage.buckets, model: model) {
        let windows = [bucket.primary, bucket.secondary].compactMap { $0 }
        if !windows.isEmpty {
            return windows.map { String(format: tr("usage_short_remaining"), usageWindowLabel($0.durationMins), $0.remainingPercent) }.joined(separator: " · ")
        }
    }
    if let plan = usage.plan, !plan.isEmpty { return plan }
    return String(format: tr("usage_groups"), usage.buckets.count)
}

struct AccountUsageDetails: View {
    let usage: AccountUsageInfo
    let provider: String?
    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            if usage.status == .failed || usage.stale {
                Text(tr(usage.updatedMs == nil ? "usage_failed" : "usage_stale"))
                    .font(.caption)
                    .foregroundStyle(usage.status == .failed && usage.updatedMs == nil ? KitePalette.error : KitePalette.warning)
            }
            if usage.status == .unavailable {
                Text(tr(unavailableKey)).font(.caption).foregroundStyle(KitePalette.muted)
            }
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(usage.buckets.enumerated()), id: \.offset) { _, bucket in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(bucket.name?.isEmpty == false ? bucket.name! : (bucket.id.isEmpty ? accountUsageProviderName(provider ?? "codex") : bucket.id))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(KitePalette.text)
                        ForEach(Array([bucket.primary, bucket.secondary].compactMap { $0 }.enumerated()), id: \.offset) { _, window in
                            let remaining = min(window.remainingPercent, 100)
                            let used = 100 - remaining
                            VStack(alignment: .leading, spacing: 3) {
                                Text(String(format: tr(usage.stale ? "usage_window_previous" : "usage_window_detail"), usageWindowLabel(window.durationMins), remaining, used))
                                    .font(.caption)
                                    .foregroundStyle(KitePalette.text)
                                ProgressView(value: Double(remaining), total: 100)
                                    .tint(usage.stale ? KitePalette.muted : KitePalette.link)
                                if let resetsAt = window.resetsAt, resetsAt > 0 {
                                    let date = Date(timeIntervalSince1970: TimeInterval(resetsAt))
                                    Text(String(format: tr("usage_resets"), date.formatted(date: .abbreviated, time: .shortened)))
                                        .font(.caption2).foregroundStyle(KitePalette.muted)
                                }
                            }
                        }
                        if bucket.limitReached {
                            Text(tr("usage_limit_reached")).font(.caption).foregroundStyle(KitePalette.warning)
                        }
                        if bucket.spendControlReached {
                            Text(tr("usage_spend_limit")).font(.caption).foregroundStyle(KitePalette.warning)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(KitePalette.toolSurface, in: cardShape)
                    .overlay {
                        cardShape.strokeBorder(KitePalette.line, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
            }
            if let credits = usage.resetCredits {
                Text(String(format: tr("usage_reset_cards"), credits.availableCount))
                    .font(.caption).foregroundStyle(KitePalette.muted)
            }
            if let updatedMs = usage.updatedMs {
                let date = Date(timeIntervalSince1970: TimeInterval(updatedMs) / 1000)
                Text(String(format: tr("usage_updated"), date.formatted(date: .omitted, time: .shortened)))
                    .font(.caption2).foregroundStyle(KitePalette.muted)
            }
        }
    }
    private var unavailableKey: String {
        switch usage.unavailable {
        case .noAccount: return "usage_no_account"
        case .unsupportedAuth: return "usage_auth_unavailable"
        case .noData:
            return provider == "claude" ? "usage_claude_plan_only" : "usage_not_provided"
        default: return "usage_not_provided"
        }
    }
}
