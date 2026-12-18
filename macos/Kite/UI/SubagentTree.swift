import SwiftUI

struct AssociatedTaskSelection: Identifiable {
    let parent: WorkspaceSessionKey
    var childID: String? = nil
    var id: WorkspaceSessionKey { parent }
}

struct WorkflowStagePill: Identifiable, Equatable {
    enum Kind: String {
        case running
        case waitingApproval
        case waitingQuestion
        case completed
        case failed
    }

    let kind: Kind
    let label: String
    var id: String { kind.rawValue }

    var color: Color {
        switch kind {
        case .running: .cyan
        case .waitingApproval, .waitingQuestion: .orange
        case .completed: .green
        case .failed: .red
        }
    }
}

enum WorkflowStageSummaryFormatting {
    static func pills(_ summary: WorkflowStageSummaryInfo) -> [WorkflowStagePill] {
        var result: [WorkflowStagePill] = []
        if summary.running > 0 {
            result.append(WorkflowStagePill(kind: .running, label: String(format: tr("workflow_stage_running"), Int(summary.running))))
        }
        if summary.waitingApproval > 0 {
            result.append(WorkflowStagePill(kind: .waitingApproval, label: String(format: tr("workflow_stage_waiting_approval"), Int(summary.waitingApproval))))
        }
        if summary.waitingQuestion > 0 {
            result.append(WorkflowStagePill(kind: .waitingQuestion, label: String(format: tr("workflow_stage_waiting_question"), Int(summary.waitingQuestion))))
        }
        if summary.completed > 0 {
            result.append(WorkflowStagePill(kind: .completed, label: String(format: tr("workflow_stage_completed"), Int(summary.completed))))
        }
        if summary.failed > 0 {
            result.append(WorkflowStagePill(kind: .failed, label: String(format: tr("workflow_stage_failed"), Int(summary.failed))))
        }
        return result
    }
}

struct WorkflowStageSummaryView: View {
    let summary: WorkflowStageSummaryInfo

    var body: some View {
        let pills = WorkflowStageSummaryFormatting.pills(summary)
        if !pills.isEmpty {
            HStack(spacing: 4) {
                ForEach(pills) { pill in
                    Text(pill.label)
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .foregroundStyle(pill.color)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(pill.color.opacity(0.14), in: Capsule())
                        .lineLimit(1)
                }
            }
        }
    }
}

struct DelegationPolicyBadge: View {
    let policy: String?
    let inheritedFromParent: Bool

    var body: some View {
        if let text = delegationPolicyLabel(policy, inheritedFromParent: inheritedFromParent) {
            let color = delegationPolicyColor(policy, inheritedFromParent: inheritedFromParent)
            Text(text)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(color)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(color.opacity(0.14), in: Capsule())
                .lineLimit(1)
        }
    }
}

struct AssociatedTasks {
    let tasks: [SubagentInfo]
    let failed: Bool
    let connected: Bool
    let workflowSummary: WorkflowStageSummaryInfo?

    init?(parent: WorkspaceSessionKey, in snapshot: CoreSnapshot?) {
        guard let host = snapshot?.hostConnections.first(where: { $0.hostId == parent.hostId }),
              let session = host.sessions.first(where: { $0.id == parent.sessionId }) else { return nil }
        tasks = session.subagents
        failed = session.subagentsError
        connected = host.connection == .connected
        workflowSummary = session.workflowSummary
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

    var associatedTaskRoleTag: String? {
        let existing = Set([
            associatedTaskTitle.trimmingCharacters(in: .whitespacesAndNewlines),
            task.trimmingCharacters(in: .whitespacesAndNewlines)
        ].filter { !$0.isEmpty })
        let parts = [role, label]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !existing.contains($0) }
        var seen: Set<String> = []
        let unique = parts.filter { seen.insert($0).inserted }
        return unique.isEmpty ? nil : unique.joined(separator: " · ")
    }

    var delegationPolicyBadgeText: String? {
        delegationPolicyLabel(delegationPolicy, inheritedFromParent: inheritedFromParent)
    }

    var takeoverTarget: WorkspaceSessionKey? {
        guard let hostId, let sessionId else { return nil }
        return WorkspaceSessionKey(hostId: hostId, sessionId: sessionId)
    }
}

struct SubagentTreeHeaderLabel: View {
    let count: Int
    let workflowSummary: WorkflowStageSummaryInfo?

    private var countLabel: some View {
        Text(String(format: tr("subagents_count"), count))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    var body: some View {
        if let workflowSummary, workflowSummary.total > 0 {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    countLabel
                        .fixedSize(horizontal: true, vertical: false)
                    WorkflowStageSummaryView(summary: workflowSummary)
                        .fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 4) {
                    countLabel
                    WorkflowStageSummaryView(summary: workflowSummary)
                }
                .padding(.vertical, 4)
            }
        } else {
            countLabel
        }
    }
}

struct SubagentTree: View {
    let model: ClientModel
    let agents: [SubagentInfo]
    let failed: Bool
    let connected: Bool
    var workflowSummary: WorkflowStageSummaryInfo? = nil
    var searching = false
    let inspect: (String) -> Void
    @State private var expanded = false

    var body: some View {
        if !agents.isEmpty || failed {
            DisclosureGroup(isExpanded: $expanded) {
                AssociatedTaskRows(model: model, tasks: agents, failed: failed, connected: connected, inspect: inspect)
                    .padding(.bottom, 4)
            } label: {
                SubagentTreeHeaderLabel(count: agents.count, workflowSummary: workflowSummary)
            }.disclosureGroupStyle(FullWidthDisclosureStyle())
            .onChange(of: searching, initial: true) { _, value in expanded = value }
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
                HStack(spacing: 5) {
                    Text(task.associatedTaskTitle).font(.caption).lineLimit(1)
                    DelegationPolicyBadge(policy: task.delegationPolicy, inheritedFromParent: task.inheritedFromParent)
                }
                let source = task.associatedTaskSource(machine: model.displayMachine(for: task))
                if !source.isEmpty { Text(source).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                if let roleTag = task.associatedTaskRoleTag {
                    Text(roleTag).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                if let executor = task.associatedTaskExecutor {
                    Text(executor).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            AssociatedTaskStatus(status: task.status, available: task.isAvailable(parentConnected: connected),
                                 unreliable: failed && task.sessionId == nil)
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, minHeight: IconControl.hitSize, alignment: .leading)
        .contentShape(Rectangle())
    }
}

internal func associatedTaskStatusKey(status: String, available: Bool, unreliable: Bool) -> String {
    if !available { return "subagent_disconnected" }
    if unreliable && ["working", "starting", "blocked", "question"].contains(status) { return "subagent_unknown" }
    switch status {
    case "working": return "subagent_running"
    case "starting": return "subagent_starting"
    case "question": return "subagent_question"
    case "blocked": return "subagent_blocked"
    case "done": return "subagent_completed"
    case "failed": return "subagent_failed"
    case "stopped": return "subagent_stopped"
    case "released": return "subagent_released"
    case "idle": return "subagent_idle"
    default: return "subagent_unknown"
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
        associatedTaskStatusKey(status: status, available: available, unreliable: unreliable)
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

struct AssociatedTaskPage: View {
    let model: ClientModel
    let selection: AssociatedTaskSelection
    let onBack: () -> Void
    let takeOver: (WorkspaceSessionKey) -> Void
    @State private var childID: String?

    init(model: ClientModel, selection: AssociatedTaskSelection, onBack: @escaping () -> Void,
         takeOver: @escaping (WorkspaceSessionKey) -> Void) {
        self.model = model
        self.selection = selection
        self.onBack = onBack
        self.takeOver = takeOver
        _childID = State(initialValue: selection.childID)
    }

    var body: some View {
        let group = AssociatedTasks(parent: selection.parent, in: model.snapshot)
        let task = childID.flatMap { group?.task(id: $0) }
        let hasParentList = selection.childID == nil
        return WorkspaceDetailPage(
            title: task?.associatedTaskTitle ?? tr("associated_tasks_title"),
            backLabel: tr(hasParentList && childID != nil ? "associated_tasks_title" : "workspace_back"),
            onBack: back
        ) {
            ZStack(alignment: .topLeading) {
                if hasParentList, let group {
                    let listVisible = childID == nil
                    VStack(alignment: .leading, spacing: 8) {
                        if let summary = group.workflowSummary, summary.total > 0 {
                            WorkflowStageSummaryView(summary: summary)
                        }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                AssociatedTaskRows(model: model, tasks: group.tasks, failed: group.failed, connected: group.connected) {
                                    childID = $0
                                }
                            }
                        }
                    }
                    .opacity(listVisible ? 1 : 0)
                    .allowsHitTesting(listVisible)
                    .accessibilityHidden(!listVisible)
                    .disabled(!listVisible)
                }
                if let task, let group {
                    let scope = AssociatedTaskPreview.Scope(parent: selection.parent, childID: task.id, target: task.takeoverTarget)
                    let canOpen = group.takeoverTarget(for: task.id) != nil && !model.busy
                    VStack(alignment: .leading, spacing: 12) {
                        taskMetadata(group, task: task)
                        Divider().overlay(SessionIslandStyle.border)
                        AssociatedTaskPreview(
                            model: model, scope: scope,
                            available: task.isAvailable(parentConnected: group.connected),
                            working: task.status == "working" && !(group.failed && task.sessionId == nil),
                            canOpenChildSession: canOpen,
                            openChildSession: task.takeoverTarget == nil ? nil : { openTask(task.id) }
                        ) {
                            try await model.inspectTask(host: scope.parent.hostId,
                                                        parent: scope.parent.sessionId, child: scope.childID)
                        }
                        .id(scope)
                    }
                } else if childID != nil || group == nil {
                    Text(tr(childID == nil ? "subagents_unavailable" : "associated_task_history_unavailable"))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)
        }
        .accessibilityIdentifier("workspace-associated-task-page")
    }

    private func back() {
        if childID != nil && selection.childID == nil { childID = nil }
        else { onBack() }
    }

    private func openTask(_ id: String) {
        guard let target = AssociatedTasks(parent: selection.parent, in: model.snapshot)?.takeoverTarget(for: id) else { return }
        takeOver(target)
    }

    private func taskMetadata(_ group: AssociatedTasks, task: SubagentInfo) -> some View {
        let source = task.associatedTaskSource(machine: model.displayMachine(for: task))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if !source.isEmpty { Text(source).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                DelegationPolicyBadge(policy: task.delegationPolicy, inheritedFromParent: task.inheritedFromParent)
                AssociatedTaskStatus(status: task.status, available: task.isAvailable(parentConnected: group.connected),
                                     unreliable: group.failed && task.sessionId == nil)
            }
            if let roleTag = task.associatedTaskRoleTag {
                Text(roleTag).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if let executor = task.associatedTaskExecutor {
                Text(String(format: tr("associated_task_executor"), executor))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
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

struct AssociatedTaskPreview: View {
    let model: ClientModel
    let scope: Scope
    let available: Bool
    let working: Bool
    var canOpenChildSession = false
    var openChildSession: (() -> Void)? = nil
    let load: () async throws -> SubagentInspectionInfo?
    @Environment(\.workspacePageActive) private var active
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
        let loading = active && available && completedRequest != request
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(tr(history.hasOlder ? "associated_task_recent_history" : "associated_task_readonly_history"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let openChildSession {
                    Button(tr("associated_take_over"), action: openChildSession)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!canOpenChildSession)
                        .accessibilityIdentifier("associated-task-open-session")
                }
                if loading {
                    ProgressView().controlSize(.small).accessibilityLabel(tr("associated_task_loading"))
                }
                Button {
                    guard active, available, completedRequest == request, refresh == request.refresh else { return }
                    refresh &+= 1
                } label: {
                    Image(systemName: "arrow.clockwise").iconHitArea()
                }
                .buttonStyle(.borderless)
                .help(tr("associated_task_refresh"))
                .accessibilityLabel(tr("associated_task_refresh"))
                .accessibilityIdentifier("associated-task-refresh")
                .disabled(!active || !available || loading)
            }
            if !available || (!loading && history.failed) {
                Text(tr(available && history.entries != nil ? "associated_task_refresh_failed" : "associated_task_history_unavailable"))
                    .font(.caption).foregroundStyle(.orange)
            }
            if let entries = history.entries, !entries.isEmpty {
                let rows = entries.map { entry -> SubagentRow in
                    let rowWorking: Bool
                    if case .work(let group) = entry {
                        rowWorking = available && working && group.calls.contains { !$0.tool.complete }
                    } else {
                        rowWorking = false
                    }
                    return SubagentRow(entry: entry, working: rowWorking)
                }
                ChatTranscriptViewport(
                    scope: ChatTranscriptScope(host: scope.parent.hostId, conversation: scope.childID),
                    rows: rows,
                    contentInset: 0,
                    keyboardActive: active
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
        .task(id: active ? request : nil) {
            guard active, completedRequest != request else { return }
            await loadHistory(request)
        }
    }

    private func loadHistory(_ request: Request) async {
        guard !Task.isCancelled else { return }
        completedRequest = nil
        guard request.available else { return }
        let inspection: SubagentInspectionInfo?
        do {
            inspection = try await load()
        } catch {
            inspection = nil
        }
        guard !Task.isCancelled else { return }
        history.receive(inspection)
        completedRequest = request
    }
}
