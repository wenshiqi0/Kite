import SwiftUI

struct AntigravitySwarmOverview: View {
    let snapshot: SwarmSnapshotInfo
    let inspect: (String) -> Void
    let jump: (UInt32) -> Void
    @State private var selectedThread: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let members = Dictionary(snapshot.members.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let tasks = snapshot.threads.flatMap(\.tasks)
        let live = tasks.filter { ["running", "blocked"].contains($0.state) }
        let settled = tasks.filter { ["done", "queued"].contains($0.state) }
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if !snapshot.alerts.isEmpty { alerts(members) }
                    objective
                    SwarmHiveMap(board: SwarmHiveBoard(antigravity: snapshot), selected: selectedThread,
                                 select: selectThread, inspect: inspect) {
                        selectedThread = nil
                        inspect(SwarmHiveBoard.coordinator)
                    }
                    if let thread = snapshot.threads.first(where: { $0.id == selectedThread }) {
                        threadDetail(thread, members: members)
                    }
                    if !live.isEmpty && !snapshot.finished {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(swarmFormat("open_tasks_count", live.count))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(SwarmPalette.running)
                                .accessibilityAddTraits(.isHeader)
                                .padding(.bottom, 3)
                            taskRows(live, members: members)
                        }
                    }
                    if !settled.isEmpty {
                        DisclosureGroup(swarmText("completed_queued")) {
                            VStack(spacing: 3) { taskRows(settled, members: members) }.padding(.top, 7)
                        }
                        .font(.system(size: 12, weight: .medium))
                        .padding(10)
                        .modifier(SwarmCard())
                    }
                }
                .padding(16)
            }
            .onChange(of: selectedThread) { _, selected in
                guard let selected else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.20)) {
                    proxy.scrollTo(selected, anchor: .bottom)
                }
            }
        }
    }

    private func selectThread(_ id: String) { selectedThread = selectedThread == id ? nil : id }

    @ViewBuilder
    private var objective: some View {
        let boardTitle = snapshot.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let goalTitle = snapshot.goal?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = goalTitle == boardTitle ? "" : goalTitle
        let goalLine = snapshot.goal?.line.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let headline = snapshot.headline.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = [goalLine, headline]
        let detail = candidates.first { !$0.isEmpty && $0 != boardTitle && $0 != title }
        if !title.isEmpty || detail != nil {
            VStack(alignment: .leading, spacing: 4) {
                if !title.isEmpty {
                    HStack(spacing: 6) {
                        Text(title).font(.system(size: 13, weight: .semibold))
                            .lineLimit(2)
                            .accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 2)
                        if let phase = snapshot.phase, !phase.label.isEmpty {
                            Text("\(phase.label) · \(phase.index)/\(phase.total)")
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(SwarmPalette.accent)
                                .lineLimit(1)
                        }
                    }
                }
                if let detail {
                    Text(detail).font(.system(size: 11)).foregroundStyle(SwarmPalette.muted)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func alerts(_ members: [String: SwarmMemberInfo]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(swarmText("alerts"), systemImage: "exclamationmark.triangle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(SwarmPalette.warning)
                .accessibilityAddTraits(.isHeader)
            ForEach(snapshot.alerts, id: \.id) { alert in
                let member = alert.member.flatMap { members[$0] }
                SwarmDetailRow(title: alert.title, details: [alert.detail].filter { !$0.isEmpty },
                               status: alertStatus(alert), bee: member.map(SwarmBeeIdentity.init),
                               select: alertAction(alert, member: member))
                    .accessibilityIdentifier("swarm-alert-\(alert.id)")
            }
        }
    }

    private func alertAction(_ alert: SwarmAlertInfo, member: SwarmMemberInfo?) -> (() -> Void)? {
        if let seq = alert.seq, seq > 0 { return { jump(seq) } }
        if let member { return { inspect(member.name) } }
        return nil
    }

    private func alertStatus(_ alert: SwarmAlertInfo) -> SwarmStatusMark {
        let label = switch alert.kind {
        case "needs_you": swarmText("needs_attention")
        case "stall", "stuck": swarmText("blocked")
        case "quota": swarmText("quota")
        case "error": swarmText("issue")
        default: alert.kind
        }
        return SwarmStatusMark(label: label, symbol: "exclamationmark",
                               color: alert.severity == "error" ? SwarmPalette.issue : SwarmPalette.warning)
    }

    private func threadDetail(_ thread: SwarmThreadInfo, members: [String: SwarmMemberInfo]) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(thread.title).font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    if !thread.goal.isEmpty {
                        Text(thread.goal).font(.system(size: 11)).foregroundStyle(SwarmPalette.muted).lineLimit(2)
                    }
                }
                Spacer(minLength: 5)
                Text("\(thread.doneCount)/\(thread.totalCount)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(SwarmPalette.accent)
                Button { selectedThread = nil } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(SwarmPalette.muted)
                        .iconHitArea(24)
                }
                .buttonStyle(SwarmControlStyle())
                .help(swarmText("close_thread"))
                .accessibilityLabel(swarmText("close_thread"))
                .accessibilityIdentifier("swarm-close-thread")
            }
            .id(thread.id)
            taskRows(thread.tasks, members: members)
            let taskOwners = Set(thread.tasks.map(\.owner))
            ForEach(thread.members.filter { !taskOwners.contains($0) }, id: \.self) { name in
                if let member = members[name] {
                    SwarmDetailRow(title: name, status: .member(member),
                                   bee: SwarmBeeIdentity(member), select: { inspect(name) })
                }
            }
        }
        .padding(10)
        .background(SwarmPalette.accentSurface, in: shape)
        .overlay { shape.strokeBorder(SwarmPalette.outline, lineWidth: 1).allowsHitTesting(false) }
        .accessibilityIdentifier("swarm-selected-thread")
    }

    @ViewBuilder
    private func taskRows(_ tasks: [SwarmTaskInfo], members: [String: SwarmMemberInfo]) -> some View {
        ForEach(tasks, id: \.id) { task in
            let detail = task.liveActivity.flatMap { $0.isEmpty ? nil : $0 } ?? task.note
            let owner = members[task.owner]
            SwarmDetailRow(title: task.title, details: [task.owner, detail].filter { !$0.isEmpty },
                           status: .task(task.state), bee: owner.map(SwarmBeeIdentity.init),
                           select: owner.map { member in { inspect(member.name) } })
        }
    }
}

struct AntigravitySwarmRoster: View {
    let snapshot: SwarmSnapshotInfo
    @Binding var retiredVisible: Bool
    let inspect: (String) -> Void

    var body: some View {
        let retired = snapshot.members.count(where: \.killed)
        let visible = snapshot.members.filter { retiredVisible || !$0.killed }
        return VStack(spacing: 0) {
            if retired > 0 {
                Toggle(swarmFormat("show_retired", retired), isOn: $retiredVisible)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .accessibilityIdentifier("swarm-retired-filter")
            }
            if visible.isEmpty {
                SwarmEmptyState(symbol: "person.2", title: swarmText("members_empty"))
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(visible, id: \.name) { member in
                            SwarmDetailRow(title: member.name, details: details(for: member),
                                           status: .member(member), bee: SwarmBeeIdentity(member),
                                           select: { inspect(member.name) })
                                .accessibilityIdentifier("swarm-member-\(member.name)")
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    private func details(for member: SwarmMemberInfo) -> [String] {
        let role = switch member.role {
        case "coordinator": swarmText("coordinator")
        case "narrator": swarmText("narrator")
        case "monitor": swarmText("monitor")
        case "worker", "": swarmText("worker")
        default: member.role
        }
        let stats = swarmFormat("member_stats", Int(member.steps), Int(member.posts))
        var metadata = [role, stats]
        if member.name == snapshot.currentMember { metadata.append(swarmText("current_member")) }
        if member.unread > 0 && !member.killed { metadata.append(swarmFormat("unread_count", Int(member.unread))) }
        let workspace = member.workspaceMode == "inherit" ? "" : member.workspaceMode
        let model = [member.model, workspace].filter { !$0.isEmpty }.joined(separator: " · ")
        let activity: String
        if let tool = member.activityTool, !tool.hidden {
            let formatted = tool.chatSingleLineActivity
            activity = formatted.isEmpty ? (member.activity.isEmpty ? member.issueDetail ?? "" : member.activity) : formatted
        } else {
            activity = member.activity.isEmpty ? member.issueDetail ?? "" : member.activity
        }
        return [metadata.joined(separator: " · "), member.taskTitle, activity, model].filter { !$0.isEmpty }
    }
}
