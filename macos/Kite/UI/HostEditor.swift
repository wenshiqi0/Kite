import SwiftUI

struct HostDraft: Identifiable {
    let id = UUID()
    var hostID = ""
    var alias = ""
    var address = ""
    var port = "22"
    var username = NSUserName()
    var terminalPath = ""
    var streamHost = ""
    var sunshinePort = "47989"
    init() {}
    init(_ host: HostRecord, alias: String?) {
        self.alias = alias ?? ""
        hostID = host.id; address = host.host; port = String(host.port); username = host.username
        terminalPath = host.terminalPath ?? ""; streamHost = host.streamHost ?? ""; sunshinePort = String(host.sunshinePort)
    }
}

struct HostEditor: View {
    let model: ClientModel
    @State var draft: HostDraft
    @State private var validation: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(tr(draft.hostID.isEmpty ? "add_host" : "edit_host"))
                .font(.title2.weight(.semibold))
                .foregroundStyle(KitePalette.text)
            Form {
                LabeledContent(tr("host_alias")) {
                    TextField("", text: $draft.alias, prompt: Text(tr("host_alias_placeholder")))
                        .labelsHidden()
                        .accessibilityLabel(tr("host_alias"))
                }
                LabeledContent(tr("ssh_host_address")) {
                    TextField("", text: $draft.address)
                        .labelsHidden()
                        .accessibilityLabel(tr("ssh_host_address"))
                }
                LabeledContent(tr("ssh_port")) {
                    TextField("", text: $draft.port)
                        .labelsHidden()
                        .accessibilityLabel(tr("ssh_port"))
                }
                LabeledContent(tr("ssh_username")) {
                    TextField("", text: $draft.username)
                        .labelsHidden()
                        .accessibilityLabel(tr("ssh_username"))
                }
                DisclosureGroup(tr("advanced")) {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent(tr("terminal_path")) {
                            TextField("", text: $draft.terminalPath)
                                .labelsHidden()
                                .accessibilityLabel(tr("terminal_path"))
                        }
                        Text(tr("terminal_optional_hint")).font(.caption).foregroundStyle(KitePalette.muted)
                        LabeledContent(tr("stream_address")) {
                            TextField("", text: $draft.streamHost)
                                .labelsHidden()
                                .accessibilityLabel(tr("stream_address"))
                        }
                        LabeledContent(tr("sunshine_port")) {
                            TextField("", text: $draft.sunshinePort)
                                .labelsHidden()
                                .accessibilityLabel(tr("sunshine_port"))
                        }
                    }
                    .padding(.top, 6)
                }.disclosureGroupStyle(FullWidthDisclosureStyle())
            }
            .scrollContentBackground(.hidden)
            .textFieldStyle(KiteTextFieldStyle())
            .disabled(saving)
            Text(tr("host_setup_hint")).font(.callout).foregroundStyle(KitePalette.muted)
            HostEditorActions(model: model, validation: validation, saving: saving, cancel: { dismiss() }, save: save)
        }
        .padding(24)
        .frame(width: WorkspaceView.sheetWidth)
        .background(KitePalette.surface)
        .foregroundStyle(KitePalette.text)
        .tint(KitePalette.link)
        .environment(\.colorScheme, .dark)
        .interactiveDismissDisabled(saving)
    }
    private func save() {
        let address = draft.address.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !username.isEmpty, let port = UInt16(draft.port), port > 0,
              let sunshine = UInt16(draft.sunshinePort), sunshine > 0 else { validation = tr("invalid_host"); return }
        let record = HostRecord(id: draft.hostID, host: address, port: port, username: username,
            terminalPath: draft.terminalPath.isEmpty ? nil : draft.terminalPath, streamHost: draft.streamHost.isEmpty ? nil : draft.streamHost, sunshinePort: sunshine)
        let alias = draft.alias
        validation = nil
        saving = true
        Task {
            let saved = await model.save(record, alias: alias)
            saving = false
            if saved { dismiss() }
            else { validation = model.nativeError ?? tr("action_failed") }
        }
    }
}

private struct HostEditorActions: View {
    let model: ClientModel
    let validation: String?
    let saving: Bool
    let cancel: () -> Void
    let save: () -> Void

    var body: some View {
        let snapshot = model.snapshot
        let keyShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Group {
            if let key = snapshot?.deviceKey?.publicKeyOpenssh {
                VStack(alignment: .leading, spacing: 8) {
                    Text(key)
                        .font(.caption.monospaced())
                        .foregroundStyle(KitePalette.text)
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button(tr("copy_public_key")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(key, forType: .string)
                    }
                    .buttonStyle(KiteSecondaryButtonStyle(minHeight: 24, horizontalPadding: 10))
                }
                .padding(10)
                .background(KitePalette.toolSurface, in: keyShape)
                .overlay { keyShape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
            }
            if let validation { Text(validation).foregroundStyle(KitePalette.error).font(.callout) }
            HStack(spacing: 8) {
                Spacer()
                Button(tr("cancel"), action: cancel)
                    .buttonStyle(KiteSecondaryButtonStyle())
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button(tr("save"), action: save)
                    .buttonStyle(KitePrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || snapshot?.initialized != true)
            }
        }
    }
}

struct TrustSheet: View {
    let model: ClientModel
    let pending: HostKeyConfirmation
    var body: some View {
        let keyShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        VStack(alignment: .leading, spacing: 18) {
            Label(tr("verify_host"), systemImage: "lock.shield")
                .font(.title2.weight(.semibold))
                .foregroundStyle(KitePalette.text)
            Text(pending.address)
                .font(.headline)
                .foregroundStyle(KitePalette.text)
            Text(tr("trust_instruction"))
                .foregroundStyle(KitePalette.muted)
            Text(pending.fingerprint)
                .font(.caption.monospaced())
                .foregroundStyle(KitePalette.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(KitePalette.toolSurface, in: keyShape)
                .overlay { keyShape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
            HStack(spacing: 8) {
                Spacer()
                Button(tr("cancel")) { model.disconnect() }
                    .buttonStyle(KiteSecondaryButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(tr("trust_connect")) {
                    model.command(scoped: false) { try await $0.trustHost(hostId: pending.hostId, fingerprint: pending.fingerprint) }
                }
                .buttonStyle(KitePrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: WorkspaceView.sheetWidth)
        .background(KitePalette.surface)
        .foregroundStyle(KitePalette.text)
        .tint(KitePalette.link)
        .environment(\.colorScheme, .dark)
        .interactiveDismissDisabled()
    }
}

func providerLabel(_ id: String) -> String {
    HarnessIcon.name(for: id)
}

struct SessionEditor: View {
    let model: ClientModel
    let onBack: () -> Void
    let onWorktreeExpansion: (Bool) -> Void
    let onCreated: () -> Void
    @State private var provider = ""
    @State private var machine = ""
    @State private var loadedHostRecommendation = false
    private var connectedHosts: [HostConnectionInfo] { model.snapshot?.hostConnections.filter { $0.connection == .connected } ?? [] }
    private var selectedConnection: HostConnectionInfo? { connectedHosts.first { $0.hostId == machine } }
    private var available: [ProviderInfo] { selectedConnection?.providers ?? [] }
    private var canCreate: Bool {
        !saving && !model.busy && available.contains { $0.id == provider }
            && WorkspaceHostResources.canStart(selectedConnection?.resources)
    }
    private func selectProvider() { if !available.contains(where: { $0.id == provider }) { provider = available.first(where: { $0.id == "codex" })?.id ?? available.first?.id ?? "" } }
    @State private var cwd = ""
    @State private var saving = false
    @State private var failed = false
    @Environment(\.workspacePageActive) private var active
    var body: some View {
        WorkspaceDetailPage(title: tr("new_session"), backEnabled: !saving, onBack: onBack) {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        sessionFields.disabled(saving)
                        if let warning = WorkspaceHostResources.warning(selectedConnection?.resources) {
                            WorkspaceResourceWarning(warning: warning)
                        } else if selectedConnection != nil && selectedConnection?.resources == nil {
                            ProgressView(tr("resource_sampling")).controlSize(.small)
                        }
                        if !machine.isEmpty {
                            WorktreePickerSection(model: model, hostId: machine, selectedCwd: $cwd, collapsible: true,
                                                  onDisclosureChange: onWorktreeExpansion)
                                .id(machine)
                                .disabled(saving)
                        }
                    }
                    .padding(16)
                }
                .frame(minHeight: 0, maxHeight: .infinity)
                Divider().overlay(KitePalette.line)
                VStack(alignment: .leading, spacing: 8) {
                    if failed {
                        Text(model.nativeError ?? tr("action_failed")).font(.caption).foregroundStyle(KitePalette.error).lineLimit(3)
                    }
                    HStack(spacing: 8) {
                        if saving { ProgressView().controlSize(.small) }
                        Spacer()
                        Button(tr("cancel"), action: onBack)
                            .buttonStyle(KiteSecondaryButtonStyle())
                            .keyboardShortcut(active ? .cancelAction : nil)
                            .disabled(saving)
                        Button(tr("create"), action: create)
                            .buttonStyle(KitePrimaryButtonStyle())
                            .keyboardShortcut(active ? .defaultAction : nil)
                            .disabled(!canCreate)
                            .accessibilityIdentifier("workspace-create-session")
                    }
                }
                .padding(12)
                .layoutPriority(1)
            }
        }
        .accessibilityIdentifier("workspace-new-session-page")
        .onAppear {
            guard !loadedHostRecommendation else { return }
            loadedHostRecommendation = true
            let eligible = connectedHosts.filter { WorkspaceHostResources.canStart($0.resources) }
            machine = model.recommendSessionHost().flatMap { recommended in
                eligible.contains { $0.hostId == recommended } ? recommended : nil
            } ?? ""
            selectProvider()
        }
        .task(id: active) {
            guard active else { return }
            let original = machine
            let recommended = await model.refreshSessionHostRecommendation()
            if !Task.isCancelled, original.isEmpty, machine.isEmpty, let recommended,
               connectedHosts.contains(where: { $0.hostId == recommended && WorkspaceHostResources.canStart($0.resources) }) {
                machine = recommended
            }
        }
        .onChange(of: machine) { _, _ in
            cwd = ""
            selectProvider()
            onWorktreeExpansion(false)
        }
        .onChange(of: available.map(\.id)) { _, _ in selectProvider() }
    }

    private var sessionFields: some View {
        let cardShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Form {
            Picker(tr("session_machine"), selection: $machine) {
                if selectedConnection == nil { Text(tr("choose_execution_host")).tag(machine) }
                ForEach((model.snapshot?.hosts ?? []).filter { host in connectedHosts.contains { $0.hostId == host.id } }, id: \.id) { host in
                    Text(model.displayName(for: host)).tag(host.id)
                }
            }
            Picker(tr("harness"), selection: $provider) {
                ForEach(available, id: \.id) { Text(providerLabel($0.id)).tag($0.id) }
            }
            LabeledContent(tr("working_directory")) {
                TextField("", text: $cwd)
                    .labelsHidden()
                    .accessibilityLabel(tr("working_directory"))
            }
        }
        .scrollContentBackground(.hidden)
        .textFieldStyle(KiteTextFieldStyle())
        .tint(KitePalette.link)
        .padding(12)
        .background(KitePalette.surface, in: cardShape)
        .overlay { cardShape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
    }

    private func create() {
        guard canCreate else { return }
        let host = machine, provider = provider, cwd = cwd
        saving = true
        failed = false
        Task {
            let created = await model.createSession(hostId: host, provider: provider, cwd: cwd, title: "")
            saving = false
            if created { onCreated() }
            else { failed = true }
        }
    }
}

struct SettingsView: View {
    static let windowSize = NSSize(width: 420, height: 590)

    @Bindable var model: ClientModel
    @State private var editingStandalone = false

    var body: some View {
        Form {
            Section(tr("standalone_title")) {
                Button(tr("standalone_edit")) { editingStandalone = true }
                    .buttonStyle(KiteSecondaryButtonStyle())
                    .accessibilityIdentifier("standalone-settings")
                Text(tr("standalone_hint")).font(.caption).foregroundStyle(KitePalette.muted)
            }
            Section(tr("desktop_settings")) {
                Toggle(tr("clipboard_sync"), isOn: $model.clipboardEnabled)
                Text(tr("clipboard_hint")).font(.caption).foregroundStyle(KitePalette.muted)
                Toggle(tr("mute"), isOn: $model.muted)
            }
            Section(tr("notifications_settings")) {
                Toggle(tr("notifications_enabled"), isOn: $model.notificationsEnabled)
                Text(tr("notifications_hint")).font(.caption).foregroundStyle(KitePalette.muted)
            }
            Section(tr("device_identity")) {
                Text(tr("identity_hint")).foregroundStyle(KitePalette.muted)
                if let key = model.snapshot?.deviceKey {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tr("ssh_key_fingerprint")).font(.caption).foregroundStyle(KitePalette.muted)
                        Text(key.fingerprint)
                            .font(.caption.monospaced())
                            .foregroundStyle(KitePalette.text)
                            .textSelection(.enabled)
                    }
                    Button(tr("copy_public_key")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(key.publicKeyOpenssh, forType: .string)
                    }
                    .buttonStyle(KiteSecondaryButtonStyle())
                }
                if let deviceId = model.snapshot?.deviceId, !deviceId.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tr("device_id")).font(.caption).foregroundStyle(KitePalette.muted)
                        Text(deviceId)
                            .font(.caption.monospaced())
                            .foregroundStyle(KitePalette.text)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .tint(KitePalette.link)
        .foregroundStyle(KitePalette.text)
        .padding(12)
        .frame(width: Self.windowSize.width, height: Self.windowSize.height)
        .background(KitePalette.background)
        .sheet(isPresented: $editingStandalone) { StandaloneSettingsSheet(model: model) }
        .environment(\.colorScheme, .dark)
    }
}
