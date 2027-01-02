import SwiftUI

extension StandaloneDefaultsInfo {
    static let empty = Self(provider: nil, model: nil, effort: nil, policy: nil)

    mutating func selectProvider(_ id: String?) {
        guard provider != id else { return }
        provider = id
        model = nil
        effort = nil
    }

    mutating func selectModel(_ id: String, using defaultProvider: String, defaultModel: String? = nil) {
        let value = id.isEmpty ? nil : id
        if value != nil && provider == nil { provider = defaultProvider }
        if (model ?? defaultModel) != (value ?? defaultModel) { effort = nil }
        model = value
    }

    mutating func selectEffort(_ id: String?, using defaultProvider: String) {
        if id != nil && provider == nil { provider = defaultProvider }
        effort = id
    }
}

private enum ModelChoice: Hashable {
    case automatic, model(String), enterID
}

extension StandaloneProviderInfo {
    func label(for id: String?) -> String {
        guard let id else { return tr("standalone_service_default") }
        guard let name = models.first(where: { $0.model == id })?.name, !name.isEmpty else { return id }
        return name
    }

    func defaultReasoning(for selection: String?) -> String? {
        (selection ?? model) == model ? effort : nil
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
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(tr("standalone_title")).font(.title2.weight(.semibold))
                    Spacer()
                    Label(tr("standalone_local"), systemImage: "desktopcomputer").font(.caption)
                        .foregroundStyle(KitePalette.muted)
                }
                Text(tr("standalone_scope")).font(.callout).foregroundStyle(KitePalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }.padding(20)
            ScrollView {
                if let settings {
                    StandaloneSettingsFields(info: settings, draft: $draft)
                        .padding(.horizontal, 20)
                        .disabled(saving)
                } else if failure == nil {
                    ProgressView().controlSize(.small)
                }
            }
            if let failure {
                HStack {
                    Text(failure).font(.caption).foregroundStyle(KitePalette.error)
                    if settings == nil { Button(tr("retry")) { retry += 1 } }
                }
                .padding(.horizontal, 20)
            }
            HStack {
                Button(tr("standalone_reset")) { draft = .empty }
                    .disabled(saving || settings == nil || draft == .empty)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button(tr("cancel")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(tr("save"), action: save)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(KitePrimaryButtonStyle())
                    .disabled(saving || settings == nil)
            }.padding(20)
        }
        .frame(width: 500, height: 476)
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

struct StandaloneSettingsFields: View {
    let info: StandaloneSettingsInfo
    @Binding var draft: StandaloneDefaultsInfo
    @State private var editingID = false
    @State private var modelID = ""

    private var provider: StandaloneProviderInfo? {
        info.providers.first { $0.provider == (draft.provider ?? info.defaultProvider) }
    }

    private var policyLabels: (name: String, hint: String) {
        switch draft.policy {
        case "auto":
            ("standalone_auto", provider?.provider == "codex" || provider?.provider == "dsh"
             ? "standalone_auto_parent_hint" : "standalone_auto_hint")
        case "strict": ("standalone_strict", "standalone_strict_hint")
        case "human_in_the_loop": ("standalone_manual", "standalone_manual_hint")
        default: ("standalone_inherit", "standalone_inherit_hint")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 11) {
                row("standalone_provider") {
                    Picker(tr("standalone_provider"), selection: Binding(
                        get: { draft.provider }, set: { draft.selectProvider($0) }
                    )) {
                        Text(String(format: tr("standalone_default"), providerLabel(info.defaultProvider))).tag(String?.none)
                        ForEach(info.providers, id: \.provider) { item in
                            Text(providerLabel(item.provider)).tag(Optional(item.provider))
                        }
                    }.accessibilityIdentifier("standalone-provider")
                }
                if let provider { modelFields(provider) }
            }
            .padding(14).background(KitePalette.surface, in: RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 8) {
                row("standalone_policy") {
                    Picker(tr("standalone_policy"), selection: $draft.policy) {
                        Text(tr("standalone_inherit")).tag(String?.none)
                        Text(tr("standalone_manual")).tag(Optional("human_in_the_loop"))
                        Text(tr("standalone_strict")).tag(Optional("strict"))
                        Text(tr("standalone_auto")).tag(Optional("auto"))
                    }.accessibilityIdentifier("standalone-policy")
                }
                Text(tr(policyLabels.hint)).font(.callout)
                    .foregroundStyle(draft.policy == "auto" ? KitePalette.warning : KitePalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14).background(KitePalette.surface, in: RoundedRectangle(cornerRadius: 10))

            if let provider {
                let effort = draft.effort ?? provider.defaultReasoning(for: draft.model)
                let row = provider.models.first { $0.model == (draft.model ?? provider.model) }
                let hasLevels = row?.efforts.isEmpty == false || (draft.model != nil && row == nil)
                let strength = effort.map(effortLabel) ?? (hasLevels ? tr("standalone_host_effort") : nil)
                HStack(spacing: 10) {
                    Image(systemName: "plus.rectangle.on.rectangle")
                        .font(.title3).foregroundStyle(KitePalette.link).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tr("standalone_preview")).font(.caption).foregroundStyle(KitePalette.muted)
                        Text([providerLabel(provider.provider), provider.label(for: draft.model ?? provider.model),
                              strength, tr(policyLabels.name)].compactMap { $0 }.joined(separator: " · "))
                            .font(.callout.weight(.medium)).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }.accessibilityElement(children: .combine).padding(.horizontal, 4)
            }
        }
        .alert(tr("standalone_enter_id"), isPresented: $editingID) {
            TextField(tr("standalone_model_id"), text: $modelID)
            Button(tr("cancel"), role: .cancel) {}
            Button(tr("standalone_use_id")) {
                draft.selectModel(trimmedID, using: info.defaultProvider, defaultModel: provider?.model)
            }.disabled(trimmedID.isEmpty || trimmedID.unicodeScalars.count > 256 || trimmedID.rangeOfCharacter(from: .controlCharacters) != nil)
        } message: { Text(tr("standalone_id_hint")) }
    }

    private var trimmedID: String { modelID.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func row<Content: View>(_ key: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(tr(key))
            Spacer()
            content().labelsHidden().pickerStyle(.menu).frame(width: 282, alignment: .trailing)
                .accessibilityLabel(tr(key))
        }
    }

    @ViewBuilder private func modelFields(_ item: StandaloneProviderInfo) -> some View {
        let current = draft.model ?? item.model
        let selected = item.models.first { $0.model == current }
        let efforts = selected?.efforts ?? []
        let fallback = item.defaultReasoning(for: draft.model)
        row("model") {
            Picker(tr("model"), selection: Binding<ModelChoice>(
                get: { draft.model.map(ModelChoice.model) ?? .automatic },
                set: { value in
                    switch value {
                    case .automatic: draft.selectModel("", using: info.defaultProvider, defaultModel: item.model)
                    case .model(let id): draft.selectModel(id, using: info.defaultProvider, defaultModel: item.model)
                    case .enterID:
                        modelID = draft.model ?? ""
                        editingID = true
                    }
                }
            )) {
                Text(item.model == nil ? tr("standalone_service_default") :
                     String(format: tr("standalone_model_default"), item.label(for: item.model)))
                    .tag(ModelChoice.automatic)
                if let id = draft.model, selected == nil {
                    Text(String(format: tr("standalone_custom"), id)).tag(ModelChoice.model(id))
                }
                ForEach(item.models, id: \.model) { option in
                    Text(option.name.isEmpty ? option.model : option.name).tag(ModelChoice.model(option.model))
                }
                Divider()
                Text(tr("standalone_enter_id")).tag(ModelChoice.enterID)
            }.id(editingID).accessibilityIdentifier("standalone-model")
        }
        let custom = draft.model != nil && selected == nil
        if custom {
            row("standalone_effort_id") {
                TextField(tr("standalone_host_default"), text: Binding(
                    get: { draft.effort ?? "" },
                    set: { value in
                        let id = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard id.unicodeScalars.count <= 64, id.rangeOfCharacter(from: .controlCharacters) == nil else { return }
                        draft.selectEffort(id.isEmpty ? nil : id, using: info.defaultProvider)
                    }
                )).accessibilityIdentifier("standalone-custom-effort")
            }
        } else if !efforts.isEmpty || draft.effort != nil {
            row("reasoning_effort") {
                Picker(tr("reasoning_effort"), selection: Binding(
                    get: { draft.effort }, set: { draft.selectEffort($0, using: info.defaultProvider) }
                )) {
                    Text(fallback.map { String(format: tr("standalone_model_default"), effortLabel($0)) }
                        ?? tr("standalone_host_default")).tag(String?.none)
                    if let old = draft.effort, !efforts.contains(old) {
                        Text(String(format: tr("standalone_unlisted"), effortLabel(old))).tag(Optional(old))
                    }
                    ForEach(efforts, id: \.self) { value in
                        Text(effortLabel(value)).tag(Optional(value))
                    }
                }.accessibilityIdentifier("standalone-effort")
            }
        }
        let unlisted = !custom && draft.effort.map { !efforts.contains($0) } == true
        let hint = custom ? "standalone_custom_hint" : unlisted ? "standalone_unlisted_hint"
            : item.models.isEmpty ? "standalone_empty" : "standalone_model_hint"
        Text(tr(hint)).font(.caption).foregroundStyle(unlisted ? KitePalette.warning : KitePalette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}
