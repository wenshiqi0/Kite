import SwiftUI

private func desktopExtra(_ key: String) -> String {
    NSLocalizedString(key, tableName: "DesktopExtras", comment: "")
}

struct DesktopWindow: View {
    @Bindable var model: ClientModel
    var returnToChat: () -> Void = {}
    var body: some View {
        DesktopPane(model: model, returnToChat: returnToChat)
            .frame(minWidth: 720, minHeight: 480)
            .tint(Color(red: 0.25, green: 0.78, blue: 0.77))
    }
}

struct DesktopPane: View {
    @Bindable var model: ClientModel
    var returnToChat: () -> Void = {}
    @State private var zoom: CGFloat = 1
    @State private var diagnostic: ClientDiagnostic?
    @State private var forgetTarget: WorkspaceHostTarget?
    private var isStreaming: Bool { model.connected && model.snapshot?.desktop.status == .streaming }

    private var activeSessionTitle: String {
        guard let session = model.selectedSession else { return tr("desktop_handoff_active_session_none") }
        return session.title.isEmpty ? tr("untitled_session") : session.title
    }

    private var activeStatusLabel: String {
        let state = model.snapshot
        return desktopAgentStatusLabel(
            sessionStatus: model.selectedSession?.status,
            connection: state?.connection ?? .disconnected,
            hasApproval: state?.approval != nil,
            hasQuestion: state?.question != nil,
            responsePhase: state?.responsePhase ?? .idle
        )
    }

    private var activeStatusColor: Color {
        let state = model.snapshot
        return desktopAgentStatusColor(
            sessionStatus: model.selectedSession?.status,
            connection: state?.connection ?? .disconnected,
            hasApproval: state?.approval != nil,
            hasQuestion: state?.question != nil,
            responsePhase: state?.responsePhase ?? .idle
        )
    }

    private var canHandoffToAgent: Bool {
        model.connected && model.selectedHost != nil && model.selectedSession != nil && !model.handoffInProgress
    }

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
                if isStreaming {
                    Text("\(model.snapshot?.desktop.width ?? 0) × \(model.snapshot?.desktop.height ?? 0)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Button { NSApp.keyWindow?.toggleFullScreen(nil) } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").iconHitArea()
                }.buttonStyle(.plain).help(tr("expand_desktop")).accessibilityLabel(tr("expand_desktop"))
            }.padding(.horizontal, 14).padding(.vertical, 6)
            Divider()
            agentContextBar
            Divider()
            ZStack {
                Color.black.opacity(0.7)
                // Keep the surface mounted through SSH recovery so Core can resume rendering.
                if let desktop = model.snapshot?.desktop,
                   model.recovering || [.starting, .streaming, .stopping].contains(desktop.status) {
                    DesktopSurface(receiver: model.media, source: CGSize(width: Int(desktop.width), height: Int(desktop.height)), zoom: zoom, takeover: model.desktopOperating)
                }
                if !isStreaming {
                    VStack(spacing: 16) {
                        Image(systemName: "display")
                            .font(.system(size: 46, weight: .ultraLight)).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        if model.recovering {
                            ProgressView(tr("desktop_reconnecting_watch_only")).multilineTextAlignment(.center)
                        } else if model.snapshot?.connection == .connecting {
                            ProgressView(connectionLabel(.connecting))
                        } else if !model.connected {
                            Text(connectionLabel(model.snapshot?.connection ?? .disconnected)).foregroundStyle(.secondary)
                            if let host = model.selectedHost {
                                Button(tr("connect")) { model.connect(host.id) }
                                    .disabled(model.busy)
                            }
                        } else if model.snapshot?.desktop.status == .pairing {
                            Text(tr("pairing_instruction")).multilineTextAlignment(.center)
                            Text(model.snapshot?.desktop.pin ?? "").font(.system(size: 36, weight: .medium, design: .monospaced)).textSelection(.enabled)
                            Button(tr("approve_pairing")) {
                                if let pin = model.snapshot?.desktop.pin, let host = model.snapshot?.selectedHost {
                                    model.command { try await $0.approvePairing(hostId: host, pin: pin) }
                                }
                            }
                        } else if model.snapshot?.desktop.status == .starting {
                            ProgressView(tr("desktop_connecting"))
                            Button(tr("cancel")) { model.desktop() }
                        } else if model.snapshot?.desktop.status == .stopping {
                            ProgressView(desktopExtra("desktop_stopping"))
                        } else {
                            let failed = model.snapshot?.desktop.status == .failed
                            Text(tr(failed ? "desktop_failed" : "desktop_description"))
                                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                            Button(tr(failed ? "retry" : "open_desktop")) { model.startDesktop() }
                                .buttonStyle(.borderedProminent)
                        }
                    }.padding(28)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 4) {
                Picker(tr("input_mode"), selection: Binding(get: { model.desktopOperating }, set: { model.takeover($0) })) {
                    Text(tr("watch")).tag(false); Text(tr("operate")).tag(true)
                }.pickerStyle(.segmented).frame(width: 150).disabled(!isStreaming)
                Spacer()
                ClientDiagnosticsButton(model: model, inspect: showDiagnostic)
                Button { zoom = max(1, zoom - 0.25) } label: {
                    Image(systemName: "minus.magnifyingglass").iconHitArea()
                }.buttonStyle(.plain).disabled(zoom <= 1)
                    .help(desktopExtra("desktop_zoom_out")).accessibilityLabel(desktopExtra("desktop_zoom_out"))
                Button { zoom = 1 } label: {
                    Text("\(Int(zoom * 100))%").font(.caption.monospacedDigit()).iconHitArea()
                }.buttonStyle(.plain).disabled(zoom == 1)
                    .help(desktopExtra("desktop_reset_zoom")).accessibilityLabel(desktopExtra("desktop_reset_zoom"))
                    .accessibilityValue("\(Int(zoom * 100))%")
                Button { zoom = min(3, zoom + 0.25) } label: {
                    Image(systemName: "plus.magnifyingglass").iconHitArea()
                }.buttonStyle(.plain).disabled(zoom >= 3)
                    .help(desktopExtra("desktop_zoom_in")).accessibilityLabel(desktopExtra("desktop_zoom_in"))
                let soundAction = model.muted ? desktopExtra("desktop_unmute") : tr("mute")
                Button { model.muted.toggle() } label: {
                    Image(systemName: model.muted ? "speaker.slash" : "speaker.wave.2").iconHitArea()
                }.buttonStyle(.plain).help(soundAction).accessibilityLabel(soundAction)
                if isStreaming {
                    Button { model.desktop() } label: { Image(systemName: "stop.circle").iconHitArea() }
                        .buttonStyle(.plain).help(tr("stop_desktop"))
                        .accessibilityLabel(tr("stop_desktop"))
                }
            }.padding(.horizontal, 14).padding(.vertical, 6)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .disabled(diagnostic != nil)
        .allowsHitTesting(diagnostic == nil)
        .accessibilityHidden(diagnostic != nil)
        .overlay {
            if let diagnostic {
                if let forgetTarget {
                    WorkspaceForgetHostPage(host: forgetTarget, onBack: { self.forgetTarget = nil }) {
                        model.forgetHost(forgetTarget.id)
                        model.dismissDiagnostic(diagnostic)
                        closeDiagnostics()
                    }
                } else {
                    ClientDiagnosticsPage(model: model, diagnostic: diagnostic, onBack: closeDiagnostics) { id in
                        guard let host = model.snapshot?.hosts.first(where: { $0.id == id }) else { return }
                        forgetTarget = WorkspaceHostTarget(id: id, name: model.displayName(for: host))
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            guard (note.object as? NSWindow)?.identifier?.rawValue == "KiteDesktop" else { return }
            closeDiagnostics()
        }
        .onDisappear { model.setDesktopDiagnosticsVisible(false) }
        .onChange(of: model.snapshot?.selectedHost) { _, _ in zoom = 1 }
    }

    private func showDiagnostic(_ diagnostic: ClientDiagnostic) {
        model.setDesktopDiagnosticsVisible(true)
        self.diagnostic = diagnostic
    }

    private func closeDiagnostics() {
        diagnostic = nil
        forgetTarget = nil
        model.setDesktopDiagnosticsVisible(false)
    }

    private var agentContextBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle().fill(activeStatusColor).frame(width: 7, height: 7)
                Text(activeStatusLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(activeStatusColor)
                    .accessibilityIdentifier("desktop-agent-status")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(activeStatusColor.opacity(0.14), in: Capsule())

            Text(activeSessionTitle)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityIdentifier("desktop-agent-session-title")

            if model.pendingActionCount > 0 {
                Text(String(format: tr("inbox_pending_banner"), model.pendingActionCount))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if model.handoffInProgress {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.small)
                    Text(tr("desktop_handoff_in_progress"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Button(tr("desktop_return_to_chat")) {
                model.takeover(false)
                model.requestShowActiveConversation()
                returnToChat()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityIdentifier("desktop-return-to-chat")

            Button {
                Task {
                    if await model.handoffDesktopToChat() {
                        returnToChat()
                    }
                }
            } label: {
                Label(tr("desktop_handoff_to_agent"), systemImage: "arrow.uturn.left.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!canHandoffToAgent)
            .accessibilityIdentifier("desktop-handoff-to-agent")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.04))
    }
}
