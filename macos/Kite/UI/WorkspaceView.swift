import SwiftUI

struct WorkspaceView: View {
    @Bindable var model: ClientModel
    let openDesktop: () -> Void
    let openLocalHost: () -> Void
    @Environment(\.openSettings) private var openSettings
    @State private var editor: HostDraft?
    @State private var creatingSession = false
    @State private var showingWorkspaceUsage = false
    @State private var sessionSearch = ""
    @State private var showingConversation = false
    @State private var opening: WorkspaceSessionKey?
    @State private var taskSelection: TaskSelection?

    private struct TaskSelection: Identifiable {
        let host: String
        let parent: String
        let task: SubagentInfo
        var id: String { "\(host)/\(parent)/\(task.id)" }
    }

    private struct SessionRow: Identifiable {
        let host: HostRecord
        let session: SessionInfo
        let connection: ConnectionStatus
        var id: WorkspaceSessionKey { WorkspaceSessionKey(hostId: host.id, sessionId: session.id) }

        func matches(_ query: String) -> Bool {
            if query.isEmpty { return true }
            return [host.host, session.title, session.preview, session.provider].contains { $0.localizedCaseInsensitiveContains(query) }
                || session.subagents.contains { task in
                    [task.name, task.task, task.machine ?? "", task.provider ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
                }
        }
    }

    private var canCreateSession: Bool {
        !model.busy && model.snapshot?.hostConnections.contains { $0.connection == .connected } == true
    }

    var body: some View {
        VStack(spacing: 0) {
            if showingConversation { conversationHeader }
            else { listHeader }
            Divider()
            ClientErrorBanner(model: model)
            if opening != nil {
                ProgressView(tr("opening_session")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showingConversation {
                VStack(spacing: 0) {
                    if !model.connected { connectionNotice }
                    ChatPane(model: model)
                }
            } else {
                sessionList
            }
            Divider()
            footer
        }
        .frame(width: 560, height: min(700, (NSScreen.main?.visibleFrame.height ?? 760) - 40))
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(Color(red: 0.25, green: 0.78, blue: 0.77))
        .sheet(item: $editor) { draft in HostEditor(model: model, draft: draft) }
        .sheet(isPresented: $creatingSession) {
            SessionEditor(model: model) { showingConversation = true }
        }
        .sheet(isPresented: $showingWorkspaceUsage) { WorkspaceAccountUsageSheet(model: model) }
        .sheet(isPresented: Binding(get: { model.snapshot?.pendingHostKey != nil }, set: { _ in })) {
            if let pending = model.snapshot?.pendingHostKey { TrustSheet(model: model, pending: pending) }
        }
        .sheet(item: $taskSelection) { value in
            AssociatedTaskPreview(model: model, host: value.host, parent: value.parent, task: value.task)
        }
    }

    private var listHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: "paperplane.fill").font(.title3).foregroundStyle(.orange)
            Text(tr("sessions")).font(.title3.weight(.semibold))
            Spacer()
            Button { creatingSession = true } label: { Label(tr("new_session"), systemImage: "square.and.pencil") }
                .buttonStyle(.borderless).disabled(!canCreateSession)
        }.padding(16)
    }

    private var conversationHeader: some View {
        HStack(spacing: 12) {
            Button {
                showingConversation = false
                opening = nil
            } label: { Image(systemName: "chevron.left").font(.body.weight(.semibold)).frame(width: 24, height: 28) }
                .buttonStyle(.plain).help(tr("back_to_sessions")).accessibilityLabel(tr("back_to_sessions"))
            VStack(alignment: .leading, spacing: 3) {
                Text(opening == nil ? (model.selectedSession?.title.isEmpty == false ? model.selectedSession!.title : tr("untitled_session")) : tr("opening_session"))
                    .font(.headline).lineLimit(1)
                if opening == nil, let host = model.selectedHost {
                    Text([providerLabel(model.selectedSession?.provider ?? ""), host.host].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Button(action: openDesktop) { Image(systemName: "display").font(.title3) }
                .buttonStyle(.borderless).help(tr("open_desktop")).accessibilityLabel(tr("open_desktop"))
                .disabled(!model.connected || opening != nil || model.busy)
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
                    Button { sessionSearch = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain).accessibilityLabel(tr("clear_search"))
                }
            }.padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
                .padding(.horizontal, 16).padding(.top, 12)
            HStack {
                Picker(tr("sessions"), selection: $model.showArchived) {
                    Text(tr("active_sessions")).tag(false)
                    Text(tr("archived_sessions")).tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                Menu {
                    sortOption("sort_newest", order: .newest)
                    sortOption("sort_oldest", order: .oldest)
                    sortOption("sort_activity", order: .recentActivity)
                    sortOption("sort_title", order: .title)
                } label: { Image(systemName: "line.3.horizontal.decrease") }
                    .menuStyle(.borderlessButton).fixedSize().help(tr("session_sort"))
            }.padding(.horizontal, 16).padding(.vertical, 12)
            if rows.isEmpty {
                emptyList(searching: !query.isEmpty)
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
            if session.delegatedChild && !model.showArchived && query.isEmpty && !selected { return nil }
            let row = SessionRow(host: host, session: session, connection: connections[key.hostId] ?? .disconnected)
            return row.matches(query) ? row : nil
        }
    }

    private func sessionRow(_ row: SessionRow, searching: Bool) -> some View {
        let session = row.session
        let selected = model.snapshot?.selectedHost == row.host.id && model.snapshot?.selectedSession == session.id
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                let key = row.id
                opening = key
                showingConversation = true
                Task {
                    let opened = await model.open(session, hostId: row.host.id)
                    guard opening == key else { return }
                    opening = nil
                    if !opened { showingConversation = false }
                }
            } label: {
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
                            Text("\(providerLabel(session.provider)) · \(row.host.host)").lineLimit(1)
                        }.font(.caption2).foregroundStyle(.secondary)
                    }
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(model.busy)
                .contextMenu {
                    Button(tr(session.archived ? "restore_session" : "archive_session")) {
                        model.command(scoped: false) { try await $0.archiveSession(hostId: row.host.id, sessionId: session.id, archived: !session.archived) }
                    }.disabled(row.connection != .connected)
                }
            SubagentTree(agents: session.subagents, failed: session.subagentsError, connected: row.connection == .connected, searching: searching) {
                taskSelection = TaskSelection(host: row.host.id, parent: session.id, task: $0)
            }.padding(.leading, 68).padding(.trailing, 12)
        }.background(selected ? Color.cyan.opacity(0.07) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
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
                    } else if model.snapshot?.connection == .connecting || model.recovering {
                        ProgressView(tr(model.recovering ? "reconnecting" : "connecting"))
                        Button(tr("disconnect")) { model.disconnect() }
                    } else if let host = model.selectedHost {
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
            } else if let host = model.selectedHost {
                Button(tr("connect")) { model.connect(host.id) }.disabled(model.busy || model.snapshot?.connection == .connecting)
            }
        }.padding(12).background(.orange.opacity(0.08))
    }

    private var footer: some View {
        HStack(spacing: 16) {
            hostMenu
            Button { showingWorkspaceUsage = true } label: { Label(tr("usage_overview_open"), systemImage: "gauge.with.dots.needle.67percent") }
                .buttonStyle(.plain).help(tr("usage_overview"))
            Spacer(minLength: 0)
            Button(action: openDesktop) { Image(systemName: "display") }
                .buttonStyle(.plain).help(tr("open_desktop")).accessibilityLabel(tr("open_desktop"))
                .disabled(!model.connected || model.busy)
            Button {
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            } label: { Image(systemName: "gearshape") }
                .buttonStyle(.plain).help(tr("settings")).accessibilityLabel(tr("settings"))
            Menu {
                Button(tr("local_host"), action: openLocalHost)
                Divider()
                Text(tr("menu_bar_hint"))
                Button(tr("quit_kite")) { NSApp.terminate(nil) }.keyboardShortcut("q")
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize().help(tr("more_actions"))
        }.font(.callout).padding(.horizontal, 18).padding(.vertical, 14)
    }

    private func sortOption(_ key: String, order: SessionSortOrder) -> some View {
        Button { model.command(scoped: false) { try await $0.setWorkspaceSort(order: order) } } label: {
            if model.snapshot?.workspaceSessionSort == order { Label(tr(key), systemImage: "checkmark") }
            else { Text(tr(key)) }
        }
    }

    private var hostMenu: some View {
        Menu {
            Button(tr("add_host")) { editor = HostDraft() }
            ForEach(model.snapshot?.hosts ?? [], id: \.id) { host in
                let status = model.snapshot?.hostConnections.first { $0.hostId == host.id }?.connection ?? .disconnected
                Menu {
                    Button(tr("machine_settings")) { editor = HostDraft(host) }
                    if status == .connected {
                        Button(tr("disconnect")) { model.command(scoped: false) { try await $0.disconnectHost(hostId: host.id) } }
                    } else {
                        Button(tr("connect")) { model.connect(host.id) }.disabled(model.busy)
                    }
                } label: { Text("\(host.host) · \(connectionLabel(status))") }
            }
        } label: { Label(tr("hosts"), systemImage: "desktopcomputer") }
            .menuStyle(.borderlessButton).fixedSize()
    }
}

struct ClientErrorBanner: View {
    let model: ClientModel
    var body: some View {
        if let error = model.nativeError ?? model.snapshot?.failure?.details {
            HStack(alignment: .top) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("action_failed")).fontWeight(.medium)
                    DisclosureGroup(tr("details")) {
                        ScrollView { Text(error).font(.caption.monospaced()).textSelection(.enabled) }.frame(maxHeight: 100)
                    }
                }
                Spacer()
                Button { model.clearError() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel(tr("dismiss_error"))
            }.padding(12).background(.orange.opacity(0.08))
            Divider()
        }
    }
}
