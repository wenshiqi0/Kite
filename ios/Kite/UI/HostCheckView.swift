import SwiftUI

/// M1 screen. Layout follows the width size class, not the device: an iPad in
/// Split View or Slide Over is compact and gets the iPhone layout.
struct HostCheckView: View {
    @State private var model = HostCheckModel()
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        NavigationStack {
            Group {
                if horizontalSizeClass == .regular {
                    regularLayout
                } else {
                    compactLayout
                }
            }
            .navigationTitle("app_name")
        }
        .task { await model.initialize() }
    }

    /// iPhone, and iPad in a narrow window: one column.
    private var compactLayout: some View {
        Form {
            machines
            HostFormSection(model: model)
            ResultSection(model: model)
        }
    }

    /// iPad with room to spare: setup on the left, results on the right.
    private var regularLayout: some View {
        HStack(spacing: 0) {
            Form {
                machines
                HostFormSection(model: model)
            }
            .frame(maxWidth: 480)
            Divider()
            Group {
                if model.state == .idle {
                    ContentUnavailableView(
                        "result_placeholder_title",
                        systemImage: "network",
                        description: Text("result_placeholder_body")
                    )
                } else {
                    Form { ResultSection(model: model) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var machines: some View {
        Section("主机") {
            ForEach(model.hosts, id: \.id) { host in
                Button { model.choose(host) } label: {
                    HStack {
                        Image(systemName: model.connection(host.id) == .connected ? "network" : "desktopcomputer")
                        Text(host.host)
                        Spacer()
                        if model.form.id == host.id { Image(systemName: "checkmark") }
                    }
                }
            }
            Button("添加主机", action: model.newHost)
        }
    }
}

private struct HostFormSection: View {
    @Bindable var model: HostCheckModel

    var body: some View {
        Section("host_title") {
            TextField("host_address", text: $model.form.host)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("host_port", text: $model.form.port)
                .keyboardType(.numberPad)
            TextField("host_username", text: $model.form.username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("host_herdr_path", text: $model.form.herdrPath)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button(action: model.check) {
                Text(model.isConnected ? "disconnect" : (model.isRunning ? "check_running" : "check_herdr"))
            }
            .disabled(model.isRunning)
            // ⌘↩ with a hardware keyboard, on iPad or iPhone.
            .keyboardShortcut(.return, modifiers: .command)
        }
    }
}

private struct ResultSection: View {
    let model: HostCheckModel

    var body: some View {
        switch model.state {
        case .idle:
            EmptyView()
        case .running:
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("check_running")
                }
            }
        case let .passed(check):
            Section("check_passed") {
                DetailRow(label: "check_capability", value: check.capability)
                DetailRow(label: "check_path", value: check.herdrPath)
                if let version = check.version {
                    DetailRow(label: "check_version", value: version)
                }
            }
        case let .failed(message):
            Section {
                Text(message)
                    .foregroundStyle(.red)
                if let details = model.failureDetails {
                    DisclosureGroup("details") { Text(details).font(.caption.monospaced()).textSelection(.enabled) }
                }
            }
        }
    }
}

private struct DetailRow: View {
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.monospaced())
                .textSelection(.enabled)
        }
    }
}
