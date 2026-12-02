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
                Text(tr("action_failed")).font(.headline)
                ViewThatFits(in: .vertical) {
                    detail(displayed).fixedSize(horizontal: false, vertical: true)
                    ScrollView { detail(displayed) }
                }.frame(maxHeight: 180)
                Button(tr("dismiss_error")) {
                    inspecting = nil
                    model.dismissDiagnostic(displayed)
                }.accessibilityIdentifier("clear-client-diagnostic")
            }.padding(16).frame(width: 320)
        }
    }

    private func detail(_ diagnostic: ClientDiagnostic) -> some View {
        Text(verbatim: diagnostic.details)
            .font(.callout.monospaced())
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("client-diagnostic-details")
    }
}
