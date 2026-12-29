import Darwin
import Foundation

enum SessionIslandFilter: String, CaseIterable {
    case all
    case running
    case pending
}

/// Formats the optional executing-machine cue shown on session list row line 2 (`docs/spec/client-interaction.md` §2.1 & §2.2).
/// Rules:
/// - Prefer explicit user alias if present (and not a raw IP/SSH target).
/// - Otherwise use the hostname with domain suffix stripped (`wenshiqideMac-mini.local` -> `wenshiqideMac-mini`).
/// - Never show IP addresses (IPv4 or IPv6), ports, usernames, or SSH target syntax; if only an IP exists, return `nil`.
enum SessionHostLabelFormatter {
    static func format(alias: String?, host: String) -> String? {
        if let alias {
            let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedAlias.isEmpty, !isDisallowedRawTarget(trimmedAlias) {
                return trimmedAlias
            }
        }
        return formatHostname(host)
    }

    static func formatHostname(_ rawHost: String) -> String? {
        var value = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        // Strip any URL scheme (e.g. `ssh://user@host:22/path`).
        if let schemeRange = value.range(of: "://") {
            value = String(value[schemeRange.upperBound...])
        }
        if let slashIndex = value.firstIndex(of: "/") {
            value = String(value[..<slashIndex])
        }
        // Strip any `user@` prefix so usernames never appear on session rows.
        if let atIndex = value.lastIndex(of: "@") {
            value = String(value[value.index(after: atIndex)...])
        }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        // Handle bracketed IPv6 (`[::1]` or `[2001:db8::1]:22`).
        if value.hasPrefix("[") {
            if let closeBracket = value.firstIndex(of: "]") {
                let inside = String(value[value.index(after: value.startIndex)..<closeBracket])
                return isIPAddress(inside) ? nil : nil
            }
            return nil
        }

        // Strip `:port` suffix when there is a single colon (IPv6 has >= 2 colons).
        let colonCount = value.filter { $0 == ":" }.count
        if colonCount == 1, let colon = value.lastIndex(of: ":") {
            value = String(value[..<colon])
        } else if colonCount >= 2 {
            // Unbracketed IPv6 (with or without `%zone`).
            return isIPAddress(value) ? nil : nil
        }

        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !isIPAddress(value) else { return nil }

        // Strip domain suffix (e.g. `wenshiqideMac-mini.local` -> `wenshiqideMac-mini`).
        if let dot = value.firstIndex(of: ".") {
            let short = String(value[..<dot]).trimmingCharacters(in: .whitespacesAndNewlines)
            return short.isEmpty ? nil : short
        }
        return value
    }

    static func isIPAddress(_ candidate: String) -> Bool {
        var trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        // Strip IPv6 zone identifier (e.g. `fe80::1%en0`).
        if let pct = trimmed.firstIndex(of: "%") {
            trimmed = String(trimmed[..<pct])
        }
        var addr4 = in_addr()
        if trimmed.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 {
            return true
        }
        var addr6 = in6_addr()
        if trimmed.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 {
            return true
        }
        return false
    }

    /// Rejects aliases containing raw IPv4, IPv6, `host:port`, `user@host`, or URL/SSH targets,
    /// scanning by ASCII address-character boundaries (after folding full-width ASCII forms like
    /// `０-９`, `．`, `：`, `［`, `］`, `＠`) so embedded addresses wrapped in Unicode/CJK
    /// punctuation (`（）【】「」：、，。` etc.) or glued to CJK text are always caught while valid
    /// multi-word and CJK aliases (`Studio Box`, `Mac Studio 2`, `研发主机（深圳）`, `主机：开发机`)
    /// are preserved (§2.2).
    private static func isDisallowedRawTarget(_ value: String) -> Bool {
        let normalized = foldFullWidthASCII(value)
        if normalized.contains("://") || normalized.contains("@") {
            return true
        }
        if isDisallowedToken(normalized) {
            return true
        }
        // Extract contiguous ASCII address-character runs (splitting on whitespace, ASCII delimiters,
        // and all Unicode/CJK punctuation and letters).
        var runs: [String] = []
        var current = ""
        for scalar in normalized.unicodeScalars {
            if isAddressTokenScalar(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                runs.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            runs.append(current)
        }
        for run in runs {
            if isDisallowedToken(run) {
                return true
            }
            // Also detect IPv4/IPv6 embedded with `-` or `_` separators (e.g., `Box-10.0.0.1`, `node_192.168.1.2`).
            if run.contains("-") || run.contains("_") {
                for sub in run.split(whereSeparator: { $0 == "-" || $0 == "_" }) {
                    let trimmedSub = trimEdgePunctuation(String(sub))
                    if !trimmedSub.isEmpty && isIPAddress(trimmedSub) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func foldFullWidthASCII(_ value: String) -> String {
        var result = String.UnicodeScalarView()
        result.reserveCapacity(value.unicodeScalars.count)
        for scalar in value.unicodeScalars {
            if scalar.value >= 0xFF01 && scalar.value <= 0xFF5E,
               let ascii = UnicodeScalar(scalar.value - 0xFEE0) {
                result.append(ascii)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    private static func isAddressTokenScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (v >= 0x30 && v <= 0x39) // 0-9
            || (v >= 0x41 && v <= 0x5A) // A-Z
            || (v >= 0x61 && v <= 0x7A) // a-z
            || v == 0x2E // '.'
            || v == 0x3A // ':'
            || v == 0x2D // '-'
            || v == 0x5F // '_'
            || v == 0x5B // '['
            || v == 0x5D // ']'
            || v == 0x25 // '%'
    }

    private static func trimEdgePunctuation(_ value: String) -> String {
        var s = value.trimmingCharacters(in: CharacterSet(charactersIn: "(),;\"'."))
        // Trim a single leading/trailing ASCII `:` (e.g. `主机:10.0.0.1` -> `10.0.0.1`, `Work:` -> `Work`),
        // while preserving `::` needed for compressed IPv6 addresses (`::1`, `fe80::`).
        if s.hasPrefix(":"), !s.hasPrefix("::") {
            s = String(s.dropFirst())
        }
        if s.hasSuffix(":"), !s.hasSuffix("::") {
            s = String(s.dropLast())
        }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private static func isDisallowedToken(_ rawToken: String) -> Bool {
        let token = trimEdgePunctuation(rawToken)
        guard !token.isEmpty else { return false }
        if token.contains("://") || token.contains("@") || token.contains("＠") {
            return true
        }
        if isIPAddress(token) {
            return true
        }
        // Bracketed IPv6 anywhere in the token (`[fe80::1]`, `[2001:db8::1]:22`).
        if let open = token.firstIndex(of: "["),
           let close = token[open...].firstIndex(of: "]"),
           close > open {
            let inside = String(token[token.index(after: open)..<close])
            if isIPAddress(inside) { return true }
        }
        let colonCount = token.filter { $0 == ":" }.count
        if colonCount == 1, let colon = token.lastIndex(of: ":") {
            let hostPart = String(token[..<colon])
            let portPart = String(token[token.index(after: colon)...])
            if !hostPart.isEmpty && !portPart.isEmpty && portPart.allSatisfy(\.isASCII) && portPart.allSatisfy(\.isNumber) {
                return true
            }
            if isIPAddress(hostPart) || isIPAddress(portPart) {
                return true
            }
        } else if colonCount >= 2, let firstColon = token.firstIndex(of: ":") {
            // Catch `label:fe80::1` where an ASCII label precedes an unbracketed IPv6 address.
            let afterFirst = String(token[token.index(after: firstColon)...])
            if isIPAddress(afterFirst) {
                return true
            }
        }
        return false
    }
}

struct SessionIslandSession: Identifiable {
    enum Activity: Equatable {
        case running, pending, other
    }

    let host: HostRecord
    let session: SessionInfo
    let connection: ConnectionStatus
    let activity: Activity
    let pendingKind: InboxPendingActionKind?
    let unreadCount: Int
    var hasUnread: Bool { unreadCount > 0 }
    let responding: Bool
    let showsHost: Bool
    let hostLabel: String?
    var id: WorkspaceSessionKey { WorkspaceSessionKey(hostId: host.id, sessionId: session.id) }

    init(
        host: HostRecord,
        session: SessionInfo,
        connection: ConnectionStatus,
        activity: Activity,
        pendingKind: InboxPendingActionKind? = nil,
        unreadCount: Int = 0,
        responding: Bool = false,
        showsHost: Bool = false,
        hostLabel: String? = nil
    ) {
        self.host = host
        self.session = session
        self.connection = connection
        self.activity = activity
        self.pendingKind = pendingKind
        self.unreadCount = max(0, unreadCount)
        self.responding = responding
        self.showsHost = showsHost
        self.hostLabel = showsHost ? hostLabel : nil
    }

    var visualStatus: SessionVisualStatus {
        SessionVisualStatus.resolve(
            status: session.status,
            connection: connection,
            pendingKind: activity == .pending ? pendingKind : nil,
            archived: session.archived,
            responding: responding
        )
    }
}

struct SessionIslandList {
    let query: String
    let providers: [String]
    let selected: WorkspaceSessionKey?
    /// Distinct hosts in the workspace owning at least one non-archived session (§2.2).
    /// Computed once at workspace level so filter/search/archived/grouping toggles never cause host cues to flicker.
    let hostsWithSessionsCount: Int
    var showsHostLabel: Bool { hostsWithSessionsCount >= 2 }
    private let sessions: [SessionIslandSession]
    private let pending: [SessionIslandSession]
    private let running: [SessionIslandSession]

    var runningCount: Int { running.count }

    init(
        snapshot: CoreSnapshot?,
        archived: Bool,
        provider: String?,
        search: String,
        unreadCounts: [WorkspaceSessionKey: Int] = [:],
        hostAlias: (String) -> String? = { _ in nil },
        providerName: (String) -> String,
        hostMatches: (HostRecord, String) -> Bool
    ) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        self.query = query
        let workspaces = snapshot?.hostConnections ?? []
        let hosts = Dictionary(uniqueKeysWithValues: (snapshot?.hosts ?? []).map { ($0.id, $0) })
        let distinctHostsWithActiveSessions = Set(
            workspaces.compactMap { workspace -> String? in
                guard hosts[workspace.hostId] != nil else { return nil }
                return workspace.sessions.contains(where: { !$0.archived }) ? workspace.hostId : nil
            }
        )
        let hostsWithSessionsCount = distinctHostsWithActiveSessions.count
        self.hostsWithSessionsCount = hostsWithSessionsCount
        let showsHost = hostsWithSessionsCount >= 2
        if let host = snapshot?.selectedHost, let session = snapshot?.selectedSession {
            selected = WorkspaceSessionKey(hostId: host, sessionId: session)
        } else {
            selected = nil
        }
        let selected = self.selected
        var providers = Set<String>()
        var available: [WorkspaceSessionKey: SessionIslandSession] = [:]
        var pendingKinds: [WorkspaceSessionKey: InboxPendingActionKind] = [:]
        for action in snapshot?.pendingActions ?? [] {
            let key = WorkspaceSessionKey(hostId: action.hostId, sessionId: action.sessionId)
            // Keep approval priority if a session has both pending approval and pending question.
            if pendingKinds[key] == nil || action.kind == .approval {
                pendingKinds[key] = action.kind
            }
        }
        if let selected {
            if snapshot?.approval != nil {
                pendingKinds[selected] = .approval
            } else if pendingKinds[selected] == nil && snapshot?.question != nil {
                pendingKinds[selected] = .question
            }
        }
        for workspace in workspaces {
            providers.formUnion(workspace.providers.map(\.id))
            guard let host = hosts[workspace.hostId] else { continue }
            let formattedHostLabel = showsHost
                ? SessionHostLabelFormatter.format(alias: hostAlias(host.id), host: host.host)
                : nil
            for session in workspace.sessions {
                providers.insert(session.provider)
                guard session.archived == archived, provider == nil || session.provider == provider else { continue }
                let key = WorkspaceSessionKey(hostId: host.id, sessionId: session.id)
                guard !session.delegatedChild || !query.isEmpty || key == selected else { continue }
                guard Self.matches(query, session: session, host: host, hosts: hosts, providerName: providerName, hostMatches: hostMatches) else { continue }
                let rawPendingKind = pendingKinds[key]
                let responding = SessionStatusResolver.isResponding(
                    hostId: host.id,
                    sessionId: session.id,
                    session: session,
                    connection: workspace.connection,
                    in: snapshot
                )
                let resolvedStatus = SessionVisualStatus.resolve(
                    status: session.status,
                    connection: workspace.connection,
                    pendingKind: rawPendingKind,
                    archived: session.archived,
                    responding: responding
                )
                let pendingKind: InboxPendingActionKind?
                let activity: SessionIslandSession.Activity
                if workspace.connection != .connected || session.archived || session.delegatedChild {
                    activity = .other
                    pendingKind = nil
                } else {
                    switch resolvedStatus {
                    case .approval:
                        activity = .pending
                        pendingKind = .approval
                    case .question:
                        activity = .pending
                        pendingKind = .question
                    case .running:
                        activity = .running
                        pendingKind = nil
                    case .paused, .failed, .offline, .none:
                        activity = .other
                        pendingKind = nil
                    }
                }
                available[key] = SessionIslandSession(
                    host: host,
                    session: session,
                    connection: workspace.connection,
                    activity: activity,
                    pendingKind: pendingKind,
                    unreadCount: key == selected ? 0 : max(0, unreadCounts[key] ?? 0),
                    responding: responding,
                    showsHost: showsHost,
                    hostLabel: formattedHostLabel
                )
            }
        }
        self.providers = providers.filter { !$0.isEmpty }.sorted()
        let sessions = (snapshot?.workspaceSessionOrder ?? []).compactMap { available[$0] }
        self.sessions = sessions
        pending = sessions.filter { $0.activity == .pending }
        running = sessions.filter { $0.activity == .running }
    }

    func count(for filter: SessionIslandFilter) -> Int {
        switch filter {
        case .all: sessions.count
        case .running: running.count
        case .pending: pending.count
        }
    }

    func rows(for filter: SessionIslandFilter) -> [SessionIslandSession] {
        switch filter {
        case .all: sessions
        case .running: running
        case .pending: pending
        }
    }

    func nextRunning(after current: WorkspaceSessionKey?) -> WorkspaceSessionKey? {
        guard let first = running.first else { return nil }
        guard let current, let index = running.firstIndex(where: { $0.id == current }) else { return first.id }
        return running[(index + 1) % running.count].id
    }

    private static func matches(
        _ query: String,
        session: SessionInfo,
        host: HostRecord,
        hosts: [String: HostRecord],
        providerName: (String) -> String,
        hostMatches: (HostRecord, String) -> Bool
    ) -> Bool {
        if query.isEmpty || hostMatches(host, query) { return true }
        let fields = [
            session.title, session.preview, session.provider, providerName(session.provider),
            session.gitWorkspace?.repoName ?? "", session.gitWorkspace?.branch ?? "",
            session.handoffOrigin?.fromTitle ?? "", session.handoffOrigin?.fromMachine ?? ""
        ]
        return fields.contains { $0.localizedCaseInsensitiveContains(query) }
            || session.subagents.contains { task in
                if let id = task.hostId, let host = hosts[id], hostMatches(host, query) { return true }
                let fields = [
                    task.name, task.task, task.machine ?? "", task.provider ?? "",
                    task.provider.map(providerName) ?? "", task.role ?? "", task.label ?? ""
                ]
                return fields.contains { $0.localizedCaseInsensitiveContains(query) }
            }
    }
}
