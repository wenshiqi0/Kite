import SwiftUI

struct WorkspaceView: View {
    static let sheetWidth: CGFloat = 400
    static let actionTint = NSColor(srgbRed: 0.25, green: 0.78, blue: 0.77, alpha: 1)

    @Bindable var model: ClientModel
    let openDesktop: () -> Void
    let openLocalHost: () -> Void
    let openSettings: () -> Void
    var openDesktopOperate: (() -> Void)? = nil
    var openControlRoom: (() -> Void)? = nil
    @State var editor: HostDraft?
    @State private var creatingSession = false
    @State private var showingWorkspaceUsage = false
    @State private var showingInbox = false
    @State private var sessionSearch = ""
    @State private var showingConversation = false
    @State private var opening: WorkspaceSessionKey?
    @State private var taskSelection: AssociatedTaskSelection?
    @State private var handoffTarget: SessionHandoffTarget?

    private struct SessionRow: Identifiable {
        let host: HostRecord
        let session: SessionInfo
        let connection: ConnectionStatus
        var id: WorkspaceSessionKey { WorkspaceSessionKey(hostId: host.id, sessionId: session.id) }
    }

    private var canCreateSession: Bool {
        !model.busy && model.snapshot?.hostConnections.contains { $0.connection == .connected } == true
    }

    var body: some View {
        VStack(spacing: 0) {
            if showingConversation { conversationHeader }
            else { listHeader }
            Divider()
            if opening != nil {
                ProgressView(tr("opening_session")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showingConversation {
                VStack(spacing: 0) {
                    if !model.connected { connectionNotice }
                    ChatPane(model: model, openDesktop: openDesktop)
                }
            } else {
                sessionList
            }
            Divider()
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(Color(nsColor: Self.actionTint))
        .sheet(item: $editor) { draft in HostEditor(model: model, draft: draft) }
        .sheet(isPresented: $creatingSession) {
            SessionEditor(model: model) { showingConversation = true }
        }
        .sheet(isPresented: $showingWorkspaceUsage) { WorkspaceAccountUsageSheet(model: model) }
        .sheet(isPresented: Binding(get: { editor == nil && model.pendingHostKey != nil }, set: { _ in })) {
            if let pending = model.pendingHostKey { TrustSheet(model: model, pending: pending) }
        }
        .sheet(item: $taskSelection) { value in
            AssociatedTaskSheet(model: model, selection: value, takeOver: { openSession($0) })
        }
        .sheet(item: $handoffTarget) { value in
            SessionHandoffSheet(model: model, source: value.source) {
                showingInbox = false
                opening = nil
                showingConversation = true
            }
        }
        .onChange(of: showingConversation, initial: true) { _, value in
            model.setViewingConversation(value)
        }
        .onChange(of: model.navigationRequest?.id, initial: true) { _, _ in
            guard let request = model.navigationRequest else { return }
            model.consumeNavigationRequest(request.id)
            showingInbox = false
            openSession(request.session, markSessionRead: true)
        }
        .onChange(of: model.showActiveConversationTrigger) { _, _ in
            guard model.selectedSession != nil else { return }
            showingInbox = false
            opening = nil
            showingConversation = true
        }
        .onChange(of: model.sessionHandoffRequestTrigger) { _, _ in
            guard model.connected,
                  canCreateSession,
                  let hostId = model.snapshot?.selectedHost,
                  let sessionId = model.snapshot?.selectedSession else { return }
            showingInbox = false
            handoffTarget = SessionHandoffTarget(source: WorkspaceSessionKey(hostId: hostId, sessionId: sessionId))
        }
    }

    private var listHeader: some View {
        HStack(spacing: 10) {
            Image(nsImage: KiteMark.image).renderingMode(.template).foregroundStyle(.orange).accessibilityHidden(true)
            Text(tr("sessions")).font(.title3.weight(.semibold))
            Spacer()
            inboxButton
            Button { creatingSession = true } label: { Image(systemName: "square.and.pencil").font(.title3).iconHitArea() }
                .buttonStyle(.borderless).help(tr("new_session")).accessibilityLabel(tr("new_session"))
                .disabled(!canCreateSession)
        }.padding(.leading, 16).padding(.trailing, 12).padding(.vertical, 10)
    }

    private var inboxButton: some View {
        let pending = model.pendingActionCount
        let unread = model.unreadCount
        let count = model.inboxBadgeCount
        return Button {
            showingInbox.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: count > 0 ? "tray.full.fill" : "tray")
                    .font(.title3)
                    .foregroundStyle(pending > 0 ? Color.orange : count > 0 ? Color.accentColor : Color.primary)
                if count > 0 {
                    Text(WorkspaceStatusItem.badgeText(count: count))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(pending > 0 ? Color.black : Color.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(pending > 0 ? Color.orange : Color.accentColor, in: Capsule())
                }
            }
        }
        .buttonStyle(.borderless)
        .help(pending > 0
            ? String(format: tr("inbox_badge_pending"), pending)
            : unread > 0 ? String(format: tr("inbox_badge_unread"), unread) : tr("inbox_open"))
        .accessibilityLabel(tr("inbox_title"))
        .accessibilityValue(count > 0 ? WorkspaceStatusItem.badgeText(count: count) : "")
        .accessibilityIdentifier("workspace-inbox-button")
        .popover(isPresented: $showingInbox, arrowEdge: .bottom) {
            InboxView(model: model) { key, _ in
                showingInbox = false
                openSession(key, markSessionRead: true)
            }
        }
    }

    private var conversationHeader: some View {
        let desktopStatus = model.snapshot?.desktop.status ?? .idle
        let desktopStreaming = desktopStatus == .streaming
        return HStack(spacing: 6) {
            Button {
                showingConversation = false
                opening = nil
            } label: {
                Image(systemName: "chevron.left").font(.body.weight(.semibold)).iconHitArea()
            }
                .buttonStyle(.plain).help(tr("back_to_sessions")).accessibilityLabel(tr("back_to_sessions"))
            VStack(alignment: .leading, spacing: 3) {
                Text(opening == nil ? (model.selectedSession?.title.isEmpty == false ? model.selectedSession!.title : tr("untitled_session")) : tr("opening_session"))
                    .font(.headline).lineLimit(1)
                if opening == nil, let host = model.selectedHost {
                    HStack(spacing: 5) {
                        Text([providerLabel(model.selectedSession?.provider ?? ""), model.displayName(for: host)].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        if let session = model.selectedSession {
                            DelegationPolicyBadge(policy: session.delegationPolicy, inheritedFromParent: session.inheritedFromParent)
                        }
                    }
                }
                if opening == nil, let origin = model.selectedSession?.handoffOrigin {
                    handoffOriginChip(origin)
                }
                if opening == nil, let summary = model.selectedSession?.workflowSummary, summary.total > 0 {
                    WorkflowStageSummaryView(summary: summary)
                }
            }
            Spacer(minLength: 0)
            inboxButton
            if opening == nil, let state = model.snapshot, let hostID = state.selectedHost, let sessionID = state.selectedSession {
                let parent = WorkspaceSessionKey(hostId: hostID, sessionId: sessionID)
                if AssociatedTasks(parent: parent, in: state)?.hasContent == true {
                    Button { taskSelection = AssociatedTaskSelection(parent: parent) } label: {
                        Image(systemName: "arrow.triangle.branch").font(.title3).iconHitArea()
                    }
                    .buttonStyle(.borderless).help(tr("associated_tasks_title"))
                    .accessibilityLabel(tr("associated_tasks_title"))
                    .accessibilityIdentifier("chat-associated-tasks")
                }
                Button { handoffTarget = SessionHandoffTarget(source: parent) } label: {
                    Image(systemName: "arrow.right.arrow.left.circle").font(.title3).iconHitArea()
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
                    Image(systemName: paused ? "play.circle" : "pause.circle").font(.title3).iconHitArea()
                }
                    .buttonStyle(.borderless).help(action).accessibilityLabel(action)
            }
            Button(action: openDesktop) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "display").font(.title3)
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
                        .font(.callout)
                        .foregroundStyle(model.desktopOperating ? Color.orange : Color.secondary)
                }
                .buttonStyle(.borderless)
                .help(tr(model.desktopOperating ? "desktop_watch_now" : "desktop_operate_now"))
                .accessibilityLabel(tr("toggle_desktop_operate"))
                .accessibilityIdentifier("chat-toggle-desktop-operate")
                .disabled(!model.connected || opening != nil || model.busy)
            }
        }.padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var sessionList: some View {
        let query = sessionSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = sessions(matching: query)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(tr("search_sessions"), text: $sessionSearch).textFieldStyle(.plain)
                    .accessibilityLabel(tr("search_sessions"))
                if !sessionSearch.isEmpty {
                    Button { sessionSearch = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).iconHitArea()
                    }
                        .buttonStyle(.plain).accessibilityLabel(tr("clear_search"))
                }
            }.padding(.leading, 10).padding(.trailing, 3).padding(.vertical, 2)
                .frame(minHeight: IconControl.hitSize + 4)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
                .padding(.horizontal, 16).padding(.top, 12)
            HStack {
                Picker(tr("sessions"), selection: $model.showArchived) {
                    Text(tr("active_sessions")).tag(false)
                    Text(tr("archived_sessions")).tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                Button { model.groupByProject.toggle() } label: {
                    Image(systemName: model.groupByProject ? "folder.fill" : "folder")
                        .foregroundStyle(model.groupByProject ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.borderless)
                .help(tr("group_by_project"))
                .accessibilityLabel(tr("group_by_project"))
                .accessibilityIdentifier("workspace-group-by-project")
                Menu {
                    sortOption("sort_newest", order: .newest)
                    sortOption("sort_oldest", order: .oldest)
                    sortOption("sort_activity", order: .recentActivity)
                    sortOption("sort_title", order: .title)
                } label: { IconMenuLabel.sessionSort }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help(tr("session_sort")).accessibilityLabel(tr("session_sort"))
            }.padding(.leading, 16).padding(.trailing, 12).padding(.vertical, 6)
            if model.pendingActionCount > 0 {
                Button { showingInbox = true } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                        Text(String(format: tr("inbox_pending_banner"), model.pendingActionCount))
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .accessibilityIdentifier("workspace-pending-banner")
            }
            if rows.isEmpty {
                emptyList(searching: !query.isEmpty)
            } else if model.groupByProject {
                let groups = SessionProjectGrouper.group(
                    rows,
                    otherTitle: tr("project_group_other"),
                    workspaceOf: { $0.session.gitWorkspace }
                )
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(groups) { group in
                            HStack(spacing: 6) {
                                Image(systemName: group.isGitRepo ? "folder.fill" : "tray")
                                    .font(.caption2)
                                    .foregroundStyle(group.isGitRepo ? Color.accentColor : Color.secondary)
                                Text(group.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(group.rows.count)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.top, 10)
                            .padding(.bottom, 4)
                            ForEach(group.rows) { row in
                                sessionRow(row, searching: !query.isEmpty)
                                Divider().padding(.leading, 70)
                            }
                        }
                    }.padding(.horizontal, 10)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            sessionRow(row, searching: !query.isEmpty)
                            Divider().padding(.leading, 70)
                        }
                    }.padding(.horizontal, 10)
                }
            }
        }
    }

    private func sessions(matching query: String) -> [SessionRow] {
        guard let snapshot = model.snapshot else { return [] }
        let hosts = Dictionary(uniqueKeysWithValues: snapshot.hosts.map { ($0.id, $0) })
        let connections = Dictionary(uniqueKeysWithValues: snapshot.hostConnections.map { ($0.hostId, $0.connection) })
        let sessions = Dictionary(uniqueKeysWithValues: snapshot.hostConnections.map { workspace in
            (workspace.hostId, Dictionary(uniqueKeysWithValues: workspace.sessions.map { ($0.id, $0) }))
        })
        return snapshot.workspaceSessionOrder.compactMap { key in
            guard let host = hosts[key.hostId], let session = sessions[key.hostId]?[key.sessionId],
                  session.archived == model.showArchived else { return nil }
            let selected = snapshot.selectedHost == key.hostId && snapshot.selectedSession == key.sessionId
            if session.delegatedChild && query.isEmpty && !selected { return nil }
            guard matches(query, session: session, host: host, hosts: hosts) else { return nil }
            return SessionRow(host: host, session: session, connection: connections[key.hostId] ?? .disconnected)
        }
    }

    private func matches(_ query: String, session: SessionInfo, host: HostRecord, hosts: [String: HostRecord]) -> Bool {
        if query.isEmpty || model.hostMatches(host, query: query) { return true }
        let workspaceFields = [
            session.gitWorkspace?.repoName ?? "",
            session.gitWorkspace?.branch ?? "",
            session.handoffOrigin?.fromTitle ?? "",
            session.handoffOrigin?.fromMachine ?? ""
        ]
        return ([session.title, session.preview, session.provider] + workspaceFields).contains { $0.localizedCaseInsensitiveContains(query) }
            || session.subagents.contains { task in
                if let id = task.hostId, let host = hosts[id], model.hostMatches(host, query: query) { return true }
                return [task.name, task.task, task.machine ?? "", task.provider ?? "", task.role ?? "", task.label ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
            }
    }

    private func handoffOriginChip(_ origin: SessionHandoffOriginInfo) -> some View {
        let machine = origin.fromHostId.map { model.displayHostLabel(for: $0, fallback: origin.fromMachine ?? "") } ?? origin.fromMachine
        return HStack(spacing: 4) {
            Image(systemName: "arrow.right.arrow.left")
                .font(.caption2)
            Text(formatHandoffOriginBadge(machine: machine, provider: origin.fromProvider))
                .font(.caption2)
                .lineLimit(1)
        }
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.accentColor.opacity(0.12), in: Capsule())
    }

    private func sessionRow(_ row: SessionRow, searching: Bool) -> some View {
        let session = row.session
        let selected = model.snapshot?.selectedHost == row.host.id && model.snapshot?.selectedSession == session.id
        return VStack(alignment: .leading, spacing: 0) {
            Button { openSession(row.id) } label: {
                HStack(alignment: .top, spacing: 12) {
                    RoundedRectangle(cornerRadius: 13).fill(.orange.opacity(0.12)).frame(width: 44, height: 44)
                        .overlay { Image(systemName: "bubble.left.and.bubble.right.fill").font(.title3).foregroundStyle(.orange) }
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(session.title.isEmpty ? tr("untitled_session") : session.title)
                                .font(.callout.weight(.semibold)).lineLimit(1)
                            Spacer(minLength: 6)
                            if session.updatedMs > 0 {
                                Text(Date(timeIntervalSince1970: Double(session.updatedMs) / 1000), style: .relative)
                                    .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                            }
                        }
                        Text(session.preview.isEmpty ? tr("session_no_preview") : session.preview)
                            .font(.callout).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                        HStack(spacing: 5) {
                            Circle().fill(sessionStatusColor(session.status, connection: row.connection)).frame(width: 5, height: 5)
                            Text(sessionStatusLabel(session.status, connection: row.connection))
                            Text("·")
                            Text("\(providerLabel(session.provider)) · \(model.displayName(for: row.host))").lineLimit(1)
                        }.font(.caption2).foregroundStyle(.secondary)
                        if let workspace = session.gitWorkspace {
                            HStack(spacing: 5) {
                                Image(systemName: workspace.linked ? "arrow.triangle.branch" : "folder")
                                    .font(.caption2)
                                    .foregroundStyle(workspace.linked ? Color.accentColor : Color.secondary)
                                Text("\(workspace.repoName)@\(workspace.branch)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if workspace.writeLocked {
                                    Label(tr("worktree_write_locked_badge"), systemImage: "lock.fill")
                                        .font(.caption2)
                                        .foregroundStyle(Color.orange)
                                        .lineLimit(1)
                                }
                            }
                        }
                        if let origin = session.handoffOrigin {
                            handoffOriginChip(origin)
                        }
                    }
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(model.busy)
                .contextMenu {
                    Button(tr("session_handoff_action")) {
                        handoffTarget = SessionHandoffTarget(source: row.id)
                    }.disabled(row.connection != .connected || !canCreateSession)
                    Button(tr(session.archived ? "restore_session" : "archive_session")) {
                        model.command(scoped: false) { try await $0.archiveSession(hostId: row.host.id, sessionId: session.id, archived: !session.archived) }
                    }.disabled(row.connection != .connected)
                }
            SubagentTree(model: model, agents: session.subagents, failed: session.subagentsError, connected: row.connection == .connected, workflowSummary: session.workflowSummary, searching: searching) {
                taskSelection = AssociatedTaskSelection(parent: row.id, childID: $0)
            }.padding(.leading, 68).padding(.trailing, 12)
        }.background(selected ? Color.cyan.opacity(0.07) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
    }

    private func openSession(_ key: WorkspaceSessionKey, markSessionRead: Bool = false) {
        guard opening == nil, !model.busy else { return }
        let previousConversation = showingConversation
        taskSelection = nil
        handoffTarget = nil
        opening = key
        showingConversation = true
        Task {
            let opened = await model.open(key)
            guard opening == key else { return }
            opening = nil
            if opened {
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
                Text(tr(searching ? "no_session_matches" : "no_sessions")).font(.headline)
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
        }.padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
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
            Button {
                if let openControlRoom { openControlRoom() }
                else { showingWorkspaceUsage = true }
            } label: { Image(systemName: "gauge.with.dots.needle.67percent").iconHitArea() }
                .buttonStyle(.plain).help(tr("control_room_title")).accessibilityLabel(tr("control_room_title"))
                .accessibilityIdentifier("workspace-control-room")
            Spacer(minLength: 0)
            ClientDiagnosticsButton(model: model)
            Button(action: openDesktop) { Image(systemName: "display").iconHitArea() }
                .buttonStyle(.plain).help(tr("open_desktop_shortcut")).accessibilityLabel(tr("open_desktop"))
                .disabled(!model.connected || model.busy)
            Button(action: openSettings) { Image(systemName: "gearshape").iconHitArea() }
                .buttonStyle(.plain).help(tr("settings")).accessibilityLabel(tr("settings"))
            Menu {
                Button(tr("local_host"), action: openLocalHost)
                Divider()
                Text(tr("menu_bar_hint"))
                Button(tr("quit_kite")) { NSApp.terminate(nil) }.keyboardShortcut("q")
            } label: { IconMenuLabel.moreActions }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(tr("more_actions")).accessibilityLabel(tr("more_actions"))
        }.font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func sortOption(_ key: String, order: SessionSortOrder) -> some View {
        Button { model.command(scoped: false) { try await $0.setWorkspaceSort(order: order) } } label: {
            if model.snapshot?.workspaceSessionSort == order { Label(tr(key), systemImage: "checkmark") }
            else { Text(tr(key)) }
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
