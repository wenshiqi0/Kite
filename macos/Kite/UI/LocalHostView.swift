import SwiftUI

struct LocalHostView: View {
    @Bindable var host: LocalHostModel
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: "desktopcomputer.and.arrow.down")
                        .font(.system(size: 32))
                        .foregroundStyle(KitePalette.warning)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("local_host")).font(.title2.bold()).foregroundStyle(KitePalette.text)
                        Text(tr("host_introduction")).foregroundStyle(KitePalette.muted)
                    }
                    Spacer()
                    Button { Task { await host.refresh() } } label: {
                        Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .medium))
                    }
                    .buttonStyle(KiteIconButtonStyle())
                    .help(tr("refresh"))
                    .accessibilityLabel(tr("refresh"))
                    .disabled(host.busy || host.refreshing)
                }
                if let error = host.error {
                    let errorShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(tr("action_failed"))
                                .fontWeight(.semibold)
                                .foregroundStyle(KitePalette.error)
                            Spacer()
                            Button { host.clearError() } label: {
                                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                            }
                            .buttonStyle(KiteIconButtonStyle())
                            .help(tr("dismiss_error"))
                            .accessibilityLabel(tr("dismiss_error"))
                        }
                        Text(error)
                            .font(.caption.monospaced())
                            .foregroundStyle(KitePalette.text)
                            .textSelection(.enabled)
                    }
                    .padding(12)
                    .background(KitePalette.errorCapsule, in: errorShape)
                    .overlay { errorShape.strokeBorder(KitePalette.error, lineWidth: 1).allowsHitTesting(false) }
                }
                if let report = host.report {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 12) {
                            state(tr("host_chat_service"), online: report.chatAvailable, detail: report.node.map { "PID \($0.pid) · \($0.version)" } ?? tr("host_not_running"))
                            ForEach(report.node?.services ?? []) { service in
                                state(service.name, online: service.active, detail: service.error ?? (service.ownership == "external" ? tr("host_external_service") : tr("host_background_service")))
                            }
                            Divider().overlay(KitePalette.line)
                            HStack(spacing: 8) {
                                if report.node != nil {
                                    Button(tr("host_disable")) { host.run("disable") }
                                        .buttonStyle(KiteSecondaryButtonStyle())
                                    Button(tr("host_update")) { host.run("update") }
                                        .buttonStyle(KiteSecondaryButtonStyle())
                                } else if report.configured {
                                    Button(tr("host_enable")) { host.run("enable") }
                                        .buttonStyle(KitePrimaryButtonStyle())
                                    Button(tr("host_reinstall")) { host.run("update") }
                                        .buttonStyle(KiteSecondaryButtonStyle())
                                } else {
                                    Button(tr("host_install")) { host.run("install") }
                                        .buttonStyle(KitePrimaryButtonStyle())
                                        .disabled(report.dependencies.terminal == nil || report.dependencies.bun == nil)
                                }
                                if host.busy { ProgressView().controlSize(.small) }
                            }.disabled(host.busy || host.refreshing)
                            Text(tr("host_lifetime")).font(.caption).foregroundStyle(KitePalette.muted)
                        }
                    } label: { Label(tr("host_chat_service"), systemImage: "bubble.left.and.bubble.right") }
                    .groupBoxStyle(LocalHostGroupBoxStyle())

                    GroupBox {
                        VStack(alignment: .leading, spacing: 12) {
                            state(tr("host_ssh"), online: report.sshAvailable, detail: report.sshAvailable ? tr("host_ssh_online") : tr("host_ssh_setup"))
                            LabeledContent(tr("host_address")) { Text(report.hostname).textSelection(.enabled).font(.body.monospaced()) }
                            LabeledContent(tr("username")) { Text(report.username).textSelection(.enabled) }
                            LabeledContent(tr("ssh_port")) { Text("\(report.sshPort)") }
                            Text(tr("host_device_auth")).font(.caption).foregroundStyle(KitePalette.muted)
                            Button(tr("host_open_sharing")) { open("x-apple.systempreferences:com.apple.Sharing-Settings.extension") }
                                .buttonStyle(KiteSecondaryButtonStyle())
                        }
                    } label: { Label(tr("host_remote_access"), systemImage: "network") }
                    .groupBoxStyle(LocalHostGroupBoxStyle())

                    GroupBox {
                        VStack(alignment: .leading, spacing: 12) {
                            state("Sunshine", online: report.desktopAvailable, detail: report.desktopAvailable ? tr("host_stream_online") : (report.dependencies.sunshine == nil ? tr("host_sunshine_missing") : tr("host_stream_offline")))
                            HStack(spacing: 8) {
                                if report.dependencies.sunshine != nil {
                                    Button(tr("host_start_sunshine")) { host.run("sunshine") }
                                        .buttonStyle(KiteSecondaryButtonStyle())
                                        .disabled(host.busy)
                                    Button(tr("host_sunshine_settings")) { open("https://localhost:47990") }
                                        .buttonStyle(KiteSecondaryButtonStyle())
                                } else {
                                    Link(tr("host_install_sunshine"), destination: URL(string: "https://docs.lizardbyte.dev/projects/sunshine/latest/md_docs_2getting__started.html#macos")!)
                                        .foregroundStyle(KitePalette.link)
                                }
                                Button(tr("host_privacy_settings")) { open("x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension") }
                                    .buttonStyle(KiteSecondaryButtonStyle())
                            }
                            Text(tr("host_sunshine_permissions")).font(.caption).foregroundStyle(KitePalette.muted)
                        }
                    } label: { Label(tr("remote_desktop"), systemImage: "display") }
                    .groupBoxStyle(LocalHostGroupBoxStyle())

                    DisclosureGroup(tr("host_components")) {
                        VStack(alignment: .leading, spacing: 8) {
                            component("Herdr Core", report.dependencies.terminal)
                            component("Bun", report.dependencies.bun)
                            if let path = report.hostApplication {
                                Text(tr("host_file_access")).font(.caption).foregroundStyle(KitePalette.muted)
                                Button(tr("host_show_component")) { NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "") }
                                    .buttonStyle(KiteSecondaryButtonStyle())
                            }
                            if report.dependencies.terminal == nil {
                                Link(tr("host_install_terminal"), destination: URL(string: "https://herdr.dev/core/")!)
                                    .foregroundStyle(KitePalette.link)
                            }
                            Text(tr("host_platform_limits")).font(.caption).foregroundStyle(KitePalette.muted)
                        }.padding(.top, 10)
                    }.disclosureGroupStyle(FullWidthDisclosureStyle())
                } else if host.refreshing { ProgressView(tr("loading")) }
                if let date = host.updatedAt {
                    Text("\(tr("host_updated")) \(date.formatted(date: .omitted, time: .standard))")
                        .font(.caption2)
                        .foregroundStyle(KitePalette.mutedPreview)
                }
            }.padding(24)
        }
        .frame(minWidth: 620, minHeight: 600)
        .background(KitePalette.background)
        .foregroundStyle(KitePalette.text)
        .tint(KitePalette.link)
        .environment(\.colorScheme, .dark)
        .task { await host.poll() }
    }
    private func state(_ name: String, online: Bool, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: online ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(online ? KitePalette.success : KitePalette.muted)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).fontWeight(.medium).foregroundStyle(KitePalette.text)
                Text(detail).font(.caption).foregroundStyle(KitePalette.muted)
            }
            Spacer()
        }
    }
    private func component(_ name: String, _ path: String?) -> some View {
        LabeledContent(name) {
            Text(path ?? tr("host_missing"))
                .font(.caption.monospaced())
                .foregroundStyle(path == nil ? KitePalette.muted : KitePalette.text)
                .textSelection(.enabled)
        }
    }
    private func open(_ value: String) { if let url = URL(string: value) { NSWorkspace.shared.open(url) } }
}

private struct LocalHostGroupBoxStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            configuration.label
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(KitePalette.text)
            configuration.content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(KitePalette.surface, in: shape)
        .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
    }
}
