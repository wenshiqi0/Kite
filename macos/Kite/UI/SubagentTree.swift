import SwiftUI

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
    let parentProvider: String
    let failed: Bool
    let connected: Bool
    let workflowSummary: WorkflowStageSummaryInfo?

    init?(parent: WorkspaceSessionKey, in snapshot: CoreSnapshot?) {
        guard let host = snapshot?.hostConnections.first(where: { $0.hostId == parent.hostId }),
              let session = host.sessions.first(where: { $0.id == parent.sessionId }) else { return nil }
        var ids = Set<String>()
        tasks = session.subagents.filter { ids.insert($0.id).inserted }
        parentProvider = session.provider
        failed = session.subagentsError
        connected = host.connection == .connected
        workflowSummary = session.workflowSummary
    }

    var hasContent: Bool { !tasks.isEmpty || failed }

    func isActive(_ task: SubagentInfo) -> Bool {
        task.isAvailable(parentConnected: connected) && !(failed && task.sessionId == nil)
            && (task.status == "working" || task.status == "starting")
    }

    var activeCount: Int { tasks.filter(isActive).count }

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
        return [machine, sessionId != nil && !role.isEmpty ? role : nil]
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

struct AssociatedTaskButton: View {
    let activeCount: Int
    let open: Bool
    let action: () -> Void

    static func iconColor(running: Bool, open: Bool) -> Color {
        if running { return KitePalette.running }
        return open ? KitePalette.link : KitePalette.muted
    }

    static func runningRailColor(open: Bool) -> Color {
        _ = open
        return KitePalette.muted
    }

    static func surfaceFill(open: Bool) -> Color {
        ChatPanelButtonSurface.fill(open: open, ready: false, hasAlert: false)
    }

    var body: some View {
        let title = tr(open ? "associated_tasks_collapse" : "associated_tasks_open")
        let value = String(format: tr("workflow_stage_running"), activeCount)
        let badge = activeCount > 0 ? SessionIslandController.badgeText(count: activeCount) : nil
        ChatPanelButton(title: title, value: value, badge: badge, open: open, ready: false, action: action) {
            TaskActivityIcon(running: activeCount > 0, open: open)
        }
        .accessibilityIdentifier("chat-associated-tasks")
    }
}

struct AssociatedTaskRoutePulse: Equatable {
    let start: CGFloat
    let end: CGFloat
    let opacity: Double
    let tipGlow: Double
}

struct AssociatedTaskFlowState: Equatable {
    static let cycleDuration: TimeInterval = 1.6
    private static let streakLength: CGFloat = 0.42

    let left: AssociatedTaskRoutePulse
    let right: AssociatedTaskRoutePulse

    static func sample(at time: TimeInterval) -> AssociatedTaskFlowState {
        let phase = (time / cycleDuration).truncatingRemainder(dividingBy: 1)
        let normalized = phase < 0 ? phase + 1 : phase
        let rightPhase = (normalized + 0.5).truncatingRemainder(dividingBy: 1)
        return AssociatedTaskFlowState(left: pulse(for: normalized), right: pulse(for: rightPhase))
    }

    private static func pulse(for phase: Double) -> AssociatedTaskRoutePulse {
        let travel = CGFloat(phase) * (1 + streakLength)
        let end = min(1, travel)
        let start = max(0, travel - streakLength)
        let fadeIn = smoothstep(phase / 0.12)
        let fadeOut = 1 - smoothstep((phase - 0.85) / 0.15)
        let tipGlow: Double = if phase > 0.56 && phase < 0.96 {
            sin(.pi * (phase - 0.56) / 0.40)
        } else {
            0
        }
        return AssociatedTaskRoutePulse(
            start: start,
            end: end,
            opacity: max(0, min(1, fadeIn * fadeOut)),
            tipGlow: max(0, min(1, tipGlow))
        )
    }

    private static func smoothstep(_ value: Double) -> Double {
        let t = max(0, min(1, value))
        return t * t * (3 - 2 * t)
    }
}

private struct TaskActivityIcon: View {
    let running: Bool
    var open = false
    var provider: String? = nil

    var body: some View {
        if let provider {
            HarnessIcon(provider: provider, size: 26, decorative: false)
                .help(HarnessIcon.name(for: provider))
        } else {
            SwarmMotionTimeline(active: running) { time in
                let flow = time.map(AssociatedTaskFlowState.sample)
                AssociatedTaskRouteMark(
                    railColor: flow == nil
                        ? AssociatedTaskButton.iconColor(running: running, open: open)
                        : AssociatedTaskButton.runningRailColor(open: open),
                    streamColor: KitePalette.running,
                    flow: flow
                )
                .frame(width: 21, height: 21)
                .accessibilityHidden(true)
            }
        }
    }
}

private struct AssociatedTaskRouteMark: View {
    let railColor: Color
    let streamColor: Color
    let flow: AssociatedTaskFlowState?

    private static func roundedTriangle(_ tip: CGPoint, _ wing1: CGPoint, _ wing2: CGPoint, radius: CGFloat) -> Path {
        let points = [tip, wing1, wing2]
        var path = Path()
        for index in 0..<3 {
            let prev = points[(index + 2) % 3]
            let curr = points[index]
            let next = points[(index + 1) % 3]
            let v1 = CGVector(dx: prev.x - curr.x, dy: prev.y - curr.y)
            let v2 = CGVector(dx: next.x - curr.x, dy: next.y - curr.y)
            let l1 = hypot(v1.dx, v1.dy)
            let l2 = hypot(v2.dx, v2.dy)
            let r = min(radius, l1 * 0.3, l2 * 0.3)
            let start = CGPoint(x: curr.x + v1.dx / l1 * r, y: curr.y + v1.dy / l1 * r)
            let end = CGPoint(x: curr.x + v2.dx / l2 * r, y: curr.y + v2.dy / l2 * r)
            if index == 0 { path.move(to: start) } else { path.addLine(to: start) }
            path.addQuadCurve(to: end, control: curr)
        }
        path.closeSubpath()
        return path
    }

    var body: some View {
        Canvas { context, size in
            let unit = min(size.width, size.height) / 24
            let ox = (size.width - 24 * unit) / 2
            let oy = (size.height - 24 * unit) / 2
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * unit, y: oy + y * unit) }

            var leftRoute = Path()
            leftRoute.move(to: pt(12, 20.6))
            leftRoute.addLine(to: pt(12, 15.8))
            leftRoute.addCurve(to: pt(6.4, 6.7), control1: pt(12, 11.4), control2: pt(9.5, 9.2))

            var rightRoute = Path()
            rightRoute.move(to: pt(12, 20.6))
            rightRoute.addLine(to: pt(12, 15.8))
            rightRoute.addCurve(to: pt(17.6, 6.7), control1: pt(12, 11.4), control2: pt(14.5, 9.2))

            var rails = Path()
            rails.move(to: pt(12, 20.6))
            rails.addLine(to: pt(12, 15.8))
            rails.addCurve(to: pt(6.4, 6.7), control1: pt(12, 11.4), control2: pt(9.5, 9.2))
            rails.move(to: pt(12, 15.8))
            rails.addCurve(to: pt(17.6, 6.7), control1: pt(12, 11.4), control2: pt(14.5, 9.2))

            let leftHead = Self.roundedTriangle(pt(4.4, 5.1), pt(9.8, 5.4), pt(5.9, 10.2), radius: 0.9 * unit)
            let rightHead = Self.roundedTriangle(pt(19.6, 5.1), pt(18.1, 10.2), pt(14.2, 5.4), radius: 0.9 * unit)

            let stroke = StrokeStyle(lineWidth: 1.85 * unit, lineCap: .round, lineJoin: .round)

            context.stroke(rails, with: .color(railColor), style: stroke)
            context.fill(leftHead, with: .color(railColor))
            context.fill(rightHead, with: .color(railColor))

            guard let flow else { return }

            for (route, head, pulse) in [(leftRoute, leftHead, flow.left), (rightRoute, rightHead, flow.right)] {
                if pulse.end > pulse.start && pulse.opacity > 0.01 {
                    let segment = route.trimmedPath(from: pulse.start, to: pulse.end)
                    context.stroke(segment, with: .color(streamColor.opacity(pulse.opacity)), style: stroke)
                    let tipStart = max(pulse.start, pulse.end - 0.13)
                    if pulse.end > tipStart && pulse.end < 0.995 {
                        let lead = route.trimmedPath(from: tipStart, to: pulse.end)
                        context.stroke(lead, with: .color(KitePalette.text.opacity(0.65 * pulse.opacity)), style: stroke)
                    }
                }
                if pulse.tipGlow > 0.01 {
                    context.fill(head, with: .color(streamColor.opacity(pulse.tipGlow)))
                }
            }
        }
    }
}

private struct AssociatedTaskRowButton: View {
    let model: ClientModel
    let group: AssociatedTasks
    let task: SubagentInfo
    let action: () -> Void

    private var metadataLine: String {
        let source = task.associatedTaskSource(machine: model.displayMachine(for: task))
        return [source, task.associatedTaskRoleTag, task.associatedTaskExecutor]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                TaskActivityIcon(running: group.isActive(task), provider: task.provider ?? group.parentProvider)
                VStack(alignment: .leading, spacing: 3) {
                    Text(task.associatedTaskTitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(KitePalette.text)
                        .lineLimit(2)
                    if !metadataLine.isEmpty {
                        Text(metadataLine)
                            .font(.system(size: 12))
                            .foregroundStyle(KitePalette.muted)
                            .lineLimit(2)
                    }
                    DelegationPolicyBadge(policy: task.delegationPolicy, inheritedFromParent: task.inheritedFromParent)
                }
                Spacer(minLength: 4)
                AssociatedTaskStatus(
                    status: task.status,
                    available: task.isAvailable(parentConnected: group.connected),
                    unreliable: group.failed && task.sessionId == nil
                )
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(KitePalette.muted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(PanelCardSurface(keyboardFocused: false))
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
    let parent: WorkspaceSessionKey
    let onBack: () -> Void
    let onDetailVisibilityChanged: (Bool) -> Void
    let takeOver: (WorkspaceSessionKey) -> Void
    @Environment(\.kiteMotion) private var motion
    @Environment(\.workspacePageActive) private var active
    @State private var childID: String?

    var body: some View {
        let group = AssociatedTasks(parent: parent, in: model.snapshot)
        let task = childID.flatMap { group?.task(id: $0) }
        WorkspaceDetailPage(
            title: task?.associatedTaskTitle ?? tr("associated_tasks_title"),
            backLabel: tr(childID == nil ? "workspace_back" : "associated_tasks_title"),
            onBack: back
        ) {
            if let group, group.hasContent {
                ZStack(alignment: .topLeading) {
                    taskList(group)
                        .opacity(childID == nil ? 1 : 0)
                        .disabled(childID != nil)
                        .accessibilityHidden(childID != nil)
                        .allowsHitTesting(childID == nil)
                    if let task {
                        taskDetailContent(group, task: task)
                    } else if childID != nil {
                        Text(tr("associated_task_history_unavailable")).foregroundStyle(KitePalette.muted).padding(16)
                    }
                }
            } else {
                Text(tr("subagents_unavailable")).foregroundStyle(KitePalette.muted).padding(16)
            }
        }
        .onChange(of: childID != nil) { _, visible in onDetailVisibilityChanged(visible) }
        .accessibilityIdentifier("workspace-associated-task-page")
    }

    private func taskList(_ group: AssociatedTasks) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                SubagentTreeHeaderLabel(count: group.tasks.count, workflowSummary: group.workflowSummary)
                if group.failed {
                    Text(tr("subagents_unavailable"))
                        .font(.caption)
                        .foregroundStyle(KitePalette.warning)
                }
                ForEach(group.tasks, id: \.id) { task in
                    AssociatedTaskRowButton(model: model, group: group, task: task) {
                        withAnimation(motion.page) { childID = task.id }
                    }
                }
            }
            .padding(12)
        }
        .environment(\.swarmAnimationEnabled, active && childID == nil)
    }

    private func taskDetailContent(_ group: AssociatedTasks, task: SubagentInfo) -> some View {
        let scope = AssociatedTaskPreview.Scope(parent: parent, childID: task.id, target: task.takeoverTarget)
        let open: (() -> Void)? = task.takeoverTarget == nil ? nil : { openTask(task.id) }
        return VStack(alignment: .leading, spacing: 12) {
            taskMetadata(group, task: task)
            Divider().overlay(KitePalette.line)
            AssociatedTaskPreview(
                model: model,
                scope: scope,
                available: task.isAvailable(parentConnected: group.connected),
                working: group.isActive(task),
                canOpenChildSession: group.takeoverTarget(for: task.id) != nil && !model.busy,
                openChildSession: open
            ) {
                try await model.inspectTask(host: scope.parent.hostId,
                                            parent: scope.parent.sessionId, child: scope.childID)
            }
            .id(scope)
        }
        .padding(16)
    }

    private func back() {
        if childID != nil {
            withAnimation(motion.page) { childID = nil }
        } else {
            onBack()
        }
    }

    private func openTask(_ id: String) {
        guard let target = AssociatedTasks(parent: parent, in: model.snapshot)?.takeoverTarget(for: id) else { return }
        takeOver(target)
    }

    private func taskMetadata(_ group: AssociatedTasks, task: SubagentInfo) -> some View {
        let source = task.associatedTaskSource(machine: model.displayMachine(for: task))
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TaskActivityIcon(running: group.isActive(task), provider: task.provider ?? group.parentProvider)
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
                Text(tr("associated_task_history_empty")).foregroundStyle(KitePalette.muted)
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
