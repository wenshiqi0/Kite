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

    var tone: KiteStatusTone {
        switch kind {
        case .running: .running
        case .waitingApproval, .waitingQuestion: .warning
        case .completed: .success
        case .failed: .error
        }
    }

    var color: Color { tone.foreground }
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
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(pill.tone.foreground)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(pill.tone.capsule, in: Capsule())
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
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(color)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(capsuleBackground, in: Capsule())
                .lineLimit(1)
        }
    }

    private var capsuleBackground: Color {
        switch policy?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "auto": KiteStatusTone.warning.capsule
        case "isolated_auto": KiteStatusTone.running.capsule
        case "human_in_the_loop": KiteStatusTone.unread.capsule
        default: KiteStatusTone.idle.capsule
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
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(KitePalette.muted)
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
                AssociatedTaskRows(
                    model: model,
                    tasks: agents,
                    failed: failed,
                    connected: connected,
                    indented: true,
                    inspect: inspect
                )
                .padding(.bottom, 4)
            } label: {
                SubagentTreeHeaderLabel(count: agents.count, workflowSummary: workflowSummary)
            }
            .disclosureGroupStyle(FullWidthDisclosureStyle(minHeight: 26))
            .onChange(of: searching, initial: true) { _, value in expanded = value }
        }
    }
}

private struct AssociatedTaskRows: View {
    let model: ClientModel
    let tasks: [SubagentInfo]
    let failed: Bool
    let connected: Bool
    var indented = false
    let inspect: (String) -> Void

    var body: some View {
        if indented {
            VStack(alignment: .leading, spacing: 2) {
                rows
            }
            .padding(.leading, 14)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(KitePalette.line)
                    .frame(width: 1)
                    .padding(.leading, 4.5)
                    .padding(.vertical, 3)
                    .allowsHitTesting(false)
            }
        } else {
            rows
        }
    }

    @ViewBuilder
    private var rows: some View {
        if failed {
            Text(tr("subagents_unavailable"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(KitePalette.warning)
                .padding(.horizontal, indented ? 6 : 0)
                .padding(.vertical, 2)
        }
        ForEach(tasks, id: \.id) { task in
            AssociatedTaskRowButton(
                model: model,
                task: task,
                failed: failed,
                connected: connected,
                indented: indented,
                action: { inspect(task.id) }
            )
        }
    }
}

private struct AssociatedTaskRowButton: View {
    let model: ClientModel
    let task: SubagentInfo
    let failed: Bool
    let connected: Bool
    let indented: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    private var metadataLine: String {
        let source = task.associatedTaskSource(machine: model.displayMachine(for: task))
        return [source, task.associatedTaskRoleTag]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: indented ? 6 : 9, style: .continuous)
        let fill: Color = if indented {
            hovering ? KitePalette.filterHover : .clear
        } else {
            hovering ? KitePalette.surfaceHover : KitePalette.surface
        }

        Button(action: action) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(task.associatedTaskTitle)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(KitePalette.text)
                            .lineLimit(1)
                        DelegationPolicyBadge(policy: task.delegationPolicy, inheritedFromParent: task.inheritedFromParent)
                    }
                    if !metadataLine.isEmpty {
                        Text(metadataLine)
                            .font(.system(size: 11))
                            .foregroundStyle(KitePalette.muted)
                            .lineLimit(1)
                    }
                    if let executor = task.associatedTaskExecutor {
                        Text(executor)
                            .font(.system(size: 11))
                            .foregroundStyle(KitePalette.mutedPreview)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                AssociatedTaskStatus(
                    status: task.status,
                    available: task.isAvailable(parentConnected: connected),
                    unreliable: failed && task.sessionId == nil
                )
            }
            .padding(.horizontal, indented ? 6 : 10)
            .padding(.vertical, indented ? 4 : 8)
            .frame(maxWidth: .infinity, minHeight: indented ? 28 : 40, alignment: .leading)
            .background(fill, in: shape)
            .overlay {
                if !indented {
                    shape.strokeBorder(hovering ? KitePalette.outline : KitePalette.line, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .onHover { hovering = $0 }
        .accessibilityIdentifier("associated-task-row-\(task.id)")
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
        HStack(spacing: 4) {
            Circle()
                .fill(tone.foreground)
                .frame(width: 5, height: 5)
                .accessibilityHidden(true)
            Text(tr(statusKey))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(tone.foreground)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var statusKey: String {
        associatedTaskStatusKey(status: status, available: available, unreliable: unreliable)
    }

    private var tone: KiteStatusTone {
        if !available || unreliable { return .idle }
        switch status {
        case "working", "starting": return .running
        case "blocked", "question": return .warning
        case "failed": return .error
        case "done": return .success
        default: return .idle
        }
    }
}

struct AssociatedTaskPage: View {
    let model: ClientModel
    let selection: AssociatedTaskSelection
    let onBack: () -> Void
    let takeOver: (WorkspaceSessionKey) -> Void
    @Environment(\.kiteMotion) private var motion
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
        let title = task?.associatedTaskTitle ?? tr("associated_tasks_title")
        let backLabel = tr(hasParentList && childID != nil ? "associated_tasks_title" : "workspace_back")

        Group {
            if let task, let group, task.takeoverTarget != nil {
                let canOpen = group.takeoverTarget(for: task.id) != nil && !model.busy
                WorkspaceDetailPage(
                    title: title,
                    backLabel: backLabel,
                    fitsContent: true,
                    onBack: back,
                    content: {
                        taskDetailContent(group, task: task)
                    },
                    footer: {
                        HStack {
                            Spacer()
                            Button(tr("associated_take_over")) { openTask(task.id) }
                                .buttonStyle(KitePrimaryButtonStyle())
                                .disabled(!canOpen)
                                .accessibilityIdentifier("associated-task-open-session")
                        }
                    }
                )
            } else {
                WorkspaceDetailPage(
                    title: title,
                    backLabel: backLabel,
                    fitsContent: true,
                    onBack: back
                ) {
                    if let task, let group {
                        taskDetailContent(group, task: task)
                    } else if hasParentList, let group {
                        VStack(alignment: .leading, spacing: 8) {
                            if let summary = group.workflowSummary, summary.total > 0 {
                                WorkflowStageSummaryView(summary: summary)
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                AssociatedTaskRows(model: model, tasks: group.tasks, failed: group.failed, connected: group.connected) { id in
                                    withAnimation(motion.page) { childID = id }
                                }
                            }
                        }
                        .padding(16)
                    } else {
                        Text(tr(childID == nil ? "subagents_unavailable" : "associated_task_history_unavailable"))
                            .foregroundStyle(KitePalette.muted)
                            .padding(16)
                    }
                }
            }
        }
        .accessibilityIdentifier("workspace-associated-task-page")
    }

    private func taskDetailContent(_ group: AssociatedTasks, task: SubagentInfo) -> some View {
        let scope = AssociatedTaskPreview.Scope(parent: selection.parent, childID: task.id, target: task.takeoverTarget)
        return VStack(alignment: .leading, spacing: 12) {
            taskMetadata(group, task: task)
            Divider().overlay(KitePalette.line)
            AssociatedTaskPreview(
                model: model,
                scope: scope,
                available: task.isAvailable(parentConnected: group.connected),
                working: task.status == "working" && !(group.failed && task.sessionId == nil),
                historyMaxHeight: 260
            ) {
                try await model.inspectTask(host: scope.parent.hostId,
                                            parent: scope.parent.sessionId, child: scope.childID)
            }
            .id(scope)
        }
        .padding(16)
    }

    private func back() {
        if childID != nil && selection.childID == nil {
            withAnimation(motion.page) { childID = nil }
        } else {
            onBack()
        }
    }

    private func openTask(_ id: String) {
        guard let target = AssociatedTasks(parent: selection.parent, in: model.snapshot)?.takeoverTarget(for: id) else { return }
        takeOver(target)
    }

    private func taskMetadata(_ group: AssociatedTasks, task: SubagentInfo) -> some View {
        let source = task.associatedTaskSource(machine: model.displayMachine(for: task))
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if !source.isEmpty { Text(source).font(.caption).foregroundStyle(KitePalette.muted).lineLimit(1) }
                DelegationPolicyBadge(policy: task.delegationPolicy, inheritedFromParent: task.inheritedFromParent)
                AssociatedTaskStatus(status: task.status, available: task.isAvailable(parentConnected: group.connected),
                                     unreliable: group.failed && task.sessionId == nil)
            }
            if let roleTag = task.associatedTaskRoleTag {
                Text(roleTag).font(.caption).foregroundStyle(KitePalette.muted).lineLimit(1)
            }
            if let executor = task.associatedTaskExecutor {
                Text(String(format: tr("associated_task_executor"), executor))
                    .font(.caption).foregroundStyle(KitePalette.muted).lineLimit(1)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(KitePalette.surface, in: shape)
        .overlay {
            shape.strokeBorder(KitePalette.line, lineWidth: 1)
                .allowsHitTesting(false)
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
    var historyMaxHeight: CGFloat? = nil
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
                    .font(.caption)
                    .foregroundStyle(KitePalette.muted)
                Spacer()
                if let openChildSession {
                    Button(tr("associated_take_over"), action: openChildSession)
                        .buttonStyle(KitePrimaryButtonStyle())
                        .disabled(!canOpenChildSession)
                        .accessibilityIdentifier("associated-task-open-session")
                }
                if loading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(KitePalette.running)
                        .accessibilityLabel(tr("associated_task_loading"))
                }
                Button {
                    guard active, available, completedRequest == request, refresh == request.refresh else { return }
                    refresh &+= 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(KiteIconButtonStyle())
                .help(tr("associated_task_refresh"))
                .accessibilityLabel(tr("associated_task_refresh"))
                .accessibilityIdentifier("associated-task-refresh")
                .disabled(!active || !available || loading)
            }
            if !available || (!loading && history.failed) {
                Text(tr(available && history.entries != nil ? "associated_task_refresh_failed" : "associated_task_history_unavailable"))
                    .font(.caption)
                    .foregroundStyle(KitePalette.warning)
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
                let viewport = ChatTranscriptViewport(
                    scope: ChatTranscriptScope(host: scope.parent.hostId, conversation: scope.childID),
                    rows: rows,
                    contentInset: 0,
                    keyboardActive: active
                ) { row, hold in
                    // Binary attachments and desktop controls are scoped to the selected workspace chat.
                    ChatEntryRow(model: model, entry: row.entry, context: nil,
                                 working: row.working, inspect: hold, openDesktop: nil)
                }
                if let historyMaxHeight {
                    viewport.frame(height: historyMaxHeight)
                } else {
                    viewport
                }
            } else if available && !loading && !history.failed {
                Text(tr("associated_task_history_empty")).foregroundStyle(KitePalette.muted)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: historyMaxHeight == nil ? .infinity : nil, alignment: .topLeading)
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
