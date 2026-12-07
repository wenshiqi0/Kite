import SwiftUI

struct ClientDiagnosticsButton: View {
    let model: ClientModel
    @State private var inspecting: ClientDiagnostic?

    var body: some View {
        let diagnostic = model.diagnostic
        Button { inspecting = diagnostic } label: {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tr("error_diagnostics"))
        .accessibilityLabel(tr("error_diagnostics"))
        .accessibilityIdentifier("client-diagnostics")
        .accessibilityHidden(diagnostic == nil)
        .disabled(diagnostic == nil)
        .opacity(diagnostic == nil ? 0 : 1)
        .popover(item: $inspecting, arrowEdge: .bottom) { displayed in
            VStack(alignment: .leading, spacing: 12) {
                Text(title(for: displayed)).font(.headline)
                if let summary = hostKeyChangedSummary(for: displayed) {
                    Text(summary).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ViewThatFits(in: .vertical) {
                    detail(displayed).fixedSize(horizontal: false, vertical: true)
                    ScrollView { detail(displayed) }
                }.frame(maxHeight: 180)
                HStack {
                    if let host = hostKeyChangedHost(for: displayed) {
                        Button(tr("forget_host_key"), role: .destructive) {
                            inspecting = nil
                            model.forgetHost(host)
                        }.accessibilityIdentifier("forget-host-key-diagnostic")
                    }
                    Spacer(minLength: 0)
                    Button(tr("dismiss_error")) {
                        inspecting = nil
                        model.dismissDiagnostic(displayed)
                    }.accessibilityIdentifier("clear-client-diagnostic")
                }
            }.padding(16).frame(width: 320)
        }
    }

    private func title(for diagnostic: ClientDiagnostic) -> String {
        if case .core(_, let failure) = diagnostic, failure.kind == .hostKeyChanged {
            return tr("host_key_changed")
        }
        return tr("action_failed")
    }

    private func hostKeyChangedSummary(for diagnostic: ClientDiagnostic) -> String? {
        guard case .core(_, let failure) = diagnostic, failure.kind == .hostKeyChanged else { return nil }
        return String(format: tr("error_host_key_changed"), failure.trustedFingerprint, failure.presentedFingerprint)
    }

    private func hostKeyChangedHost(for diagnostic: ClientDiagnostic) -> String? {
        guard case .core(let host, let failure) = diagnostic, failure.kind == .hostKeyChanged else { return nil }
        return host
    }

    private func detail(_ diagnostic: ClientDiagnostic) -> some View {
        Text(verbatim: diagnostic.details)
            .font(.callout.monospaced())
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("client-diagnostic-details")
    }
}
