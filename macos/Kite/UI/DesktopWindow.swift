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
            .tint(KitePalette.link)
            .environment(\.colorScheme, .dark)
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

    private var activeStatusTone: KiteStatusTone {
        let state = model.snapshot
        let connection = state?.connection ?? .disconnected
        guard connection == .connected else {
            return connection == .failed ? .error : connection == .disconnected ? .idle : .warning
        }
        let sessionStatus = model.selectedSession?.status
        if state?.approval != nil || state?.question != nil || sessionStatus == "blocked" || sessionStatus == "question" {
            return .warning
        }
        if sessionStatus == "working" || [.sending, .thinking, .tool, .responding].contains(state?.responsePhase ?? .idle) {
            return .running
        }
        if sessionStatus == "done" || sessionStatus == "completed" {
            return .success
        }
        if sessionStatus == "failed" || sessionStatus == "error" {
            return .error
        }
        return .idle
    }

    private var canHandoffToAgent: Bool {
        model.connected && model.selectedHost != nil && model.selectedSession != nil && !model.handoffInProgress
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Label(tr("remote_desktop"), systemImage: "display")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(KitePalette.text)
                    if let host = model.selectedHost {
                        Text(model.displayName(for: host))
                            .font(.caption)
                            .foregroundStyle(KitePalette.muted)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if isStreaming {
                    Text("\(model.snapshot?.desktop.width ?? 0) × \(model.snapshot?.desktop.height ?? 0)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(KitePalette.muted)
                }
                Button { NSApp.keyWindow?.toggleFullScreen(nil) } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(KiteIconButtonStyle())
                .help(tr("expand_desktop"))
                .accessibilityLabel(tr("expand_desktop"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(KitePalette.background)
            Divider().overlay(KitePalette.line)
            agentContextBar
            Divider().overlay(KitePalette.line)
            ZStack {
                Color.black
                // Keep the surface mounted through SSH recovery so Core can resume rendering.
                if let desktop = model.snapshot?.desktop,
                   model.recovering || [.starting, .streaming, .stopping].contains(desktop.status) {
                    DesktopSurface(receiver: model.media, source: CGSize(width: Int(desktop.width), height: Int(desktop.height)), zoom: zoom, takeover: model.desktopOperating)
                }
                if !isStreaming {
                    VStack(spacing: 16) {
                        Image(systemName: "display")
                            .font(.system(size: 46, weight: .ultraLight))
                            .foregroundStyle(KitePalette.muted)
                            .accessibilityHidden(true)
                        if model.recovering {
                            ProgressView(tr("desktop_reconnecting_watch_only")).multilineTextAlignment(.center)
                        } else if model.snapshot?.connection == .connecting {
                            ProgressView(connectionLabel(.connecting))
                        } else if !model.connected {
                            Text(connectionLabel(model.snapshot?.connection ?? .disconnected))
                                .foregroundStyle(KitePalette.muted)
                            if let host = model.selectedHost {
                                Button(tr("connect")) { model.connect(host.id) }
                                    .buttonStyle(KitePrimaryButtonStyle())
                                    .disabled(model.busy)
                            }
                        } else if model.snapshot?.desktop.status == .pairing {
                            Text(tr("pairing_instruction"))
                                .foregroundStyle(KitePalette.muted)
                                .multilineTextAlignment(.center)
                            Text(model.snapshot?.desktop.pin ?? "")
                                .font(.system(size: 36, weight: .medium, design: .monospaced))
                                .foregroundStyle(KitePalette.text)
                                .textSelection(.enabled)
                            Button(tr("approve_pairing")) {
                                if let pin = model.snapshot?.desktop.pin, let host = model.snapshot?.selectedHost {
                                    model.command { try await $0.approvePairing(hostId: host, pin: pin) }
                                }
                            }
                            .buttonStyle(KitePrimaryButtonStyle())
                        } else if model.snapshot?.desktop.status == .starting {
                            ProgressView(tr("desktop_connecting"))
                            Button(tr("cancel")) { model.desktop() }
                                .buttonStyle(KiteSecondaryButtonStyle())
                        } else if model.snapshot?.desktop.status == .stopping {
                            ProgressView(desktopExtra("desktop_stopping"))
                        } else {
                            let failed = model.snapshot?.desktop.status == .failed
                            Text(tr(failed ? "desktop_failed" : "desktop_description"))
                                .foregroundStyle(failed ? KitePalette.error : KitePalette.muted)
                                .multilineTextAlignment(.center)
                            Button(tr(failed ? "retry" : "open_desktop")) { model.startDesktop() }
                                .buttonStyle(KitePrimaryButtonStyle())
                        }
                    }.padding(28)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider().overlay(KitePalette.line)
            HStack(spacing: 4) {
                Picker(tr("input_mode"), selection: Binding(get: { model.desktopOperating }, set: { model.takeover($0) })) {
                    Text(tr("watch")).tag(false); Text(tr("operate")).tag(true)
                }
                .pickerStyle(.segmented)
                .tint(KitePalette.link)
                .frame(width: 150)
                .disabled(!isStreaming)
                Spacer()
                ClientDiagnosticsButton(model: model, inspect: showDiagnostic)
                Button { zoom = max(1, zoom - 0.25) } label: {
                    Image(systemName: "minus.magnifyingglass").font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(KiteIconButtonStyle())
                .disabled(zoom <= 1)
                .help(desktopExtra("desktop_zoom_out"))
                .accessibilityLabel(desktopExtra("desktop_zoom_out"))
                Button { zoom = 1 } label: {
                    Text("\(Int(zoom * 100))%").font(.caption.monospacedDigit())
                }
                .buttonStyle(KiteSecondaryButtonStyle(minHeight: 24, horizontalPadding: 8, cornerRadius: 7))
                .disabled(zoom == 1)
                .help(desktopExtra("desktop_reset_zoom"))
                .accessibilityLabel(desktopExtra("desktop_reset_zoom"))
                .accessibilityValue("\(Int(zoom * 100))%")
                Button { zoom = min(3, zoom + 0.25) } label: {
                    Image(systemName: "plus.magnifyingglass").font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(KiteIconButtonStyle())
                .disabled(zoom >= 3)
                .help(desktopExtra("desktop_zoom_in"))
                .accessibilityLabel(desktopExtra("desktop_zoom_in"))
                let soundAction = model.muted ? desktopExtra("desktop_unmute") : tr("mute")
                Button { model.muted.toggle() } label: {
                    Image(systemName: model.muted ? "speaker.slash" : "speaker.wave.2")
                        .font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(KiteIconButtonStyle(active: model.muted))
                .help(soundAction)
                .accessibilityLabel(soundAction)
                if isStreaming {
                    Button { model.desktop() } label: {
                        Image(systemName: "stop.circle").font(.system(size: 13, weight: .medium))
                    }
                    .buttonStyle(KiteIconButtonStyle())
                    .help(tr("stop_desktop"))
                    .accessibilityLabel(tr("stop_desktop"))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(KitePalette.surface)
        }
        .background(KitePalette.background)
        .foregroundStyle(KitePalette.text)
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
        let tone = activeStatusTone
        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle().fill(tone.foreground).frame(width: 7, height: 7)
                Text(activeStatusLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tone.foreground)
                    .accessibilityIdentifier("desktop-agent-status")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tone.capsule, in: Capsule())

            Text(activeSessionTitle)
                .font(.callout.weight(.medium))
                .foregroundStyle(KitePalette.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityIdentifier("desktop-agent-session-title")

            if model.pendingActionCount > 0 {
                Text(String(format: tr("inbox_pending_banner"), model.pendingActionCount))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(KitePalette.warning)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if model.handoffInProgress {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.small)
                    Text(tr("desktop_handoff_in_progress"))
                        .font(.caption)
                        .foregroundStyle(KitePalette.muted)
                }
            }

            Button(tr("desktop_return_to_chat")) {
                model.takeover(false)
                model.requestShowActiveConversation()
                returnToChat()
            }
            .buttonStyle(KiteSecondaryButtonStyle(minHeight: 26, horizontalPadding: 10))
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
            .buttonStyle(KitePrimaryButtonStyle(minHeight: 26, horizontalPadding: 12))
            .disabled(!canHandoffToAgent)
            .accessibilityIdentifier("desktop-handoff-to-agent")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(KitePalette.surface)
    }
}
