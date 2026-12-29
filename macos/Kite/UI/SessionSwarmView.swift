import SwiftUI

func swarmText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "Swarm", comment: "")
}

func swarmFormat(_ key: String, _ values: CVarArg...) -> String {
    String(format: swarmText(key), locale: .current, arguments: values)
}

extension View {
    func swarmSessionMonitoring(model: ClientModel, session: WorkspaceSessionKey?, loader: AntigravitySwarmLoader,
                                active: Bool, expanded: Bool) -> some View {
        modifier(SwarmSessionMonitoring(model: model, session: session, loader: loader, active: active, expanded: expanded))
    }
}

private struct SwarmSessionMonitoring: ViewModifier {
    let model: ClientModel
    let session: WorkspaceSessionKey?
    let loader: AntigravitySwarmLoader
    let active: Bool
    let expanded: Bool

    private struct Watch: Equatable {
        let session: WorkspaceSessionKey
        let expanded: Bool
    }

    private var watch: Watch? {
        guard active, let session, let context = SwarmSessionContext(session, in: model.snapshot),
              context.provider == .antigravity, context.connected else { return nil }
        return Watch(session: session, expanded: expanded)
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: watch, initial: true) { _, watch in
                guard let watch else {
                    loader.stop()
                    return
                }
                loader.start(watch.session, expanded: watch.expanded, canRead: {
                    let context = SwarmSessionContext(watch.session, in: model.snapshot)
                    return context?.provider == .antigravity && context?.connected == true
                }, subscribe: { key, expanded in
                    try model.subscribeSwarm(hostId: key.hostId, sessionId: key.sessionId, expanded: expanded)
                }, fetch: { key, etag, before in
                    try await model.antigravitySwarm(hostId: key.hostId, sessionId: key.sessionId, etag: etag, before: before)
                })
            }
            .onDisappear { loader.stop() }
    }
}

struct SessionSwarmButton: View {
    let model: ClientModel
    let session: WorkspaceSessionKey
    let loader: AntigravitySwarmLoader
    var open = false
    let action: () -> Void

    var body: some View {
        let context = SwarmSessionContext(session, in: model.snapshot)
        let board = context?.provider == .antigravity ? loader.board(for: session).snapshot : nil
        if let entry = SwarmEntryPresentation(context: context, board: board) {
            let title = swarmText(open ? "collapse" : "open")
            let value = [entry.activeCount > 0 ? swarmFormat("active_members_count", entry.activeCount) : nil,
                         entry.hasAlert ? swarmText("alerts") : nil].compactMap { $0 }.joined(separator: " · ")
            ChatPanelButton(title: title, value: value, badge: entry.badge, open: open,
                            ready: entry.ready, hasAlert: entry.hasAlert, action: action) {
                SwarmBeeSprite(name: SwarmBeeArtwork.coordinator, state: entry.activeCount > 0 ? .working : .waiting, width: 22)
            }
            .accessibilityIdentifier("chat-swarm")
        }
    }
}

enum ChatPanelButtonSurface {
    /// Header panel buttons (Swarm, Associated Tasks) only show a filled plate when the panel is open (§3.2).
    static func fill(open: Bool, ready: Bool, hasAlert: Bool) -> Color {
        _ = ready
        _ = hasAlert
        return open ? SwarmPalette.accentSurface : Color.clear
    }

    /// Count-badge colors per §1.5: active/running counts use Running fill + Background text;
    /// pending/alert counts use Warning fill + OnWarning text (Success green is reserved for completed).
    static func badgeColors(hasAlert: Bool) -> (fill: Color, text: Color) {
        if hasAlert {
            return (KitePalette.warning, KitePalette.onWarning)
        }
        return (KitePalette.running, KitePalette.background)
    }
}

struct ChatPanelButton<Icon: View>: View {
    let title: String
    let value: String
    let badge: String?
    let open: Bool
    var ready = true
    var hasAlert = false
    let action: () -> Void
    @ViewBuilder var icon: Icon

    var body: some View {
        let fill = ChatPanelButtonSurface.fill(open: open, ready: ready, hasAlert: hasAlert)
        let badgeColors = ChatPanelButtonSurface.badgeColors(hasAlert: hasAlert)
        Button(action: action) {
            icon
                .frame(width: 34, height: 28)
                .background(fill, in: RoundedRectangle(cornerRadius: 7))
                .overlay(alignment: .topTrailing) {
                    if let badge {
                        Text(badge)
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 3)
                            .frame(height: 12)
                            .foregroundStyle(badgeColors.text)
                            .background(badgeColors.fill, in: Capsule())
                            .offset(x: 3, y: -2)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(SwarmControlStyle())
        .help(value.isEmpty ? title : "\(title) · \(value)")
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .accessibilityAddTraits(open ? .isSelected : [])
    }
}

struct SessionSwarmView: View {
    let model: ClientModel
    let session: WorkspaceSessionKey
    let loader: AntigravitySwarmLoader
    var keyboardActive = true
    var onDetailVisibilityChanged: (Bool) -> Void = { _ in }
    let onBack: () -> Void

    var body: some View {
        Group {
            if let context = SwarmSessionContext(session, in: model.snapshot) {
                switch context.provider {
                case .codex:
                    CodexSessionSwarm(model: model, session: session, context: context, keyboardActive: keyboardActive,
                                      detailChanged: onDetailVisibilityChanged, onBack: onBack)
                case .antigravity:
                    AntigravitySessionSwarm(model: model, session: session, context: context, loader: loader,
                                            keyboardActive: keyboardActive, detailChanged: onDetailVisibilityChanged,
                                            onBack: onBack)
                }
            } else {
                VStack(spacing: 0) {
                    SwarmPanelHeader(title: swarmText("title"), onBack: onBack, keyboardActive: keyboardActive)
                    SwarmEmptyState(symbol: "rectangle.slash", title: swarmText("session_unavailable"))
                }
            }
        }
        .id(session)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SwarmPalette.background)
        .foregroundStyle(SwarmPalette.text)
        .tint(SwarmPalette.accent)
        .environment(\.colorScheme, .dark)
        .environment(\.swarmAnimationEnabled, keyboardActive)
        .accessibilityIdentifier("session-swarm")
    }
}

private enum SwarmTab: Hashable {
    case overview, board, members
}

private struct SwarmPanelHeader: View {
    let title: String
    var subtitle: String? = nil
    let onBack: () -> Void
    var sessionTitle: String? = nil
    var keyboardActive = true
    var isDetail = false
    var beeName = SwarmBeeArtwork.coordinator
    var beeState = SwarmBeeState.waiting
    var live: Bool? = nil
    var refresh: (() -> Void)? = nil
    var refreshing = false
    var canRefresh = true
    @FocusState private var backFocused: Bool

    var body: some View {
        let backTitle = swarmText(isDetail ? "back" : "back_to_chat")
        HStack(spacing: 9) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SwarmPalette.muted)
                    .iconHitArea(30)
            }
            .buttonStyle(SwarmControlStyle(keyboardFocused: backFocused))
            .focusEffectDisabled()
            .keyboardShortcut(keyboardActive ? .cancelAction : nil)
            .focused($backFocused)
            .disabled(!keyboardActive)
            .help(backTitle)
            .accessibilityLabel(backTitle)
            .accessibilityIdentifier("swarm-back")

            SwarmBeeSprite(name: beeName, state: beeState, width: 33)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    heading
                    if let live {
                        Label(swarmText(live ? "live" : "finished"), systemImage: "circle.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(live ? SwarmPalette.running : SwarmPalette.muted)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(live ? SwarmPalette.runningSurface : SwarmPalette.surface, in: Capsule())
                            .overlay {
                                Capsule()
                                    .strokeBorder(SwarmPalette.line, lineWidth: 1)
                                    .allowsHitTesting(false)
                            }
                            .fixedSize()
                    }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(SwarmPalette.muted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if let refresh {
                Button(action: refresh) {
                    Group {
                        if refreshing { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .medium)) }
                    }
                    .iconHitArea(30)
                }
                .buttonStyle(SwarmControlStyle())
                .foregroundStyle(SwarmPalette.muted)
                .disabled(!canRefresh || refreshing || !keyboardActive)
                .help(swarmText("refresh"))
                .accessibilityLabel(swarmText(refreshing ? "loading" : "refresh"))
                .accessibilityIdentifier("swarm-refresh")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 57)
        .background(alignment: .bottom) { SwarmPalette.line.frame(height: 1) }
        .onChange(of: isDetail) { _, _ in if keyboardActive { backFocused = true } }
    }

    @ViewBuilder
    private var heading: some View {
        let label = Text(title)
            .font(.system(size: 15, weight: .semibold))
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
        if let sessionTitle, !sessionTitle.isEmpty {
            label.help(sessionTitle).accessibilityValue(sessionTitle)
        } else {
            label
        }
    }
}

private struct SwarmTabs: View {
    @Binding var selection: SwarmTab
    let messages: UInt32?
    let members: Int
    let alerts: Int

    var body: some View {
        HStack(spacing: 6) {
            tab(.overview, title: swarmText("overview"), count: alerts, warning: true, identifier: "swarm-tab-overview")
            if let messages {
                tab(.board, title: swarmText("board"), count: Int(messages), identifier: "swarm-tab-board")
            }
            tab(.members, title: swarmText("members"), count: members, identifier: "swarm-tab-members")
        }
        .padding(.horizontal, 15)
        .background(alignment: .bottom) { SwarmPalette.line.frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(swarmText("tabs"))
        .accessibilityIdentifier("swarm-tabs")
    }

    private func tab(_ value: SwarmTab, title: String, count: Int, warning: Bool = false, identifier: String) -> some View {
        let selected = value == selection
        return Button { selection = value } label: {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 12, weight: selected ? .semibold : .medium))
                if count > 0 {
                    Text(count.formatted())
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(warning ? SwarmPalette.warning : SwarmPalette.muted)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(warning ? SwarmPalette.warningSurface : SwarmPalette.raised, in: Capsule())
                        .accessibilityHidden(true)
                }
            }
            .lineLimit(1)
            .foregroundStyle(selected ? SwarmPalette.text : SwarmPalette.muted)
            .frame(maxWidth: .infinity, minHeight: 35)
            .background(alignment: .bottom) {
                if selected {
                    SwarmPalette.accent
                        .frame(height: 2)
                        .clipShape(Capsule())
                        .padding(.horizontal, 10)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(SwarmControlStyle())
        .accessibilityLabel(title)
        .accessibilityValue(count > 0 ? count.formatted() : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

struct SwarmEmptyState: View {
    let symbol: String
    let title: String
    var detail: String? = nil
    var button: String? = nil
    var action: (() -> Void)? = nil
    var working = false

    var body: some View {
        VStack(spacing: 9) {
            SwarmBeeSprite(name: SwarmBeeArtwork.coordinator, state: working ? .working : .parked, width: 55)
            Label(title, systemImage: symbol)
                .font(.headline)
                .labelStyle(.titleOnly)
            if let detail { Text(detail).font(.callout).foregroundStyle(SwarmPalette.muted) }
            if let button, let action {
                Button(button, action: action)
                    .buttonStyle(KiteSecondaryButtonStyle())
                    .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct CodexSessionSwarm: View {
    let model: ClientModel
    let session: WorkspaceSessionKey
    let context: SwarmSessionContext
    let keyboardActive: Bool
    let detailChanged: (Bool) -> Void
    let onBack: () -> Void

    @State private var tab = SwarmTab.overview
    @State private var inspectedID: String?

    var body: some View {
        let swarm = CodexSwarmPresentation(tasks: context.session.subagents, failed: context.session.subagentsError,
                                           connected: context.connected)
        let member = swarm.members.first { $0.id == inspectedID }
        let openDetail = member != nil
        let summary = swarm.members.isEmpty ? nil
            : swarmFormat("codex_summary", swarm.members.count, swarm.activeCount, swarm.doneCount)
        return VStack(spacing: 0) {
            SwarmPanelHeader(title: member?.title ?? swarmText("codex_title"),
                             subtitle: openDetail ? swarmText("codex_title") : summary,
                             onBack: openDetail ? returnToSwarm : onBack, sessionTitle: context.session.title,
                             keyboardActive: keyboardActive, isDetail: openDetail,
                             beeName: member?.id ?? SwarmBeeArtwork.coordinator,
                             beeState: member?.beeState ?? (swarm.activeCount > 0 ? .working : .waiting))
            ZStack {
                dashboard(swarm)
                    .opacity(openDetail ? 0 : 1)
                    .disabled(openDetail)
                    .allowsHitTesting(!openDetail)
                    .accessibilityHidden(openDetail)
                    .environment(\.swarmAnimationEnabled, keyboardActive && !openDetail)
                if let member {
                    let scope = AssociatedTaskPreview.Scope(parent: session, childID: member.id, target: nil)
                    SwarmMemberHistory(model: model, scope: scope, status: .codex(member, connected: swarm.connected),
                                       available: swarm.connected && keyboardActive, working: member.active) {
                        guard keyboardActive && canRead else { return nil }
                        let history = try await model.inspectTask(host: session.hostId, parent: session.sessionId, child: member.id)
                        return keyboardActive && canRead ? history : nil
                    }
                    .id(scope)
                }
            }
        }
        .onChange(of: openDetail) { _, showing in detailChanged(showing) }
    }

    @ViewBuilder
    private func dashboard(_ swarm: CodexSwarmPresentation) -> some View {
        if swarm.members.isEmpty {
            SwarmEmptyState(symbol: swarm.connected ? "hexagon" : "wifi.slash",
                            title: swarmText(!swarm.connected ? "disconnected" : swarm.failed ? "codex_unavailable" : "codex_empty"))
        } else {
            VStack(spacing: 0) {
                if !swarm.connected {
                    SwarmNotice(text: swarmText("disconnected"), symbol: "wifi.slash")
                } else if swarm.failed {
                    SwarmNotice(text: swarmText("codex_unavailable"), symbol: "exclamationmark.triangle")
                }
                SwarmTabs(selection: $tab, messages: nil, members: swarm.members.count, alerts: swarm.alerts.count)
                if tab == .overview {
                    CodexSwarmOverview(swarm: swarm, onBack: onBack, inspect: inspect)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(swarm.members) { member in
                                CodexMemberRow(member: member, connected: swarm.connected, inspect: inspect)
                            }
                        }
                        .padding(16)
                    }
                }
            }
        }
    }

    private var canRead: Bool {
        let current = SwarmSessionContext(session, in: model.snapshot)
        return current?.provider == .codex && current?.connected == true
    }

    private func inspect(_ id: String) { inspectedID = id }
    private func returnToSwarm() { inspectedID = nil }
}

private struct CodexSwarmOverview: View {
    let swarm: CodexSwarmPresentation
    let onBack: () -> Void
    let inspect: (String) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 13) {
                SwarmHiveMap(board: SwarmHiveBoard(codex: swarm), selected: nil, select: inspect, inspect: inspect, coordinatorAction: onBack)
                if !swarm.alerts.isEmpty { memberSection(swarmText("alerts"), swarm.alerts, color: SwarmPalette.warning) }
                if swarm.activeCount > 0 {
                    memberSection(swarmFormat("active_count", swarm.activeCount), swarm.members.filter(\.active), color: SwarmPalette.running)
                }
            }
            .padding(16)
        }
    }

    private func memberSection(_ title: String, _ members: [CodexSwarmMember], color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(color)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 3)
            ForEach(members) { member in
                CodexMemberRow(member: member, connected: swarm.connected, inspect: inspect)
            }
        }
    }
}

private struct CodexMemberRow: View {
    let member: CodexSwarmMember
    let connected: Bool
    let inspect: (String) -> Void

    var body: some View {
        let name = member.task.name
        let detail = name.isEmpty || name == member.title ? member.task.associatedTaskRoleTag : name
        SwarmDetailRow(title: member.title, details: [detail].compactMap { $0 },
                       status: .codex(member, connected: connected),
                       bee: .init(name: member.id, state: member.beeState), select: { inspect(member.id) })
            .accessibilityIdentifier("swarm-codex-member-\(member.id)")
    }
}

private struct AntigravitySessionSwarm: View {
    let model: ClientModel
    let session: WorkspaceSessionKey
    let context: SwarmSessionContext
    let loader: AntigravitySwarmLoader
    let keyboardActive: Bool
    let detailChanged: (Bool) -> Void
    let onBack: () -> Void

    var body: some View {
        let manual = loader.pending ?? (loader.loading == .poll ? nil : loader.loading)
        let board = loader.board(for: session)
        let snapshot = board.snapshot
        if context.connected, let snapshot, snapshot.status == .ready {
            AntigravitySwarmContent(model: model, session: session, snapshot: snapshot, loader: loader,
                                    keyboardActive: keyboardActive, detailChanged: detailChanged, onBack: onBack)
                .id(snapshot.swarmId)
        } else {
            VStack(spacing: 0) {
                SwarmPanelHeader(title: swarmText("title"), subtitle: context.session.title, onBack: onBack,
                                 keyboardActive: keyboardActive, refresh: loader.refresh, refreshing: manual == .refresh,
                                 canRefresh: context.connected)
                if !context.connected {
                    SwarmEmptyState(symbol: "wifi.slash", title: swarmText("disconnected"))
                } else if snapshot?.status == .unavailable {
                    SwarmEmptyState(symbol: "exclamationmark.triangle", title: swarmText("board_unavailable"),
                                    button: swarmText("retry"), action: loader.refresh)
                } else if board.refreshFailed {
                    SwarmEmptyState(symbol: "exclamationmark.triangle", title: swarmText("board_failed"),
                                    button: swarmText("retry"), action: loader.refresh)
                } else if snapshot?.status == .empty {
                    SwarmEmptyState(symbol: "hexagon", title: swarmText("board_empty"))
                } else {
                    SwarmEmptyState(symbol: "hexagon", title: swarmText("loading"), working: true)
                        .accessibilityIdentifier("swarm-loading")
                }
            }
        }
    }
}

private struct AntigravitySwarmContent: View {
    let model: ClientModel
    let session: WorkspaceSessionKey
    let snapshot: SwarmSnapshotInfo
    let loader: AntigravitySwarmLoader
    let keyboardActive: Bool
    let detailChanged: (Bool) -> Void
    let onBack: () -> Void

    @State private var tab = SwarmTab.overview
    @State private var filter = SwarmMessageFilter()
    @State private var jump: SwarmPostJump?
    @State private var inspectedName: String?
    @State private var retiredVisible = false

    private var manual: AntigravitySwarmLoader.Operation? {
        loader.pending ?? (loader.loading == .poll ? nil : loader.loading)
    }

    var body: some View {
        let member = snapshot.members.first { $0.name == inspectedName }
        let openDetail = member != nil
        let refresh: (() -> Void)? = openDetail ? nil : { loader.refresh() }
        let working = !snapshot.finished && snapshot.counts.active > 0
        return VStack(spacing: 0) {
            SwarmPanelHeader(title: member?.name ?? (snapshot.title.isEmpty ? swarmText("title") : snapshot.title),
                             subtitle: openDetail ? snapshot.title : headerSummary, onBack: openDetail ? returnToOverview : onBack,
                             keyboardActive: keyboardActive, isDetail: openDetail, beeName: member?.name ?? SwarmBeeArtwork.coordinator,
                             beeState: member.map(SwarmBeeState.init) ?? (working ? .working : .waiting),
                             live: openDetail ? nil : !snapshot.finished, refresh: refresh,
                             refreshing: manual == .refresh, canRefresh: manual == nil)
            ZStack {
                dashboard
                    .opacity(openDetail ? 0 : 1)
                    .disabled(openDetail)
                    .allowsHitTesting(!openDetail)
                    .accessibilityHidden(openDetail)
                    .environment(\.swarmAnimationEnabled, keyboardActive && !openDetail)
                if let member { history(for: member) }
            }
        }
        .onChange(of: openDetail) { _, showing in detailChanged(showing) }
        .onDisappear { if openDetail { detailChanged(false) } }
    }

    private var headerSummary: String {
        var parts = [swarmFormat("active_members_count", Int(snapshot.counts.active)),
                     swarmFormat("waiting_count", Int(snapshot.counts.waiting))]
        if snapshot.counts.killed > 0 { parts.append(swarmFormat("retired_count", Int(snapshot.counts.killed))) }
        return parts.joined(separator: " · ")
    }

    private var dashboard: some View {
        VStack(spacing: 0) {
            if loader.board(for: session).refreshFailed {
                SwarmNotice(text: swarmText("board_refresh_failed"), symbol: "exclamationmark.triangle")
            }
            SwarmTabs(selection: $tab, messages: snapshot.totalMessages,
                      members: snapshot.members.count { !$0.killed && !$0.systemRole }, alerts: snapshot.alerts.count)
            switch tab {
            case .overview:
                AntigravitySwarmOverview(snapshot: snapshot, inspect: inspect, jump: showPost)
            case .board:
                SwarmBoardView(session: session, snapshot: snapshot, filter: $filter, jump: $jump,
                               pageFailed: loader.board(for: session).pageFailed, loadingEarlier: manual == .earlier,
                               canLoadEarlier: manual == nil, loadEarlier: loader.loadEarlier, inspect: inspect)
            case .members:
                AntigravitySwarmRoster(snapshot: snapshot, retiredVisible: $retiredVisible, inspect: inspect)
            }
        }
    }

    private func history(for member: SwarmMemberInfo) -> some View {
        let child = "\(member.name)/\(member.conversationId)"
        let scope = AssociatedTaskPreview.Scope(parent: session, childID: child, target: nil)
        return SwarmMemberHistory(model: model, scope: scope, status: .member(member), available: keyboardActive,
                                  working: member.status == "working") {
            guard keyboardActive && canRead else { return nil }
            let history = try await model.inspectSwarmMember(hostId: session.hostId, sessionId: session.sessionId,
                                                             memberName: member.name)
            return keyboardActive && canRead ? history : nil
        }
        .id(scope)
    }

    private var canRead: Bool {
        let current = SwarmSessionContext(session, in: model.snapshot)
        return current?.provider == .antigravity && current?.connected == true
    }

    private func inspect(_ name: String) {
        if snapshot.members.contains(where: { $0.name == name }) { inspectedName = name }
    }

    private func returnToOverview() { inspectedName = nil }

    private func showPost(_ sequence: UInt32) {
        jump = SwarmPostJump(sequence: sequence)
        tab = .board
    }
}

private struct SwarmMemberHistory: View {
    let model: ClientModel
    let scope: AssociatedTaskPreview.Scope
    let status: SwarmStatusMark
    let available: Bool
    let working: Bool
    let load: () async throws -> SubagentInspectionInfo?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            SwarmStatusLabel(status: status)
            AssociatedTaskPreview(model: model, scope: scope, available: available, working: working, load: load)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("swarm-member-history")
    }
}

struct SwarmCard: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        content
            .background(SwarmPalette.surface, in: shape)
            .overlay { shape.strokeBorder(SwarmPalette.line, lineWidth: 1).allowsHitTesting(false) }
    }
}

struct SwarmNotice: View {
    let text: String
    let symbol: String

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.callout)
            .foregroundStyle(SwarmPalette.warning)
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SwarmPalette.warningSurface)
            .overlay(alignment: .leading) {
                SwarmPalette.warning.frame(width: 3).allowsHitTesting(false)
            }
            .overlay(alignment: .bottom) {
                KitePalette.warningBorder.frame(height: 1).allowsHitTesting(false)
            }
    }
}

struct SwarmBeeIdentity {
    let name: String
    let state: SwarmBeeState

    init(name: String, state: SwarmBeeState) {
        self.name = name
        self.state = state
    }

    init(_ member: SwarmMemberInfo) {
        self.init(name: member.name, state: SwarmBeeState(member))
    }
}

struct SwarmDetailRow: View {
    let title: String
    var details: [String] = []
    var status: SwarmStatusMark? = nil
    var bee: SwarmBeeIdentity? = nil
    var select: (() -> Void)? = nil

    @ViewBuilder
    var body: some View {
        if let select {
            Button(action: select) { row }.buttonStyle(SwarmControlStyle(raised: true))
        } else {
            row.modifier(SwarmCard())
        }
    }

    private var row: some View {
        HStack(spacing: 9) {
            if let bee {
                SwarmBeeSprite(name: bee.name, state: bee.state, width: 33)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12, weight: .medium)).lineLimit(2)
                ForEach(Array(details.enumerated()), id: \.offset) { _, detail in
                    Text(detail).font(.system(size: 11)).foregroundStyle(SwarmPalette.muted).lineLimit(2)
                }
            }
            Spacer(minLength: 3)
            if let status { SwarmStatusLabel(status: status).layoutPriority(1) }
            if select != nil {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(SwarmPalette.muted)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(minHeight: 40)
        .contentShape(Rectangle())
    }
}

struct SwarmControlStyle: ButtonStyle {
    var raised = false
    var keyboardFocused = false

    func makeBody(configuration: Configuration) -> some View {
        Control(configuration: configuration, raised: raised, keyboardFocused: keyboardFocused)
    }

    private struct Control: View {
        let configuration: Configuration
        let raised: Bool
        let keyboardFocused: Bool
        @Environment(\.isFocused) private var focused
        @State private var hovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
            let fill: Color = if configuration.isPressed {
                SwarmPalette.accentSurface
            } else if hovered {
                raised ? KitePalette.surfaceHover : KitePalette.iconHover
            } else if raised {
                SwarmPalette.surface
            } else {
                Color.clear
            }
            return configuration.label
                .background(fill, in: shape)
                .overlay {
                    if raised {
                        shape.strokeBorder(hovered ? SwarmPalette.outline : SwarmPalette.line, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
                .focusEffectDisabled()
                .kiteFocusRing(active: focused || keyboardFocused, cornerRadius: 7, lineWidth: 1.5)
                .onHover { hovered = $0 }
        }
    }
}
