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
            Text(tr(draft.hostID.isEmpty ? "add_host" : "edit_host")).font(.title2.weight(.semibold))
            Form {
                TextField(tr("host_alias"), text: $draft.alias, prompt: Text(tr("host_alias_placeholder")))
                TextField(tr("ssh_host_address"), text: $draft.address)
                TextField(tr("ssh_port"), text: $draft.port)
                TextField(tr("ssh_username"), text: $draft.username)
                DisclosureGroup(tr("advanced")) {
                    TextField(tr("terminal_path"), text: $draft.terminalPath)
                    Text(tr("terminal_optional_hint")).font(.caption).foregroundStyle(.secondary)
                    TextField(tr("stream_address"), text: $draft.streamHost)
                    TextField(tr("sunshine_port"), text: $draft.sunshinePort)
                }.disclosureGroupStyle(FullWidthDisclosureStyle())
            }.textFieldStyle(.roundedBorder).disabled(saving)
            Text(tr("host_setup_hint")).font(.callout).foregroundStyle(.secondary)
            HostEditorActions(model: model, validation: validation, saving: saving, cancel: { dismiss() }, save: save)
        }.padding(24).frame(width: WorkspaceView.sheetWidth).interactiveDismissDisabled(saving)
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
        Group {
            if let key = snapshot?.deviceKey?.publicKeyOpenssh {
                Text(key).font(.caption.monospaced()).lineLimit(3).textSelection(.enabled)
                Button(tr("copy_public_key")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(key, forType: .string)
                }
            }
            if let validation { Text(validation).foregroundStyle(.orange).font(.callout) }
            HStack {
                Spacer()
                Button(tr("cancel"), action: cancel).keyboardShortcut(.cancelAction).disabled(saving)
                Button(tr("save"), action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(saving || snapshot?.initialized != true)
            }
        }
    }
}

struct TrustSheet: View {
    let model: ClientModel
    let pending: HostKeyConfirmation
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Label(tr("verify_host"), systemImage: "lock.shield").font(.title2.weight(.semibold))
            Text(pending.address).font(.headline)
            Text(tr("trust_instruction")).foregroundStyle(.secondary)
            Text(pending.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(tr("cancel")) { model.disconnect() }.keyboardShortcut(.cancelAction)
                Button(tr("trust_connect")) {
                    model.command(scoped: false) { try await $0.trustHost(hostId: pending.hostId, fingerprint: pending.fingerprint) }
                }.buttonStyle(.borderedProminent)
            }
        }.padding(24).frame(width: WorkspaceView.sheetWidth).interactiveDismissDisabled()
    }
}

func providerLabel(_ id: String) -> String {
    switch id.lowercased() {
    case "antigravity": "Antigravity"
    case "pi": "Pi"
    default: id
    }
}

struct SessionEditor: View {
    let model: ClientModel
    let onCreated: () -> Void
    @State private var provider = ""
    @State private var machine = ""
    @State private var loadedHostRecommendation = false
    private var available: [ProviderInfo] { model.snapshot?.hostConnections.first { $0.hostId == machine && $0.connection == .connected }?.providers ?? [] }
    private func selectProvider() { if !available.contains(where: { $0.id == provider }) { provider = available.first(where: { $0.id == "codex" })?.id ?? available.first?.id ?? "" } }
    @State private var title = ""
    @State private var cwd = ""
    @State private var saving = false
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(tr("new_session")).font(.title2.weight(.semibold))
            Form {
                Picker(tr("session_machine"), selection: $machine) {
                    if machine.isEmpty { Text(tr("choose_execution_host")).tag("") }
                    ForEach((model.snapshot?.hosts ?? []).filter { host in model.snapshot?.hostConnections.contains { $0.hostId == host.id && $0.connection == .connected } == true }, id: \.id) { host in
                        Text(model.displayName(for: host)).tag(host.id)
                    }
                }
                Picker(tr("harness"), selection: $provider) {
                    ForEach(available, id: \.id) { Text(providerLabel($0.id)).tag($0.id) }
                }
                TextField(tr("session_title"), text: $title)
                TextField(tr("working_directory"), text: $cwd)
            }.textFieldStyle(.roundedBorder).disabled(saving)
            if !machine.isEmpty {
                WorktreePickerSection(model: model, hostId: machine, selectedCwd: $cwd, collapsible: true)
                    .id(machine)
                    .disabled(saving)
            }
            if failed {
                Text(model.nativeError ?? tr("action_failed")).font(.caption).foregroundStyle(.orange).lineLimit(3)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer(); Button(tr("cancel")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(tr("create")) {
                    let host = machine, provider = provider, title = title, cwd = cwd
                    saving = true
                    failed = false
                    Task {
                        if await model.createSession(hostId: host, provider: provider, cwd: cwd, title: title) {
                            onCreated()
                            dismiss()
                        } else { failed = true }
                        saving = false
                    }
                }.buttonStyle(.borderedProminent).disabled(saving || model.busy || machine.isEmpty || provider.isEmpty || available.isEmpty)
            }
        }.padding(24).frame(width: WorkspaceView.sheetWidth)
            .interactiveDismissDisabled(saving)
            .onAppear {
                guard !loadedHostRecommendation else { return }
                loadedHostRecommendation = true
                machine = model.recommendSessionHost() ?? ""
                selectProvider()
            }
            .onChange(of: machine) { _, _ in cwd = ""; selectProvider() }
            .onChange(of: available.map(\.id)) { _, _ in selectProvider() }
    }
}

struct SettingsView: View {
    static let windowSize = NSSize(width: 420, height: 500)

    @Bindable var model: ClientModel
    var body: some View {
        Form {
            Section(tr("desktop_settings")) {
                Toggle(tr("clipboard_sync"), isOn: $model.clipboardEnabled)
                Text(tr("clipboard_hint")).font(.caption).foregroundStyle(.secondary)
                Toggle(tr("mute"), isOn: $model.muted)
            }
            Section(tr("notifications_settings")) {
                Toggle(tr("notifications_enabled"), isOn: $model.notificationsEnabled)
                Text(tr("notifications_hint")).font(.caption).foregroundStyle(.secondary)
            }
            Section(tr("device_identity")) {
                Text(tr("identity_hint")).foregroundStyle(.secondary)
                if let key = model.snapshot?.deviceKey {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tr("ssh_key_fingerprint")).font(.caption).foregroundStyle(.secondary)
                        Text(key.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    Button(tr("copy_public_key")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(key.publicKeyOpenssh, forType: .string)
                    }
                }
                if let deviceId = model.snapshot?.deviceId, !deviceId.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tr("device_id")).font(.caption).foregroundStyle(.secondary)
                        Text(deviceId).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
        }.formStyle(.grouped).padding(12).frame(width: Self.windowSize.width, height: Self.windowSize.height)
    }
}
