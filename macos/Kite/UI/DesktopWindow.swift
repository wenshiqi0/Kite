import SwiftUI

struct DesktopWindow: View {
    @Bindable var model: ClientModel
    var body: some View {
        DesktopPane(model: model)
            .frame(minWidth: 720, minHeight: 480)
            .tint(Color(red: 0.25, green: 0.78, blue: 0.77))
    }
}

struct DesktopPane: View {
    @Bindable var model: ClientModel
    @State private var zoom: CGFloat = 1
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Label(tr("remote_desktop"), systemImage: "display").font(.callout.weight(.medium))
                    if let host = model.selectedHost {
                        Text(model.displayName(for: host)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if model.snapshot?.desktop.status == .streaming {
                    Text("\(model.snapshot?.desktop.width ?? 0) × \(model.snapshot?.desktop.height ?? 0)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Button { NSApp.keyWindow?.toggleFullScreen(nil) } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").iconHitArea()
                }.buttonStyle(.plain).help(tr("expand_desktop")).accessibilityLabel(tr("expand_desktop"))
            }.padding(.horizontal, 14).padding(.vertical, 6)
            Divider()
            ZStack {
                Color.black.opacity(0.7)
                // Core advances Starting to Streaming only after a native frame.
                if let desktop = model.snapshot?.desktop,
                   [.starting, .streaming, .stopping].contains(desktop.status) {
                    DesktopSurface(receiver: model.media, source: CGSize(width: Int(desktop.width), height: Int(desktop.height)), zoom: zoom, takeover: model.desktopOperating)
                }
                if model.snapshot?.desktop.status != .streaming {
                    VStack(spacing: 16) {
                        Image(systemName: "display").font(.system(size: 46, weight: .ultraLight)).foregroundStyle(.secondary)
                        if !model.connected {
                            Text(connectionLabel(model.snapshot?.connection ?? .disconnected)).foregroundStyle(.secondary)
                            if let host = model.selectedHost {
                                Button(tr("connect")) { model.connect(host.id) }
                                    .disabled(model.busy || model.recovering || model.snapshot?.connection == .connecting)
                            }
                        } else if model.snapshot?.desktop.status == .pairing {
                            Text(tr("pairing_instruction")).multilineTextAlignment(.center)
                            Text(model.snapshot?.desktop.pin ?? "").font(.system(size: 36, weight: .medium, design: .monospaced)).textSelection(.enabled)
                            Button(tr("approve_pairing")) {
                                if let pin = model.snapshot?.desktop.pin, let host = model.snapshot?.selectedHost {
                                    model.command { try await $0.approvePairing(hostId: host, pin: pin) }
                                }
                            }
                        } else if model.snapshot?.desktop.status == .starting || model.snapshot?.desktop.status == .stopping {
                            ProgressView(tr("desktop_connecting"))
                            Button(tr("cancel")) { model.desktop() }.disabled(model.snapshot?.desktop.status == .stopping)
                        } else {
                            Text(tr(model.snapshot?.desktop.status == .failed ? "desktop_failed" : "desktop_description"))
                                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                            Button(tr("open_desktop")) { model.startDesktop() }.buttonStyle(.borderedProminent)
                        }
                    }.padding(28)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 4) {
                Picker(tr("input_mode"), selection: Binding(get: { model.desktopOperating }, set: { model.takeover($0) })) {
                    Text(tr("watch")).tag(false); Text(tr("operate")).tag(true)
                }.pickerStyle(.segmented).frame(width: 150).disabled(model.snapshot?.desktop.status != .streaming)
                Spacer()
                ClientDiagnosticsButton(model: model)
                Button { zoom = max(1, zoom - 0.25) } label: {
                    Image(systemName: "minus.magnifyingglass").iconHitArea()
                }.buttonStyle(.plain)
                Button { zoom = 1 } label: {
                    Text("\(Int(zoom * 100))%").font(.caption.monospacedDigit()).iconHitArea()
                }.buttonStyle(.plain)
                Button { zoom = min(3, zoom + 0.25) } label: {
                    Image(systemName: "plus.magnifyingglass").iconHitArea()
                }.buttonStyle(.plain)
                Button { model.muted.toggle() } label: {
                    Image(systemName: model.muted ? "speaker.slash" : "speaker.wave.2").iconHitArea()
                }.buttonStyle(.plain).help(tr("mute"))
                if model.snapshot?.desktop.status == .streaming {
                    Button { model.desktop() } label: { Image(systemName: "stop.circle").iconHitArea() }
                        .buttonStyle(.plain).help(tr("stop_desktop"))
                }
            }.padding(.horizontal, 14).padding(.vertical, 6)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .onChange(of: model.snapshot?.selectedHost) { _, _ in zoom = 1 }
    }
}
