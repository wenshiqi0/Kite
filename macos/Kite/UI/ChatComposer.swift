import SwiftUI

struct ChatComposer: View {
    @Bindable var model: ClientModel
    var keyboardActive = true
    @Environment(\.openChatReadingPage) private var openPage

    var body: some View {
        let target = model.destination
        let scope = ChatTranscriptScope(host: target.host, conversation: target.conversation)
        let provider = model.composerProvider
        VStack(alignment: .leading, spacing: 8) {
            if let session = model.sessionNeedingResume {
                resumeControls(session, for: target)
            } else if let issue = model.composerIssue, issue != "disconnected" {
                HStack {
                    Text(tr(issue)).font(.caption).foregroundStyle(.secondary)
                    if issue == "chat_backend_unavailable" {
                        Button(tr("retry")) {
                            guard model.destination == target else { return }
                            model.command { try await $0.reloadComposer() }
                        }.buttonStyle(.link)
                    }
                }
            }
            if let notice = model.handoffNotice {
                HStack(spacing: 6) {
                    Image(systemName: "display").foregroundStyle(.secondary)
                    Text(notice).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer(minLength: 4)
                    Button { model.dismissHandoffNotice() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).font(.caption2).foregroundStyle(.secondary)
                        .accessibilityLabel(tr("dismiss_error"))
                }
            }
            if let question = model.snapshot?.question, !question.fields.isEmpty {
                let request = ChatRequestTarget(destination: target, request: question.id)
                HStack {
                    Label(tr("question_required"), systemImage: "questionmark.bubble").font(.caption)
                    Spacer()
                    Button(tr("chat_go_answer")) { model.reopenQuestion(request) }
                        .buttonStyle(.link).accessibilityIdentifier("chat-go-answer")
                }
            }
            if let composer = model.snapshot?.composer, target.agent != nil {
                drafts(composer, for: target)
            }
            ComposerEditor(text: model.draft, onEdit: { text in
                guard model.destination.host == scope.host, model.destination.conversation == scope.conversation else { return }
                model.draft = text
            }, onSubmit: {
                guard model.destination.host == scope.host, model.destination.conversation == scope.conversation else { return }
                send(for: model.destination)
            }, keyboardActive: keyboardActive)
                .id(scope)
                .frame(maxWidth: .infinity)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
                .clipShape(RoundedRectangle(cornerRadius: 9))
            HStack(spacing: 4) {
                if provider?.attachments == true || provider?.skills == true {
                    Menu {
                        if provider?.attachments == true {
                            Button(tr("attach_file")) { chooseFiles(for: target) }.disabled(!model.canAddAttachment)
                        }
                        if provider?.skills == true {
                            Button(tr("choose_skills")) {
                                guard keyboardActive, model.destination == target,
                                      model.canChooseSkills, let agent = target.agent else { return }
                                model.command { try await $0.refreshSkills(agentId: agent) }
                                openPage(ChatReadingPage(title: tr("choose_skills")) {
                                    SkillPicker(model: model, target: target)
                                })
                            }.disabled(!model.canChooseSkills)
                        }
                    } label: { IconMenuLabel.addToMessage }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help(tr("add_to_message")).accessibilityLabel(tr("add_to_message"))
                }
                if target.agent != nil,
                   provider?.models != false || provider?.usage == true || model.snapshot?.composer.settings.isEmpty == false {
                    Button {
                        guard keyboardActive, model.destination == target else { return }
                        openPage(ChatReadingPage(title: tr("session_options")) {
                            ChatSessionOptions(model: model, target: target)
                        })
                    } label: { Image(systemName: "slider.horizontal.3").font(.title3).iconHitArea() }
                        .buttonStyle(.borderless)
                        .help(tr("session_options")).accessibilityLabel(tr("session_options"))
                        .accessibilityValue(model.snapshot?.composer.model ?? "")
                        .accessibilityIdentifier("chat-session-options")
                }
                if model.editingComposerDraft { ProgressView().controlSize(.small) }
                Spacer()
                if model.showsInterrupt {
                    Button { model.interrupt(for: target) } label: {
                        actionIcon("stop.fill", busy: model.chatAction == .interrupting)
                    }
                    .buttonStyle(.borderedProminent).disabled(!model.canInterrupt)
                    .help(tr("chat_interrupt")).accessibilityLabel(tr("chat_interrupt"))
                    .accessibilityIdentifier("chat-interrupt")
                } else {
                    Button { send(for: target) } label: {
                        actionIcon("arrow.up", busy: model.chatAction == .sending)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(keyboardActive ? KeyboardShortcut(.return, modifiers: .command) : nil)
                    .help(tr("send_shortcut")).accessibilityLabel(tr("send")).accessibilityHint(tr("send_shortcut"))
                    .accessibilityIdentifier("chat-send").disabled(!model.canSend)
                }
            }
        }.padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 5)
            .disabled(!keyboardActive)
    }

    private func send(for target: Destination) {
        guard keyboardActive, model.destination == target,
              (NSApp.keyWindow?.firstResponder as? ComposerTextView)?.hasMarkedText() != true else { return }
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        model.send(for: target)
    }

    private func actionIcon(_ symbol: String, busy: Bool) -> some View {
        Group {
            if busy { ProgressView().controlSize(.small) }
            else { Image(systemName: symbol).font(.body.weight(.semibold)) }
        }.iconHitArea()
    }

    private func resumeControls(_ session: SessionInfo, for target: Destination) -> some View {
        let action = session.archived ? "chat_restore_and_continue" :
            session.provider == "claude" && !session.recorded ? "chat_connect_claude" : "chat_continue_session"
        let status = session.archived ? "chat_session_archived" :
            session.provider == "claude" && !session.recorded ? "chat_claude_not_connected" : "chat_session_not_running"
        return HStack {
            Text(tr(model.connected && !model.resumeProviderAvailable ? "chat_provider_unavailable" : status))
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            if model.chatAction == .resuming { ProgressView().controlSize(.small) }
            Button(tr(action)) { model.resumeSession(session, for: target) }
                .disabled(!model.canResumeSession).accessibilityIdentifier("chat-resume-session")
        }
    }

    private func drafts(_ composer: ComposerInfo, for target: Destination) -> some View {
        Group {
            if !composer.skills.selected.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(composer.skills.selected, id: \.path) { skill in
                            Button { model.selectSkill(skill.path, selected: false, for: target) } label: {
                                Label(skill.displayName ?? skill.name, systemImage: "xmark.circle.fill")
                            }.buttonStyle(.bordered).font(.caption).disabled(!model.canChooseSkills)
                        }
                    }
                }.frame(height: 28)
            }
            if !composer.uploads.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(composer.uploads, id: \.file.id) { upload in
                            attachmentDraft(upload, for: target)
                        }
                    }
                }.scrollIndicators(.hidden)
            }
        }
    }

    private func attachmentDraft(_ upload: UploadInfo, for target: Destination) -> some View {
        HStack(spacing: 6) {
            Image(systemName: upload.failed ? "exclamationmark.circle" : "paperclip")
                .foregroundStyle(upload.failed ? Color.orange : Color.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(upload.file.name).lineLimit(1).frame(maxWidth: 140, alignment: .leading)
                if upload.failed {
                    Button(tr("chat_attachment_retry")) { model.retryAttachment(upload, for: target) }
                        .buttonStyle(.link).disabled(!model.canEditAttachments || upload.localPath.isEmpty)
                } else if !upload.ready {
                    let fraction = Double(min(upload.sent, upload.file.size)) / Double(max(1, upload.file.size))
                    ProgressView(value: fraction).frame(width: 104)
                        .accessibilityLabel(tr("chat_attachment_uploading"))
                }
            }
            Button { model.removeAttachment(upload, for: target) } label: { Image(systemName: "xmark").iconHitArea(24) }
                .buttonStyle(.plain).help(tr("remove_attachment")).accessibilityLabel(tr("remove_attachment"))
                .disabled(!model.canEditAttachments || (!upload.ready && !upload.failed))
        }.font(.caption).padding(.leading, 7).padding(.trailing, 2).padding(.vertical, 4)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
    }

    private func chooseFiles(for target: Destination) {
        guard keyboardActive, model.destination == target, model.canAddAttachment else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = model.attachmentSlots > 1
        panel.canChooseDirectories = false
        panel.message = String(format: tr("chat_attachment_limit"), model.attachmentSlots)
        if panel.runModal() == .OK { model.upload(panel.urls, for: target) }
    }
}

struct ChatSessionOptions: View {
    let model: ClientModel
    let target: Destination
    var page: Page? = nil
    @State var permissionsExpanded = false
    @Environment(\.openChatReadingPage) private var openPage
    @Environment(\.closeChatReadingPage) private var closePage

    enum Page: Equatable { case models, effort, setting(String), usage }

    var body: some View {
        if model.destination == target, let state = model.snapshot, let agent = target.agent {
            let composer = state.composer
            let provider = model.composerProvider
            VStack(alignment: .leading, spacing: 12) {
                if page == .usage {
                    HStack {
                        Spacer()
                        if composer.usage.loading { ProgressView().controlSize(.small) }
                        refreshButton("usage_refresh") { try await $0.refreshAccountUsage() }
                            .disabled(state.connection != .connected || !composer.ready || composer.usage.loading)
                    }
                } else if (page == nil || page == .models), provider?.models != false {
                    HStack {
                        Spacer()
                        if composer.loading { ProgressView().controlSize(.small) }
                        refreshButton("refresh_models") { try await $0.reloadComposer() }.disabled(composer.loading)
                    }
                }
                ViewThatFits(in: .vertical) {
                    pageContent(composer, provider: provider, agent: agent).fixedSize(horizontal: false, vertical: true)
                    ScrollView { pageContent(composer, provider: provider, agent: agent) }
                }
            }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func show(_ page: Page, title: String) {
        openPage(ChatReadingPage(title: title) {
            ChatSessionOptions(model: model, target: target, page: page)
        })
    }

    @ViewBuilder private func pageContent(_ composer: ComposerInfo, provider: ProviderInfo?, agent: String) -> some View {
        let selected = composer.models.first { $0.model == composer.model }
        let host = target.host ?? ""
        switch page {
        case .models:
            VStack(spacing: 0) {
                ForEach(composer.models, id: \.model) { choice in
                    choiceRow(modelName(choice), selected: choice.model == composer.model) {
                        select { try await $0.setChatModel(hostId: host, agentId: agent, model: choice.model, effort: choice.defaultEffort) }
                    }
                }
            }.disabled(composer.loading)
        case .effort:
            VStack(spacing: 0) {
                ForEach(selected?.efforts ?? [], id: \.self) { effort in
                    choiceRow(effortLabel(effort), selected: effort == composer.effort) {
                        select { try await $0.setChatModel(hostId: host, agentId: agent, model: composer.model, effort: effort) }
                    }
                }
            }.disabled(composer.loading)
        case .setting(let id):
            if let setting = composer.settings.first(where: { $0.id == id }) {
                VStack(spacing: 2) {
                    ForEach(setting.options, id: \.value) { choice in
                        choiceRow(setting.label(for: choice.value, fallback: choice.name),
                                  description: setting.description(for: choice.value), selected: choice.value == setting.currentValue) {
                            select { try await $0.setChatSetting(hostId: host, agentId: agent, setting: id, value: choice.value) }
                        }
                    }
                }.disabled(!composer.ready || composer.loading)
            }
        case .usage:
            VStack(alignment: .leading, spacing: 8) {
                if let plan = composer.usage.plan, !plan.isEmpty {
                    Text(plan.capitalized).font(.caption).foregroundStyle(.secondary)
                } else if provider?.id == "antigravity" {
                    Text("Antigravity").font(.caption).foregroundStyle(.secondary)
                }
                AccountUsageDetails(usage: composer.usage, provider: provider?.id)
            }.frame(maxWidth: .infinity, alignment: .leading)
        case nil:
            VStack(alignment: .leading, spacing: 4) {
                if provider?.models != false {
                    modelRow(selected.map(modelName) ?? composer.model)
                        .disabled(composer.models.isEmpty || composer.loading)
                    if let selected, !selected.efforts.isEmpty {
                        optionRow(tr("reasoning_effort"), value: effortLabel(composer.effort)) {
                            show(.effort, title: tr("reasoning_effort"))
                        }
                            .disabled(composer.loading)
                    }
                }
                ForEach(composer.settings.filter { !$0.isPermission }, id: \.id) { setting in
                    settingRow(setting).disabled(!composer.ready || composer.loading)
                }
                if provider?.usage == true {
                    optionRow(tr("usage_title"), value: usageSummary(composer.usage, model: composer.model),
                              valueColor: composer.usage.stale || composer.usage.status == .failed ? .orange : .secondary) {
                        show(.usage, title: tr("usage_title"))
                        command { try await $0.refreshAccountUsage() }
                    }
                }
                let permissions = composer.settings.filter(\.isPermission)
                if !permissions.isEmpty {
                    Divider().padding(.vertical, 4)
                    DisclosureGroup(tr("permission_settings"), isExpanded: $permissionsExpanded) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(permissions, id: \.id) { setting in
                                VStack(alignment: .leading, spacing: 1) {
                                    settingRow(setting).disabled(!composer.ready || composer.loading)
                                    if let description = setting.description(for: setting.currentValue) {
                                        Text(description).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Text(tr("permission_next_message")).font(.caption).foregroundStyle(.secondary)
                        }.padding(.top, 4)
                    }.disclosureGroupStyle(FullWidthDisclosureStyle())
                }
            }
        }
    }

    private func modelName(_ model: ChatModelInfo) -> String {
        model.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? model.model : model.name
    }

    private func modelRow(_ name: String) -> some View {
        Button { show(.models, title: tr("model")) } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(tr("model")).font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: name).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(8)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(tr("model")).accessibilityValue(name)
    }

    private func settingRow(_ setting: SessionSettingInfo) -> some View {
        optionRow(setting.optionTitle, value: setting.currentLabel) {
            show(.setting(setting.id), title: setting.optionTitle)
        }
    }

    private func optionRow(_ title: String, value: String, valueColor: Color = .secondary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).lineLimit(2).fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                Spacer(minLength: 0)
                Text(value).foregroundStyle(valueColor).lineLimit(1)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: IconControl.hitSize, alignment: .leading)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title).accessibilityValue(value)
    }

    private func choiceRow(_ title: String, description: String? = nil, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let description { Text(description).font(.caption).foregroundStyle(.secondary) }
                }.fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if selected { Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor) }
            }
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: IconControl.hitSize, alignment: .leading)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func refreshButton(_ label: String, action: @escaping @MainActor (KiteCore) async throws -> Void) -> some View {
        Button { command(action) } label: { Image(systemName: "arrow.clockwise").iconHitArea() }
            .buttonStyle(.borderless).help(tr(label)).accessibilityLabel(tr(label))
    }

    private func select(_ action: @escaping @MainActor (KiteCore) async throws -> Void) {
        guard model.destination == target else { return }
        closePage()
        command(action)
    }

    private func command(_ action: @escaping @MainActor (KiteCore) async throws -> Void) {
        guard model.destination == target else { return }
        model.command(action)
    }
}

extension SessionSettingInfo {
    // Native harnesses supply permission settings, plus Antigravity's mode and Codex's model speed.
    var isPermission: Bool { id != "service_tier" && id != "mode" }

    var optionTitle: String {
        switch id {
        case "approval_policy", "approval_mode": tr("permission_approval")
        case "sandbox_mode": tr("permission_file_access")
        case "tool_permission": tr("permission_tool")
        case "service_tier": tr("Speed")
        default: name
        }
    }

    var currentLabel: String {
        let fallback = options.first { $0.value == currentValue }?.name ?? currentValue
        return label(for: currentValue, fallback: fallback.isEmpty ? name : fallback)
    }

    func label(for value: String, fallback: String) -> String {
        if let key = permissionChoiceKey(value) { return tr(key) }
        return id == "service_tier" ? tr(fallback) : fallback
    }

    func description(for value: String) -> String? {
        guard let key = permissionChoiceKey(value), key != "permission_default" else { return nil }
        return tr("\(key)_hint")
    }

    private func permissionChoiceKey(_ value: String) -> String? {
        switch (id, value) {
        case ("approval_mode", "ask"): "permission_ask"
        case ("approval_mode", "risk"): "permission_risk"
        case ("approval_mode", "bypass"): "permission_bypass"
        case ("approval_policy", "untrusted"): "permission_untrusted"
        case ("approval_policy", "on-request"): "permission_on_request"
        case ("approval_policy", "never"): "permission_never"
        case ("sandbox_mode", "read-only"): "permission_read_only"
        case ("sandbox_mode", "workspace-write"): "permission_workspace_write"
        case ("sandbox_mode", "danger-full-access"): "permission_full_access"
        case ("tool_permission", "turbo"): "permission_turbo"
        case ("approval_policy", "default"), ("approval_mode", "default"), ("sandbox_mode", "default"), ("tool_permission", "default"):
            "permission_default"
        default: nil
        }
    }
}

private func effortLabel(_ effort: String) -> String {
    switch effort {
    case "": tr("effort_default")
    case "none", "off": tr("effort_none")
    case "minimal", "low", "medium", "high", "xhigh", "max", "ultra": tr("effort_\(effort)")
    default: effort
    }
}
