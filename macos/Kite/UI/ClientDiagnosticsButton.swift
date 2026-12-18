import SwiftUI

struct ClientDiagnosticsButton: View {
    let model: ClientModel
    let inspect: (ClientDiagnostic) -> Void

    var body: some View {
        let diagnostic = model.diagnostic
        Button {
            if let diagnostic { inspect(diagnostic) }
        } label: {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
                .iconHitArea()
        }
        .buttonStyle(.plain)
        .help(tr("error_diagnostics"))
        .accessibilityLabel(tr("error_diagnostics"))
        .accessibilityIdentifier("client-diagnostics")
        .accessibilityHidden(diagnostic == nil)
        .disabled(diagnostic == nil)
        .opacity(diagnostic == nil ? 0 : 1)
    }
}

struct ClientDiagnosticsPage: View {
    let model: ClientModel
    let diagnostic: ClientDiagnostic
    let onBack: () -> Void
    let onForgetHost: (String) -> Void

    var body: some View {
        WorkspaceDetailPage(title: title, onBack: onBack) {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let summary {
                            Text(summary).font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(verbatim: diagnostic.details)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(SessionIslandStyle.card, in: RoundedRectangle(cornerRadius: 8))
                            .accessibilityIdentifier("client-diagnostic-details")
                    }
                    .padding(16)
                }
                Divider().overlay(SessionIslandStyle.border)
                HStack {
                    if let host = changedHost {
                        Button(tr("forget_host_key")) {
                            onForgetHost(host)
                        }.accessibilityIdentifier("forget-host-key-diagnostic")
                    }
                    Spacer(minLength: 0)
                    Button(tr("dismiss_error")) {
                        model.dismissDiagnostic(diagnostic)
                        onBack()
                    }.accessibilityIdentifier("clear-client-diagnostic")
                }
                .padding(12)
            }
        }
        .accessibilityIdentifier("client-diagnostics-page")
    }

    private var title: String {
        if case .core(_, let failure) = diagnostic, failure.kind == .hostKeyChanged {
            return tr("host_key_changed")
        }
        return tr("action_failed")
    }

    private var summary: String? {
        guard case .core(_, let failure) = diagnostic, failure.kind == .hostKeyChanged else { return nil }
        return String(format: tr("error_host_key_changed"), failure.trustedFingerprint, failure.presentedFingerprint)
    }

    private var changedHost: String? {
        guard case .core(let host, let failure) = diagnostic, failure.kind == .hostKeyChanged else { return nil }
        return host
    }

}

struct WorkspaceForgetHostPage: View {
    let host: WorkspaceHostTarget
    let onBack: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        WorkspaceDetailPage(title: tr("forget_host_key"), subtitle: host.name, onBack: onBack) {
            VStack(alignment: .leading, spacing: 12) {
                ScrollView {
                    Text(tr("forget_host_key_confirmation"))
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button(tr("cancel"), action: onBack)
                    Button(tr("forget_host_key"), role: .destructive, action: onConfirm)
                        .accessibilityIdentifier("confirm-forget-host-key")
                }
            }
            .padding(16)
        }
    }
}
