import SwiftUI

extension StandaloneDefaultsInfo {
    static let empty = Self(provider: nil, model: nil, effort: nil, policy: nil)

    mutating func selectProvider(_ id: String?) {
        guard provider != id else { return }
        provider = id
        model = nil
        effort = nil
    }

    mutating func selectModel(_ id: String) {
        let value = id.isEmpty ? nil : id
        if model != value { effort = nil }
        model = value
    }
}

struct StandaloneSettingsSheet: View {
    let model: ClientModel
    @Environment(\.dismiss) private var dismiss
    @State private var settings: StandaloneSettingsInfo?
    @State private var draft = StandaloneDefaultsInfo.empty
    @State private var saving = false
    @State private var failure: String?
    @State private var retry = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(tr("standalone_title")).font(.title2.weight(.semibold)).padding([.horizontal, .top], 20)
            Form {
                Text(tr("standalone_scope")).font(.callout).foregroundStyle(KitePalette.muted)
                if let settings {
                    choices(settings)
                } else if failure == nil {
                    ProgressView().controlSize(.small)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .disabled(saving)
            if let failure {
                HStack {
                    Text(failure).font(.caption).foregroundStyle(KitePalette.error)
                    if settings == nil { Button(tr("retry")) { retry += 1 } }
                }
                .padding(.horizontal, 20)
            }
            HStack {
                Button(tr("standalone_reset")) { draft = .empty }
                    .disabled(saving || settings == nil)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button(tr("cancel")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(tr("save"), action: save)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(KitePrimaryButtonStyle())
                    .disabled(saving || settings == nil)
            }.padding(20)
        }
        .frame(width: 470, height: 462)
        .background(KitePalette.background)
        .foregroundStyle(KitePalette.text)
        .tint(KitePalette.link)
        .interactiveDismissDisabled(saving)
        .task(id: retry) {
            failure = nil
            do {
                let value = try await model.standaloneSettings()
                settings = value
                draft = value.defaults
            } catch {
                failure = tr("standalone_load_failed")
            }
        }
    }

    @ViewBuilder private func choices(_ info: StandaloneSettingsInfo) -> some View {
        let provider = info.providers.first { $0.provider == (draft.provider ?? info.defaultProvider) }
        Section {
            Picker(tr("standalone_provider"), selection: Binding(
                get: { draft.provider }, set: { draft.selectProvider($0) }
            )) {
                Text(String(format: tr("standalone_default"), providerLabel(info.defaultProvider))).tag(String?.none)
                ForEach(info.providers, id: \.provider) { item in
                    Text(providerLabel(item.provider)).tag(Optional(item.provider))
                }
            }
            if let provider, draft.provider != nil {
                modelFields(provider)
                Text(tr("standalone_model_hint")).font(.caption).foregroundStyle(KitePalette.muted)
            } else if let provider, let modelID = provider.model {
                LabeledContent(tr("model"), value: [modelID, provider.effort.map(effortLabel)].compactMap { $0 }.joined(separator: " · "))
            }
        }
        Section {
            Picker(tr("permission_settings"), selection: $draft.policy) {
                Text(tr("standalone_inherit")).tag(String?.none)
                Text(tr("standalone_manual")).tag(Optional("human_in_the_loop"))
                Text(tr("standalone_auto")).tag(Optional("auto"))
                Text(tr("standalone_strict")).tag(Optional("strict"))
            }
            if let policy = draft.policy {
                let hint = policy == "auto" ? "standalone_auto_hint" :
                    policy == "strict" ? "standalone_strict_hint" : "standalone_manual_hint"
                Text(tr(hint)).font(.caption).foregroundStyle(KitePalette.muted)
            }
        }
    }

    @ViewBuilder private func modelFields(_ provider: StandaloneProviderInfo) -> some View {
        let current = draft.model ?? provider.model
        let selected = provider.models.first { $0.model == current }
        let effort = current == provider.model ? provider.effort : selected?.defaultEffort
        LabeledContent(tr("model")) {
            TextField(tr("model"), text: Binding(get: { draft.model ?? "" }, set: { draft.selectModel($0) }),
                      prompt: Text(provider.model ?? tr("standalone_model_id"))).labelsHidden()
            if !provider.models.isEmpty {
                Menu {
                    Button(tr("effort_default")) { draft.selectModel("") }
                    ForEach(provider.models, id: \.model) { choice in
                        Button(choice.name.isEmpty ? choice.model : choice.name) { draft.selectModel(choice.model) }
                    }
                } label: { Image(systemName: "chevron.down") }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel(tr("standalone_options"))
            }
        }
        LabeledContent(tr("reasoning_effort")) {
            TextField(tr("reasoning_effort"), text: Binding(get: { draft.effort ?? "" }, set: { draft.effort = $0.isEmpty ? nil : $0 }),
                      prompt: Text(effortLabel(effort ?? ""))).labelsHidden()
            Menu {
                Button(tr("effort_default")) { draft.effort = nil }
                ForEach(selected?.efforts ?? ["low", "medium", "high", "xhigh", "max"], id: \.self) { choice in
                    Button(effortLabel(choice)) { draft.effort = choice }
                }
            } label: { Image(systemName: "chevron.down") }
            .menuStyle(.borderlessButton).fixedSize().accessibilityLabel(tr("standalone_options"))
        }
    }

    private func save() {
        guard !saving, settings != nil else { return }
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                _ = try await model.standaloneSettings(update: draft)
                dismiss()
            } catch {
                failure = tr("standalone_save_failed")
            }
        }
    }
}
