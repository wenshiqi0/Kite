import SwiftUI

func tr(_ key: String) -> String { NSLocalizedString(key, comment: "") }

func connectionLabel(_ connection: ConnectionStatus) -> String {
    switch connection {
    case .connected: tr("connected")
    case .connecting: tr("connecting")
    case .reconnecting: tr("reconnecting")
    case .awaitingTrust: tr("awaiting_trust")
    case .failed: tr("connection_failed")
    case .disconnected: tr("disconnected")
    }
}

func sessionStatusLabel(_ status: String, connection: ConnectionStatus) -> String {
    guard connection == .connected else { return connectionLabel(connection) }
    let key = switch status {
    case "working": "session_running"
    case "question": "session_question"
    case "blocked": "session_attention"
    case "starting": "session_starting"
    case "paused": "session_paused"
    case "done", "completed": "session_completed"
    case "idle": "session_idle"
    case "failed", "error": "session_failed"
    case "saved": "session_saved"
    case "stopped", "released": "session_stopped"
    default: "session_unknown"
    }
    return tr(key)
}

func sessionStatusColor(_ status: String, connection: ConnectionStatus) -> Color {
    guard connection == .connected else {
        return connection == .failed ? .red : connection == .disconnected ? .gray : .orange
    }
    switch status {
    case "working", "starting": return .cyan
    case "question", "blocked", "paused": return .orange
    case "done", "completed": return .green
    case "failed", "error": return .red
    default: return .gray
    }
}
