import SwiftUI

struct ClientDiagnosticsButton: View {
    let model: ClientModel
    let inspect: (ClientDiagnostic) -> Void

    var body: some View {
        let diagnostic = model.diagnostic
        Button {
            if let diagnostic { inspect(diagnostic) }
        } label: {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(iconColor(for: diagnostic))
        }
        .buttonStyle(KiteIconButtonStyle())
        .help(tr("error_diagnostics"))
        .accessibilityLabel(tr("error_diagnostics"))
        .accessibilityIdentifier("client-diagnostics")
        .accessibilityHidden(diagnostic == nil)
        .disabled(diagnostic == nil)
        .opacity(diagnostic == nil ? 0 : 1)
    }

    private func iconColor(for diagnostic: ClientDiagnostic?) -> Color {
        guard let diagnostic else { return KitePalette.warning }
        if case .core(_, let failure) = diagnostic {
            switch failure.kind {
            case .connection, .authentication, .hostKeyChanged, .invalidKey, .agentStart:
                return KitePalette.error
            default:
                return KitePalette.warning
            }
        }
        return KitePalette.warning
    }
}

struct ClientDiagnosticsPage: View {
    let model: ClientModel
    let diagnostic: ClientDiagnostic
    let onBack: () -> Void
    let onForgetHost: (String) -> Void
    @State private var detailsHeight: CGFloat = 0

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        WorkspaceDetailPage(title: title, fitsContent: true, onBack: onBack) {
            VStack(alignment: .leading, spacing: 10) {
                if let summary {
                    Text(summary)
                        .font(.callout)
                        .foregroundStyle(KitePalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Group {
                    if detailsHeight > 200 {
                        ScrollView(.vertical) {
                            detailsText
                        }
                        .frame(height: 200)
                    } else {
                        detailsText
                    }
                }
                .background(KitePalette.surface, in: cardShape)
                .overlay { cardShape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
                .clipShape(cardShape)
            }
            .padding(16)
        } footer: {
            HStack(spacing: 8) {
                if let host = changedHost {
                    Button(tr("forget_host_key")) {
                        onForgetHost(host)
                    }
                    .buttonStyle(KiteDestructiveButtonStyle())
                    .accessibilityIdentifier("forget-host-key-diagnostic")
                }
                Spacer(minLength: 0)
                Button(tr("dismiss_error")) {
                    model.dismissDiagnostic(diagnostic)
                    onBack()
                }
                .buttonStyle(KiteSecondaryButtonStyle())
                .accessibilityIdentifier("clear-client-diagnostic")
            }
        }
        .accessibilityIdentifier("client-diagnostics-page")
        .onChange(of: diagnostic) { _, _ in detailsHeight = 0 }
    }

    private var detailsText: some View {
        Text(verbatim: diagnostic.details)
            .font(.callout.monospaced())
            .foregroundStyle(KitePalette.text)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background {
                GeometryReader { proxy in
                    Color.clear.onChange(of: proxy.size.height, initial: true) { _, height in
                        if height > 0 && abs(detailsHeight - height) > 0.5 {
                            detailsHeight = height
                        }
                    }
                }
            }
            .accessibilityIdentifier("client-diagnostic-details")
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
    @Environment(\.workspacePageActive) private var active

    var body: some View {
        WorkspaceDetailPage(title: tr("forget_host_key"), subtitle: host.name,
                            fitsContent: true, onBack: onBack) {
            Text(tr("forget_host_key_confirmation"))
                .font(.callout)
                .foregroundStyle(KitePalette.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        } footer: {
            HStack(spacing: 8) {
                Spacer()
                Button(tr("cancel"), action: onBack)
                    .buttonStyle(KiteSecondaryButtonStyle())
                    .keyboardShortcut(active ? .cancelAction : nil)
                Button(tr("forget_host_key"), role: .destructive, action: onConfirm)
                    .buttonStyle(KiteDestructiveButtonStyle(prominent: true))
                    .accessibilityIdentifier("confirm-forget-host-key")
            }
        }
    }
}
