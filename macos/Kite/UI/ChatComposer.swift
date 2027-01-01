import SwiftUI

struct ChatComposer: View {
    @Bindable var model: ClientModel
    var keyboardActive = true
    var skillMenu: ComposerSkillMenuState? = nil
    @Environment(\.openChatReadingPage) private var openPage
    @FocusState private var interruptFocused: Bool
    @State private var editorFocused = false
    @State private var localSkillMenu = ComposerSkillMenuState()

    private var activeSkillMenu: ComposerSkillMenuState { skillMenu ?? localSkillMenu }

    var body: some View {
        let target = model.destination
        let scope = ChatTranscriptScope(host: target.host, conversation: target.conversation)
        let provider = model.composerProvider
        let selectedSkills = target.agent != nil ? (model.snapshot?.composer.skills.selected ?? []) : []
        VStack(alignment: .leading, spacing: 6) {
            if let session = model.sessionNeedingResume {
                resumeControls(session, for: target)
            } else if let issue = model.composerIssue, issue != "disconnected" {
                HStack {
                    Text(tr(issue)).font(.caption).foregroundStyle(KitePalette.muted)
                    if issue == "chat_backend_unavailable" {
                        Button(tr("retry")) {
                            guard model.destination == target else { return }
                            model.command { try await $0.reloadComposer() }
                        }
                        .buttonStyle(.link)
                        .foregroundStyle(KitePalette.link)
                    }
                }
            }
            if let notice = model.handoffNotice {
                HStack(spacing: 6) {
                    Image(systemName: "display").foregroundStyle(KitePalette.muted)
                    Text(notice).font(.caption).foregroundStyle(KitePalette.muted).lineLimit(2)
                    Spacer(minLength: 4)
                    Button { model.dismissHandoffNotice() } label: { Image(systemName: "xmark").font(.caption2) }
                        .buttonStyle(KiteIconButtonStyle(hitSize: 24, visualSize: 20, cornerRadius: 6))
                        .accessibilityLabel(tr("dismiss_error"))
                }
            }
            if let question = model.snapshot?.question, !question.fields.isEmpty {
                let request = ChatRequestTarget(destination: target, request: question.id)
                HStack(spacing: 6) {
                    Image(systemName: "questionmark.bubble")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(KitePalette.warning)
                        .accessibilityHidden(true)
                    Text(tr("question_required"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(KitePalette.text)
                    Spacer()
                    Button(tr("chat_go_answer")) { model.reopenQuestion(request) }
                        .buttonStyle(.link)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(KitePalette.link)
                        .accessibilityIdentifier("chat-go-answer")
                }
            }
            if let composer = model.snapshot?.composer, target.agent != nil, !composer.uploads.isEmpty {
                uploadDrafts(composer, for: target)
            }
            let editorShape = RoundedRectangle(cornerRadius: 20, style: .continuous)
            VStack(alignment: .leading, spacing: 0) {
                if !selectedSkills.isEmpty {
                    ComposerSkillChips(
                        skills: selectedSkills,
                        enabled: model.canChooseSkills,
                        onRemove: { skill in model.selectSkill(skill.path, selected: false, for: target) }
                    )
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    .padding(.bottom, 2)
                }
                ComposerEditor(
                    text: model.draft,
                    onEdit: { text in
                        guard model.destination.host == scope.host, model.destination.conversation == scope.conversation else { return }
                        model.draft = text
                    },
                    onSubmit: {
                        guard model.destination.host == scope.host, model.destination.conversation == scope.conversation else { return }
                        send(for: model.destination)
                    },
                    keyboardActive: keyboardActive,
                    onFocusChange: { focused in
                        editorFocused = focused
                    },
                    controller: activeSkillMenu.editorController,
                    onSelectionChange: { text, selection, marked in
                        guard model.destination.host == scope.host, model.destination.conversation == scope.conversation else { return }
                        activeSkillMenu.updateEditor(text: text, selection: selection, hasMarkedText: marked)
                    },
                    onSkillKeyDown: { event in
                        guard model.destination.host == scope.host, model.destination.conversation == scope.conversation else { return false }
                        return activeSkillMenu.handleKeyDown(event, model: model, target: model.destination)
                    },
                    onSkillCancel: {
                        guard model.destination.host == scope.host, model.destination.conversation == scope.conversation else { return false }
                        return activeSkillMenu.handleCancel(canUseSkills: model.canChooseSkills)
                    },
                    onBackspaceAtStart: {
                        guard model.destination.host == scope.host,
                              model.destination.conversation == scope.conversation,
                              model.canChooseSkills,
                              let last = model.snapshot?.composer.skills.selected.last else { return false }
                        model.selectSkill(last.path, selected: false, for: model.destination)
                        return true
                    }
                )
                .id(scope)
                .frame(maxWidth: .infinity)
            }
            .background(KitePalette.field, in: editorShape)
            .clipShape(editorShape)
            .overlay {
                editorShape.strokeBorder(
                    editorFocused ? KitePalette.focus : KitePalette.outline,
                    lineWidth: editorFocused ? 1.5 : 1
                ).allowsHitTesting(false)
            }
            HStack(spacing: 4) {
                if provider?.attachments == true || provider?.skills == true {
                    ComposerAddMenu {
                        if provider?.attachments == true {
                            Button(tr("attach_file")) { chooseFiles(for: target) }.disabled(!model.canAddAttachment)
                        }
                        if provider?.skills == true {
                            Button(tr("choose_skills")) {
                                guard keyboardActive, model.destination == target, model.canChooseSkills else { return }
                                let alreadyLoaded = model.snapshot?.composer.skills.loaded == true
                                let alreadyLoading = model.snapshot?.composer.skills.loading == true
                                activeSkillMenu.openManual()
                                if alreadyLoaded && !alreadyLoading {
                                    model.refreshSkills(for: target)
                                }
                            }.disabled(!model.canChooseSkills)
                        }
                    }
                }
                if target.agent != nil,
                   provider?.models != false || provider?.usage == true || model.snapshot?.composer.settings.isEmpty == false {
                    Button {
                        guard keyboardActive, model.destination == target else { return }
                        openPage(ChatReadingPage(
                            title: tr("session_options"),
                            fitsContent: true,
                            fitRange: 220...560,
                            accessory: AnyView(ChatSessionOptionsAccessory(model: model, target: target, page: nil))
                        ) {
                            ChatSessionOptions(model: model, target: target)
                        })
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 15, weight: .medium))
                    }
                    .buttonStyle(KiteIconButtonStyle())
                    .help(tr("session_options")).accessibilityLabel(tr("session_options"))
                    .accessibilityValue(model.snapshot?.composer.model ?? "")
                    .accessibilityIdentifier("chat-session-options")
                }
                if model.editingComposerDraft { ProgressView().controlSize(.small).tint(KitePalette.running) }
                Spacer()
                if model.showsInterrupt {
                    Button { model.interrupt(for: target) } label: {
                        ChatInterruptButtonLabel(busy: model.chatAction == .interrupting)
                    }
                    .buttonStyle(.plain)
                    .focused($interruptFocused)
                    .focusEffectDisabled()
                    .kiteFocusRing(active: interruptFocused && model.canInterrupt, cornerRadius: 18, lineWidth: 2, inset: -2)
                    .disabled(!model.canInterrupt)
                    .help(tr("chat_interrupt")).accessibilityLabel(tr("chat_interrupt"))
                    .accessibilityIdentifier("chat-interrupt")
                } else {
                    Button { send(for: target) } label: {
                        if model.chatAction == .sending {
                            ProgressView()
                                .controlSize(.small)
                                .tint(KitePalette.onAction)
                                .frame(width: 36, height: 36)
                                .background(KitePalette.action, in: Circle())
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 15, weight: .semibold))
                        }
                    }
                    .buttonStyle(KiteSendButtonStyle())
                    .keyboardShortcut(keyboardActive ? KeyboardShortcut(.return, modifiers: .command) : nil)
                    .help(tr("send_shortcut")).accessibilityLabel(tr("send")).accessibilityHint(tr("send_shortcut"))
                    .accessibilityIdentifier("chat-send").disabled(!model.canSend)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .disabled(!keyboardActive)
    }

    private func send(for target: Destination) {
        guard keyboardActive, model.destination == target,
              (NSApp.keyWindow?.firstResponder as? ComposerTextView)?.hasMarkedText() != true else { return }
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        activeSkillMenu.close()
        model.send(for: target)
    }

    private func resumeControls(_ session: SessionInfo, for target: Destination) -> some View {
        let isArchived = model.isSelectedSessionArchived
        let action = isArchived ? "chat_restore_and_continue" :
            session.provider == "claude" && !session.recorded ? "chat_connect_claude" : "chat_continue_session"
        let status = isArchived ? "chat_session_archived" :
            session.provider == "claude" && !session.recorded ? "chat_claude_not_connected" : "chat_session_not_running"
        return HStack(spacing: 8) {
            Text(tr(model.connected && !model.resumeProviderAvailable ? "chat_provider_unavailable" : status))
                .font(.caption).foregroundStyle(KitePalette.muted)
            Spacer()
            if model.chatAction == .resuming { ProgressView().controlSize(.small).tint(KitePalette.running) }
            Button(tr(action)) { model.resumeSession(session, for: target) }
                .buttonStyle(KitePrimaryButtonStyle())
                .disabled(!model.canResumeSession).accessibilityIdentifier("chat-resume-session")
        }
    }

    private func uploadDrafts(_ composer: ComposerInfo, for target: Destination) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(composer.uploads, id: \.file.id) { upload in
                    attachmentDraft(upload, for: target)
                }
            }
        }.scrollIndicators(.hidden)
    }

    private func attachmentDraft(_ upload: UploadInfo, for target: Destination) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return HStack(spacing: 6) {
            Image(systemName: upload.failed ? "exclamationmark.circle" : "paperclip")
                .foregroundStyle(upload.failed ? KitePalette.error : KitePalette.muted)
            VStack(alignment: .leading, spacing: 3) {
                Text(upload.file.name)
                    .foregroundStyle(KitePalette.text)
                    .lineLimit(1)
                    .frame(maxWidth: 140, alignment: .leading)
                if upload.failed {
                    Button(tr("chat_attachment_retry")) { model.retryAttachment(upload, for: target) }
                        .buttonStyle(.link)
                        .foregroundStyle(KitePalette.link)
                        .disabled(!model.canEditAttachments || upload.localPath.isEmpty)
                } else if !upload.ready {
                    let fraction = Double(min(upload.sent, upload.file.size)) / Double(max(1, upload.file.size))
                    ProgressView(value: fraction)
                        .tint(KitePalette.link)
                        .frame(width: 104)
                        .accessibilityLabel(tr("chat_attachment_uploading"))
                }
            }
            Button { model.removeAttachment(upload, for: target) } label: { Image(systemName: "xmark").font(.caption2) }
                .buttonStyle(KiteIconButtonStyle(hitSize: 24, visualSize: 20, cornerRadius: 6))
                .help(tr("remove_attachment")).accessibilityLabel(tr("remove_attachment"))
                .disabled(!model.canEditAttachments || (!upload.ready && !upload.failed))
        }
        .font(.caption)
        .padding(.leading, 8).padding(.trailing, 4).padding(.vertical, 5)
        .background(KitePalette.field, in: shape)
        .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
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

private struct ComposerAddMenu<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        Menu(content: content) {
            IconMenuLabel.addToMessage
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hovering && isEnabled ? KitePalette.iconHover : Color.clear)
                .frame(width: 28, height: 28)
                .allowsHitTesting(false)
        }
        .focusEffectDisabled()
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .onHover { hovering = isEnabled && $0 }
        .help(tr("add_to_message"))
        .accessibilityLabel(tr("add_to_message"))
    }
}

private struct ChatInterruptButtonLabel: View {
    let busy: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        Group {
            if busy {
                ProgressView()
                    .controlSize(.small)
                    .tint(KitePalette.link)
            } else {
                Image(systemName: "stop.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isEnabled ? KitePalette.link : KitePalette.muted)
            }
        }
        .frame(width: 36, height: 36)
        .background(hovering && isEnabled ? KitePalette.secondaryHover : KitePalette.field, in: Circle())
        .overlay {
            Circle()
                .strokeBorder(isEnabled ? KitePalette.outline : KitePalette.line, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .contentShape(Circle().inset(by: -4))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .onHover { hovering = isEnabled && $0 }
    }
}

struct ChatSessionOptionsAccessory: View {
    let model: ClientModel
    let target: Destination
    var page: ChatSessionOptions.Page? = nil
    @Environment(\.kiteMotion) private var motion

    var body: some View {
        if model.destination == target, let state = model.snapshot, target.agent != nil {
            let composer = state.composer
            let provider = model.composerProvider
            if page == .usage {
                slot(
                    loading: composer.usage.loading,
                    disabled: state.connection != .connected || !composer.ready || composer.usage.loading,
                    labelKey: "usage_refresh"
                ) {
                    try await $0.refreshAccountUsage()
                }
            } else if (page == nil || page == .models), provider?.models != false {
                slot(
                    loading: composer.loading,
                    disabled: composer.loading,
                    labelKey: "refresh_models"
                ) {
                    try await $0.reloadComposer()
                }
            }
        }
    }

    private func slot(
        loading: Bool,
        disabled: Bool,
        labelKey: String,
        action: @escaping @MainActor (KiteCore) async throws -> Void
    ) -> some View {
        ZStack {
            if loading {
                ProgressView()
                    .controlSize(.small)
                    .tint(KitePalette.running)
                    .frame(width: 28, height: 28)
                    .transition(.opacity)
            } else {
                Button {
                    guard model.destination == target else { return }
                    model.command(action)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(KiteIconButtonStyle())
                .disabled(disabled)
                .help(tr(labelKey))
                .accessibilityLabel(tr(labelKey))
                .transition(.opacity)
            }
        }
        .frame(width: IconControl.hitSize, height: IconControl.hitSize)
        .contentTransition(.opacity)
        .animation(motion.micro, value: loading)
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

    private enum ConversationRow: Identifiable {
        case model(name: String, disabled: Bool)
        case effort(value: String, disabled: Bool)
        case setting(SessionSettingInfo, disabled: Bool)

        var id: String {
            switch self {
            case .model: "model"
            case .effort: "effort"
            case .setting(let setting, _): "setting-\(setting.id)"
            }
        }
    }

    var body: some View {
        if model.destination == target, let state = model.snapshot, let agent = target.agent {
            let composer = state.composer
            let provider = model.composerProvider
            pageContent(composer, provider: provider, agent: agent)
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private func show(_ page: Page, title: String) {
        let accessory: AnyView? = switch page {
        case .models, .usage:
            AnyView(ChatSessionOptionsAccessory(model: model, target: target, page: page))
        case .effort, .setting:
            nil
        }
        openPage(ChatReadingPage(
            title: title,
            fitsContent: true,
            fitRange: 220...560,
            accessory: accessory
        ) {
            ChatSessionOptions(model: model, target: target, page: page)
        })
    }

    @ViewBuilder private func pageContent(_ composer: ComposerInfo, provider: ProviderInfo?, agent: String) -> some View {
        let selected = composer.models.first { $0.model == composer.model }
        let host = target.host ?? ""
        switch page {
        case .models:
            if !composer.models.isEmpty {
                SessionOptionsCard {
                    ForEach(Array(composer.models.enumerated()), id: \.element.model) { index, choice in
                        if index > 0 { rowDivider }
                        SessionChoiceRow(
                            title: modelName(choice),
                            selected: choice.model == composer.model
                        ) {
                            select { try await $0.setChatModel(hostId: host, agentId: agent, model: choice.model, effort: choice.defaultEffort) }
                        }
                    }
                }
                .disabled(composer.loading)
            }
        case .effort:
            let efforts = selected?.efforts ?? []
            if !efforts.isEmpty {
                SessionOptionsCard {
                    ForEach(Array(efforts.enumerated()), id: \.element) { index, effort in
                        if index > 0 { rowDivider }
                        SessionChoiceRow(
                            title: effortLabel(effort),
                            selected: effort == composer.effort
                        ) {
                            select { try await $0.setChatModel(hostId: host, agentId: agent, model: composer.model, effort: effort) }
                        }
                    }
                }
                .disabled(composer.loading)
            }
        case .setting(let id):
            if let setting = composer.settings.first(where: { $0.id == id }), !setting.options.isEmpty {
                SessionOptionsCard {
                    ForEach(Array(setting.options.enumerated()), id: \.element.value) { index, choice in
                        if index > 0 { rowDivider }
                        SessionChoiceRow(
                            title: setting.label(for: choice.value, fallback: choice.name),
                            description: setting.description(for: choice.value),
                            selected: choice.value == setting.currentValue
                        ) {
                            select { try await $0.setChatSetting(hostId: host, agentId: agent, setting: id, value: choice.value) }
                        }
                    }
                }
                .disabled(!composer.ready || composer.loading)
            }
        case .usage:
            VStack(alignment: .leading, spacing: 8) {
                if let plan = composer.usage.plan, !plan.isEmpty {
                    Text(plan.capitalized)
                        .font(.caption)
                        .foregroundStyle(KitePalette.muted)
                        .padding(.horizontal, 4)
                } else if provider?.id == "antigravity" {
                    Text("Antigravity")
                        .font(.caption)
                        .foregroundStyle(KitePalette.muted)
                        .padding(.horizontal, 4)
                }
                SessionOptionsCard {
                    AccountUsageDetails(usage: composer.usage, provider: provider?.id)
                        .padding(12)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case nil:
            let conversationRows = buildConversationRows(composer: composer, provider: provider, selected: selected)
            let permissions = composer.settings.filter(\.isPermission)
            VStack(alignment: .leading, spacing: 10) {
                if !conversationRows.isEmpty {
                    SessionOptionsCard {
                        ForEach(Array(conversationRows.enumerated()), id: \.element.id) { index, row in
                            if index > 0 { rowDivider }
                            conversationRowView(row)
                        }
                    }
                }
                if provider?.usage == true {
                    let usageColor = composer.usage.status == .failed && composer.usage.updatedMs == nil
                        ? KitePalette.error
                        : (composer.usage.stale || composer.usage.status == .failed ? KitePalette.warning : KitePalette.muted)
                    SessionOptionsCard {
                        SessionOptionRow(
                            title: tr("usage_title"),
                            value: usageSummary(composer.usage, model: composer.model),
                            valueColor: usageColor
                        ) {
                            show(.usage, title: tr("usage_title"))
                            command { try await $0.refreshAccountUsage() }
                        }
                    }
                }
                if !permissions.isEmpty {
                    SessionOptionsCard {
                        DisclosureGroup(isExpanded: $permissionsExpanded) {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(permissions.enumerated()), id: \.element.id) { _, setting in
                                    rowDivider
                                    VStack(alignment: .leading, spacing: 0) {
                                        settingRow(setting)
                                            .disabled(!composer.ready || composer.loading)
                                        if let description = setting.description(for: setting.currentValue) {
                                            Text(description)
                                                .font(.caption)
                                                .foregroundStyle(KitePalette.muted)
                                                .lineLimit(nil)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .padding(.horizontal, 12)
                                                .padding(.bottom, 8)
                                        }
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Text(tr("permission_settings"))
                                    .font(.system(size: 13))
                                    .foregroundStyle(KitePalette.text)
                                Spacer(minLength: 8)
                                if !permissionsExpanded {
                                    Text("\(permissions.count)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(KitePalette.muted)
                                }
                            }
                        }
                        .disclosureGroupStyle(FullWidthDisclosureStyle(horizontalPadding: 12, minHeight: 36))
                    }
                    if permissionsExpanded {
                        Text(tr("permission_next_message"))
                            .font(.caption)
                            .foregroundStyle(KitePalette.muted)
                            .padding(.horizontal, 4)
                    }
                }
            }
        }
    }

    private func buildConversationRows(
        composer: ComposerInfo,
        provider: ProviderInfo?,
        selected: ChatModelInfo?
    ) -> [ConversationRow] {
        var rows: [ConversationRow] = []
        if provider?.models != false {
            rows.append(.model(
                name: selected.map(modelName) ?? composer.model,
                disabled: composer.models.isEmpty || composer.loading
            ))
            if let selected, !selected.efforts.isEmpty {
                rows.append(.effort(value: effortLabel(composer.effort), disabled: composer.loading))
            }
        }
        for setting in composer.settings where !setting.isPermission {
            rows.append(.setting(setting, disabled: !composer.ready || composer.loading))
        }
        return rows
    }

    @ViewBuilder
    private func conversationRowView(_ row: ConversationRow) -> some View {
        switch row {
        case .model(let name, let disabled):
            SessionOptionRow(
                title: tr("model"),
                value: name,
                valueMaxWidth: 230,
                helpText: name
            ) {
                show(.models, title: tr("model"))
            }
            .disabled(disabled)
        case .effort(let value, let disabled):
            SessionOptionRow(title: tr("reasoning_effort"), value: value) {
                show(.effort, title: tr("reasoning_effort"))
            }
            .disabled(disabled)
        case .setting(let setting, let disabled):
            settingRow(setting)
                .disabled(disabled)
        }
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(KitePalette.line)
            .frame(height: 1)
            .padding(.leading, 12)
    }

    private func modelName(_ model: ChatModelInfo) -> String {
        model.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? model.model : model.name
    }

    private func settingRow(_ setting: SessionSettingInfo) -> some View {
        SessionOptionRow(title: setting.optionTitle, value: setting.currentLabel) {
            show(.setting(setting.id), title: setting.optionTitle)
        }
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

private struct SessionOptionsCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(KitePalette.surface, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(KitePalette.line, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}

private struct SessionOptionRow: View {
    let title: String
    let value: String
    var valueColor: Color = KitePalette.muted
    var valueMaxWidth: CGFloat? = nil
    var helpText: String? = nil
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.kiteMotion) private var motion
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(KitePalette.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                Spacer(minLength: 10)
                Text(value)
                    .font(.system(size: 13))
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: valueMaxWidth, alignment: .trailing)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(KitePalette.muted.opacity(0.6))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .background(hovering && isEnabled ? KitePalette.filterHover : Color.clear)
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .animation(motion.micro, value: hovering)
        .onHover { hovering = isEnabled && $0 }
        .help(helpText ?? "")
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}

private struct SessionChoiceRow: View {
    let title: String
    var description: String? = nil
    let selected: Bool
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.kiteMotion) private var motion
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(KitePalette.text)
                        .lineLimit(nil)
                    if let description {
                        Text(description)
                            .font(.caption)
                            .foregroundStyle(KitePalette.muted)
                            .lineLimit(nil)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(KitePalette.link)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .background(hovering && isEnabled ? KitePalette.filterHover : Color.clear)
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .animation(motion.micro, value: hovering)
        .onHover { hovering = isEnabled && $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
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
