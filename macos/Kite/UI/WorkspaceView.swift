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
    @State private var expandedSwarm: WorkspaceSessionKey?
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
    @State private var sessionFilter: SessionIslandFilter = .recent
    @State private var searchFilter: SessionIslandFilter?
    @State private var sessionProvider: String?
    @State private var showingConversation = false
    @State private var opening: WorkspaceSessionKey?
    @State private var lastConversationTrigger: UInt64 = 0
    @State private var lastHandoffTrigger: UInt64 = 0
    @State private var lastControlRoomTrigger: UInt64 = 0
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var measuredHeights: [SessionIslandHeightPart: CGFloat] = [:]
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
        let list = SessionIslandList(
            snapshot: model.snapshot,
            archived: model.showArchived,
            provider: sessionProvider,
            search: sessionSearch,
            providerName: HarnessIcon.name(for:),
            hostMatches: model.hostMatches
        )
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
            guard let request = model.navigationRequest else { return }
            model.consumeNavigationRequest(request.id)
            openSession(request.session, markSessionRead: true)
        }
        .onChange(of: model.showActiveConversationTrigger, initial: true) { _, trigger in
            guard trigger != lastConversationTrigger else { return }
            lastConversationTrigger = trigger
            guard model.selectedSession != nil else { return }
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
                navigation.discardSwarm(for: selection)
                if expandedSwarm != selection { expandedSwarm = nil }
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
        .onPreferenceChange(SessionIslandHeightPreference.self) { measuredHeights = $0 }
        .onPreferenceChange(WorkspacePageFitHeight.self) { incoming in
            pageFitHeights.merge(incoming) { _, new in new }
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
        let activeSwarm = visibleSwarm
        let preferredLayoutWidth: CGFloat? = island != nil
            ? (preferredContentSize.width ?? island?.preferredContentSize.width).map { max(0, $0 - 24) }
            : nil
        let layoutWidth = max(width, preferredLayoutWidth ?? width)
        let splitWidth = activeSwarm != nil && expandedSwarm != activeSwarm && !showingInbox
            ? WorkspaceNavigation.swarmChatWidth(in: layoutWidth) : nil
        let baseVisible = navigation.top == nil || splitWidth != nil
        let conversationVisible = baseVisible && showingConversation && !showingInbox
            && opening == nil && selectedSessionKey != nil
        let listActive = baseVisible && !showingConversation && !showingInbox && allowsPageKeyboard
        let contentWidth = splitWidth ?? (island != nil || navigation.top != nil ? min(width, 444) : width)
        let motion = self.motion
        return ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    workspaceContent(list, listActive: listActive,
                                     chatActive: conversationVisible && allowsPageKeyboard,
                                     swarmOpen: activeSwarm != nil)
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
                if !showingInbox && (navigation.top == nil || (visibleSwarm != nil && expandedSwarm != visibleSwarm && splitWidth != nil)) {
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
                let pageSplit = visible && activeSwarm != nil ? splitWidth : nil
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
        .clipped()
        .onChange(of: conversationVisible && allowsPageKeyboard, initial: true) { _, visible in
            model.setViewingConversation(visible)
        }
        .swarmSessionMonitoring(model: model, session: selectedSessionKey, loader: swarmLoader,
                                active: allowsPageKeyboard && (conversationVisible || (activeSwarm != nil && expandedSwarm != activeSwarm)),
                                expanded: activeSwarm != nil)
    }

    private var visibleSwarm: WorkspaceSessionKey? {
        guard case .swarm(let key) = navigation.top, key.isSelected(in: model.snapshot) else { return nil }
        return key
    }

    @ViewBuilder
    private func pageContent(_ page: WorkspacePage, keyboardActive: Bool) -> some View {
        let back = { closePage(page.id) }
        switch page {
        case .newSession:
            SessionEditor(model: model, onBack: back, onWorktreeExpansion: { newSessionWorktreesExpanded = $0 }) {
                completeSessionPage(page.id)
            }
        case .controlRoom:
            ControlRoomView(model: model, onBack: back, openHostResources: { host in
                if navigation.top?.id == page.id { openPage(.resources(host)) }
            })
        case .associatedTasks(let selection):
            AssociatedTaskPage(model: model, selection: selection, onBack: back) { key in
                if navigation.top?.id == page.id { openSession(key) }
            }
        case .handoff(let key):
            SessionHandoffPage(model: model, source: key, onBack: back) { completeSessionPage(page.id) }
        case .resources(let host):
            WorkspaceHostResourcesPage(model: model, host: host, onBack: back)
        case .releaseArchived(let host):
            WorkspaceReleaseArchivedPage(model: model, host: host, onBack: back)
        case .delete(let target):
            WorkspaceSessionDeletePage(model: model, target: target, onDeletedSelection: returnToListIfEmpty, onBack: back)
        case .terminal(let target):
            WorkspaceTerminalPage(model: model, target: target, onBack: back)
        case .swarm(let key):
            SessionSwarmView(model: model, session: key, loader: swarmLoader, keyboardActive: keyboardActive,
                             onDetailVisibilityChanged: { detail in
                                 withAnimation(motion.page) {
                                     if detail && navigation.pages.contains(where: { $0.id == .swarm(key) }) { expandedSwarm = key }
                                     else if expandedSwarm == key { expandedSwarm = nil }
                                 }
                             }, onBack: back)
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
            if case .swarm(let key) = id, expandedSwarm == key { expandedSwarm = nil }
            navigation.back(from: id)
        }
    }

    private func showConversation() {
        PanelInboxBackButton.deactivateActiveBackButton()
        pageFitHeights.removeAll()
        withAnimation(motion.page) {
            navigation.reset()
            expandedSwarm = nil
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

    private func workspaceContent(_ list: SessionIslandList, listActive: Bool, chatActive: Bool, swarmOpen: Bool) -> some View {
        let motion = self.motion
        return ZStack {
            VStack(spacing: 0) {
                listHeader(list, keyboardActive: listActive)
                    .measuredForSessionIsland(.listHeader)
                    .layoutPriority(1)
                sessionList(list, keyboardActive: listActive)
            }
            .offset(x: showingConversation ? (motion.offsets ? KiteMotion.coverOffset : 0) : 0)
            .opacity(showingConversation ? 0 : 1)
            .allowsHitTesting(!showingConversation)
            .accessibilityHidden(showingConversation)
            .disabled(showingConversation)

            if showingConversation {
                VStack(spacing: 0) {
                    conversationHeader(list, swarmOpen: swarmOpen)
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
                        ChatPane(model: model, openDesktop: openDesktop, keyboardActive: chatActive)
                    }
                }
                .background(KitePalette.background)
                .zIndex(1)
                .transition(.kitePage(offsets: motion.offsets))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onExitCommand(perform: chatActive && !swarmOpen ? backToSessions : nil)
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
                if list.runningCount > 0 { jumpButton(list) }
                searchButton(keyboardActive: keyboardActive)
                inboxButton
                newSessionButton
                islandControls
            }
            if showingSearch {
                searchField(list, keyboardActive: keyboardActive)
                    .transition(.opacity.combined(with: .offset(y: motion.offsets ? -6 : 0)))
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

    private var inboxButton: some View {
        let pending = model.pendingActionCount
        let unread = model.unreadCount
        let badge = model.inboxBadgeCount
        let counts = String(format: tr("session_island_inbox_counts"), pending, unread)
        return Button {
            island?.activate()
            if let active = visibleSwarm { closePage(.swarm(active)) }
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
            if badge > 0 {
                let text = SessionIslandController.badgeText(count: badge)
                if pending > 0 {
                    Text(text)
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .contentTransition(.numericText())
                        .foregroundStyle(KitePalette.onWarning)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(KitePalette.warning, in: Capsule())
                        .offset(x: 0, y: 1)
                        .allowsHitTesting(false)
                        .animation(motion.micro, value: badge)
                } else if unread > 0 {
                    Text(text)
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .contentTransition(.numericText())
                        .foregroundStyle(KitePalette.link)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(KitePalette.selected, in: Capsule())
                        .overlay { Capsule().strokeBorder(KitePalette.outline, lineWidth: 0.75) }
                        .offset(x: 0, y: 1)
                        .allowsHitTesting(false)
                        .animation(motion.micro, value: badge)
                }
            }
        }
        .disabled(opening != nil)
        .help("\(tr("inbox_open")) · \(counts)")
        .accessibilityLabel(tr("inbox_title"))
        .accessibilityValue(counts)
        .accessibilityIdentifier("workspace-inbox-button")
    }

    private var newSessionButton: some View {
        let resourceHint = hasConnectedHost && !hasStartableHost ? tr("resource_new_sessions_paused") : ""
        return Button { openPage(.newSession) } label: {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 12, weight: .semibold))
        }
        .buttonStyle(NewSessionActionButtonStyle())
        .help(tr("new_session"))
        .accessibilityLabel(tr("new_session"))
        .accessibilityHint(resourceHint)
        .accessibilityIdentifier("workspace-new-session")
        .disabled(!canCreateSession)
    }

    private func inboxPage(keyboardActive: Bool) -> some View {
        VStack(spacing: 0) {
            inboxHeader(keyboardActive: keyboardActive).measuredForSessionIsland(.inboxHeader)
            InboxView(model: model, keyboardActive: keyboardActive, onBack: closeInbox) { key, _ in
                openSession(key, markSessionRead: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KitePalette.background)
    }

    private func inboxHeader(keyboardActive: Bool) -> some View {
        let back = tr(showingConversation ? "session_island_inbox_back_to_chat" : "back_to_sessions")
        return HStack(spacing: 6) {
            PanelInboxBackButton(
                label: back, enabled: opening == nil && navigation.top == nil, autoFocus: keyboardActive,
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
        if opening == nil {
            PanelInboxBackButton.deactivateActiveBackButton()
            withAnimation(motion.page) {
                showingInbox = false
            }
        }
    }

    private func backToSessions() {
        if let active = visibleSwarm { pageFitHeights.removeValue(forKey: .swarm(active)) }
        withAnimation(motion.page) {
            if let active = visibleSwarm {
                if expandedSwarm == active { expandedSwarm = nil }
                navigation.back(from: .swarm(active))
            }
            showingConversation = false
            opening = nil
        }
    }

    private func conversationHeader(_ list: SessionIslandList, swarmOpen: Bool) -> some View {
        let desktopStreaming = model.snapshot?.desktop.status == .streaming
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button(action: backToSessions) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(KiteIconButtonStyle())
                .help(tr("back_to_sessions"))
                .accessibilityLabel(tr("back_to_sessions"))
                .accessibilityIdentifier("workspace-back-to-sessions")
                WorkspaceConversationTitle(title: conversationTitle, canInspect: opening == nil && model.selectedSession != nil)
                    .id(selectedSessionKey)
                    .layoutPriority(1)
                islandControls
            }
            HStack(spacing: 4) {
                if opening == nil, let host = model.selectedHost, let session = model.selectedSession {
                    HarnessIcon(provider: session.provider, size: 15)
                    Text(HarnessIcon.name(for: session.provider))
                        .foregroundStyle(KitePalette.muted)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Text("· \(model.displayName(for: host))")
                        .font(.caption)
                        .foregroundStyle(KitePalette.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 10)
                    .frame(height: IconControl.hitSize)
                    .background { if island != nil { SessionIslandDragHandle() } }
                if list.runningCount > 0 { jumpButton(list) }
                if opening == nil, let key = selectedSessionKey {
                    SessionSwarmButton(model: model, session: key, loader: swarmLoader, open: swarmOpen) {
                        if visibleSwarm == key { closePage(.swarm(key)) }
                        else if key.isSelected(in: model.snapshot) { openPage(.swarm(key)) }
                    }
                }
                inboxButton
                conversationDesktopButton(streaming: desktopStreaming)
                if opening == nil, let key = selectedSessionKey {
                    WorkspaceNativeMenu(
                        title: tr("session_actions"), symbol: "ellipsis.circle", identifier: "chat-session-actions",
                        tint: KitePalette.mutedNS
                    ) { conversationMenu(for: key) }
                    .frame(width: IconControl.hitSize, height: IconControl.hitSize)
                }
            }
            .padding(.horizontal, 5)
            if opening == nil, let session = model.selectedSession {
                HStack(spacing: 5) {
                    DelegationPolicyBadge(policy: session.delegationPolicy, inheritedFromParent: session.inheritedFromParent)
                    if let origin = session.handoffOrigin {
                        SessionIslandHandoffOriginChip(model: model, origin: origin)
                    }
                    if let summary = session.workflowSummary, summary.total > 0 {
                        WorkflowStageSummaryView(summary: summary)
                    }
                }
                .padding(.horizontal, 5)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 7)
        .background(alignment: .bottom) { Divider().overlay(KitePalette.line) }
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
        let connected = model.connected && !model.busy
        var items: [WorkspaceMenuItem] = [
            .button(tr("new_session"), symbol: "square.and.pencil", enabled: canCreateSession) {
                if canCreateSession { openPage(.newSession) }
            }
        ]
        if AssociatedTasks(parent: key, in: state)?.hasContent == true {
            items.append(.button(tr("associated_tasks_title"), symbol: "arrow.triangle.branch", id: "chat-associated-tasks") {
                guard key.isSelected(in: model.snapshot) else { return }
                openPage(.associatedTasks(AssociatedTaskSelection(parent: key)))
            })
        }
        items.append(.button(tr("session_handoff_action"), symbol: "arrow.right.arrow.left.circle",
                             id: "chat-handoff-session", enabled: connected && hasConnectedHost && !session.archived) {
            guard key.isSelected(in: model.snapshot), model.connected, !model.busy,
                  model.selectedSession?.archived == false else { return }
            openPage(.handoff(key))
        })
        items.append(.separator)
        if let agentID = state.selectedAgent, state.agents.first(where: { $0.id == agentID })?.canPause == true {
            let paused = state.agentPause == .paused
            items.append(.button(tr(paused ? "resume_agent" : "pause_agent"),
                                 symbol: paused ? "play.circle" : "pause.circle", enabled: connected) {
                guard key.isSelected(in: model.snapshot), model.snapshot?.selectedAgent == agentID, model.connected else { return }
                model.command { core in
                    let latest = try core.snapshot()
                    guard key.isSelected(in: latest), latest.selectedAgent == agentID,
                          latest.agents.first(where: { $0.id == agentID })?.canPause == true else { return }
                    try await core.setAgentPaused(hostId: key.hostId, agentId: agentID, paused: !paused)
                }
            })
        }
        if let terminal = WorkspaceTerminalTarget(session: key, state: state) {
            items.append(.button(tr("terminal_output"), symbol: "terminal", id: "chat-terminal-output") {
                if terminal.matches(model.snapshot) { openPage(.terminal(terminal)) }
            })
        }
        if state.desktop.status == .streaming, let openDesktopOperate {
            items.append(.button(tr(model.desktopOperating ? "desktop_watch_now" : "desktop_operate_now"),
                                 symbol: model.desktopOperating ? "hand.raised.fill" : "cursorarrow.click.2",
                                 id: "chat-toggle-desktop-operate", enabled: connected) {
                if key.isSelected(in: model.snapshot), model.connected, !model.busy,
                   model.snapshot?.desktop.status == .streaming { openDesktopOperate() }
            })
        }
        items.append(.button(tr("machine_settings"), symbol: "gearshape") { editHost(key.hostId) })
        items.append(.separator)
        items.append(.button(tr(session.archived ? "restore_session" : "archive_session"),
                             symbol: session.archived ? "arrow.uturn.backward" : "archivebox", enabled: connected) {
            setArchived(!session.archived, for: key)
        })
        items.append(.button(tr("delete_session"), symbol: "trash", id: "chat-delete-session", enabled: connected) {
            requestDeletion(key)
        })
        return items
    }

    private var islandControls: some View {
        WorkspaceIslandButtons(island: island)
    }

    private func jumpButton(_ list: SessionIslandList) -> some View {
        let count = list.runningCount
        let label = String(format: tr("session_island_jump"), count)
        return Button {
            if let key = list.nextRunning(after: list.selected) { openSession(key) }
        } label: {
            Image(systemName: "bolt.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(KitePalette.running)
        }
        .buttonStyle(KiteIconButtonStyle())
        .disabled(count == 0 || model.busy || opening != nil)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("workspace-jump-running")
    }

    private func activeFilter(_ list: SessionIslandList) -> SessionIslandFilter {
        if model.showArchived { return .allSessions }
        if !list.query.isEmpty { return searchFilter ?? .allSessions }
        return sessionFilter
    }

    private func selectFilter(_ filter: SessionIslandFilter, in list: SessionIslandList) {
        if list.query.isEmpty { sessionFilter = filter }
        else { searchFilter = filter }
    }

    private func sessionList(_ list: SessionIslandList, keyboardActive: Bool) -> some View {
        let filter = activeFilter(list)
        let rows = list.rows(for: filter)
        let groups = projectGroups(for: rows)
        let resultKeys = (groups?.flatMap(\.rows) ?? rows).map(\.id)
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
                canOpen: !model.busy && opening == nil,
                label: tr("panel_session_results"),
                open: { openSession($0) },
                escape: showingSearch ? focusSearch : nil
            ) { focusedRow in
                if rows.isEmpty {
                    emptyList(searching: !list.query.isEmpty || model.showArchived || sessionProvider != nil || filter != .recent)
                } else {
                    sessionRows(rows, groups: groups, list: list, focusedRow: focusedRow)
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
        let all: SessionIslandFilter = active == .allSessions || !list.query.isEmpty ? .allSessions : .all
        let filters: [SessionIslandFilter] = model.showArchived ? [.allSessions] : [.recent, all, .running, .pending]
        let options = filters.map { filter in
            PanelFilterOption(
                id: filter,
                label: tr(model.showArchived ? "session_island_archived" : "session_island_\(filter.rawValue)"),
                count: list.count(for: filter),
                identifier: "workspace-filter-\(filter.rawValue)",
                hint: filter == .all ? tr("session_island_active_hint") : ""
            )
        }
        return HStack(alignment: .center, spacing: 8) {
            PanelFilterStrip(
                options: options,
                selection: active,
                scrolls: true,
                allowsKeyboardFocus: keyboardActive
            ) {
                selectFilter($0, in: list)
            }
            listOptions(list, active: active)
        }
        .padding(.horizontal, 12)
        .frame(height: IconControl.hitSize)
    }

    private func listOptions(_ list: SessionIslandList, active: SessionIslandFilter) -> some View {
        let providers = list.providers.sorted {
            HarnessIcon.name(for: $0).localizedStandardCompare(HarnessIcon.name(for: $1)) == .orderedAscending
        }
        let platform = sessionProvider.map(HarnessIcon.name(for:)) ?? tr("session_island_all_harnesses")
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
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
            Toggle(isOn: $model.showArchived) {
                Label(tr("archived_sessions"), systemImage: "archivebox")
            }
            Toggle(isOn: $model.groupByProject) {
                Label(tr("group_by_project"), systemImage: "folder")
            }
            .accessibilityIdentifier("workspace-group-by-project")
            if !model.showArchived && list.query.isEmpty {
                Button(tr(active == .allSessions ? "session_island_all" : "session_island_allSessions")) {
                    selectFilter(active == .allSessions ? .all : .allSessions, in: list)
                }
            }
            Menu(tr("session_sort")) {
                sortOption("sort_newest", order: .newest, list: list, active: active)
                sortOption("sort_oldest", order: .oldest, list: list, active: active)
                sortOption("sort_activity", order: .recentActivity, list: list, active: active)
                sortOption("sort_title", order: .title, list: list, active: active)
            }
        } label: {
            Label {
                Text(platform)
            } icon: {
                if let sessionProvider { harnessMenuIcon(for: sessionProvider) }
                else { Image(systemName: "square.grid.2x2") }
            }
            .labelStyle(.titleAndIcon)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(KitePalette.link)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 6)
        .frame(height: 28)
        .background(listOptionsHovering ? KitePalette.filterHover : .clear, in: shape)
        .contentShape(shape)
        .onHover { listOptionsHovering = $0 }
        .help(tr("session_island_list_options"))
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
        focusedRow: WorkspaceSessionKey?
    ) -> some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            if let groups {
                ForEach(groups) { group in
                    HStack(spacing: 5) {
                        Image(systemName: group.isGitRepo ? "folder.fill" : "tray")
                            .accessibilityHidden(true)
                        Text(group.title).fontWeight(.semibold).lineLimit(1)
                        Spacer(minLength: 0)
                        Text("\(group.rows.count)").monospacedDigit()
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(KitePalette.muted)
                    .padding(.horizontal, 6)
                    .padding(.top, group.id == groups.first?.id ? 2 : 8)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                    ForEach(group.rows) { row in sessionRow(row, list: list, focused: focusedRow == row.id) }
                }
            } else {
                ForEach(rows) { row in sessionRow(row, list: list, focused: focusedRow == row.id) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .measuredForSessionIsland(.listRows)
    }

    private func sessionRow(_ row: SessionIslandSession, list: SessionIslandList, focused: Bool) -> some View {
        SessionIslandRow(
            model: model,
            row: row,
            selected: list.selected == row.id,
            searching: !list.query.isEmpty,
            canHandoff: !model.busy && hasConnectedHost,
            open: { openSession(row.id) },
            handoff: { openPage(.handoff(row.id)) },
            archive: { setArchived(!row.session.archived, for: row.id) },
            delete: { requestDeletion(row.id) },
            inspect: { openPage(.associatedTasks(AssociatedTaskSelection(parent: row.id, childID: $0))) },
            keyboardFocused: focused,
            managesRowFocus: true
        )
        .id(row.id)
    }

    private func requestDeletion(_ key: WorkspaceSessionKey) {
        guard !model.busy, key.isAvailable(in: model.snapshot), let session = key.session(in: model.snapshot),
              let host = hostTarget(key.hostId) else { return }
        let title = session.title.isEmpty ? tr("untitled_session") : session.title
        openPage(.delete(WorkspaceSessionDeletion(key: key, title: title, hostName: host.name)))
    }

    private func setArchived(_ archived: Bool, for key: WorkspaceSessionKey) {
        guard !model.busy, key.isAvailable(in: model.snapshot) else { return }
        model.command(scoped: false) { core in
            let before = try core.snapshot()
            guard !model.busy, key.connection(in: before)?.connection == .connected,
                  let session = key.session(in: before), session.archived != archived else { return }
            try await core.archiveSession(hostId: key.hostId, sessionId: key.sessionId, archived: archived)
            if let after = try? core.snapshot() { model.accept(after) }
            if key.isSelected(in: before) { returnToListIfEmpty() }
        }
    }

    private func returnToListIfEmpty() {
        guard opening == nil, model.selectedSession == nil else { return }
        withAnimation(motion.page) {
            showingConversation = false
        }
    }

    private func openSession(_ key: WorkspaceSessionKey, markSessionRead: Bool = false) {
        guard opening == nil, !model.busy else { return }
        island?.activate()
        let previousConversation = showingConversation
        let from = navigation.top?.id
        if !showingConversation && !showingInbox { restoreResultsFocus = resultsFocused }
        requestsSearchFocus = false
        resultsFocused = false
        opening = key
        if !showingInbox {
            withAnimation(motion.page) {
                showingConversation = true
            }
        }
        Task {
            let opened = await model.open(key)
            guard opening == key else { return }
            opening = nil
            if opened {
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
                if markSessionRead {
                    model.markSessionNotificationsRead(hostId: key.hostId, sessionId: key.sessionId)
                }
            } else {
                withAnimation(motion.page) {
                    showingConversation = previousConversation
                }
            }
        }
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
                model: model, island: island, openLocalHost: openLocalHost, openDesktop: openDesktop,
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

    private func sortOption(
        _ key: String,
        order: SessionSortOrder,
        list: SessionIslandList,
        active: SessionIslandFilter
    ) -> some View {
        let current = active == .recent ? .recentActivity : model.snapshot?.workspaceSessionSort
        return Button {
            if active == .recent && order != .recentActivity { selectFilter(.allSessions, in: list) }
            model.command(scoped: false) { try await $0.setWorkspaceSort(order: order) }
        } label: {
            if current == order { Label(tr(key), systemImage: "checkmark") }
            else { Text(tr(key)) }
        }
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

private struct SessionIslandHeightPreference: PreferenceKey {
    static let defaultValue: [SessionIslandHeightPart: CGFloat] = [:]

    static func reduce(value: inout [SessionIslandHeightPart: CGFloat], nextValue: () -> [SessionIslandHeightPart: CGFloat]) {
        value.merge(nextValue()) { _, next in next }
    }
}

extension View {
    func measuredForSessionIsland(_ part: SessionIslandHeightPart) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: SessionIslandHeightPreference.self, value: [part: geometry.size.height])
            }
        }
    }
}
