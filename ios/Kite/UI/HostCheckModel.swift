import Foundation
import Observation

struct TerminalConnectionViewData: Equatable {
    let terminalPath: String
    let capability: String
    let version: String?
    let hostKeyFingerprint: String
}
enum CheckState: Equatable {
    case idle
    case running
    case passed(TerminalConnectionViewData)
    case confirmHostKey(HostKeyConfirmation)
    case failed(message: String, hostKeyChanged: Bool)
}

@MainActor
@Observable
final class HostCheckModel {
    private let engine = CoreController.shared
    var form = HostForm()
    private var localFailure: String?
    var deviceKey: DeviceKeyInfo? { engine.snapshot?.deviceKey }
    var deviceKeyError: String? { deviceKey == nil ? engine.nativeError ?? engine.snapshot?.failure?.details : nil }
    var hosts: [HostRecord] { engine.snapshot?.hosts ?? [] }
    func connection(_ host: String) -> ConnectionStatus { engine.snapshot?.hostConnections.first { $0.hostId == host }?.connection ?? .disconnected }
    var isRunning: Bool { connection(form.id) == .connecting || connection(form.id) == .reconnecting }
    var isConnected: Bool { connection(form.id) == .connected }
    var pendingHostKey: HostKeyConfirmation? { engine.snapshot?.pendingHostKey }
    var failureDetails: String? { engine.snapshot?.failure?.details ?? engine.nativeError }
    var state: CheckState {
        if let localFailure { return .failed(message: localFailure, hostKeyChanged: false) }
        guard let snapshot = engine.snapshot else { return .idle }
        if let pending = snapshot.pendingHostKey { return .confirmHostKey(pending) }
        if snapshot.connection == .connecting { return .running }
        if let failure = snapshot.failure {
            let message: String
            switch failure.kind {
            case .authentication: message = localized("error_auth_rejected", [failure.username])
            case .hostKeyChanged: message = localized("error_host_key_changed", [failure.trustedFingerprint, failure.presentedFingerprint])
            case .terminalMissing: message = localized("error_terminal_not_found")
            default: message = localized("error_action")
            }
            return .failed(message: message, hostKeyChanged: failure.kind == .hostKeyChanged)
        }
        if snapshot.connection == .connected {
            return .passed(TerminalConnectionViewData(terminalPath: snapshot.terminalPath ?? "", capability: snapshot.capability ?? "",
                version: snapshot.terminalVersion, hostKeyFingerprint: snapshot.hostKeyFingerprint ?? ""))
        }
        return .idle
    }
    func initialize() async {
        do {
            try await engine.initialize()
            if let snapshot = engine.snapshot,
               let h = snapshot.hosts.first(where: { $0.id == snapshot.selectedHost }) ?? snapshot.hosts.first {
                form = HostForm(id: h.id, host: h.host, port: String(h.port), username: h.username, terminalPath: h.terminalPath ?? "")
            }
        } catch { engine.nativeError = String(describing: error) }
    }
    func check() {
        if isConnected { let host = form.id; engine.command { try await $0.disconnectHost(hostId: host) }; return }
        guard !isRunning else { return }
        let f = form
        guard !f.host.trimmingCharacters(in: .whitespaces).isEmpty else { localFailure = localized("error_host_required"); return }
        guard !f.username.trimmingCharacters(in: .whitespaces).isEmpty else { localFailure = localized("error_username_required"); return }
        guard let port = UInt16(f.port.trimmingCharacters(in: .whitespaces)), port > 0 else { localFailure = localized("error_port_invalid"); return }
        localFailure = nil
        engine.command { [weak self] core in
            let id = try await core.saveHost(host: HostRecord(id: f.id, host: f.host, port: port, username: f.username,
                terminalPath: f.terminalPath.isEmpty ? nil : f.terminalPath, streamHost: nil, sunshinePort: 47989))
            self?.form.id = id
            try await core.connect(hostId: id)
        }
    }
    func choose(_ host: HostRecord) {
        form = HostForm(id: host.id, host: host.host, port: String(host.port), username: host.username, terminalPath: host.terminalPath ?? "")
        engine.command { try await $0.selectHost(hostId: host.id) }
    }
    func newHost() { form = HostForm() }
    func trustHostKey(_ c: HostKeyConfirmation) { engine.command { try await $0.trustHost(hostId: c.hostId, fingerprint: c.fingerprint) } }
    func dismissHostKey() { engine.command { try await $0.disconnect() } }
    func forgetHostKey() { guard let id = engine.snapshot?.selectedHost else { return }; engine.command { try await $0.forgetHost(hostId: id) } }
    private func localized(_ key: String, _ args: [CVarArg] = []) -> String { String(format: NSLocalizedString(key, comment: ""), arguments: args) }
}
