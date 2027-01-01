import SwiftUI

struct WorkspaceView: View {
    static let sheetWidth: CGFloat = 400
    static let actionTint = KitePalette.linkNS
    private static let harnessMenuImages = NSCache<NSString, NSImage>()

    @Bindable var model: ClientModel
    let openDesktop: () -> Void
    let openLocalHost: () -> Void
    let openSettings: () -> Void
    var openDesktopOperate: (() -> Void)? = nil
    var island: SessionIslandControls? = nil
    @State var editor: HostDraft?
    @State private var navigation = WorkspaceNavigation()
    @State private var newSessionWorktreesExpanded = false
    @State private var swarmLoader = AntigravitySwarmLoader()
    @State private var expandedPanel: WorkspacePage.ID?
    @State private var showingInbox = false
    @State private var sessionSearch = ""
    @State private var showingSearch = false
    @State private var requestsSearchFocus = false
    @State private var searchEditing = false
    @State private var searchFocusFromKeyboard = false
    @State private var listOptionsHovering = false
    @FocusState private var searchButtonFocused: Bool
    @FocusState private var resultsFocused: Bool
    @State private var sessionCursor = PanelRowCursor<WorkspaceSessionKey>()
    @State private var restoreResultsFocus = false
    @State private var sessionFilter: SessionIslandFilter = .all
    @State private var searchFilter: SessionIslandFilter?
    @State private var sessionProvider: String?
    @State private var showingConversation = false
    @State private var opening: WorkspaceSessionKey?
    @State private var openingGeneration: UInt64 = 0
    @State private var openingReturnConversation = false
    @State private var listCache = SessionIslandListCache()
    @State private var lastConversationTrigger: UInt64 = 0
    @State private var lastHandoffTrigger: UInt64 = 0
    @State private var lastControlRoomTrigger: UInt64 = 0
    @State private var chatFindRequestTrigger: UInt64 = 0
    @State private var chatTurnListRequestTrigger: UInt64 = 0
    @State private var chatTurnRailVisible = false
    @State private var chatHasTurns = false
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var measuredHeights: [SessionIslandHeightPart: CGFloat] = [:]
    @State private var heightMeasurementCache = SessionIslandHeightCache()
    @State private var pageFitHeights: [WorkspacePage.ID: CGFloat] = [:]

    private var motion: KiteMotionContext {
        KiteMotionContext(
            enabled: island?.motionEnabled == true,
            reduceMotion: systemReduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
    }

    private var interactive: Bool { island?.isInteractive != false }
    private var allowsPageKeyboard: Bool { interactive && editor == nil && model.pendingHostKey == nil }

    private var canCreateSession: Bool {
        !model.busy && hasStartableHost
    }

    private var hasStartableHost: Bool {
        model.snapshot?.hostConnections.contains {
            $0.connection == .connected && WorkspaceHostResources.canStart($0.resources)
        } == true
    }

    private var hasConnectedHost: Bool {
        model.snapshot?.hostConnections.contains { $0.connection == .connected } == true
    }

    var body: some View {
        let viewingConversation = showingConversation && !showingInbox && opening == nil
            && navigation.top == nil && selectedSessionKey != nil
        let list = resolvedSessionList(viewingConversation: viewingConversation)
        return GeometryReader { geometry in
            workspaceSurface(list, size: geometry.size)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KitePalette.background)
        .tint(KitePalette.link)
        .environment(\.workspaceIsland, island)
        .environment(\.kiteMotion, motion)
        .onChange(of: searchButtonFocused) { _, focused in
            if !focused {
                searchFocusFromKeyboard = false
            } else if NSApp.currentEvent?.type == .keyDown {
                searchFocusFromKeyboard = true
            }
        }
        .sheet(item: hostEditor) { draft in HostEditor(model: model, draft: draft) }
        .sheet(isPresented: trustPresented) {
            if let pending = model.pendingHostKey { TrustSheet(model: model, pending: pending) }
        }
        .onDisappear { model.setViewingConversation(false) }
        .onChange(of: model.navigationRequest?.id, initial: true) { _, _ in
            drainPendingNavigationRequestIfPossible()
        }
        .onChange(of: model.busy) { _, busy in
            if !busy { drainPendingNavigationRequestIfPossible() }
        }
        .onChange(of: opening) { _, current in
            if current == nil { drainPendingNavigationRequestIfPossible() }
        }
        .onChange(of: model.openGeneration) { _, gen in
            if opening != nil && openingGeneration != gen {
                openingGeneration = gen
                opening = nil
            }
        }
        .onChange(of: model.showActiveConversationTrigger, initial: true) { _, trigger in
            guard trigger != lastConversationTrigger else { return }
            lastConversationTrigger = trigger
            guard model.selectedSession != nil else { return }
            if opening != nil {
                model.cancelPendingSessionOpen()
                openingGeneration = model.openGeneration
            }
            showConversation()
        }
        .onChange(of: model.sessionHandoffRequestTrigger, initial: true) { _, trigger in
            guard trigger != lastHandoffTrigger else { return }
            lastHandoffTrigger = trigger
            guard model.connected,
                  !model.busy, hasConnectedHost,
                  let hostId = model.snapshot?.selectedHost,
                  let sessionId = model.snapshot?.selectedSession else { return }
            openPage(.handoff(WorkspaceSessionKey(hostId: hostId, sessionId: sessionId)))
        }
        .onChange(of: model.controlRoomRequestTrigger, initial: true) { _, trigger in
            guard trigger != lastControlRoomTrigger else { return }
            lastControlRoomTrigger = trigger
            openPage(.controlRoom)
        }
        .onChange(of: selectedSessionKey) { _, selection in
            withAnimation(motion.page) {
                navigation.discardPanels(for: selection)
                if expandedPanel?.panelSession != selection { expandedPanel = nil }
            }
        }
        .onChange(of: navigation.pages.map(\.id)) { _, ids in
            let valid = Set(ids)
            pageFitHeights = pageFitHeights.filter { valid.contains($0.key) }
        }
        .onChange(of: list.query.isEmpty) { _, empty in
            if empty { searchFilter = nil }
        }
        .onChange(of: list.providers) { _, providers in
            if let sessionProvider, !providers.contains(sessionProvider) { self.sessionProvider = nil }
        }
        .onPreferenceChange(SessionIslandHeightPreference.self) { incoming in
            heightMeasurementCache.latest = incoming
            // Ignore hidden list preference churn while viewing an active conversation (preferredContentHeight is nil).
            guard usesMeasuredSessionIslandHeights else { return }
            if !Self.heightsMatch(measuredHeights, incoming) {
                measuredHeights = incoming
            }
        }
        .onChange(of: usesMeasuredSessionIslandHeights) { _, active in
            guard active else { return }
            let latest = heightMeasurementCache.latest
            if !Self.heightsMatch(measuredHeights, latest) {
                measuredHeights = latest
            }
        }
        .onPreferenceChange(WorkspacePageFitHeight.self) { incoming in
            var next = pageFitHeights
            var changed = false
            for (key, value) in incoming {
                let quantized = ceil(max(0, value))
                if let existing = next[key], abs(existing - quantized) < 0.5 { continue }
                next[key] = quantized
                changed = true
            }
            if changed {
                pageFitHeights = next
            }
        }
        .onChange(of: preferredContentSize, initial: true) { _, size in
            island?.setPreferredContentSize(width: size.width, height: size.height)
        }
    }

    private var preferredContentSize: WorkspacePanelSize {
        if navigation.top?.id == .newSession && newSessionWorktreesExpanded {
            return WorkspacePanelSize(height: 510)
        }
        guard let top = navigation.top else {
            return WorkspacePanelSize(height: preferredContentHeight)
        }
        switch top.sizing {
        case .fixed(let size):
            return size
        case .fit(let lo, let hi, let width):
            let lastAppliedHeight = island?.preferredContentSize.height
            let measured = pageFitHeights[top.id] ?? lastAppliedHeight ?? hi
            return WorkspacePanelSize(width: width, height: min(hi, max(lo, ceil(measured))))
        }
    }

    private static func heightsMatch(
        _ lhs: [SessionIslandHeightPart: CGFloat],
        _ rhs: [SessionIslandHeightPart: CGFloat]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (key, value) in lhs {
            guard let other = rhs[key], abs(value - other) < 0.5 else { return false }
        }
        return true
    }

    private var usesMeasuredSessionIslandHeights: Bool {
        showingInbox || (!showingConversation && opening == nil)
    }

    private var preferredContentHeight: CGFloat? {
        let parts: [SessionIslandHeightPart]
        if showingInbox {
            parts = [.inboxHeader, .inboxControls, .inboxRows, .workspaceFooter]
        } else if showingConversation || opening != nil {
            return nil
        } else {
            parts = [.listHeader, .listControls, .listRows, .workspaceFooter]
        }
        let heights = parts.compactMap { measuredHeights[$0] }
        guard heights.count == parts.count else { return nil }
        return heights.reduce(0, +)
    }

    private func workspaceSurface(_ list: SessionIslandList, size: CGSize) -> some View {
        let width = size.width
        let height = size.height
        let constrainedHeight: CGFloat? = height > 0 ? height : nil
        let panel = visiblePanel
        let swarmOpen = if case .swarm = panel { true } else { false }
        let preferredLayoutWidth: CGFloat? = island != nil
            ? (preferredContentSize.width ?? island?.preferredContentSize.width).map { max(0, $0 - 24) }
            : nil
        let layoutWidth = max(width, preferredLayoutWidth ?? width)
        let splitWidth = panel != nil && expandedPanel != panel && !showingInbox
            ? WorkspaceNavigation.panelChatWidth(in: layoutWidth) : nil
        let baseVisible = navigation.top == nil || splitWidth != nil
        let conversationVisible = baseVisible && showingConversation && !showingInbox
            && opening == nil && selectedSessionKey != nil
        let viewingConversation = conversationVisible && allowsPageKeyboard
        let chatVisiblyMounted = conversationVisible && island?.presentation != .collapsed
        let listActive = baseVisible && !showingConversation && !showingInbox && allowsPageKeyboard
        let contentWidth = splitWidth ?? (island != nil || navigation.top != nil ? min(width, 444) : width)
        let motion = self.motion
        return ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    workspaceContent(list, listActive: listActive,
                                     chatActive: viewingConversation,
                                     chatVisible: chatVisiblyMounted,
                                     contentWidth: contentWidth,
                                     panel: panel)
                        .offset(x: showingInbox ? (motion.offsets ? KiteMotion.coverOffset : 0) : 0)
                        .opacity(showingInbox ? 0 : 1)
                        .allowsHitTesting(!showingInbox)
                        .accessibilityHidden(showingInbox)
                        .disabled(showingInbox)
                    if showingInbox {
                        inboxPage(keyboardActive: baseVisible && allowsPageKeyboard)
                            .zIndex(1)
                            .transition(.kitePage(offsets: motion.offsets))
                    }
                }
                .clipped()
                VStack(spacing: 0) {
                    Divider().overlay(KitePalette.line)
                    footer
                }
                .measuredForSessionIsland(.workspaceFooter)
                .layoutPriority(1)
            }
            .frame(width: contentWidth, height: baseVisible ? constrainedHeight : nil, alignment: .topLeading)
            .offset(x: baseVisible ? 0 : (motion.offsets ? KiteMotion.coverOffset : 0))
            .opacity(baseVisible ? 1 : 0)
            .allowsHitTesting(baseVisible)
            .accessibilityHidden(!baseVisible)
            .disabled(!baseVisible)
            .environment(\.workspacePageActive, baseVisible && allowsPageKeyboard)
            .environment(\.openChatReadingPage, { page in
                if !showingInbox && baseVisible {
                    openPage(.reading(page))
                }
            })
            .onChange(of: listActive, initial: true) { _, active in
                if active && restoreResultsFocus {
                    restoreResultsFocus = false
                    resultsFocused = true
                }
            }

            ForEach(Array(navigation.pages.enumerated()), id: \.element.id) { index, page in
                let visible = page.id == navigation.top?.id
                let active = visible && allowsPageKeyboard
                let pageSplit = visible ? splitWidth : nil
                let pageWidth = pageSplit != nil ? max(0, layoutWidth - pageSplit!) : width
                pageContent(page, keyboardActive: active)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(KitePalette.background)
                    .overlay(alignment: .leading) {
                        if pageSplit != nil {
                            Rectangle().fill(KitePalette.line).frame(width: 1).allowsHitTesting(false)
                        }
                    }
                    .frame(width: pageWidth, height: constrainedHeight)
                    .clipped()
                    .padding(.leading, pageSplit ?? 0)
                    .frame(width: width, height: constrainedHeight, alignment: .topLeading)
                    .offset(x: visible ? 0 : (motion.offsets ? KiteMotion.coverOffset : 0))
                    .opacity(visible ? 1 : 0)
                    .allowsHitTesting(visible)
                    .accessibilityHidden(!visible)
                    .disabled(!visible)
                    .zIndex(Double(index + 1))
                    .transition(.kitePage(offsets: motion.offsets))
                    .environment(\.workspacePageActive, active)
                    .environment(\.workspacePageID, page.id)
                    .environment(\.openChatReadingPage, { reading in
                        if navigation.top?.id == page.id { openPage(.reading(reading)) }
                    })
                    .environment(\.closeChatReadingPage, { closePage(page.id) })
            }
        }
        .frame(width: width, height: constrainedHeight, alignment: .topLeading)
        .overlay(alignment: .bottom) {
            if let toast = model.workspaceToast {
                workspaceToastBanner(toast)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 48)
                    .transition(.opacity)
                    .zIndex(50)
            }
        }
        .animation(KiteMotion.fade, value: model.workspaceToast)
        .clipped()
        .onChange(of: viewingConversation, initial: true) { _, visible in
            model.setViewingConversation(visible)
        }
        .swarmSessionMonitoring(model: model, session: selectedSessionKey, loader: swarmLoader,
                                active: allowsPageKeyboard && (conversationVisible || (swarmOpen && expandedPanel != panel)),
                                expanded: swarmOpen)
    }

    private var visiblePanel: WorkspacePage.ID? {
        guard let id = navigation.top?.id, id.panelSession?.isSelected(in: model.snapshot) == true else { return nil }
        return id
    }

    private func togglePanel(_ page: WorkspacePage) {
        guard page.id.panelSession?.isSelected(in: model.snapshot) == true else { return }
        if page.id == visiblePanel { closePage(page.id) }
        else { openPage(page) }
    }

    @ViewBuilder
    private func pageContent(_ page: WorkspacePage, keyboardActive: Bool) -> some View {
        let back = { closePage(page.id) }
        let detailChanged: (Bool) -> Void = { detail in
            withAnimation(motion.page) {
                if detail && navigation.pages.contains(where: { $0.id == page.id }) { expandedPanel = page.id }
                else if expandedPanel == page.id { expandedPanel = nil }
            }
        }
        switch page {
        case .newSession:
            SessionEditor(model: model, onBack: back, onWorktreeExpansion: { newSessionWorktreesExpanded = $0 }) {
                completeSessionPage(page.id)
            }
        case .controlRoom:
            ControlRoomView(model: model, onBack: back, openHostResources: { host in
                if navigation.top?.id == page.id { openPage(.resources(host)) }
            })
        case .associatedTasks(let parent):
            AssociatedTaskPage(model: model, parent: parent, onBack: back, onDetailVisibilityChanged: detailChanged) { key in
                if navigation.top?.id == page.id { openSession(key) }
            }
            .environment(\.swarmAnimationEnabled, keyboardActive)
        case .handoff(let key):
            SessionHandoffPage(model: model, source: key, onBack: back) { completeSessionPage(page.id) }
        case .resources(let host):
            WorkspaceHostResourcesPage(model: model, host: host, onBack: back)
        case .releaseArchived(let host):
            WorkspaceReleaseArchivedPage(model: model, host: host, onBack: back)
        case .delete(let target):
            WorkspaceSessionDeletePage(model: model, target: target, onDeletedSelection: returnToListIfEmpty, onBack: back)
        case .rename(let target):
            WorkspaceSessionRenamePage(model: model, target: target, onBack: back)
        case .terminal(let target):
            WorkspaceTerminalPage(model: model, target: target, onBack: back)
        case .swarm(let key):
            SessionSwarmView(model: model, session: key, loader: swarmLoader, keyboardActive: keyboardActive,
                             onDetailVisibilityChanged: detailChanged, onBack: back)
        case .diagnostic(let diagnostic):
            ClientDiagnosticsPage(model: model, diagnostic: diagnostic, onBack: back, onForgetHost: { id in
                if navigation.top?.id == page.id, let host = hostTarget(id) { openPage(.forgetHost(host)) }
            })
        case .forgetHost(let host):
            WorkspaceForgetHostPage(host: host, onBack: back) {
                model.forgetHost(host.id)
                closePage(page.id)
                if case .diagnostic(let diagnostic) = navigation.top {
                    model.dismissDiagnostic(diagnostic)
                    closePage(.diagnostic(diagnostic))
                }
            }
        case .reading(let reading):
            WorkspaceDetailPage(
                title: reading.title,
                fitsContent: reading.sizing.isFit,
                onBack: back,
                accessory: { reading.accessory ?? AnyView(EmptyView()) }
            ) {
                reading.content
            }
        }
    }

    private func openPage(_ page: WorkspacePage) {
        island?.activate()
        if resultsFocused { restoreResultsFocus = true }
        requestsSearchFocus = false
        searchEditing = false
        searchFocusFromKeyboard = false
        resultsFocused = false
        searchButtonFocused = false
        if page.id == .newSession && !navigation.pages.contains(where: { $0.id == .newSession }) {
            newSessionWorktreesExpanded = false
        }
        withAnimation(motion.page) {
            navigation.open(page)
        }
    }

    private func closePage(_ id: WorkspacePage.ID) {
        PanelInboxBackButton.deactivateActiveBackButton()
        pageFitHeights.removeValue(forKey: id)
        withAnimation(motion.page) {
            if expandedPanel == id { expandedPanel = nil }
            navigation.back(from: id)
        }
    }

    private func resolvedSessionList(viewingConversation: Bool) -> SessionIslandList {
        listCache.resolve(
            snapshot: model.snapshot,
            hostAliasesRevision: model.hostAliasesRevision,
            archived: model.showArchived,
            provider: sessionProvider,
            search: sessionSearch,
            viewingConversation: viewingConversation,
            archiveOverrides: model.pendingArchiveOverrides,
            hostAlias: model.hostAlias(for:),
            providerName: HarnessIcon.name(for:),
            hostMatches: model.hostMatches
        )
    }

    private func visibleSessionKeys(in list: SessionIslandList) -> [WorkspaceSessionKey] {
        let filter = activeFilter(list)
        let rows = list.rows(for: filter)
        let groups = projectGroups(for: rows)
        return (groups?.flatMap(\.rows) ?? rows).map(\.id)
    }

    static func shouldReturnToList(
        selectedSession: SessionInfo?,
        isSelectedSessionArchived: Bool,
        showArchived: Bool,
        isOpeningSession: Bool
    ) -> Bool {
        guard !isOpeningSession else { return false }
        guard selectedSession != nil else { return true }
        return !showArchived && isSelectedSessionArchived
    }

    private func showConversation() {
        PanelInboxBackButton.deactivateActiveBackButton()
        pageFitHeights.removeAll()
        withAnimation(motion.page) {
            navigation.reset()
            expandedPanel = nil
            showingInbox = false
            opening = nil
            showingConversation = true
        }
    }

    private func completeSessionPage(_ id: WorkspacePage.ID) {
        if navigation.top?.id == id {
            showConversation()
        } else if navigation.pages.contains(where: { $0.id == id }) {
            PanelInboxBackButton.deactivateActiveBackButton()
            pageFitHeights.removeValue(forKey: id)
            withAnimation(motion.page) {
                navigation.remove(id)
                showingInbox = false
                showingConversation = true
            }
        }
    }

    private func workspaceContent(_ list: SessionIslandList, listActive: Bool, chatActive: Bool, chatVisible: Bool, contentWidth: CGFloat, panel: WorkspacePage.ID?) -> some View {
        let motion = self.motion
        return ZStack {
            VStack(spacing: 0) {
                listHeader(list, keyboardActive: listActive)
                    .measuredForSessionIsland(.listHeader)
                    .layoutPriority(1)
                sessionList(list, keyboardActive: listActive, contentWidth: contentWidth)
            }
            .offset(x: showingConversation ? (motion.offsets ? KiteMotion.coverOffset : 0) : 0)
            .opacity(showingConversation ? 0 : 1)
            .allowsHitTesting(!showingConversation)
            .accessibilityHidden(showingConversation)
            .disabled(showingConversation)

            if showingConversation {
                VStack(spacing: 0) {
                    conversationHeader(contentWidth: contentWidth, panel: panel)
                        .environment(\.swarmAnimationEnabled, chatActive)
                        .layoutPriority(1)
                    if opening != nil && !showingInbox {
                        ProgressView(tr("opening_session"))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .transition(.opacity)
                    } else {
                        if !model.connected { connectionNotice }
                        if let hostID = model.snapshot?.selectedHost,
                           let connection = model.snapshot?.hostConnections.first(where: { $0.hostId == hostID }) {
                            resourceWarning(for: connection)
                        }
                        ChatPane(
                            model: model,
                            openDesktop: openDesktop,
                            keyboardActive: chatActive,
                            isConversationVisible: chatVisible,
                            findRequestTrigger: chatFindRequestTrigger,
                            turnListRequestTrigger: chatTurnListRequestTrigger,
                            onTurnRailStateChange: { railShown, hasTurns in
                                if chatTurnRailVisible != railShown { chatTurnRailVisible = railShown }
                                if chatHasTurns != hasTurns { chatHasTurns = hasTurns }
                            }
                        )
                    }
                }
                .background(KitePalette.background)
                .zIndex(1)
                .transition(.kitePage(offsets: motion.offsets))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onExitCommand(perform: chatActive && panel == nil ? backToSessions : nil)
    }

    private var hostEditor: Binding<HostDraft?> {
        Binding(get: { interactive ? editor : nil }, set: { editor = $0 })
    }

    private var trustPresented: Binding<Bool> {
        Binding(get: { interactive && editor == nil && model.pendingHostKey != nil }, set: { _ in })
    }

    private func listHeader(_ list: SessionIslandList, keyboardActive: Bool) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 2) {
                HStack(spacing: 0) {
                    Image(nsImage: KiteMark.image).renderingMode(.template)
                        .foregroundStyle(KitePalette.text)
                        .frame(width: IconControl.hitSize, height: IconControl.hitSize)
                        .accessibilityLabel("Kite")
                    Spacer(minLength: 3)
                }
                .frame(height: IconControl.hitSize)
                .background { if island != nil { SessionIslandDragHandle() } }
                searchButton(keyboardActive: keyboardActive)
                inboxButton(showsUnreadFallback: true)
                newSessionButton(keyboardActive: keyboardActive)
                islandControls
            }
            if showingSearch {
                searchField(list, keyboardActive: keyboardActive)
                    .transition(.opacity.combined(with: .offset(y: motion.offsets ? -6 : 0)))
            }
        }
        .background {
            // Keep jump-to-running reachable via keyboard shortcut only (⌘⇧J), not as a header button (§2.4 / §3.2).
            if list.runningCount > 0 {
                Button("") {
                    if let key = list.nextRunning(after: list.selected) { openSession(key) }
                }
                .labelsHidden()
                .buttonStyle(.plain)
                .focusable(false)
                .allowsHitTesting(false)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
                .keyboardShortcut(keyboardActive ? KeyboardShortcut("j", modifiers: [.command, .shift]) : nil)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .clipped()
    }

    private func searchButton(keyboardActive: Bool) -> some View {
        Button(action: focusSearch) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
        }
        .buttonStyle(KiteIconButtonStyle(
            active: showingSearch,
            keyboardFocused: searchButtonFocused && searchFocusFromKeyboard
        ))
        .animation(motion.micro, value: showingSearch)
        .focusable(keyboardActive, interactions: .edit)
        .focused($searchButtonFocused)
        .focusEffectDisabled()
        .help(tr("session_island_open_search"))
        .accessibilityLabel(tr("search_sessions"))
        .accessibilityIdentifier("workspace-open-session-search")
        .keyboardShortcut(keyboardActive ? KeyboardShortcut("f") : nil)
    }

    private func searchField(_ list: SessionIslandList, keyboardActive: Bool) -> some View {
        let capsule = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(KitePalette.muted)
                    .accessibilityHidden(true)
                PanelSearchField(
                    text: $sessionSearch,
                    requestsFocus: requestsSearchFocus,
                    active: keyboardActive,
                    onFocus: { requestsSearchFocus = false },
                    onMoveToResults: { focusSearchResults(list) },
                    onClose: { closeSearch(viaKeyboard: true) },
                    onEditingChange: { searchEditing = $0 }
                )
                .frame(maxWidth: .infinity)
                .frame(height: 18)
                if !sessionSearch.isEmpty {
                    Button {
                        sessionSearch = ""
                        requestsSearchFocus = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13, weight: .regular))
                    }
                    .buttonStyle(KiteIconButtonStyle(hitSize: 28, visualSize: 22, cornerRadius: 6))
                    .help(tr("clear_search"))
                    .accessibilityLabel(tr("clear_search"))
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, sessionSearch.isEmpty ? 10 : 2)
            .frame(height: 30)
            .background(KitePalette.field, in: capsule)
            .overlay {
                capsule
                    .strokeBorder(searchEditing ? KitePalette.focus : KitePalette.outline, lineWidth: searchEditing ? 1.5 : 1)
                    .allowsHitTesting(false)
            }

            Button { closeSearch(viaKeyboard: false) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(KiteIconButtonStyle())
            .help(tr("session_island_close_search"))
            .accessibilityLabel(tr("session_island_close_search"))
            .accessibilityIdentifier("workspace-close-session-search")
        }
        .frame(height: IconControl.hitSize)
    }

    private func focusSearch() {
        guard !showingInbox, !showingConversation, navigation.top == nil, allowsPageKeyboard else { return }
        resultsFocused = false
        searchFocusFromKeyboard = false
        searchButtonFocused = false
        withAnimation(motion.page) {
            showingSearch = true
        }
        requestsSearchFocus = true
    }

    private func closeSearch(viaKeyboard: Bool) {
        requestsSearchFocus = false
        searchEditing = false
        sessionSearch = ""
        withAnimation(motion.page) {
            showingSearch = false
        }
        if viaKeyboard {
            searchFocusFromKeyboard = true
            searchButtonFocused = true
        } else {
            searchFocusFromKeyboard = false
            searchButtonFocused = false
            resultsFocused = false
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
    }

    private func focusSearchResults(_ list: SessionIslandList) -> Bool {
        let rows = list.rows(for: activeFilter(list))
        guard let first = (projectGroups(for: rows)?.first?.rows.first ?? rows.first)?.id else { return false }
        sessionCursor.start(at: first)
        resultsFocused = true
        return true
    }

    private func inboxButton(showsUnreadFallback: Bool) -> some View {
        let pending = model.pendingActionCount
        let unread = model.unreadTotal
        let showsUnread = showsUnreadFallback && pending == 0 && unread > 0
        let badgeCount = pending > 0 ? pending : (showsUnread ? unread : 0)
        let badgeFill = pending > 0 ? KitePalette.warning : KitePalette.link
        let badgeForeground = pending > 0 ? KitePalette.onWarning : KitePalette.background
        let summary: String = if pending > 0 {
            String(format: tr("inbox_pending_banner"), pending)
        } else if showsUnread {
            String(format: tr("session_unread_count_a11y"), unread)
        } else {
            tr("inbox_empty_pending")
        }
        return Button {
            island?.activate()
            if let panel = visiblePanel { closePage(panel) }
            model.setViewingConversation(false)
            if resultsFocused { restoreResultsFocus = true }
            requestsSearchFocus = false
            resultsFocused = false
            withAnimation(motion.page) {
                showingInbox = true
            }
        } label: {
            Image(systemName: "tray")
                .font(.system(size: 13, weight: .medium))
        }
        .buttonStyle(KiteIconButtonStyle())
        .overlay(alignment: .topTrailing) {
            if badgeCount > 0 {
                let text = SessionIslandController.badgeText(count: badgeCount)
                Text(text)
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .contentTransition(.numericText())
                    .foregroundStyle(badgeForeground)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 14, minHeight: 14)
                    .background(badgeFill, in: Capsule())
                    .offset(x: 0, y: 1)
                    .allowsHitTesting(false)
                    .animation(motion.micro, value: badgeCount)
            }
        }
        .help("\(tr("inbox_open")) · \(summary)")
        .accessibilityLabel(tr("inbox_title"))
        .accessibilityValue(summary)
        .accessibilityIdentifier("workspace-inbox-button")
    }

    private func newSessionButton(keyboardActive: Bool) -> some View {
        let resourceHint = hasConnectedHost && !hasStartableHost ? tr("resource_new_sessions_paused") : ""
        return Button { openPage(.newSession) } label: {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 12, weight: .semibold))
        }
        .buttonStyle(NewSessionActionButtonStyle())
        .keyboardShortcut(keyboardActive ? KeyboardShortcut("n", modifiers: .command) : nil)
        .help(tr("new_session_shortcut"))
        .accessibilityLabel(tr("new_session"))
        .accessibilityHint(resourceHint)
        .accessibilityIdentifier("workspace-new-session")
        .disabled(!canCreateSession)
    }

    private func inboxPage(keyboardActive: Bool) -> some View {
        VStack(spacing: 0) {
            inboxHeader(keyboardActive: keyboardActive).measuredForSessionIsland(.inboxHeader)
            InboxView(model: model, keyboardActive: keyboardActive, onBack: closeInbox) { key, noticeId in
                openSession(key, noticeId: noticeId, markSessionRead: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KitePalette.background)
    }

    private func inboxHeader(keyboardActive: Bool) -> some View {
        let back = tr(showingConversation ? "session_island_inbox_back_to_chat" : "back_to_sessions")
        return HStack(spacing: 6) {
            PanelInboxBackButton(
                label: back, enabled: navigation.top == nil, autoFocus: keyboardActive,
                close: closeInbox
            )
            .frame(width: IconControl.hitSize, height: IconControl.hitSize)
            Text(tr("inbox_title"))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(KitePalette.text)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, minHeight: IconControl.hitSize, alignment: .leading)
                .background { if island != nil { SessionIslandDragHandle() } }
            if opening != nil { ProgressView().controlSize(.small) }
            islandControls
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func closeInbox() {
        if opening != nil {
            model.cancelPendingSessionOpen()
            openingGeneration = model.openGeneration
            opening = nil
        }
        PanelInboxBackButton.deactivateActiveBackButton()
        withAnimation(motion.page) {
            showingInbox = false
        }
    }

    private func backToSessions() {
        if let panel = visiblePanel { closePage(panel) }
        model.cancelPendingSessionOpen()
        openingGeneration = model.openGeneration
        withAnimation(motion.page) {
            showingConversation = false
            opening = nil
        }
    }

    private func conversationHeader(contentWidth: CGFloat, panel: WorkspacePage.ID?) -> some View {
        let desktopStreaming = model.snapshot?.desktop.status == .streaming
        let isWideSingleRow = contentWidth >= 600
        let selectedHost = model.selectedHost
        let selectedSession = model.selectedSession
        let hostConnection = selectedHost.flatMap { host in
            model.snapshot?.hostConnections.first { $0.hostId == host.id }
        }
        let hostName = selectedHost.map { model.displayName(for: $0) }
        let infoDetails: SessionInfoDetails? = if opening == nil, let host = selectedHost, let connection = hostConnection, let session = selectedSession {
            SessionInfoDetails(model: model, host: host, connection: connection, session: session)
        } else {
            nil
        }
        let headerStatus: SessionVisualStatus = infoDetails?.visualStatus ?? .none
        let historySyncing = model.chatPaneState.historyLoading
        let canRenameSelected = opening == nil && model.connected && !model.busy && selectedHost != nil && selectedSession != nil
        let renameHandler: ((String) async throws -> Void)? = if let host = selectedHost, let session = selectedSession {
            { newTitle in
                try await model.renameSession(hostId: host.id, sessionId: session.id, title: newTitle)
            }
        } else {
            nil
        }

        return Group {
            if isWideSingleRow {
                HStack(spacing: 4) {
                    backToSessionsButton
                    WorkspaceConversationTitle(
                        title: conversationTitle,
                        provider: opening == nil ? selectedSession?.provider : nil,
                        status: headerStatus,
                        subtitle: opening == nil ? hostName : nil,
                        infoDetails: infoDetails,
                        canRename: canRenameSelected,
                        onRename: renameHandler,
                        onOpenHandoffSource: { key in openSession(key) },
                        onOpenHostSettings: { hostID in editHost(hostID) },
                        canInspect: opening == nil && selectedSession != nil
                    )
                    .id(selectedSessionKey)
                    .layoutPriority(1)
                    Spacer(minLength: 8)
                        .frame(height: IconControl.hitSize)
                        .background { if island != nil { SessionIslandDragHandle() } }
                    conversationActionSlots(panel: panel, desktopStreaming: desktopStreaming)
                    islandControls
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            } else {
                // Compact 2-row header for narrow widths (<600pt, total height <= 76pt per §3.1).
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 4) {
                        backToSessionsButton
                        WorkspaceConversationTitle(
                            title: conversationTitle,
                            provider: opening == nil ? selectedSession?.provider : nil,
                            status: headerStatus,
                            subtitle: nil,
                            infoDetails: infoDetails,
                            canRename: canRenameSelected,
                            onRename: renameHandler,
                            onOpenHandoffSource: { key in openSession(key) },
                            onOpenHostSettings: { hostID in editHost(hostID) },
                            canInspect: opening == nil && selectedSession != nil
                        )
                        .id(selectedSessionKey)
                        .layoutPriority(1)
                        islandControls
                    }
                    HStack(spacing: 4) {
                        if opening == nil, let hostName, !hostName.isEmpty {
                            Text(hostName)
                                .font(.system(size: 12))
                                .foregroundStyle(KitePalette.muted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.leading, 8)
                        }
                        Spacer(minLength: 8)
                            .frame(height: 30)
                            .background { if island != nil { SessionIslandDragHandle() } }
                        conversationActionSlots(panel: panel, desktopStreaming: desktopStreaming)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 2)
            }
        }
        .background(alignment: .bottom) {
            if historySyncing {
                ChatHeaderSyncProgressBar()
            } else {
                Rectangle()
                    .fill(KitePalette.line)
                    .frame(height: 0.5)
                    .allowsHitTesting(false)
            }
        }
    }

    private var backToSessionsButton: some View {
        let otherUnread = model.otherSessionsUnreadCount(excluding: selectedSessionKey)
        return WorkspaceBackToSessionsButton(unreadCount: otherUnread, action: backToSessions)
    }

    /// Strict §3.2 desktop action slots (≤5 icons total): [Inbox? (count>0)] [Tasks?] [Swarm?] [Desktop] [⋯]
    @ViewBuilder
    private func conversationActionSlots(panel: WorkspacePage.ID?, desktopStreaming: Bool) -> some View {
        HStack(spacing: 2) {
            if model.inboxBadgeCount > 0 {
                inboxButton(showsUnreadFallback: false)
            }
            if opening == nil, let key = selectedSessionKey {
                if let group = AssociatedTasks(parent: key, in: model.snapshot), group.hasContent {
                    AssociatedTaskButton(activeCount: group.activeCount, open: panel == .associatedTasks(key)) {
                        togglePanel(.associatedTasks(key))
                    }
                }
                SessionSwarmButton(model: model, session: key, loader: swarmLoader, open: panel == .swarm(key)) {
                    togglePanel(.swarm(key))
                }
            }
            conversationDesktopButton(streaming: desktopStreaming)
            if opening == nil, let key = selectedSessionKey {
                WorkspaceNativeMenu(
                    title: tr("session_actions"), symbol: "ellipsis.circle", identifier: "chat-session-actions",
                    tint: KitePalette.mutedNS
                ) { conversationMenu(for: key) }
                .frame(width: IconControl.hitSize, height: IconControl.hitSize)
            }
        }
    }

    private var selectedSessionKey: WorkspaceSessionKey? {
        guard let state = model.snapshot, let host = state.selectedHost, let session = state.selectedSession else { return nil }
        return WorkspaceSessionKey(hostId: host, sessionId: session)
    }

    private var conversationTitle: String {
        guard opening == nil else { return tr("opening_session") }
        guard let title = model.selectedSession?.title, !title.isEmpty else { return tr("untitled_session") }
        return title
    }

    private func conversationDesktopButton(streaming: Bool) -> some View {
        Button(action: openDesktop) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "display")
                    .font(.system(size: 13, weight: .medium))
                if streaming {
                    Circle()
                        .fill(model.desktopOperating ? KitePalette.warning : KitePalette.running)
                        .frame(width: 7, height: 7)
                        .offset(x: 3, y: -2)
                }
            }
        }
        .buttonStyle(KiteIconButtonStyle())
        .help(tr(streaming ? "focus_desktop_shortcut" : "open_desktop_shortcut"))
        .accessibilityLabel(tr("open_desktop"))
        .accessibilityIdentifier("chat-open-desktop")
        .disabled(!model.connected || opening != nil || model.busy)
        .contextMenu {
            if let openDesktopOperate {
                Button(tr(model.desktopOperating ? "desktop_watch_now" : "desktop_operate_now"), action: openDesktopOperate)
                    .disabled(!model.connected || opening != nil || model.busy)
            }
        }
    }

    private func conversationMenu(for key: WorkspaceSessionKey) -> [WorkspaceMenuItem] {
        guard let state = model.snapshot, key.isSelected(in: state), let session = model.selectedSession else { return [] }
        let archiving = model.isArchiving(key)
        let effectiveArchived = model.effectiveArchived(for: key, session: session)
        let connected = model.connected && !model.busy && !archiving
        let pauseAgentID: String? = if let agentID = state.selectedAgent,
                                       state.agents.first(where: { $0.id == agentID })?.canPause == true {
            agentID
        } else {
            nil
        }
        let terminal = WorkspaceTerminalTarget(session: key, state: state)
        return WorkspaceConversationMenuBuilder.build(
            state: WorkspaceConversationMenuState(
                connected: connected,
                canHandoff: connected && hasConnectedHost && !effectiveArchived,
                archived: effectiveArchived,
                canPause: pauseAgentID != nil,
                isPaused: state.agentPause == .paused,
                hasTerminal: terminal != nil,
                showTurnsAndBookmarks: !chatTurnRailVisible && chatHasTurns
            ),
            actions: WorkspaceConversationMenuActions(
                onFind: { chatFindRequestTrigger &+= 1 },
                onTurnsAndBookmarks: { chatTurnListRequestTrigger &+= 1 },
                onHandoff: {
                    guard key.isSelected(in: model.snapshot), model.connected, !model.busy, !model.isArchiving(key),
                          !model.isSelectedSessionArchived else { return }
                    openPage(.handoff(key))
                },
                onTogglePause: {
                    guard let agentID = pauseAgentID,
                          key.isSelected(in: model.snapshot),
                          model.snapshot?.selectedAgent == agentID,
                          model.connected else { return }
                    let currentlyPaused = model.snapshot?.agentPause == .paused
                    model.command { core in
                        let latest = try core.snapshot()
                        guard key.isSelected(in: latest), latest.selectedAgent == agentID,
                              latest.agents.first(where: { $0.id == agentID })?.canPause == true else { return }
                        try await core.setAgentPaused(hostId: key.hostId, agentId: agentID, paused: !currentlyPaused)
                    }
                },
                onTerminal: {
                    if let terminal, terminal.matches(model.snapshot) {
                        openPage(.terminal(terminal))
                    }
                },
                onToggleArchive: { setArchived(!effectiveArchived, for: key) },
                onDelete: { requestDeletion(key) }
            )
        )
    }

    private var islandControls: some View {
        WorkspaceIslandButtons(island: island)
    }

    private func activeFilter(_ list: SessionIslandList) -> SessionIslandFilter {
        if model.showArchived { return .all }
        if !list.query.isEmpty { return searchFilter ?? .all }
        return sessionFilter
    }

    private func selectFilter(_ filter: SessionIslandFilter, in list: SessionIslandList) {
        if list.query.isEmpty { sessionFilter = filter }
        else { searchFilter = filter }
    }

    private func sessionList(_ list: SessionIslandList, keyboardActive: Bool, contentWidth: CGFloat) -> some View {
        let filter = activeFilter(list)
        let rows = list.rows(for: filter)
        let groups = projectGroups(for: rows)
        let resultKeys = (groups?.flatMap(\.rows) ?? rows).map(\.id)
        let availableRowWidth = max(0, contentWidth - 16)
        return VStack(spacing: 0) {
            VStack(spacing: 0) {
                statusFilters(list, active: filter, keyboardActive: keyboardActive).padding(.bottom, 8)
                if !hasStartableHost, let connection = blockedHostForNewSessions {
                    resourceWarning(for: connection)
                }
            }
            .measuredForSessionIsland(.listControls)
            .layoutPriority(1)
            PanelResultList(
                rows: resultKeys,
                cursor: $sessionCursor,
                focus: $resultsFocused,
                allowsKeyboardFocus: keyboardActive,
                canOpen: !model.busy,
                label: tr("panel_session_results"),
                open: { openSession($0) },
                escape: showingSearch ? focusSearch : nil
            ) { focusedRow in
                if rows.isEmpty {
                    emptyList(searching: !list.query.isEmpty || model.showArchived || sessionProvider != nil || filter != .all)
                } else {
                    sessionRows(rows, groups: groups, list: list, focusedRow: focusedRow, availableRowWidth: availableRowWidth)
                }
            }
        }
    }

    private var blockedHostForNewSessions: HostConnectionInfo? {
        guard let state = model.snapshot else { return nil }
        let blocked = state.hostConnections.filter {
            $0.connection == .connected && WorkspaceHostResources.warning($0.resources) != nil
        }
        return blocked.first { $0.hostId == state.selectedHost } ?? blocked.first
    }

    @ViewBuilder
    private func resourceWarning(for connection: HostConnectionInfo) -> some View {
        if connection.connection == .connected,
           let warning = WorkspaceHostResources.warning(connection.resources),
           let host = hostTarget(connection.hostId) {
            WorkspaceResourceWarning(warning: warning) { openPage(.resources(host)) }
                .padding(.horizontal, 12)
                .padding(.bottom, 7)
        }
    }

    private func statusFilters(_ list: SessionIslandList, active: SessionIslandFilter, keyboardActive: Bool) -> some View {
        let runningCount = list.count(for: .running)
        let pendingCount = list.count(for: .pending)
        let options: [PanelFilterOption<SessionIslandFilter>] = [
            PanelFilterOption(
                id: .all,
                label: tr("session_filter_all"),
                count: nil,
                identifier: "workspace-filter-all"
            ),
            PanelFilterOption(
                id: .running,
                label: tr("session_filter_running"),
                count: runningCount > 0 ? runningCount : nil,
                identifier: "workspace-filter-running"
            ),
            PanelFilterOption(
                id: .pending,
                label: tr("session_filter_pending"),
                count: pendingCount > 0 ? pendingCount : nil,
                identifier: "workspace-filter-pending"
            )
        ]
        return HStack(alignment: .center, spacing: 8) {
            if model.showArchived {
                HStack(spacing: 6) {
                    Text(tr("session_archived_banner"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(KitePalette.text)
                    Text("·")
                        .font(.system(size: 12))
                        .foregroundStyle(KitePalette.muted)
                        .accessibilityHidden(true)
                    Button(tr("session_archived_back")) {
                        model.showArchived = false
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(KitePalette.link)
                    .accessibilityIdentifier("workspace-archived-back")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                PanelFilterStrip(
                    options: options,
                    selection: active,
                    scrolls: true,
                    allowsKeyboardFocus: keyboardActive
                ) {
                    selectFilter($0, in: list)
                }
            }
            listOptions(list)
        }
        .padding(.horizontal, 12)
        .frame(height: IconControl.hitSize)
    }

    private func listOptions(_ list: SessionIslandList) -> some View {
        let providers = list.providers.sorted {
            HarnessIcon.name(for: $0).localizedStandardCompare(HarnessIcon.name(for: $1)) == .orderedAscending
        }
        let platform = sessionProvider.map(HarnessIcon.name(for:)) ?? tr("session_island_all_harnesses")
        let hasActiveOption = sessionProvider != nil || model.groupByProject || model.showArchived
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Menu {
            Picker(tr("session_island_all_harnesses"), selection: $sessionProvider) {
                Label(tr("session_island_all_harnesses"), systemImage: "square.grid.2x2").tag(String?.none)
                ForEach(providers, id: \.self) { provider in
                    Label { Text(HarnessIcon.name(for: provider)) } icon: { harnessMenuIcon(for: provider) }
                        .tag(Optional(provider))
                }
            }
            .pickerStyle(.inline)
            Divider()
            Toggle(isOn: $model.groupByProject) {
                Label(tr("group_by_project"), systemImage: "folder")
            }
            .accessibilityIdentifier("workspace-group-by-project")
            Menu(tr("session_sort")) {
                sortOption("sort_newest", order: .newest)
                sortOption("sort_oldest", order: .oldest)
                sortOption("sort_activity", order: .recentActivity)
                sortOption("sort_title", order: .title)
            }
            Divider()
            Toggle(isOn: $model.showArchived) {
                Label(tr("archived_sessions"), systemImage: "archivebox")
            }
            if model.unreadTotal > 0 {
                Divider()
                Button {
                    model.markAllNotificationsRead()
                } label: {
                    Label(tr("inbox_mark_all_read"), systemImage: "checkmark.circle")
                }
                .accessibilityIdentifier("workspace-mark-all-read")
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(hasActiveOption ? KitePalette.link : (listOptionsHovering ? KitePalette.text : KitePalette.muted))
                .frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 28, height: 28)
        .background(listOptionsHovering ? KitePalette.iconHover : (hasActiveOption ? KitePalette.selected : .clear), in: shape)
        .contentShape(shape)
        .onHover { listOptionsHovering = $0 }
        .help("\(tr("session_island_list_options")) · \(platform)")
        .accessibilityLabel(tr("session_island_list_options"))
        .accessibilityValue(platform)
        .accessibilityIdentifier("workspace-list-options")
    }

    private func harnessMenuIcon(for provider: String) -> Image {
        let key = provider as NSString
        if let cached = Self.harnessMenuImages.object(forKey: key) { return Image(nsImage: cached) }
        let renderer = ImageRenderer(content: HarnessIcon(provider: provider, size: 14))
        renderer.scale = 2
        guard let image = renderer.nsImage else { return Image(systemName: "cpu") }
        image.isTemplate = false
        Self.harnessMenuImages.setObject(image, forKey: key)
        return Image(nsImage: image)
    }

    private func projectGroups(for rows: [SessionIslandSession]) -> [SessionProjectGroup<SessionIslandSession>]? {
        guard model.groupByProject else { return nil }
        return SessionProjectGrouper.group(rows, otherTitle: tr("project_group_other"), workspaceOf: { $0.session.gitWorkspace })
    }

    private func sessionRows(
        _ rows: [SessionIslandSession],
        groups: [SessionProjectGroup<SessionIslandSession>]?,
        list: SessionIslandList,
        focusedRow: WorkspaceSessionKey?,
        availableRowWidth: CGFloat
    ) -> some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            if let groups {
                ForEach(groups) { group in
                    HStack(spacing: 5) {
                        Text(group.title).fontWeight(.semibold).lineLimit(1)
                        Spacer(minLength: 0)
                        Text("\(group.rows.count)").monospacedDigit()
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(KitePalette.muted)
                    .padding(.horizontal, 12)
                    .padding(.top, group.id == groups.first?.id ? 4 : 12)
                    .padding(.bottom, 2)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                    ForEach(group.rows) { row in
                        sessionRow(row, list: list, focused: focusedRow == row.id, availableRowWidth: availableRowWidth)
                    }
                }
            } else {
                ForEach(rows) { row in
                    sessionRow(row, list: list, focused: focusedRow == row.id, availableRowWidth: availableRowWidth)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        .measuredForSessionIsland(.listRows)
    }

    private func sessionRow(
        _ row: SessionIslandSession,
        list: SessionIslandList,
        focused: Bool,
        availableRowWidth: CGFloat
    ) -> some View {
        SessionIslandRow(
            model: model,
            row: row,
            selected: list.selected == row.id,
            viewing: list.visibleSession == row.id,
            archiving: model.isArchiving(row.id),
            canHandoff: !model.busy && hasConnectedHost,
            open: { openSession(row.id) },
            markRead: { model.markSessionNotificationsRead(hostId: row.id.hostId, sessionId: row.id.sessionId) },
            rename: { requestRename(row.id) },
            handoff: { openPage(.handoff(row.id)) },
            archive: { setArchived(!row.effectiveArchived, for: row.id, in: list) },
            delete: { requestDeletion(row.id) },
            keyboardFocused: focused,
            managesRowFocus: true,
            showsHost: list.showsHostLabel,
            hostLabel: row.hostLabel,
            availableRowWidth: availableRowWidth
        )
        .id(row.id)
    }

    private func requestRename(_ key: WorkspaceSessionKey) {
        guard !model.busy, key.isAvailable(in: model.snapshot), let session = key.session(in: model.snapshot),
              let host = hostTarget(key.hostId) else { return }
        openPage(.rename(WorkspaceSessionRename(key: key, currentTitle: session.title, hostName: host.name)))
    }

    private func requestDeletion(_ key: WorkspaceSessionKey) {
        guard !model.busy, key.isAvailable(in: model.snapshot), let session = key.session(in: model.snapshot),
              let host = hostTarget(key.hostId) else { return }
        let title = session.title.isEmpty ? tr("untitled_session") : session.title
        openPage(.delete(WorkspaceSessionDeletion(key: key, title: title, hostName: host.name)))
    }

    private func setArchived(_ archived: Bool, for key: WorkspaceSessionKey, in providedList: SessionIslandList? = nil) {
        guard !model.busy, !model.isArchiving(key), key.isAvailable(in: model.snapshot) else { return }
        let wasSelected = key.isSelected(in: model.snapshot)
        let wasShowingConversation = showingConversation
        let viewingConversation = showingConversation && !showingInbox && opening == nil
            && navigation.top == nil && selectedSessionKey != nil
        let currentList = providedList ?? resolvedSessionList(viewingConversation: viewingConversation)
        let nextCandidate: WorkspaceSessionKey? = if archived && wasSelected {
            SessionIslandList.nextSessionAfterRemoving(
                key,
                in: visibleSessionKeys(in: currentList),
                excluding: model.archivingKeys
            )
        } else {
            nil
        }

        let startOpenGen = model.openGeneration
        let startDestGen = model.currentDestinationGeneration
        guard let archiveTask = model.startArchiveSession(key, archived: archived) else { return }

        let expectedOpenGenAfterSwitch: UInt64
        if archived && wasSelected {
            if let nextCandidate {
                if wasShowingConversation {
                    openSession(nextCandidate, returnToConversationOnFailure: false)
                } else {
                    selectSessionInBackground(nextCandidate)
                }
                expectedOpenGenAfterSwitch = model.openGeneration
            } else {
                expectedOpenGenAfterSwitch = startOpenGen
                if wasShowingConversation {
                    withAnimation(motion.page) {
                        showingConversation = false
                    }
                }
            }
        } else {
            expectedOpenGenAfterSwitch = startOpenGen
        }

        Task { @MainActor in
            let outcome = await archiveTask.value
            let userNavigatedDuringArchive = model.openGeneration != expectedOpenGenAfterSwitch
                || (!wasSelected && model.currentDestinationGeneration != startDestGen)
            guard !userNavigatedDuringArchive else { return }
            switch outcome {
            case .completed, .failed, .timedOut:
                if archived && wasSelected {
                    returnToListIfEmpty()
                }
            case .ignored:
                break
            }
        }
    }

    private func selectSessionInBackground(_ key: WorkspaceSessionKey) {
        guard !model.busy else { return }
        let gen = model.beginSessionOpen(for: key)
        openingGeneration = gen
        opening = nil
        Task { @MainActor in
            _ = await model.openSessionWithOutcome(key, generation: gen)
        }
    }

    private func returnToListIfEmpty() {
        guard Self.shouldReturnToList(
            selectedSession: model.selectedSession,
            isSelectedSessionArchived: model.isSelectedSessionArchived,
            showArchived: model.showArchived,
            isOpeningSession: opening != nil
        ) else { return }
        withAnimation(motion.page) {
            showingConversation = false
        }
    }

    private func drainPendingNavigationRequestIfPossible() {
        guard !model.busy, let request = model.navigationRequest else { return }
        model.consumeNavigationRequest(request.id)
        openSession(request.session, noticeId: request.noticeId, markSessionRead: true)
    }

    private func openSession(
        _ key: WorkspaceSessionKey,
        noticeId: String? = nil,
        markSessionRead: Bool = true,
        returnToConversationOnFailure: Bool? = nil
    ) {
        guard !model.busy else { return }
        if opening == key { return }
        island?.activate()
        // Spec §2.1 / §2.3: Clear unread BEFORE and independently of open succeeding.
        if markSessionRead {
            model.markSessionNotificationsRead(hostId: key.hostId, sessionId: key.sessionId)
        }
        if let noticeId, !noticeId.isEmpty {
            model.acknowledgeNotificationRead(id: noticeId)
        }
        if let returnToConversationOnFailure {
            openingReturnConversation = returnToConversationOnFailure
        } else if opening == nil {
            openingReturnConversation = showingConversation
            if !showingConversation && !showingInbox { restoreResultsFocus = resultsFocused }
        }
        let from = navigation.top?.id
        requestsSearchFocus = false
        resultsFocused = false
        let gen = model.beginSessionOpen(for: key)
        openingGeneration = gen
        opening = key
        if !showingInbox {
            withAnimation(motion.page) {
                showingConversation = true
            }
        }
        Task { @MainActor in
            let outcome = await model.openSessionWithOutcome(key, generation: gen)
            guard outcome != .superseded, openingGeneration == gen else { return }
            opening = nil
            if outcome == .opened {
                if navigation.top?.id == from {
                    showConversation()
                } else {
                    if let from { pageFitHeights.removeValue(forKey: from) }
                    withAnimation(motion.page) {
                        if let from { navigation.remove(from) }
                        showingConversation = true
                        showingInbox = false
                    }
                }
            } else {
                let shouldLeaveConversation = Self.shouldReturnToList(
                    selectedSession: model.selectedSession,
                    isSelectedSessionArchived: model.isSelectedSessionArchived,
                    showArchived: model.showArchived,
                    isOpeningSession: false
                )
                withAnimation(motion.page) {
                    showingConversation = shouldLeaveConversation ? false : openingReturnConversation
                }
                if outcome == .missing || (noticeId != nil && key.session(in: model.snapshot) == nil) {
                    model.showWorkspaceToast(tr("session_missing_marked_read"))
                } else if outcome == .timedOut {
                    model.showWorkspaceToast(tr("session_open_timed_out"))
                }
            }
        }
    }

    private func workspaceToastBanner(_ message: String) -> some View {
        let shape = Capsule()
        return Button {
            model.dismissWorkspaceToast()
        } label: {
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(KitePalette.text)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(KitePalette.surface, in: shape)
                .overlay {
                    shape.strokeBorder(KitePalette.outline, lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.35), radius: 12, x: 0, y: 4)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workspace-toast")
    }

    private func emptyList(searching: Bool) -> some View {
        VStack(spacing: 14) {
            Image(systemName: searching ? "magnifyingglass" : "bubble.left.and.bubble.right")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(KitePalette.muted)
            if model.snapshot?.initialized != true {
                if model.nativeError != nil {
                    Button(tr("retry")) { Task { await model.initialize() } }
                        .buttonStyle(KitePrimaryButtonStyle())
                } else { ProgressView(tr("initializing_identity")) }
            } else {
                Text(tr(searching ? "no_session_matches" : "no_sessions"))
                    .font(.headline)
                    .foregroundStyle(KitePalette.text)
                if !searching {
                    Text(tr("session_list_hint"))
                        .font(.callout)
                        .foregroundStyle(KitePalette.muted)
                        .multilineTextAlignment(.center)
                    if canCreateSession {
                        Button(tr("new_session")) { openPage(.newSession) }
                            .buttonStyle(KitePrimaryButtonStyle())
                    } else if model.snapshot?.connection == .connecting || model.recovering || model.snapshot?.connection == .awaitingTrust {
                        ProgressView(tr(model.recovering ? "reconnecting" : model.snapshot?.connection == .awaitingTrust ? "awaiting_trust" : "connecting"))
                        Button(tr("disconnect")) { model.disconnect() }
                            .buttonStyle(KiteSecondaryButtonStyle())
                    } else if model.connected {
                        EmptyView()
                    } else if let host = model.selectedHost {
                        if model.snapshot?.failure?.kind == .hostKeyChanged {
                            Button(tr("forget_host_key")) { requestForgetHost(host.id) }
                                .buttonStyle(KiteSecondaryButtonStyle())
                        }
                        Button(tr("connect")) { model.connect(host.id) }
                            .buttonStyle(KitePrimaryButtonStyle())
                            .disabled(model.busy)
                    } else {
                        Button(tr("add_host")) { editor = HostDraft() }
                            .buttonStyle(KitePrimaryButtonStyle())
                    }
                }
            }
        }
        .padding(28)
        .measuredForSessionIsland(.listRows)
        .frame(maxWidth: .infinity)
    }

    private var connectionNotice: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.slash")
                .foregroundStyle(KitePalette.warning)
            Text(connectionLabel(model.snapshot?.connection ?? .disconnected))
                .font(.caption)
                .foregroundStyle(KitePalette.text)
            Spacer()
            if model.recovering {
                Button(tr("cancel_reconnect")) { model.disconnect() }
                    .buttonStyle(KiteSecondaryButtonStyle(minHeight: 24, horizontalPadding: 10))
            } else if model.snapshot?.connection == .awaitingTrust {
                Button(tr("disconnect")) { model.disconnect() }
                    .buttonStyle(KiteSecondaryButtonStyle(minHeight: 24, horizontalPadding: 10))
            } else if let host = model.selectedHost {
                if model.snapshot?.failure?.kind == .hostKeyChanged {
                    Button(tr("forget_host_key")) { requestForgetHost(host.id) }
                        .buttonStyle(KiteSecondaryButtonStyle(minHeight: 24, horizontalPadding: 10))
                }
                Button(tr("connect")) { model.connect(host.id) }
                    .buttonStyle(KitePrimaryButtonStyle(minHeight: 24, horizontalPadding: 10))
                    .disabled(model.busy || model.snapshot?.connection == .connecting)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .padding(.vertical, 10)
        .background(KitePalette.surface)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(KitePalette.warning)
                .frame(width: 3)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(KitePalette.line)
                .frame(height: 1)
                .allowsHitTesting(false)
        }
    }

    private var footer: some View {
        HStack(spacing: 4) {
            WorkspaceNativeMenu(
                title: tr("hosts"),
                symbol: "server.rack",
                identifier: "workspace-hosts",
                tint: KitePalette.mutedNS,
                items: hostMenu
            )
            .frame(width: IconControl.hitSize, height: IconControl.hitSize)
            footerHostSummary
            Spacer(minLength: 0)
            if model.diagnostic != nil {
                ClientDiagnosticsButton(model: model) { openPage(.diagnostic($0)) }
            }
            Button(action: openSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(KiteIconButtonStyle())
            .help(tr("settings"))
            .accessibilityLabel(tr("settings"))
            WorkspaceMoreMenu(
                model: model, island: island, openLocalHost: openLocalHost,
                openControlRoom: { openPage(.controlRoom) }
            )
            .frame(width: IconControl.hitSize, height: IconControl.hitSize)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private var footerHostSummary: some View {
        if let connections = model.snapshot?.hostConnections, !connections.isEmpty {
            let total = connections.count
            let online = connections.filter { $0.connection == .connected }.count
            let dotColor: Color = online == total ? KitePalette.success : online > 0 ? KitePalette.warning : KitePalette.muted
            HStack(spacing: 5) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                Text(String(format: tr("session_island_hosts_online"), online, total))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(KitePalette.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.leading, 2)
            .layoutPriority(-1)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
        }
    }

    private func hostMenu() -> [WorkspaceMenuItem] {
        var items: [WorkspaceMenuItem] = [.button(tr("add_host"), symbol: "plus") { editor = HostDraft() }]
        guard let snapshot = model.snapshot else { return items }
        for host in snapshot.hosts {
            let target = WorkspaceHostTarget(id: host.id, name: model.displayName(for: host))
            let info = target.connection(in: snapshot)
            let status = info?.connection ?? .disconnected
            let title = "\(target.name) · \(connectionLabel(status))"
            var actions: [WorkspaceMenuItem] = []
            if status == .connected, let backend = info?.terminalBackend {
                actions.append(.label(terminalBackendLabel(backend)))
                actions.append(.separator)
            }
            actions.append(.button(tr("machine_settings"), symbol: "gearshape") { editHost(host.id) })
            actions.append(.button(tr("host_resources"), symbol: "gauge.with.dots.needle.50percent") {
                openPage(.resources(target))
            })
            if status == .connected {
                actions.append(.button(tr("open_desktop"), symbol: "display", enabled: !model.busy) {
                    openHostDesktop(target)
                })
            }
            if target.canReleaseArchived(in: snapshot) {
                actions.append(.button(tr("release_archived_processes"), symbol: "archivebox", enabled: !model.busy) {
                    guard target.canReleaseArchived(in: model.snapshot), !model.busy else { return }
                    openPage(.releaseArchived(target))
                })
            }
            actions.append(.separator)
            if status == .connected || status == .awaitingTrust {
                actions.append(.button(tr("disconnect"), symbol: "link.badge.minus") {
                    model.command(scoped: false) { try await $0.disconnectHost(hostId: host.id) }
                })
            } else {
                actions.append(.button(tr("connect"), symbol: "link", enabled: !model.busy) { model.connect(host.id) })
            }
            items.append(.submenu(title, nil, actions))
        }
        return items
    }

    private func hostTarget(_ id: String) -> WorkspaceHostTarget? {
        guard let host = model.snapshot?.hosts.first(where: { $0.id == id }) else { return nil }
        return WorkspaceHostTarget(id: id, name: model.displayName(for: host))
    }

    private func requestForgetHost(_ id: String) {
        if let host = hostTarget(id) { openPage(.forgetHost(host)) }
    }

    private func editHost(_ id: String) {
        guard let host = model.snapshot?.hosts.first(where: { $0.id == id }) else { return }
        editor = HostDraft(host, alias: model.hostAlias(for: id))
    }

    private func openHostDesktop(_ host: WorkspaceHostTarget) {
        guard host.isConnected(in: model.snapshot), !model.busy else { return }
        Task {
            guard await model.selectConnectedHostForDesktop(host.id),
                  model.snapshot?.selectedHost == host.id, model.connected else { return }
            returnToListIfEmpty()
            openDesktop()
        }
    }

    private func sortOption(_ key: String, order: SessionSortOrder) -> some View {
        let current = model.snapshot?.workspaceSessionSort ?? .recentActivity
        return Button {
            model.command(scoped: false) { try await $0.setWorkspaceSort(order: order) }
        } label: {
            if current == order { Label(tr(key), systemImage: "checkmark") }
            else { Text(tr(key)) }
        }
    }

}

/// Pure action slot planner for the main chat header right-side action bar (`docs/spec/client-interaction.md` §3.2).
/// Guarantees: max 5 actions, `[inbox?, tasks?, swarm?, desktop, more]`, with `desktop` permanently left of `more`.
enum WorkspaceConversationHeaderAction: Equatable, Hashable, Sendable {
    case inbox
    case tasks
    case swarm
    case desktop
    case more

    static let maxSlotCount = 5

    static func build(
        inboxBadgeCount: Int,
        hasAssociatedTasks: Bool,
        hasSwarm: Bool
    ) -> [WorkspaceConversationHeaderAction] {
        var slots: [WorkspaceConversationHeaderAction] = []
        if inboxBadgeCount > 0 { slots.append(.inbox) }
        if hasAssociatedTasks { slots.append(.tasks) }
        if hasSwarm { slots.append(.swarm) }
        slots.append(.desktop)
        slots.append(.more)
        return slots
    }
}

/// Chat-header back chevron with optional WeChat-style aggregate unread `Link` pill (`docs/spec/client-interaction.md` §3.2).
struct WorkspaceBackToSessionsButton: View {
    let unreadCount: Int
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let unreadSummary = unreadCount > 0 ? String(format: tr("session_unread_count_a11y"), unreadCount) : ""
        let badgeText = SessionIslandController.badgeText(count: unreadCount)
        if unreadCount > 0 {
            Button(action: action) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(hovering ? KitePalette.text : KitePalette.muted)
                    Text(badgeText)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .contentTransition(.numericText())
                        .foregroundStyle(KitePalette.background)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, unreadCount < 10 ? 0 : SessionUnreadCountBadge.horizontalPadding)
                        .frame(minWidth: SessionUnreadCountBadge.minWidth, minHeight: SessionUnreadCountBadge.height, maxHeight: SessionUnreadCountBadge.height)
                        .background(KitePalette.link, in: Capsule())
                        .accessibilityHidden(true)
                }
                .fixedSize()
                .padding(.horizontal, 7)
                .frame(minWidth: IconControl.hitSize, minHeight: 28, maxHeight: 28)
                .background(hovering ? KitePalette.iconHover : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .frame(minHeight: IconControl.hitSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
            .onHover { hovering = $0 }
            .help("\(tr("back_to_sessions")) · \(unreadSummary)")
            .accessibilityLabel(tr("back_to_sessions"))
            .accessibilityValue(unreadSummary)
            .accessibilityIdentifier("workspace-back-to-sessions")
        } else {
            Button(action: action) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(KiteIconButtonStyle())
            .help(tr("back_to_sessions"))
            .accessibilityLabel(tr("back_to_sessions"))
            .accessibilityIdentifier("workspace-back-to-sessions")
        }
    }
}

/// Pure, unit-testable builder for the main chat "More" menu (`docs/spec/client-interaction.md` §3.3).
struct WorkspaceConversationMenuState: Equatable, Sendable {
    let connected: Bool
    let canHandoff: Bool
    let archived: Bool
    let canPause: Bool
    let isPaused: Bool
    let hasTerminal: Bool
    let showTurnsAndBookmarks: Bool
}

struct WorkspaceConversationMenuActions {
    let onFind: () -> Void
    let onTurnsAndBookmarks: () -> Void
    let onHandoff: () -> Void
    let onTogglePause: () -> Void
    let onTerminal: () -> Void
    let onToggleArchive: () -> Void
    let onDelete: () -> Void
}

enum WorkspaceConversationMenuBuilder {
    static let maxCommandCount = 8
    static let maxGroupCount = 3

    static func build(
        state: WorkspaceConversationMenuState,
        actions: WorkspaceConversationMenuActions
    ) -> [WorkspaceMenuItem] {
        var items: [WorkspaceMenuItem] = []

        // Group 1: Navigate current conversation
        items.append(.button(
            chatExtra("turn_menu_find"),
            symbol: "magnifyingglass",
            id: "chat-find-in-conversation",
            shortcut: "f",
            modifiers: [.command, .shift],
            action: actions.onFind
        ))
        if state.showTurnsAndBookmarks {
            items.append(.button(
                chatExtra("turn_menu_turns_bookmarks"),
                symbol: "list.bullet.indent",
                id: "chat-turns-and-bookmarks",
                action: actions.onTurnsAndBookmarks
            ))
        }

        // Group 2: Session actions
        items.append(.separator)
        items.append(.button(
            tr("session_handoff_to"),
            symbol: "arrow.right.arrow.left",
            id: "chat-handoff-session",
            shortcut: "h",
            modifiers: [.command, .shift],
            enabled: state.canHandoff,
            action: actions.onHandoff
        ))
        if state.canPause {
            items.append(.button(
                tr(state.isPaused ? "resume_agent" : "pause_agent"),
                symbol: state.isPaused ? "play.circle" : "pause.circle",
                id: "chat-pause-resume-agent",
                enabled: state.connected,
                action: actions.onTogglePause
            ))
        }
        if state.hasTerminal {
            items.append(.button(
                tr("terminal_output"),
                symbol: "terminal",
                id: "chat-terminal-output",
                action: actions.onTerminal
            ))
        }

        // Group 3: Management (Delete always last & destructive)
        items.append(.separator)
        items.append(.button(
            tr(state.archived ? "restore_action" : "archive_action"),
            symbol: state.archived ? "arrow.uturn.backward" : "archivebox",
            id: "chat-archive-session",
            enabled: state.connected,
            action: actions.onToggleArchive
        ))
        items.append(.button(
            tr("delete_session_ellipsis"),
            symbol: "trash",
            id: "chat-delete-session",
            enabled: state.connected,
            destructive: true,
            action: actions.onDelete
        ))

        return items
    }
}

private struct ChatHeaderSyncProgressBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sweep = false

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(KitePalette.line.opacity(0.6))
                if reduceMotion {
                    Rectangle()
                        .fill(KitePalette.running)
                } else {
                    let barWidth = max(48, width * 0.32)
                    Capsule()
                        .fill(KitePalette.running)
                        .frame(width: barWidth, height: 2)
                        .offset(x: sweep ? width : -barWidth)
                        .animation(
                            .easeInOut(duration: 1.1).repeatForever(autoreverses: false),
                            value: sweep
                        )
                        .onAppear { sweep = true }
                }
            }
        }
        .frame(height: 2)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityLabel(tr("opening_session"))
    }
}

enum SessionIslandHeightPart: Hashable {
    case listHeader, listControls, listRows, workspaceFooter
    case inboxHeader, inboxControls, inboxRows
}

private struct NewSessionActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration)
    }

    private struct BodyView: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovering = false

        var body: some View {
            let fill: Color = if !isEnabled {
                .clear
            } else if configuration.isPressed {
                KitePalette.actionPressed
            } else if hovering {
                KitePalette.actionHover
            } else {
                KitePalette.action
            }
            let foreground = isEnabled ? KitePalette.onAction : KitePalette.muted

            configuration.label
                .foregroundStyle(foreground)
                .frame(width: 26, height: 26)
                .background(fill, in: Circle())
                .frame(width: IconControl.hitSize, height: IconControl.hitSize)
                .contentShape(Rectangle())
                .focusEffectDisabled()
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
                .onHover { hovering = isEnabled && $0 }
        }
    }
}

private final class SessionIslandHeightCache {
    var latest: [SessionIslandHeightPart: CGFloat] = [:]
}

struct SessionIslandHeightPreference: PreferenceKey {
    static let defaultValue: [SessionIslandHeightPart: CGFloat] = [:]

    static func reduce(value: inout [SessionIslandHeightPart: CGFloat], nextValue: () -> [SessionIslandHeightPart: CGFloat]) {
        value.merge(nextValue()) { _, next in next }
    }
}

extension View {
    func measuredForSessionIsland(_ part: SessionIslandHeightPart) -> some View {
        background {
            GeometryReader { geometry in
                let rawHeight = geometry.size.height.isFinite ? max(0, geometry.size.height) : 0
                let quantized = ceil(rawHeight)
                // Cap scrollable LazyVStack row measurements at the island's max expanded height
                // so scrolling tall lists/Inboxes never triggers preference feedback loops.
                let reported: CGFloat = switch part {
                case .listRows, .inboxRows:
                    min(quantized, SessionIslandPlacement.expandedSize.height)
                default:
                    quantized
                }
                Color.clear.preference(key: SessionIslandHeightPreference.self, value: [part: reported])
            }
        }
    }
}
