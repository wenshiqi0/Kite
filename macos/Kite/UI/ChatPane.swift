import SwiftUI

struct ChatPane: View {
    @Bindable var model: ClientModel
    var openDesktop: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            ChatTranscriptSection(model: model, openDesktop: openDesktop)
            Divider()
            ChatComposer(model: model)
        }.background(Color(nsColor: .textBackgroundColor))
    }
}

private struct ChatTranscriptSection: View {
    let model: ClientModel
    var openDesktop: (() -> Void)?

    private enum Row: Identifiable, Equatable {
        case empty(waiting: Bool, loading: Bool)
        case entry(ChatEntry, context: String?, working: Bool, streaming: Bool, canOpenDesktop: Bool)
        case retryHistory
        case approval(ApprovalInfo, target: Destination)
        case question(QuestionInfo, target: Destination)
        case failure(String)
        case phase(ResponsePhase)

        enum ID: Hashable {
            case empty
            case entry(ChatEntry.ID)
            case retryHistory
            case request(ChatRequestTarget)
            case failure
            case phase
        }

        var id: ID {
            switch self {
            case .empty: .empty
            case .entry(let entry, _, _, _, _): .entry(entry.id)
            case .retryHistory: .retryHistory
            case .approval(let approval, let target): .request(ChatRequestTarget(destination: target, request: approval.id))
            case .question(let question, let target): .request(ChatRequestTarget(destination: target, request: question.id))
            case .failure: .failure
            case .phase: .phase
            }
        }
    }

    var body: some View {
        let pane = model.chatPaneState
        let destination = pane.destination
        let context = destination.conversation.isEmpty ? nil : destination.conversation
        let entries = model.chatEntries
        let rows = buildRows(pane: pane, destination: destination, context: context, entries: entries)
        ChatTranscriptViewport(
            scope: ChatTranscriptScope(host: destination.host, conversation: destination.conversation),
            rows: rows,
            scrollToID: model.questionReopenTarget.map { Row.ID.request($0) },
            didScrollToID: { id in
                if case .request(let target) = id {
                    model.clearQuestionReopen(for: target)
                }
            }
        ) { row, hold in
            switch row {
            case .empty(let waiting, let loading):
                VStack(spacing: 10) {
                    if loading { ProgressView().controlSize(.small) }
                    Text(tr(waiting ? "history_waiting" : "chat_no_messages"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 24)
            case .entry(let entry, let entryContext, let working, let streaming, let canOpenDesktop):
                let streamingID: String? = if streaming, case .message(let item) = entry { item.id } else { nil }
                ChatEntryRow(
                    model: model,
                    entry: entry,
                    context: entryContext,
                    working: working,
                    streamingID: streamingID,
                    inspect: hold,
                    openDesktop: canOpenDesktop ? openDesktop : nil
                )
            case .retryHistory:
                Button(tr("retry_history")) { model.command { try await $0.retryHistory() } }
            case .approval(let approval, let target):
                ApprovalCard(model: model, approval: approval, target: target)
            case .question(let question, let target):
                QuestionCard(model: model, question: question, target: target)
            case .failure(let details):
                ChatTurnFailure(details: details)
            case .phase(let phase):
                HStack(spacing: 8) {
                    if phase != .waiting { ProgressView().controlSize(.small) }
                    Text(phaseLabel(phase)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if pane.historyLoading, !entries.isEmpty {
                ProgressView().controlSize(.small)
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
    }

    private func buildRows(
        pane: ChatPaneState,
        destination: Destination,
        context: String?,
        entries: [ChatEntry]
    ) -> [Row] {
        var rows: [Row] = []
        rows.reserveCapacity(entries.count + 4)
        if entries.isEmpty, pane.approval == nil, pane.question == nil {
            rows.append(.empty(waiting: pane.historyWaiting, loading: pane.historyLoading))
        }
        let allowDesktop = pane.canOpenDesktop && openDesktop != nil
        for entry in entries {
            let entryWorking: Bool
            let entryStreaming: Bool
            let entryDesktop: Bool
            switch entry {
            case .message(let item):
                entryWorking = false
                entryStreaming = item.id == pane.streamingMessageID
                entryDesktop = allowDesktop && item.blocks.contains { block in
                    if case .tool(let tool) = block { return tool.computer }
                    return false
                }
            case .work(let group):
                entryWorking = pane.working && group.calls.contains { !$0.tool.complete }
                entryStreaming = false
                entryDesktop = allowDesktop && group.calls.contains { $0.tool.computer }
            }
            rows.append(.entry(entry, context: context, working: entryWorking, streaming: entryStreaming, canOpenDesktop: entryDesktop))
        }
        if pane.historyFailed {
            rows.append(.retryHistory)
        }
        if let approval = pane.approval {
            rows.append(.approval(approval, target: destination))
        }
        if let question = pane.question {
            rows.append(.question(question, target: destination))
        }
        if pane.responsePhase != .idle {
            if pane.responsePhase == .failed {
                rows.append(.failure(pane.failureDetails))
            } else {
                rows.append(.phase(pane.responsePhase))
            }
        }
        return rows
    }

    private func phaseLabel(_ phase: ResponsePhase) -> String {
        switch phase {
        case .sending: tr("phase_sending")
        case .thinking: tr("phase_thinking")
        case .tool: tr("phase_tool")
        case .responding: tr("phase_responding")
        case .waiting: tr("phase_waiting")
        default: ""
        }
    }
}

struct ApprovalCard: View {
    let model: ClientModel
    let approval: ApprovalInfo
    let target: Destination

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(tr("approval_required"), systemImage: "hand.raised").fontWeight(.medium).foregroundStyle(.orange)
                Spacer()
                if model.chatAction == .approving { ProgressView().controlSize(.small) }
            }
            ViewThatFits(in: .vertical) {
                details.fixedSize(horizontal: false, vertical: true)
                ScrollView { details }
            }.frame(maxHeight: 240)
            if approval.id.hasPrefix("rpc-") {
                Text(tr("chat_approval_once_hint")).font(.caption).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack { choices }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading) { choices }
            }.disabled(!model.canRespond(to: approval, for: target))
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let operation = approval.operation {
                Text(operationLabel(operation)).font(.callout.weight(.semibold))
            }
            if approval.command == nil && (approval.operation == nil || approval.details.isEmpty) && !approval.prompt.isEmpty {
                Text(approval.prompt).font(.callout)
                    .chatTextActions { approval.prompt }
            } else if let explanation = approval.explanation, !explanation.isEmpty {
                ChatMarkdown(source: explanation)
            }
            if let command = approval.command, !command.isEmpty {
                Text(command).font(.callout.monospaced())
                    .chatTextActions { command }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            }
            if let cwd = approval.workingDirectory, !cwd.isEmpty { detail(tr("chat_approval_directory"), value: cwd) }
            ForEach(Array(approval.details.enumerated()), id: \.offset) { _, argument in
                detail(argument.name, value: argument.value)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detail(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.monospaced())
                .chatTextActions { value }
        }
    }

    private var choices: some View {
        ForEach(Array(approval.choices.enumerated()), id: \.offset) { index, choice in
            Button {
                model.respond(to: approval, choice: index, for: target)
            } label: {
                Text(choiceLabel(choice.label)).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("chat-approval-choice-\(index)")
        }
    }

    private func choiceLabel(_ label: String) -> String {
        switch label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "yes": return tr(approval.id.hasPrefix("rpc-") ? "chat_approval_allow_once" : "chat_approval_allow")
        case "no": return tr("chat_approval_deny")
        default: return label
        }
    }

    private func operationLabel(_ operation: String) -> String {
        switch operation.lowercased() {
        case "bash", "shell", "terminal": return tr("chat_approval_run_command")
        case "read": return tr("chat_approval_read_file")
        case "create", "write": return tr("chat_approval_write_file")
        case "edit": return tr("chat_approval_edit_file")
        case "remove", "delete": return tr("chat_approval_delete_file")
        case "agent": return tr("chat_approval_delegate")
        default: return operation
        }
    }
}

struct QuestionCard: View {
    let model: ClientModel
    let question: QuestionInfo
    let target: Destination
    @FocusState private var editingAnswer: Bool

    private var request: ChatRequestTarget { ChatRequestTarget(destination: target, request: question.id) }

    var body: some View {
        let draft = model.questionDraft(for: request)
        if !question.fields.isEmpty {
            let last = question.fields.count - 1
            let page = min(draft.page, last)
            let field = question.fields[page]
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(tr("question_required"), systemImage: "questionmark.bubble").fontWeight(.medium)
                    Spacer()
                    if draft.expanded {
                        if last > 0 {
                            Text(String(format: tr("chat_question_progress"), page + 1, question.fields.count))
                                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                        Button(tr("chat_answer_later")) {
                            editingAnswer = false
                            model.dismissQuestion(request)
                        }.buttonStyle(.link).accessibilityIdentifier("chat-answer-later")
                    } else {
                        Button(tr("chat_go_answer")) { model.reopenQuestion(request) }.buttonStyle(.link)
                    }
                }
                if draft.expanded {
                    Text(tr(question.blocking ? "chat_question_blocking_hint" : "chat_question_async_hint"))
                        .font(.caption).foregroundStyle(.secondary)
                    ViewThatFits(in: .vertical) {
                        answerField(field, draft: draft).fixedSize(horizontal: false, vertical: true)
                        ScrollView { answerField(field, draft: draft) }
                    }.frame(maxHeight: 220).id(field.id)
                        .disabled(!model.canAnswer(request))
                    HStack {
                        if page > 0 {
                            Button(tr("chat_question_previous")) {
                                editingAnswer = false
                                model.editQuestion(request) { $0.page = page - 1 }
                            }.disabled(!model.canAnswer(request))
                        }
                        Spacer()
                        if model.chatAction == .answering { ProgressView().controlSize(.small) }
                        let fieldsToCheck = page == last ? question.fields : [field]
                        Button(tr(page == last ? "submit_answer" : "chat_question_next")) {
                            editingAnswer = false
                            if page == last { model.answerQuestion(question, for: request) }
                            else { model.editQuestion(request) { $0.page = page + 1 } }
                        }.buttonStyle(.borderedProminent)
                            .disabled(!model.canAnswer(request) || fieldsToCheck.contains { draft.value(for: $0).isEmpty })
                            .accessibilityIdentifier(page == last ? "chat-submit-answer" : "chat-next-question")
                    }
                }
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(.cyan.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func answerField(_ field: QuestionFieldInfo, draft: ChatQuestionDraft) -> some View {
        let answer = draft.answers[field.id] ?? ChatQuestionAnswerDraft()
        return VStack(alignment: .leading, spacing: 8) {
            if !field.header.isEmpty { Text(field.header).font(.caption).foregroundStyle(.secondary) }
            ChatMarkdown(source: field.text)
            ForEach(Array(field.options.enumerated()), id: \.offset) { _, option in
                let selected = answer.selected.contains(option.label)
                Button {
                    model.editQuestion(request) {
                        $0.answers[field.id, default: ChatQuestionAnswerDraft()].select(option.label, multiSelect: field.multiSelect)
                    }
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: selectionSymbol(selected, multiSelect: field.multiSelect))
                        VStack(alignment: .leading, spacing: 3) {
                            ChatMarkdownLabel(source: option.label)
                            if !option.description.isEmpty {
                                ChatMarkdownLabel(source: option.description).font(.caption).foregroundStyle(.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.padding(7).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .background(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityAddTraits(selected ? .isSelected : [])
            }
            if field.options.isEmpty || field.allowOther {
                let value = Binding(
                    get: { model.questionDraft(for: request).answers[field.id]?.custom ?? "" },
                    set: { input in
                        model.editQuestion(request) {
                            $0.answers[field.id, default: ChatQuestionAnswerDraft()].setCustom(input, multiSelect: field.multiSelect)
                        }
                    }
                )
                let title = tr(field.options.isEmpty ? "answer" : "chat_question_custom")
                if field.secret { SecureField(title, text: value).focused($editingAnswer) }
                else { TextField(title, text: value, axis: .vertical).lineLimit(1...4).focused($editingAnswer) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func selectionSymbol(_ selected: Bool, multiSelect: Bool) -> String {
        if multiSelect { return selected ? "checkmark.square.fill" : "square" }
        return selected ? "largecircle.fill.circle" : "circle"
    }
}

struct SkillPicker: View {
    let model: ClientModel
    let target: Destination
    @State private var search = ""
    var body: some View {
        if model.destination == target, let skills = model.snapshot?.composer.skills {
            VStack {
                TextField(tr("search_skills"), text: $search).textFieldStyle(.roundedBorder).padding()
                if skills.loading { ProgressView() }
                List(skills.available.filter { search.isEmpty || ($0.displayName ?? $0.name).localizedCaseInsensitiveContains(search) || $0.description.localizedCaseInsensitiveContains(search) }, id: \.path) { skill in
                    let selected = skills.selected.contains { $0.path == skill.path }
                    Button {
                        model.selectSkill(skill.path, selected: !selected, for: target)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(skill.displayName ?? skill.name)
                                Text(skill.shortDescription ?? skill.description).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                            }
                            Spacer()
                            if selected { Image(systemName: "checkmark") }
                        }
                    }.buttonStyle(.plain).disabled(!model.canChooseSkills)
                }
            }
        }
    }
}

private func usageWindowLabel(_ minutes: UInt64?) -> String {
    guard let minutes else { return tr("usage_window") }
    if minutes > 0 && minutes % 1440 == 0 { return String(format: tr("usage_days"), minutes / 1440) }
    if minutes > 0 && minutes % 60 == 0 { return String(format: tr("usage_hours"), minutes / 60) }
    return String(format: tr("usage_minutes"), minutes)
}

private func primaryUsageBucket(_ buckets: [UsageBucketInfo], model: String) -> UsageBucketInfo? {
    if let codex = buckets.first(where: { $0.id == "codex" }) { return codex }
    let lower = model.lowercased()
    if !lower.isEmpty {
        if lower.contains("argon"), let match = buckets.first(where: { $0.id.lowercased().contains("argon") || ($0.name?.lowercased().contains("argon") == true) }) {
            return match
        }
        if lower.contains("claude") || lower.contains("gpt"), let match = buckets.first(where: { $0.id == "3p" || ($0.name?.lowercased().contains("claude") == true) || ($0.name?.lowercased().contains("gpt") == true) }) {
            return match
        }
        if lower.contains("gemini") || lower.contains("orchestrator"), let match = buckets.first(where: { $0.id == "gemini" || (($0.name?.lowercased().contains("gemini") == true) && !($0.name?.lowercased().contains("argon") == true)) }) {
            return match
        }
    }
    return buckets.first
}

func usageSummary(_ usage: AccountUsageInfo, model: String) -> String {
    if usage.status == .notLoaded { return usage.loading ? tr("usage_loading") : "" }
    if usage.status == .failed || usage.stale { return tr("usage_stale_summary") }
    if usage.status == .unavailable { return tr("usage_not_provided") }
    if let bucket = primaryUsageBucket(usage.buckets, model: model) {
        let windows = [bucket.primary, bucket.secondary].compactMap { $0 }
        if !windows.isEmpty {
            return windows.map { String(format: tr("usage_short_remaining"), usageWindowLabel($0.durationMins), $0.remainingPercent) }.joined(separator: " · ")
        }
    }
    if let plan = usage.plan, !plan.isEmpty { return plan }
    return String(format: tr("usage_groups"), usage.buckets.count)
}

struct AccountUsageDetails: View {
    let usage: AccountUsageInfo
    let provider: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if usage.status == .failed || usage.stale {
                Text(tr(usage.updatedMs == nil ? "usage_failed" : "usage_stale"))
                    .font(.caption).foregroundStyle(.orange)
            }
            if usage.status == .unavailable {
                Text(tr(unavailableKey)).font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(usage.buckets.enumerated()), id: \.offset) { _, bucket in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(bucket.name?.isEmpty == false ? bucket.name! : (bucket.id.isEmpty ? (provider == "antigravity" ? "Antigravity" : "Codex") : bucket.id))
                            .font(.subheadline.weight(.medium))
                        ForEach(Array([bucket.primary, bucket.secondary].compactMap { $0 }.enumerated()), id: \.offset) { _, window in
                            let remaining = min(window.remainingPercent, 100)
                            let used = 100 - remaining
                            VStack(alignment: .leading, spacing: 3) {
                                Text(String(format: tr(usage.stale ? "usage_window_previous" : "usage_window_detail"), usageWindowLabel(window.durationMins), remaining, used))
                                    .font(.caption)
                                ProgressView(value: Double(remaining), total: 100)
                                    .tint(usage.stale ? .secondary : .accentColor)
                                if let resetsAt = window.resetsAt, resetsAt > 0 {
                                    let date = Date(timeIntervalSince1970: TimeInterval(resetsAt))
                                    Text(String(format: tr("usage_resets"), date.formatted(date: .abbreviated, time: .shortened)))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if bucket.limitReached {
                            Text(tr("usage_limit_reached")).font(.caption).foregroundStyle(.orange)
                        }
                        if bucket.spendControlReached {
                            Text(tr("usage_spend_limit")).font(.caption).foregroundStyle(.orange)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            if let credits = usage.resetCredits {
                Text(String(format: tr("usage_reset_cards"), credits.availableCount))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let updatedMs = usage.updatedMs {
                let date = Date(timeIntervalSince1970: TimeInterval(updatedMs) / 1000)
                Text(String(format: tr("usage_updated"), date.formatted(date: .omitted, time: .shortened)))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
    private var unavailableKey: String {
        switch usage.unavailable {
        case .noAccount: return "usage_no_account"
        case .unsupportedAuth: return "usage_auth_unavailable"
        default: return "usage_not_provided"
        }
    }
}

struct WorkspaceAccountUsageSheet: View {
    let model: ClientModel
    @State private var hosts: [HostAccountUsageInfo]?
    @State private var loading = false
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(tr("usage_overview")).font(.headline)
                Spacer()
                if loading { ProgressView().controlSize(.small).accessibilityLabel(tr("usage_loading")) }
                Button(tr("usage_refresh")) { Task { await refresh() } }.disabled(loading)
                Button(tr("usage_close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if failed { Text(tr("usage_failed")).foregroundStyle(.orange) }
            if hosts?.isEmpty == true { Text(tr("usage_no_hosts")).foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(hosts ?? [], id: \.hostId) { host in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(model.hostAlias(for: host.hostId) ?? host.host).font(.headline)
                            switch host.status {
                            case .offline:
                                Text(tr("usage_host_offline")).foregroundStyle(.secondary)
                            case .unavailable:
                                Text(tr("usage_host_unavailable")).foregroundStyle(.secondary)
                            case .ready:
                                if host.providers.isEmpty {
                                    Text(tr("usage_host_no_providers")).foregroundStyle(.secondary)
                                }
                                ForEach(host.providers, id: \.provider) { profile in
                                    HStack {
                                        Text(profile.provider == "codex" ? "Codex" : providerLabel(profile.provider))
                                            .fontWeight(.medium)
                                        if let plan = profile.usage.plan, !plan.isEmpty {
                                            Text(plan.capitalized).foregroundStyle(.secondary)
                                        }
                                    }.font(.subheadline)
                                    AccountUsageDetails(usage: profile.usage, provider: profile.provider)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(20).frame(width: WorkspaceView.sheetWidth, height: 480)
        .task { await refresh() }
    }

    private func refresh() async {
        guard !loading else { return }
        loading = true
        failed = false
        defer { loading = false }
        do {
            hosts = try await model.workspaceAccountUsage()
        } catch is CancellationError {
            return
        } catch {
            hosts = nil
            failed = true
        }
    }
}
