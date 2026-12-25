import SwiftUI

struct ChatPane: View {
    @Bindable var model: ClientModel
    var openDesktop: (() -> Void)?
    var keyboardActive = true
    @State private var findController = ChatFindController()
    @Environment(\.kiteMotion) private var motion

    var body: some View {
        VStack(spacing: 0) {
            ChatTranscriptSection(
                model: model,
                findController: findController,
                openDesktop: openDesktop,
                keyboardActive: keyboardActive
            )
            Rectangle()
                .fill(KitePalette.line)
                .frame(height: 1)
            ChatComposer(model: model, keyboardActive: keyboardActive)
                .background(KitePalette.surface)
        }
        .foregroundStyle(KitePalette.text)
        .background(KitePalette.background)
        .onExitCommand(perform: keyboardActive && findController.isPresented ? {
            withAnimation(motion.micro) {
                findController.dismiss()
            }
        } : nil)
    }
}

private struct ChatTranscriptSection: View {
    let model: ClientModel
    @Bindable var findController: ChatFindController
    var openDesktop: (() -> Void)?
    let keyboardActive: Bool

    @Environment(\.kiteMotion) private var motion
    @State private var turnStops: [ChatTurnStop] = []
    @State private var indexedTimelineVersion: ChatTimelineVersion?
    @State private var bookmarkedIDs: Set<ChatEntry.ID> = []
    @State private var localScrollToID: Row.ID?
    @State private var activeTurnID: ChatEntry.ID?
    @State private var perfMonitor = ChatPerformanceMonitor()

    private enum Row: Identifiable, Equatable {
        case empty(waiting: Bool, loading: Bool)
        case entry(ChatEntry, context: String?, working: Bool, streaming: Bool, canOpenDesktop: Bool)
        case olderHistory(loading: Bool)
        case retryHistory
        case approval(ApprovalInfo, target: Destination)
        case question(QuestionInfo, target: Destination)
        case failure(String)
        case phase(ResponsePhase)

        enum ID: Hashable {
            case empty
            case entry(ChatEntry.ID)
            case olderHistory
            case retryHistory
            case request(ChatRequestTarget)
            case failure
            case phase
        }

        var id: ID {
            switch self {
            case .empty: .empty
            case .entry(let entry, _, _, _, _): .entry(entry.id)
            case .olderHistory: .olderHistory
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
        }
        .onChange(of: keyboardActive) { _, active in
            if !active {
                findController.reset()
                localScrollToID = nil
            }
        }
        .onChange(of: model.questionReopenTarget) { _, target in
            if target != nil {
                findController.noteManualNavigation()
                localScrollToID = nil
            }
        }
        .onChange(of: model.timelineVersion, initial: true) { _, nextVersion in
            handleTimelineVersionChange(nextVersion)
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
        }
    }

    @MainActor
    private func navigateToEntry(_ entryID: ChatEntry.ID) {
        localScrollToID = .entry(entryID)
        if let ownerTurn = ChatTurnIndex.turnID(containing: entryID, in: model.chatEntries, stops: turnStops) {
            activeTurnID = ownerTurn
        }
    }

    @MainActor
    private func triggerLoadOlder(pane: ChatPaneState, destination: Destination) {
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
            ChatTranscriptViewport(
                scope: scope,
                rows: rows,
                contentInset: 12,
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
                estimatedHeight: { row, contentWidth in
                    estimateRowHeight(row, contentWidth: contentWidth)
                },
                onPrewarm: { row in
                    prewarmRow(row)
                },
                onLayoutMetric: layoutMetricHandler,
                metricClock: nil,
                onLayoutPass: nil,
                rowContent: { row, hold in
                    viewportRowView(row: row, hold: hold, loadOlder: loadOlderAction)
                }
            )
            .frame(width: proxy.size.width, height: proxy.size.height)
            .environment(\.chatPerformanceMonitor, perfMonitor)
            .overlay(alignment: .topTrailing) {
                topTrailingControls(pane: pane, entries: entries, rowCount: rows.count)
            }
            .background {
                perfShortcutTrigger(rowCount: rows.count)
            }
            .overlay(alignment: .trailing) {
                turnRailOverlay(
                    viewportSize: proxy.size,
                    bookmarkContext: bookmarkContext,
                    destination: destination
                )
            }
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
        case .entry(let entry, let entryContext, let working, let streaming, let canOpenDesktop):
            ChatEntryRow(
                model: model,
                entry: entry,
                context: entryContext,
                working: working,
                streamingID: streamingMessageID(for: entry, streaming: streaming),
                inspect: hold,
                openDesktop: canOpenDesktop ? openDesktop : nil
            )
        case .olderHistory(let loading):
            Button(tr("load_older_history")) { hold(); loadOlder() }
                .buttonStyle(KiteSecondaryButtonStyle())
                .disabled(loading)
        case .retryHistory:
            Button(tr("retry_history")) { model.command { try await $0.retryHistory() } }
                .buttonStyle(KiteSecondaryButtonStyle())
        case .approval(let approval, let target):
            ApprovalCard(model: model, approval: approval, target: target)
        case .question(let question, let target):
            QuestionCard(model: model, question: question, target: target)
        case .failure(let details):
            ChatTurnFailure(details: details)
        case .phase(let phase):
            HStack(spacing: 8) {
                if phase != .waiting { ProgressView().controlSize(.small).tint(KitePalette.running) }
                Text(phaseLabel(phase))
                    .font(.caption)
                    .foregroundStyle(phase == .waiting ? KitePalette.warning : KitePalette.running)
            }
        }
    }

    @MainActor
    @ViewBuilder
    private func topTrailingControls(pane: ChatPaneState, entries: [ChatEntry], rowCount: Int) -> some View {
        HStack(spacing: 6) {
            ChatPerformanceHUD(monitor: perfMonitor, rowCount: rowCount)
            if pane.historyLoading, !entries.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .tint(KitePalette.running)
                    .allowsHitTesting(false)
            }
            if !findController.isPresented {
                if !entries.isEmpty {
                    ChatFindTriggerButton(keyboardActive: keyboardActive) {
                        withAnimation(motion.micro) {
                            findController.open()
                        }
                    }
                    .disabled(!keyboardActive)
                } else {
                    Button("") {
                        withAnimation(motion.micro) {
                            findController.open()
                        }
                    }
                    .labelsHidden()
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .keyboardShortcut(keyboardActive ? KeyboardShortcut("f", modifiers: [.command, .shift]) : nil)
                }
            }
        }
        .padding(.top, 8)
        .padding(.trailing, 14)
    }

    @MainActor
    private func perfShortcutTrigger(rowCount: Int) -> some View {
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

    @MainActor
    @ViewBuilder
    private func turnRailOverlay(
        viewportSize: CGSize,
        bookmarkContext: String,
        destination: Destination
    ) -> some View {
        if ChatTurnRail.shouldDisplay(stopCount: turnStops.count, viewportSize: viewportSize) {
            ChatTurnRail(
                stops: turnStops,
                activeStopID: activeTurnID,
                bookmarkedIDs: bookmarkedIDs,
                availableHeight: max(0, viewportSize.height - ChatTurnRail.defaultVerticalChromeInset),
                onSelect: { stopID in
                    findController.noteManualNavigation()
                    activeTurnID = stopID
                    localScrollToID = .entry(stopID)
                },
                onToggleBookmark: { stopID in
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
            )
            .padding(.trailing, 14)
            .padding(.top, 44)
            .padding(.bottom, 54)
        }
    }

    private func estimateRowHeight(_ row: Row, contentWidth: CGFloat) -> CGFloat {
        switch row {
        case .entry(let entry, _, _, _, _):
            ChatRowHeightEstimator.estimateEntryHeight(entry, contentWidth: contentWidth)
        case .olderHistory, .retryHistory:
            ChatRowHeightEstimator.olderHistoryButtonHeight
        case .empty:
            ChatRowHeightEstimator.emptyStateHeight
        case .approval:
            ChatRowHeightEstimator.approvalCardDefaultHeight
        case .question:
            ChatRowHeightEstimator.questionCardDefaultHeight
        case .failure(let details):
            ChatRowHeightEstimator.estimateFailureHeight(details, contentWidth: contentWidth)
        case .phase:
            ChatRowHeightEstimator.phaseRowHeight
        }
    }

    private func prewarmRow(_ row: Row) {
        guard case .entry(.message(let item), _, _, let streaming, _) = row,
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

    private func buildRows(
        pane: ChatPaneState,
        destination: Destination,
        context: String?,
        entries: [ChatEntry]
    ) -> [Row] {
        var rows: [Row] = []
        rows.reserveCapacity(entries.count + 5)
        if pane.hasOlderHistory { rows.append(.olderHistory(loading: pane.historyLoading)) }
        if entries.isEmpty, pane.approval == nil, pane.question == nil {
            rows.append(.empty(waiting: pane.historyWaiting, loading: pane.historyLoading))
        }
        let allowDesktop = pane.canOpenDesktop && openDesktop != nil
        for entry in entries {
            let entryWorking: Bool
            let entryStreaming: Bool
            let entryDesktop: Bool
            switch entry {
            case .message(let item):
                entryWorking = false
                entryStreaming = item.id == pane.streamingMessageID
                entryDesktop = allowDesktop && item.blocks.contains { block in
                    if case .tool(let tool) = block { return tool.computer }
                    return false
                }
            case .work(let group):
                entryWorking = pane.working && group.calls.contains { !$0.tool.complete }
                entryStreaming = false
                entryDesktop = allowDesktop && group.calls.contains { $0.tool.computer }
            }
            rows.append(.entry(entry, context: context, working: entryWorking, streaming: entryStreaming, canOpenDesktop: entryDesktop))
        }
        if pane.historyFailed {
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
                rows.append(.phase(pane.responsePhase))
            }
        }
        return rows
    }

    private func phaseLabel(_ phase: ResponsePhase) -> String {
        switch phase {
        case .sending: tr("phase_sending")
        case .thinking: tr("phase_thinking")
        case .tool: tr("phase_tool")
        case .responding: tr("phase_responding")
        case .waiting: tr(model.selectedSession?.delegatedChild == true ? "phase_waiting_parent" : "phase_waiting")
        default: ""
        }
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

struct SkillPicker: View {
    let model: ClientModel
    let target: Destination
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        if model.destination == target, let skills = model.snapshot?.composer.skills {
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
            let matches = skills.available.filter { skill in
                query.isEmpty || (skill.displayName ?? skill.name).localizedCaseInsensitiveContains(query)
                    || skill.description.localizedCaseInsensitiveContains(query)
            }
            let selectedPaths = Set(skills.selected.map(\.path))
            let searchShape = RoundedRectangle(cornerRadius: 9, style: .continuous)
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KitePalette.muted)
                        .accessibilityHidden(true)
                    TextField(tr("search_skills"), text: $search)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundStyle(KitePalette.text)
                        .focused($searchFocused)
                        .focusEffectDisabled()
                        .accessibilityIdentifier("chat-skill-search")
                    if !search.isEmpty {
                        Button {
                            search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(KitePalette.muted)
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .accessibilityLabel(chatExtra("clear_search"))
                    }
                    if skills.loading { ProgressView().controlSize(.small).tint(KitePalette.running) }
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(KitePalette.field, in: searchShape)
                .overlay {
                    searchShape.strokeBorder(
                        searchFocused ? KitePalette.focus : KitePalette.outline,
                        lineWidth: searchFocused ? 1.5 : 1
                    ).allowsHitTesting(false)
                }
                if matches.isEmpty && !skills.loading {
                    Text(chatExtra(query.isEmpty ? "skills_empty" : "skills_no_match"))
                        .font(.callout).foregroundStyle(KitePalette.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(matches, id: \.path) { skill in
                                let selected = selectedPaths.contains(skill.path)
                                Button {
                                    model.selectSkill(skill.path, selected: !selected, for: target)
                                } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(skill.displayName ?? skill.name)
                                                .font(.callout.weight(.medium))
                                                .foregroundStyle(KitePalette.text)
                                            Text(skill.shortDescription ?? skill.description)
                                                .font(.caption)
                                                .foregroundStyle(KitePalette.muted)
                                        }
                                        Spacer(minLength: 8)
                                        if selected {
                                            Image(systemName: "checkmark")
                                                .foregroundStyle(KitePalette.link)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                    .padding(.horizontal, 8).padding(.vertical, 9)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        selected ? KitePalette.selected : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .focusEffectDisabled()
                                .disabled(!model.canChooseSkills)
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                Rectangle()
                                    .fill(KitePalette.line)
                                    .frame(height: 1)
                                    .padding(.horizontal, 8)
                            }
                        }
                    }.scrollBounceBehavior(.basedOnSize)
                }
            }
            .foregroundStyle(KitePalette.text)
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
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
