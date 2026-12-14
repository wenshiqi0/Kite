import SwiftUI

struct WorkspaceView: View {
    static let sheetWidth: CGFloat = 400
    static let actionTint = NSColor(srgbRed: 0.25, green: 0.78, blue: 0.77, alpha: 1)
    private static let harnessMenuImages = NSCache<NSString, NSImage>()

    @Bindable var model: ClientModel
    let openDesktop: () -> Void
    let openLocalHost: () -> Void
    let openSettings: () -> Void
    var openDesktopOperate: (() -> Void)? = nil
    var openControlRoom: (() -> Void)? = nil
    var island: SessionIslandControls? = nil
    @State var editor: HostDraft?
    @State private var creatingSession = false
    @State private var showingWorkspaceUsage = false
    @State private var showingInbox = false
    @State private var sessionSearch = ""
    @State private var showingSearch = false
    @FocusState private var searchFocused: Bool
    @State private var sessionFilter: SessionIslandFilter = .recent
    @State private var searchFilter: SessionIslandFilter?
    @State private var sessionProvider: String?
    @State private var showingConversation = false
    @State private var opening: WorkspaceSessionKey?
    @State private var taskSelection: AssociatedTaskSelection?
    @State private var handoffTarget: SessionHandoffTarget?
    @State private var lastConversationTrigger: UInt64 = 0
    @State private var lastHandoffTrigger: UInt64 = 0
    @State private var measuredHeights: [SessionIslandHeightPart: CGFloat] = [:]

    private var canCreateSession: Bool {
        !model.busy && model.snapshot?.hostConnections.contains { $0.connection == .connected } == true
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
        return VStack(spacing: 0) {
            workspaceContent(list)
                .opacity(showingInbox ? 0 : 1)
                .allowsHitTesting(!showingInbox)
                .accessibilityHidden(showingInbox)
                .disabled(showingInbox)
                .overlay {
                    if showingInbox { inboxPage }
                }
            VStack(spacing: 0) {
                Divider().overlay(SessionIslandStyle.border)
                footer
            }
            .measuredForSessionIsland(.workspaceFooter)
            .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SessionIslandStyle.background)
        .tint(Color(nsColor: Self.actionTint))
        .sheet(item: whileInteractive($editor)) { draft in HostEditor(model: model, draft: draft) }
        .sheet(isPresented: whileInteractive($creatingSession)) {
            SessionEditor(model: model) { showingConversation = true }
        }
        .sheet(isPresented: whileInteractive($showingWorkspaceUsage)) { WorkspaceAccountUsageSheet(model: model) }
        .sheet(isPresented: whileInteractive(Binding(get: { editor == nil && model.pendingHostKey != nil }, set: { _ in }))) {
            if let pending = model.pendingHostKey { TrustSheet(model: model, pending: pending) }
        }
        .sheet(item: whileInteractive($taskSelection)) { value in
            AssociatedTaskSheet(model: model, selection: value, takeOver: { openSession($0) })
        }
        .sheet(item: whileInteractive($handoffTarget)) { value in
            SessionHandoffSheet(model: model, source: value.source) {
                showingInbox = false
                opening = nil
                showingConversation = true
            }
        }
        .onChange(of: showingConversation && opening == nil && !showingInbox, initial: true) { _, value in
            model.setViewingConversation(value)
        }
        .onChange(of: model.navigationRequest?.id, initial: true) { _, _ in
            guard let request = model.navigationRequest else { return }
            model.consumeNavigationRequest(request.id)
            openSession(request.session, markSessionRead: true)
        }
        .onChange(of: model.showActiveConversationTrigger, initial: true) { _, trigger in
            guard trigger != lastConversationTrigger else { return }
            lastConversationTrigger = trigger
            guard model.selectedSession != nil else { return }
            showingInbox = false
            opening = nil
            showingConversation = true
        }
        .onChange(of: model.sessionHandoffRequestTrigger, initial: true) { _, trigger in
            guard trigger != lastHandoffTrigger else { return }
            lastHandoffTrigger = trigger
            guard model.connected,
                  canCreateSession,
                  let hostId = model.snapshot?.selectedHost,
                  let sessionId = model.snapshot?.selectedSession else { return }
            showingInbox = false
            handoffTarget = SessionHandoffTarget(source: WorkspaceSessionKey(hostId: hostId, sessionId: sessionId))
        }
        .onChange(of: list.query.isEmpty) { _, empty in
            if empty { searchFilter = nil }
        }
        .onChange(of: list.providers) { _, providers in
            if let sessionProvider, !providers.contains(sessionProvider) { self.sessionProvider = nil }
        }
        .onPreferenceChange(SessionIslandHeightPreference.self) { measuredHeights = $0 }
        .onChange(of: preferredContentHeight, initial: true) { _, height in
            island?.setPreferredContentHeight(height)
        }
    }

    private var preferredContentHeight: CGFloat? {
        let parts: [SessionIslandHeightPart]
        if showingInbox {
            parts = [.inboxHeader, .inboxControls, .inboxRows, .inboxHint, .workspaceFooter]
        } else if showingConversation || opening != nil {
            return nil
        } else {
            parts = [.listHeader, .listControls, .listRows, .workspaceFooter]
        }
        let heights = parts.compactMap { measuredHeights[$0] }
        guard heights.count == parts.count else { return nil }
        return heights.reduce(0, +)
    }

    private func workspaceContent(_ list: SessionIslandList) -> some View {
        VStack(spacing: 0) {
            if showingConversation {
                conversationHeader(list).layoutPriority(1)
            } else {
                listHeader(list).measuredForSessionIsland(.listHeader).layoutPriority(1)
            }
            if opening != nil && !showingInbox {
                ProgressView(tr("opening_session")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showingConversation {
                VStack(spacing: 0) {
                    if !model.connected { connectionNotice }
                    ChatPane(model: model, openDesktop: openDesktop)
                }
            } else {
                sessionList(list)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func whileInteractive<Item>(_ binding: Binding<Item?>) -> Binding<Item?> {
        Binding(get: { island?.isInteractive == false ? nil : binding.wrappedValue },
                set: { binding.wrappedValue = $0 })
    }

    private func whileInteractive(_ binding: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { island?.isInteractive != false && binding.wrappedValue },
                set: { binding.wrappedValue = $0 })
    }

    private func listHeader(_ list: SessionIslandList) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 1) {
                HStack(spacing: 0) {
                    Image(nsImage: KiteMark.image).renderingMode(.template)
                        .foregroundStyle(SessionIslandStyle.text)
                        .frame(width: IconControl.hitSize, height: IconControl.hitSize)
                        .accessibilityLabel("Kite")
                    Spacer(minLength: 3)
                }
                .frame(height: IconControl.hitSize)
                .background { if island != nil { SessionIslandDragHandle() } }
                if list.runningCount > 0 { jumpButton(list) }
                searchButton
                inboxButton
                newSessionButton
                islandControls
            }
            if showingSearch { searchField }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var searchButton: some View {
        Button {
            showingSearch = true
            searchFocused = true
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(showingSearch ? SessionIslandStyle.running : SessionIslandStyle.secondaryText)
                .iconHitArea()
        }
        .buttonStyle(.plain)
        .help(tr("session_island_open_search"))
        .accessibilityLabel(tr("search_sessions"))
        .accessibilityIdentifier("workspace-open-session-search")
        .keyboardShortcut("f", modifiers: .command)
    }

    private var searchField: some View {
        HStack(spacing: 0) {
            TextField(tr("session_island_search"), text: $sessionSearch)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(SessionIslandStyle.text)
                .padding(.leading, 10)
                .focused($searchFocused)
                .accessibilityLabel(tr("search_sessions"))
                .accessibilityIdentifier("workspace-session-search")
            Button {
                sessionSearch = ""
                showingSearch = false
                searchFocused = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(SessionIslandStyle.mutedText)
                    .iconHitArea()
            }
            .buttonStyle(.plain)
            .help(tr("session_island_close_search"))
            .accessibilityLabel(tr("session_island_close_search"))
            .accessibilityIdentifier("workspace-close-session-search")
            .keyboardShortcut(.cancelAction)
        }
        .frame(height: IconControl.hitSize)
        .background(SessionIslandStyle.card, in: RoundedRectangle(cornerRadius: 7))
        .onAppear { searchFocused = true }
    }

    private var inboxButton: some View {
        let pending = model.pendingActionCount
        let unread = model.unreadCount
        let counts = String(format: tr("session_island_inbox_counts"), pending, unread)
        return Button {
            island?.activate()
            model.setViewingConversation(false)
            NSApp.keyWindow?.makeFirstResponder(nil)
            showingInbox = true
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "tray")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SessionIslandStyle.secondaryText)
                Text(unread == 0 ? "0" : SessionIslandController.badgeText(count: unread))
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(unread > 0 ? SessionIslandStyle.text : SessionIslandStyle.mutedText)
            }
            .fixedSize()
            .padding(.horizontal, 2)
            .frame(minWidth: IconControl.hitSize, minHeight: IconControl.hitSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(opening != nil)
        .help("\(tr("inbox_open")) · \(counts)")
        .accessibilityLabel(tr("inbox_title"))
        .accessibilityValue(counts)
        .accessibilityIdentifier("workspace-inbox-button")
    }

    private var newSessionButton: some View {
        Button { creatingSession = true } label: {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(SessionIslandStyle.secondaryText)
                .iconHitArea()
        }
        .buttonStyle(.plain)
        .help(tr("new_session"))
        .accessibilityLabel(tr("new_session"))
        .accessibilityIdentifier("workspace-new-session")
        .disabled(!canCreateSession)
        .opacity(canCreateSession ? 1 : 0.42)
    }

    private var inboxPage: some View {
        VStack(spacing: 0) {
            inboxHeader.measuredForSessionIsland(.inboxHeader)
            InboxView(model: model) { key, _ in
                openSession(key, markSessionRead: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SessionIslandStyle.background)
    }

    private var inboxHeader: some View {
        let back = tr(showingConversation ? "session_island_inbox_back_to_chat" : "back_to_sessions")
        return HStack(spacing: 6) {
            Button {
                showingInbox = false
            } label: {
                Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold)).iconHitArea()
            }
            .buttonStyle(.plain)
            .foregroundStyle(SessionIslandStyle.secondaryText)
            .help(back)
            .accessibilityLabel(back)
            .accessibilityIdentifier("workspace-inbox-back")
            .keyboardShortcut(.cancelAction)
            .disabled(opening != nil)
            Text(tr("inbox_title"))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SessionIslandStyle.text)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, minHeight: IconControl.hitSize, alignment: .leading)
                .background { if island != nil { SessionIslandDragHandle() } }
            if opening != nil { ProgressView().controlSize(.small) }
            islandControls
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func conversationHeader(_ list: SessionIslandList) -> some View {
        let desktopStreaming = model.snapshot?.desktop.status == .streaming
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    showingConversation = false
                    opening = nil
                } label: {
                    Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold)).iconHitArea()
                }
                .buttonStyle(.plain)
                .help(tr("back_to_sessions"))
                .accessibilityLabel(tr("back_to_sessions"))
                .accessibilityIdentifier("workspace-back-to-sessions")
                Text(conversationTitle)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SessionIslandStyle.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: IconControl.hitSize, alignment: .leading)
                    .background { if island != nil { SessionIslandDragHandle() } }
                if list.runningCount > 0 { jumpButton(list) }
                islandControls
            }
            HStack(spacing: 6) {
                if opening == nil, let host = model.selectedHost, let session = model.selectedSession {
                    HarnessIcon(provider: session.provider, size: 15)
                    Text(HarnessIcon.name(for: session.provider))
                        .foregroundStyle(HarnessIcon.tint(for: session.provider))
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text("· \(model.displayName(for: host))")
                        .font(.caption)
                        .foregroundStyle(SessionIslandStyle.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                conversationActions(desktopStreaming: desktopStreaming)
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
        .background(alignment: .bottom) { Divider().overlay(SessionIslandStyle.border) }
    }

    private var conversationTitle: String {
        guard opening == nil else { return tr("opening_session") }
        guard let title = model.selectedSession?.title, !title.isEmpty else { return tr("untitled_session") }
        return title
    }

    private func conversationActions(desktopStreaming: Bool) -> some View {
        HStack(spacing: 1) {
            inboxButton
            if opening == nil, let state = model.snapshot, let hostID = state.selectedHost, let sessionID = state.selectedSession {
                let parent = WorkspaceSessionKey(hostId: hostID, sessionId: sessionID)
                if AssociatedTasks(parent: parent, in: state)?.hasContent == true {
                    Button { taskSelection = AssociatedTaskSelection(parent: parent) } label: {
                        Image(systemName: "arrow.triangle.branch").font(.system(size: 13)).iconHitArea()
                    }
                    .buttonStyle(.borderless).help(tr("associated_tasks_title"))
                    .accessibilityLabel(tr("associated_tasks_title"))
                    .accessibilityIdentifier("chat-associated-tasks")
                }
                Button { handoffTarget = SessionHandoffTarget(source: parent) } label: {
                    Image(systemName: "arrow.right.arrow.left.circle").font(.system(size: 13)).iconHitArea()
                }
                .buttonStyle(.borderless)
                .help(tr("session_handoff_shortcut"))
                .accessibilityLabel(tr("session_handoff_action"))
                .accessibilityIdentifier("chat-handoff-session")
                .disabled(!model.connected || !canCreateSession || model.busy)
            }
            if opening == nil, let state = model.snapshot, let agent = state.selectedAgent,
               state.agents.first(where: { $0.id == agent })?.canPause == true {
                let paused = state.agentPause == .paused
                let action = tr(paused ? "resume_agent" : "pause_agent")
                Button {
                    model.command { try await $0.setAgentPaused(hostId: state.selectedHost ?? "", agentId: agent, paused: !paused) }
                } label: {
                    Image(systemName: paused ? "play.circle" : "pause.circle").font(.system(size: 13)).iconHitArea()
                }
                    .buttonStyle(.borderless).help(action).accessibilityLabel(action)
            }
            Button(action: openDesktop) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "display").font(.system(size: 13))
                    if desktopStreaming {
                        Circle()
                            .fill(model.desktopOperating ? Color.orange : Color.green)
                            .frame(width: 7, height: 7)
                            .offset(x: 3, y: -2)
                    }
                }.iconHitArea()
            }
            .buttonStyle(.borderless)
            .help(tr(desktopStreaming ? "focus_desktop_shortcut" : "open_desktop_shortcut"))
            .accessibilityLabel(tr("open_desktop"))
            .accessibilityIdentifier("chat-open-desktop")
            .disabled(!model.connected || opening != nil || model.busy)
            .contextMenu {
                if let openDesktopOperate {
                    Button(tr(model.desktopOperating ? "desktop_watch_now" : "desktop_operate_now"), action: openDesktopOperate)
                        .disabled(!model.connected || opening != nil || model.busy)
                }
            }
            if desktopStreaming, let openDesktopOperate {
                Button(action: openDesktopOperate) {
                    Image(systemName: model.desktopOperating ? "hand.raised.fill" : "cursorarrow.click.2")
                        .font(.system(size: 13))
                        .foregroundStyle(model.desktopOperating ? Color.orange : Color.secondary)
                        .iconHitArea()
                }
                .buttonStyle(.borderless)
                .help(tr(model.desktopOperating ? "desktop_watch_now" : "desktop_operate_now"))
                .accessibilityLabel(tr("toggle_desktop_operate"))
                .accessibilityIdentifier("chat-toggle-desktop-operate")
                .disabled(!model.connected || opening != nil || model.busy)
            }
        }
    }

    @ViewBuilder
    private var islandControls: some View {
        if let island {
            let pinLabel = tr(island.isPinned ? "session_island_unpin" : "session_island_pin")
            Button(action: island.togglePin) {
                Image(systemName: island.isPinned ? "pin.fill" : "pin")
                    .foregroundStyle(island.isPinned ? SessionIslandStyle.running : SessionIslandStyle.secondaryText)
                    .font(.system(size: 13, weight: .medium))
                    .iconHitArea()
            }
            .buttonStyle(.plain)
            .help(pinLabel)
            .accessibilityLabel(pinLabel)
            .accessibilityIdentifier("workspace-island-pin")
            Button(action: island.collapse) {
                Image(systemName: "chevron.up")
                    .foregroundStyle(SessionIslandStyle.secondaryText)
                    .font(.system(size: 12, weight: .semibold))
                    .iconHitArea()
            }
            .buttonStyle(.plain)
            .help(tr("session_island_collapse"))
            .accessibilityLabel(tr("session_island_collapse"))
            .accessibilityIdentifier("workspace-island-collapse")
        }
    }

    private func jumpButton(_ list: SessionIslandList) -> some View {
        let count = list.runningCount
        let label = String(format: tr("session_island_jump"), count)
        return Button {
            if let key = list.nextRunning(after: list.selected) { openSession(key) }
        } label: {
            Image(systemName: "bolt.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SessionIslandStyle.running)
                .iconHitArea()
        }
        .buttonStyle(.plain)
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

    private func sessionList(_ list: SessionIslandList) -> some View {
        let filter = activeFilter(list)
        let rows = list.rows(for: filter)
        return VStack(spacing: 0) {
            statusFilters(list, active: filter)
                .padding(.bottom, 8)
                .measuredForSessionIsland(.listControls)
                .layoutPriority(1)
            if rows.isEmpty {
                ScrollView {
                    emptyList(searching: !list.query.isEmpty || model.showArchived || sessionProvider != nil || filter != .recent)
                }
                .frame(minHeight: 0, maxHeight: .infinity)
            } else {
                sessionRows(rows, list: list)
            }
        }
    }

    private func statusFilters(_ list: SessionIslandList, active: SessionIslandFilter) -> some View {
        let all: SessionIslandFilter = active == .allSessions || !list.query.isEmpty ? .allSessions : .all
        let filters: [SessionIslandFilter] = model.showArchived ? [.allSessions] : [.recent, all, .running, .pending]
        return HStack(spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 3) {
                    ForEach(filters, id: \.self) { filter in
                        filterButton(filter, active: active, list: list)
                    }
                }
            }
            .scrollIndicators(.hidden)
            listOptions(list, active: active)
        }
        .padding(.horizontal, 12)
        .frame(height: IconControl.hitSize)
    }

    private func filterButton(_ filter: SessionIslandFilter, active: SessionIslandFilter, list: SessionIslandList) -> some View {
        let selected = filter == active
        let name = tr(model.showArchived ? "session_island_archived" : "session_island_\(filter.rawValue)")
        let count = list.count(for: filter)
        return Button {
            selectFilter(filter, in: list)
        } label: {
            HStack(spacing: 4) {
                Text(name)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            }
            .fixedSize()
            .foregroundStyle(selected ? SessionIslandStyle.text : SessionIslandStyle.secondaryText)
            .padding(.horizontal, 5)
            .frame(minHeight: 29)
            .overlay(alignment: .bottom) {
                if selected {
                    Capsule().fill(SessionIslandStyle.running)
                        .frame(height: 2)
                        .padding(.horizontal, 5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityValue("\(count)")
        .accessibilityHint(filter == .all ? tr("session_island_active_hint") : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("workspace-filter-\(filter.rawValue)")
    }

    private func listOptions(_ list: SessionIslandList, active: SessionIslandFilter) -> some View {
        let providers = list.providers.sorted {
            HarnessIcon.name(for: $0).localizedStandardCompare(HarnessIcon.name(for: $1)) == .orderedAscending
        }
        let platform = sessionProvider.map(HarnessIcon.name(for:)) ?? tr("session_island_all_harnesses")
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
            .font(.system(size: 11.5, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .controlSize(.small)
        .fixedSize()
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

    private func sessionRows(_ rows: [SessionIslandSession], list: SessionIslandList) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 7) {
                if model.groupByProject {
                    let groups = SessionProjectGrouper.group(rows, otherTitle: tr("project_group_other"), workspaceOf: { $0.session.gitWorkspace })
                    ForEach(groups) { group in
                        HStack(spacing: 5) {
                            Image(systemName: group.isGitRepo ? "folder.fill" : "tray")
                            Text(group.title).fontWeight(.semibold).lineLimit(1)
                            Spacer(minLength: 0)
                            Text("\(group.rows.count)").monospacedDigit()
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(SessionIslandStyle.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.top, 5)
                        ForEach(group.rows) { row in sessionRow(row, list: list) }
                    }
                } else {
                    ForEach(rows) { row in sessionRow(row, list: list) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .measuredForSessionIsland(.listRows)
        }
        .frame(maxHeight: .infinity)
    }

    private func sessionRow(_ row: SessionIslandSession, list: SessionIslandList) -> some View {
        SessionIslandRow(
            model: model,
            row: row,
            selected: list.selected == row.id,
            searching: !list.query.isEmpty,
            canHandoff: canCreateSession,
            open: { openSession(row.id) },
            handoff: { handoffTarget = SessionHandoffTarget(source: row.id) },
            inspect: { taskSelection = AssociatedTaskSelection(parent: row.id, childID: $0) }
        )
    }

    private func openSession(_ key: WorkspaceSessionKey, markSessionRead: Bool = false) {
        guard opening == nil, !model.busy else { return }
        island?.activate()
        let previousConversation = showingConversation
        taskSelection = nil
        handoffTarget = nil
        opening = key
        if !showingInbox { showingConversation = true }
        Task {
            let opened = await model.open(key)
            guard opening == key else { return }
            opening = nil
            if opened {
                showingConversation = true
                showingInbox = false
                if markSessionRead {
                    model.markSessionNotificationsRead(hostId: key.hostId, sessionId: key.sessionId)
                }
            } else {
                showingConversation = previousConversation
            }
        }
    }

    private func emptyList(searching: Bool) -> some View {
        VStack(spacing: 14) {
            Image(systemName: searching ? "magnifyingglass" : "bubble.left.and.bubble.right")
                .font(.system(size: 36, weight: .light)).foregroundStyle(.secondary)
            if model.snapshot?.initialized != true {
                if model.nativeError != nil {
                    Button(tr("retry")) { Task { await model.initialize() } }
                } else { ProgressView(tr("initializing_identity")) }
            } else {
                Text(tr(searching ? "no_session_matches" : "no_sessions"))
                    .font(.headline)
                    .foregroundStyle(SessionIslandStyle.text)
                if !searching {
                    Text(tr("session_list_hint")).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if canCreateSession {
                        Button(tr("new_session")) { creatingSession = true }.buttonStyle(.borderedProminent)
                    } else if model.snapshot?.connection == .connecting || model.recovering || model.snapshot?.connection == .awaitingTrust {
                        ProgressView(tr(model.recovering ? "reconnecting" : model.snapshot?.connection == .awaitingTrust ? "awaiting_trust" : "connecting"))
                        Button(tr("disconnect")) { model.disconnect() }
                    } else if let host = model.selectedHost {
                        if model.snapshot?.failure?.kind == .hostKeyChanged {
                            Button(tr("forget_host_key"), role: .destructive) { model.forgetHost(host.id) }
                        }
                        Button(tr("connect")) { model.connect(host.id) }.buttonStyle(.borderedProminent).disabled(model.busy)
                    } else {
                        Button(tr("add_host")) { editor = HostDraft() }.buttonStyle(.borderedProminent)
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
            Text(connectionLabel(model.snapshot?.connection ?? .disconnected)).font(.caption)
            Spacer()
            if model.recovering {
                Button(tr("cancel_reconnect")) { model.disconnect() }
            } else if model.snapshot?.connection == .awaitingTrust {
                Button(tr("disconnect")) { model.disconnect() }
            } else if let host = model.selectedHost {
                if model.snapshot?.failure?.kind == .hostKeyChanged {
                    Button(tr("forget_host_key"), role: .destructive) { model.forgetHost(host.id) }
                }
                Button(tr("connect")) { model.connect(host.id) }.disabled(model.busy || model.snapshot?.connection == .connecting)
            }
        }.padding(12).background(.orange.opacity(0.08))
    }

    private var footer: some View {
        HStack(spacing: 4) {
            WorkspaceHostMenu(model: model) { editor = $0 }
                .frame(width: IconControl.hitSize, height: IconControl.hitSize)
            Spacer(minLength: 0)
            if model.diagnostic != nil { ClientDiagnosticsButton(model: model) }
            Button(action: openSettings) { Image(systemName: "gearshape").iconHitArea() }
                .buttonStyle(.plain).help(tr("settings")).accessibilityLabel(tr("settings"))
            WorkspaceMoreMenu(
                model: model, island: island, openLocalHost: openLocalHost, openDesktop: openDesktop,
                openControlRoom: {
                    if let openControlRoom { openControlRoom() }
                    else { showingWorkspaceUsage = true }
                }
            )
            .frame(width: IconControl.hitSize, height: IconControl.hitSize)
        }.font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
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
    case inboxHeader, inboxControls, inboxRows, inboxHint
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

private struct WorkspaceHostMenu: NSViewRepresentable {
    let model: ClientModel
    let edit: (HostDraft) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(model: model, edit: edit) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let label = tr("hosts")
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.isBordered = false
        button.bezelStyle = .smallSquare
        button.imagePosition = .imageOnly
        (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        button.toolTip = label
        button.setAccessibilityLabel(label)

        let heading = NSMenuItem(title: label, action: nil, keyEquivalent: "")
        heading.image = NSImage(systemSymbolName: "server.rack", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: NSFont.smallSystemFontSize, weight: .regular))
        let menu = NSMenu(title: label)
        menu.autoenablesItems = false
        menu.addItem(heading)
        menu.addItem(context.coordinator.item(tr("add_host"), .add))
        menu.delegate = context.coordinator
        button.menu = menu
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.model = model
        context.coordinator.edit = edit
    }

    @MainActor
    final class Coordinator: NSObject, NSMenuDelegate {
        enum Action {
            case add, edit(String), connect(String), disconnect(String)
        }

        var model: ClientModel
        var edit: (HostDraft) -> Void
        private var tracking = false

        init(model: ClientModel, edit: @escaping (HostDraft) -> Void) {
            self.model = model
            self.edit = edit
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            // Keep the same native rows and submenus until the current tracking session ends.
            guard !tracking else { return }
            for item in menu.items.dropFirst(2) { menu.removeItem(item) }
            guard let snapshot = model.snapshot else { return }
            let connections = Dictionary(uniqueKeysWithValues: snapshot.hostConnections.map { ($0.hostId, $0) })
            for host in snapshot.hosts {
                let info = connections[host.id]
                let status = info?.connection ?? .disconnected
                let title = "\(model.displayName(for: host)) · \(connectionLabel(status))"
                let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let submenu = NSMenu(title: title)
                submenu.autoenablesItems = false
                if status == .connected, let backend = info?.terminalBackend {
                    let runtimeItem = NSMenuItem(title: terminalBackendLabel(backend), action: nil, keyEquivalent: "")
                    runtimeItem.isEnabled = false
                    submenu.addItem(runtimeItem)
                    submenu.addItem(.separator())
                }
                submenu.addItem(item(tr("machine_settings"), .edit(host.id)))
                if status == .connected || status == .awaitingTrust {
                    submenu.addItem(item(tr("disconnect"), .disconnect(host.id)))
                } else {
                    let connect = item(tr("connect"), .connect(host.id))
                    connect.isEnabled = !model.busy
                    submenu.addItem(connect)
                }
                row.submenu = submenu
                menu.addItem(row)
            }
        }

        func menuWillOpen(_ menu: NSMenu) { tracking = true }
        func menuDidClose(_ menu: NSMenu) { tracking = false }

        func item(_ title: String, _ action: Action) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action
            return item
        }

        @objc private func invoke(_ item: NSMenuItem) {
            switch item.representedObject as? Action {
            case .add: edit(HostDraft())
            case .edit(let id):
                guard let host = model.snapshot?.hosts.first(where: { $0.id == id }) else { return }
                edit(HostDraft(host, alias: model.hostAlias(for: id)))
            case .connect(let id): model.connect(id)
            case .disconnect(let id):
                model.command(scoped: false) { try await $0.disconnectHost(hostId: id) }
            case nil: break
            }
        }
    }
}
