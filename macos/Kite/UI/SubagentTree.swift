import SwiftUI

struct AssociatedTaskSelection: Identifiable {
    let parent: WorkspaceSessionKey
    var childID: String? = nil
    var id: WorkspaceSessionKey { parent }
}

struct AssociatedTasks {
    let tasks: [SubagentInfo]
    let failed: Bool
    let connected: Bool

    init?(parent: WorkspaceSessionKey, in snapshot: CoreSnapshot?) {
        guard let host = snapshot?.hostConnections.first(where: { $0.hostId == parent.hostId }),
              let session = host.sessions.first(where: { $0.id == parent.sessionId }) else { return nil }
        tasks = session.subagents
        failed = session.subagentsError
        connected = host.connection == .connected
    }

    var hasContent: Bool { !tasks.isEmpty || failed }

    func task(id: String) -> SubagentInfo? { tasks.first { $0.id == id } }

    func takeoverTarget(for childID: String) -> WorkspaceSessionKey? {
        guard let task = task(id: childID), task.isAvailable(parentConnected: connected) else { return nil }
        return task.takeoverTarget
    }
}

extension SubagentInfo {
    func isAvailable(parentConnected: Bool) -> Bool { connected ?? parentConnected }

    var associatedTaskTitle: String {
        guard sessionId == nil else { return name }
        let leaf = task.components(separatedBy: "/").last ?? ""
        return leaf.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? name : leaf
    }

    var associatedTaskExecutor: String? {
        guard sessionId == nil, name != associatedTaskTitle,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return name
    }

    func associatedTaskSource(machine: String?) -> String {
        let role = task.trimmingCharacters(in: .whitespacesAndNewlines)
        return [machine, provider.map(providerLabel), sessionId != nil && !role.isEmpty ? role : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var takeoverTarget: WorkspaceSessionKey? {
        guard let hostId, let sessionId else { return nil }
        return WorkspaceSessionKey(hostId: hostId, sessionId: sessionId)
    }
}

struct SubagentTree: View {
    let model: ClientModel
    let agents: [SubagentInfo]
    let failed: Bool
    let connected: Bool
    var searching = false
    let inspect: (String) -> Void
    @State private var expanded = false

    var body: some View {
        if !agents.isEmpty || failed {
            DisclosureGroup(isExpanded: $expanded) {
                AssociatedTaskRows(model: model, tasks: agents, failed: failed, connected: connected, inspect: inspect)
            } label: {
                Text(String(format: tr("subagents_count"), agents.count)).font(.caption).foregroundStyle(.secondary)
            }.onChange(of: searching, initial: true) { _, value in expanded = value }
        }
    }
}

private struct AssociatedTaskRows: View {
    let model: ClientModel
    let tasks: [SubagentInfo]
    let failed: Bool
    let connected: Bool
    let inspect: (String) -> Void

    var body: some View {
        if failed { Text(tr("subagents_unavailable")).foregroundStyle(.orange).font(.caption) }
        ForEach(tasks, id: \.id) { task in
            Button { inspect(task.id) } label: { row(task) }
                .buttonStyle(.plain)
                .accessibilityIdentifier("associated-task-row-\(task.id)")
        }
    }

    private func row(_ task: SubagentInfo) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(task.associatedTaskTitle).font(.caption).lineLimit(1)
                let source = task.associatedTaskSource(machine: model.displayMachine(for: task))
                if !source.isEmpty { Text(source).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                if let executor = task.associatedTaskExecutor {
                    Text(executor).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            AssociatedTaskStatus(status: task.status, available: task.isAvailable(parentConnected: connected),
                                 unreliable: failed && task.sessionId == nil)
        }.padding(.vertical, 3).contentShape(Rectangle())
    }
}

private struct AssociatedTaskStatus: View {
    let status: String
    let available: Bool
    let unreliable: Bool

    var body: some View {
        Text(tr(statusKey)).font(.caption2).foregroundStyle(statusColor)
    }

    private var statusKey: String {
        if !available { return "subagent_disconnected" }
        if unreliable && ["working", "starting", "blocked", "question"].contains(status) { return "subagent_unknown" }
        switch status {
        case "working": return "subagent_running"
        case "starting": return "subagent_starting"
        case "question": return "subagent_question"
        case "blocked": return "subagent_blocked"
        case "done": return "subagent_completed"
        case "failed": return "subagent_failed"
        case "stopped", "released": return "subagent_stopped"
        case "idle": return "subagent_idle"
        default: return "subagent_unknown"
        }
    }

    private var statusColor: Color {
        if !available || unreliable { return .secondary }
        switch status {
        case "working", "starting": return .cyan
        case "blocked", "question": return .orange
        case "failed": return .red
        case "done": return .green
        default: return .secondary
        }
    }
}

struct AssociatedTaskSheet: View {
    let model: ClientModel
    let selection: AssociatedTaskSelection
    let takeOver: (WorkspaceSessionKey) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var childID: String?

    init(model: ClientModel, selection: AssociatedTaskSelection, takeOver: @escaping (WorkspaceSessionKey) -> Void) {
        self.model = model
        self.selection = selection
        self.takeOver = takeOver
        _childID = State(initialValue: selection.childID)
    }

    var body: some View {
        let group = AssociatedTasks(parent: selection.parent, in: model.snapshot)
        let task = childID.flatMap { group?.task(id: $0) }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                if childID != nil, selection.childID == nil {
                    Button { childID = nil } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(.borderless).help(tr("associated_tasks_title"))
                        .accessibilityLabel(tr("associated_tasks_title"))
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(task?.associatedTaskTitle ?? tr("associated_tasks_title")).font(.headline).lineLimit(2)
                    if let task, let group {
                        let source = task.associatedTaskSource(machine: model.displayMachine(for: task))
                        HStack(spacing: 6) {
                            if !source.isEmpty { Text(source).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            AssociatedTaskStatus(status: task.status, available: task.isAvailable(parentConnected: group.connected),
                                                 unreliable: group.failed && task.sessionId == nil)
                        }
                        if let executor = task.associatedTaskExecutor {
                            Text(String(format: tr("associated_task_executor"), executor))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 0)
                if let task, task.takeoverTarget != nil {
                    Button(tr("associated_take_over")) {
                        if let target = AssociatedTasks(parent: selection.parent, in: model.snapshot)?.takeoverTarget(for: task.id) {
                            takeOver(target)
                        }
                    }.disabled(group?.takeoverTarget(for: task.id) == nil || model.busy)
                        .accessibilityIdentifier("associated-task-takeover")
                }
                Button(tr("associated_task_close")) { dismiss() }
            }
            if let task, let group {
                let scope = AssociatedTaskPreview.Scope(parent: selection.parent, childID: task.id, target: task.takeoverTarget)
                AssociatedTaskPreview(model: model, scope: scope, task: task,
                                      available: task.isAvailable(parentConnected: group.connected),
                                      unreliable: group.failed && task.sessionId == nil)
                    .id(scope)
            } else if childID == nil, let group {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        AssociatedTaskRows(model: model, tasks: group.tasks, failed: group.failed, connected: group.connected) {
                            childID = $0
                        }
                    }
                }
            } else {
                Text(tr(childID == nil ? "subagents_unavailable" : "associated_task_history_unavailable"))
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(20).frame(width: WorkspaceView.sheetWidth, height: 360)
    }
}

struct AssociatedTaskHistory {
    private(set) var entries: [ChatEntry]?
    private(set) var hasOlder = false
    private(set) var revision: UInt64 = 0
    private(set) var failed = false

    mutating func receive(_ inspection: SubagentInspectionInfo?) {
        failed = inspection == nil
        guard let inspection else { return }
        hasOlder = inspection.hasOlder
        let next = ChatTimeline.project(inspection.items)
        if entries != next {
            entries = next
            revision &+= 1
        }
    }
}

private struct AssociatedTaskPreview: View {
    let model: ClientModel
    let scope: Scope
    let task: SubagentInfo
    let available: Bool
    let unreliable: Bool
    @State private var history = AssociatedTaskHistory()
    @State private var refresh: UInt64 = 0
    @State private var completedRequest: Request?

    struct Scope: Hashable {
        let parent: WorkspaceSessionKey
        let childID: String
        let target: WorkspaceSessionKey?
    }

    private struct Request: Equatable {
        let available: Bool
        let refresh: UInt64
    }

    private struct SubagentRow: Identifiable, Equatable {
        let entry: ChatEntry
        let working: Bool
        var id: ChatEntry.ID { entry.id }
    }

    var body: some View {
        let request = Request(available: available, refresh: refresh)
        let loading = available && completedRequest != request
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(tr(history.hasOlder ? "associated_task_recent_history" : "associated_task_readonly_history"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if loading {
                    ProgressView().controlSize(.small).accessibilityLabel(tr("associated_task_loading"))
                }
                Button {
                    guard available, completedRequest == request, refresh == request.refresh else { return }
                    refresh &+= 1
                } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 24, height: 20)
                }
                .buttonStyle(.borderless)
                .help(tr("associated_task_refresh"))
                .accessibilityLabel(tr("associated_task_refresh"))
                .accessibilityIdentifier("associated-task-refresh")
                .disabled(!available || loading)
            }
            if !available || (!loading && history.failed) {
                Text(tr(available && history.entries != nil ? "associated_task_refresh_failed" : "associated_task_history_unavailable"))
                    .font(.caption).foregroundStyle(.orange)
            }
            if let entries = history.entries, !entries.isEmpty {
                let isWorking = available && !unreliable && task.status == "working"
                let rows = entries.map { entry -> SubagentRow in
                    let rowWorking: Bool
                    if case .work(let group) = entry {
                        rowWorking = isWorking && group.calls.contains { !$0.tool.complete }
                    } else {
                        rowWorking = false
                    }
                    return SubagentRow(entry: entry, working: rowWorking)
                }
                ChatTranscriptViewport(
                    scope: ChatTranscriptScope(host: scope.parent.hostId, conversation: scope.childID),
                    rows: rows,
                    contentInset: 0
                ) { row, hold in
                    // Binary attachments and desktop controls are scoped to the selected workspace chat.
                    ChatEntryRow(model: model, entry: row.entry, context: nil,
                                 working: row.working, inspect: hold, openDesktop: nil)
                }
            } else if available && !loading && !history.failed {
                Text(tr("associated_task_history_empty")).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: request) { await loadHistory(request) }
    }

    private func loadHistory(_ request: Request) async {
        guard !Task.isCancelled else { return }
        completedRequest = nil
        guard request.available else { return }
        let inspection: SubagentInspectionInfo?
        do {
            inspection = try await model.inspectTask(host: scope.parent.hostId, parent: scope.parent.sessionId, child: scope.childID)
        } catch {
            inspection = nil
        }
        guard !Task.isCancelled else { return }
        history.receive(inspection)
        completedRequest = request
    }
}
