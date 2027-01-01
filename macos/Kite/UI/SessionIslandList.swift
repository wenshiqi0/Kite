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

        let folded = foldFullWidthASCII(value)
        if containsEmbeddedIPAddress(folded) {
            return nil
        }

        // Free-form fallback labels (containing whitespace or non-ASCII characters, e.g. from
        // Rust `hostLabel` in Inbox rows) must pass the same alias safety check instead of being
        // naively truncated at `.` or `:` (`服务器（IP：studio.local:22）` -> `nil`, `研发主机（深圳）` -> preserved).
        let isFreeFormLabel = value.unicodeScalars.contains { scalar in
            scalar.value > 0x7F || scalar.properties.isWhitespace
        }
        if isFreeFormLabel {
            return isDisallowedRawTarget(value) ? nil : value
        }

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
            return nil
        }

        // Strip `:port` suffix when there is a single colon (IPv6 has >= 2 colons).
        let colonCount = value.filter { $0 == ":" }.count
        if colonCount == 1, let colon = value.lastIndex(of: ":") {
            value = String(value[..<colon])
        } else if colonCount >= 2 {
            // Unbracketed IPv6 or multi-colon raw target.
            return nil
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
        return isIPv4Address(trimmed) || isIPv6Address(trimmed)
    }

    private static func isIPv4Address(_ candidate: String) -> Bool {
        guard !candidate.isEmpty else { return false }
        var addr4 = in_addr()
        return candidate.withCString { inet_pton(AF_INET, $0, &addr4) } == 1
    }

    private static func isIPv6Address(_ candidate: String) -> Bool {
        var trimmed = candidate
        guard !trimmed.isEmpty else { return false }
        // Strip IPv6 zone identifier (e.g. `fe80::1%en0`).
        if let pct = trimmed.firstIndex(of: "%") {
            trimmed = String(trimmed[..<pct])
        }
        guard trimmed.contains(":") else { return false }
        var addr6 = in6_addr()
        return trimmed.withCString { inet_pton(AF_INET6, $0, &addr6) } == 1
    }

    /// Rejects aliases containing raw IPv4, IPv6, `host:port`, `user@host`, URL schemes, or
    /// explicit SSH targets across ANY ASCII, Unicode/CJK punctuation, full-width ASCII
    /// (`0xFF01..0xFF5E`, e.g. `．`, `：`, `＠`, `（）`, `０-９`), or `label:` prefix boundary
    /// (e.g. `服务器（IP：10.0.0.1:22）`, `A（10．0．0．1）`, `IP:studio.local:22`, `节点（[fe80::1]:22）`)
    /// while preserving valid multi-word and CJK aliases (`Studio Box`, `Mac Studio 2`,
    /// `研发主机（深圳）`, `主机：北京`, `Work: Dev`, `Build-Box v2.0`, `研发主机：2号`) (§2.2).
    private static func isDisallowedRawTarget(_ value: String) -> Bool {
        let normalized = foldFullWidthASCII(value)
        if normalized.contains("://") || normalized.contains("@") {
            return true
        }
        if containsExplicitSSHTarget(normalized) {
            return true
        }
        if containsEmbeddedIPAddress(normalized) {
            return true
        }
        // Scan contiguous ASCII address-character runs for `<host>:<port>` across ANY prefix/colon
        // chain (e.g. `myhost:2222`, `node(studio:22)`, `IP:studio.local:22`, `Host:my-box:2222`),
        // while keeping `Work: Dev`, `主机：北京`, `研发主机：2号`, and `Work:Dev` allowed.
        for run in asciiAddressRuns(in: normalized) {
            if containsHostPortPair(in: run) {
                return true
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
            } else if scalar.value == 0x3000 {
                result.append(UnicodeScalar(0x20)!)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    /// Detects explicit SSH command target syntax (`ssh -p 22 host`, `ssh host.local`) without
    /// rejecting benign display aliases like `"SSH Relay"` or `"SSH Bastion"`.
    private static func containsExplicitSSHTarget(_ normalized: String) -> Bool {
        let tokens = normalized.split { scalar in
            let v = scalar.unicodeScalars.first?.value ?? 0
            return scalar.isWhitespace || v == 0x28 || v == 0x29 || v == 0x5B || v == 0x5D
                || v == 0x2C || v == 0x3B || v == 0x22 || v == 0x27 || v > 0x7F
        }
        for idx in tokens.indices where tokens[idx].lowercased() == "ssh" {
            guard idx + 1 < tokens.count else { continue }
            let next = tokens[idx + 1]
            if next.hasPrefix("-") && next.count >= 2 {
                return true
            }
            if next.contains(".") || next.contains(":") {
                return true
            }
        }
        return false
    }

    /// Complete embedded IPv4 and IPv6 detector over a full-width-folded string:
    /// 1. Any bracketed `[...]` substring whose interior is an IPv4/IPv6 address (with optional `%zone`).
    /// 2. Any maximal contiguous `[0-9.]+` run that validates under `inet_pton(AF_INET)`.
    /// 3. Any suffix of a multi-colon address run starting at `:`, or after `:`, `-`, `_`, that
    ///    validates under `inet_pton(AF_INET6)` (with optional `%zone`).
    private static func containsEmbeddedIPAddress(_ normalized: String) -> Bool {
        // 1. Bracketed `[...]` IPv6 / IPv4 anywhere in the string.
        var searchStart = normalized.startIndex
        while searchStart < normalized.endIndex,
              let open = normalized[searchStart...].firstIndex(of: "["),
              let close = normalized[normalized.index(after: open)...].firstIndex(of: "]") {
            let inside = String(normalized[normalized.index(after: open)..<close])
            if isIPAddress(inside) {
                return true
            }
            searchStart = normalized.index(after: close)
        }

        // 2. Embedded IPv4: scan every maximal `[0-9.]+` run regardless of prefix/suffix punctuation or labels.
        var digitDotRun = ""
        for scalar in normalized.unicodeScalars {
            let v = scalar.value
            if (v >= 0x30 && v <= 0x39) || v == 0x2E {
                digitDotRun.unicodeScalars.append(scalar)
            } else if !digitDotRun.isEmpty {
                let candidate = digitDotRun.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if candidate.contains("."), isIPv4Address(candidate) {
                    return true
                }
                digitDotRun.removeAll(keepingCapacity: true)
            }
        }
        if !digitDotRun.isEmpty {
            let candidate = digitDotRun.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if candidate.contains("."), isIPv4Address(candidate) {
                return true
            }
        }

        // 3. Embedded IPv6:
        //    (a) Reject compressed IPv6 double-colon `::` directly (matching Android; covers
        //        `::1`, `fe80::abcd-备用`, `2001:db8::abcd-prod`, `节点（fe80：：abcd）`).
        //    (b) Scan maximal RFC 4291 hex/colon/dot runs `[0-9A-Fa-f:.]+` (which naturally stop at
        //        `-`, `_`, `%`, CJK, and non-hex suffixes like `-prod` / `-备用`) across BOTH start
        //        and end colon boundaries to catch uncompressed IPv6 with any prefix or suffix
        //        (e.g. `2001:0db8:0000:0000:0000:ff00:0042:8329-prod`, `ab:2001:0db8:...:8329:22`)
        //        with zero false positives on timestamps like `12:30:45`.
        if normalized.contains("::") {
            return true
        }
        for run in ipv6CandidateRuns(in: normalized) {
            var colonCount = 0
            for ch in run where ch == ":" { colonCount += 1 }
            guard colonCount >= 2 else { continue }

            var starts: [String.Index] = [run.startIndex]
            var ends: [String.Index] = [run.endIndex]
            var idx = run.startIndex
            while idx < run.endIndex {
                let next = run.index(after: idx)
                if run[idx] == ":" {
                    if idx > run.startIndex {
                        ends.append(idx)
                    }
                    if next < run.endIndex {
                        starts.append(next)
                    }
                }
                idx = next
            }

            for start in starts {
                for end in ends where end > start {
                    let slice = String(run[start..<end]).trimmingCharacters(in: CharacterSet(charactersIn: ".:"))
                    if slice.contains(":"), isIPv6Address(slice) {
                        return true
                    }
                }
            }
        }

        return false
    }

    private static func ipv6CandidateRuns(in normalized: String) -> [String] {
        var runs: [String] = []
        var current = ""
        for scalar in normalized.unicodeScalars {
            let v = scalar.value
            let isIPv6Char = (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x46) // A-F
                || (v >= 0x61 && v <= 0x66) // a-f
                || v == 0x3A // ':'
                || v == 0x2E // '.'
            if isIPv6Char {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                runs.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            runs.append(current)
        }
        return runs
    }

    private static func asciiAddressRuns(in normalized: String) -> [String] {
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
        return runs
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
            || v == 0x25 // '%'
    }

    /// Detects any `<host>:<digits>` segment pair inside an ASCII address run (including
    /// label-prefixed forms like `IP:studio.local:22` or `Host:my-box:2222`) without
    /// rejecting empty-host prefixes like `:2` (`研发主机：2号`) or non-numeric labels (`Work:Dev`).
    private static func containsHostPortPair(in run: String) -> Bool {
        guard run.contains(":") else { return false }
        let segments = run.split(separator: ":", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return false }
        for i in 0..<(segments.count - 1) {
            let hostPart = String(segments[i]).trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let portPart = String(segments[i + 1]).trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !hostPart.isEmpty,
                  hostPart.unicodeScalars.contains(where: { v in
                      (v.value >= 0x30 && v.value <= 0x39)
                          || (v.value >= 0x41 && v.value <= 0x5A)
                          || (v.value >= 0x61 && v.value <= 0x7A)
                  }),
                  !portPart.isEmpty,
                  portPart.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                continue
            }
            return true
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
    let effectiveArchived: Bool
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
        hostLabel: String? = nil,
        archivedOverride: Bool? = nil
    ) {
        self.host = host
        self.session = session
        self.effectiveArchived = archivedOverride ?? session.archived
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
            archived: effectiveArchived,
            responding: responding
        )
    }
}

struct SessionIslandList {
    let query: String
    let providers: [String]
    let selected: WorkspaceSessionKey?
    let visibleSession: WorkspaceSessionKey?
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
        viewingConversation: Bool = false,
        archiveOverrides: [WorkspaceSessionKey: Bool] = [:],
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
                return workspace.sessions.contains(where: { session in
                    let key = WorkspaceSessionKey(hostId: workspace.hostId, sessionId: session.id)
                    let effectiveArchived = archiveOverrides[key] ?? session.archived
                    return !effectiveArchived
                }) ? workspace.hostId : nil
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
        let visibleSession = viewingConversation ? selected : nil
        self.visibleSession = visibleSession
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
                let key = WorkspaceSessionKey(hostId: host.id, sessionId: session.id)
                let effectiveArchived = archiveOverrides[key] ?? session.archived
                guard effectiveArchived == archived, provider == nil || session.provider == provider else { continue }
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
                    archived: effectiveArchived,
                    responding: responding
                )
                let pendingKind: InboxPendingActionKind?
                let activity: SessionIslandSession.Activity
                if workspace.connection != .connected || effectiveArchived || session.delegatedChild {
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
                    unreadCount: key == visibleSession ? 0 : Int(session.unreadCount),
                    responding: responding,
                    showsHost: showsHost,
                    hostLabel: formattedHostLabel,
                    archivedOverride: effectiveArchived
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

    /// Computes the next visible session to switch to when `removing` is archived/removed
    /// from the currently displayed ordered rows (`orderedKeys` already reflects active filter,
    /// search, provider, project grouping, and cross-host workspace sort order).
    /// Prefers the next visible row after `removing`, falling back to the previous visible row
    /// when `removing` is last, skipping any keys in `excluding` (such as currently archiving keys).
    static func nextSessionAfterRemoving(
        _ removing: WorkspaceSessionKey,
        in orderedKeys: [WorkspaceSessionKey],
        excluding: Set<WorkspaceSessionKey> = []
    ) -> WorkspaceSessionKey? {
        var blocked = excluding
        blocked.insert(removing)
        if let index = orderedKeys.firstIndex(of: removing) {
            if let after = orderedKeys[(index + 1)...].first(where: { !blocked.contains($0) }) {
                return after
            }
            if let before = orderedKeys[..<index].last(where: { !blocked.contains($0) }) {
                return before
            }
            return nil
        }
        return orderedKeys.first(where: { !blocked.contains($0) })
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

/// Lightweight main-actor memoization cache avoiding full `SessionIslandList` rebuilds on unrelated SwiftUI updates.
@MainActor
final class SessionIslandListCache {
    private struct CacheKey: Equatable {
        let hasSnapshot: Bool
        let snapshotRevision: UInt64?
        let selectedHost: String?
        let selectedSession: String?
        let hostAliasesRevision: UInt64
        let archived: Bool
        let provider: String?
        let search: String
        let viewingConversation: Bool
        let archiveOverrides: [WorkspaceSessionKey: Bool]
    }

    private var cachedKey: CacheKey?
    private var cachedList: SessionIslandList?

    func resolve(
        snapshot: CoreSnapshot?,
        hostAliasesRevision: UInt64,
        archived: Bool,
        provider: String?,
        search: String,
        viewingConversation: Bool,
        archiveOverrides: [WorkspaceSessionKey: Bool],
        hostAlias: (String) -> String?,
        providerName: (String) -> String,
        hostMatches: (HostRecord, String) -> Bool
    ) -> SessionIslandList {
        let key = CacheKey(
            hasSnapshot: snapshot != nil,
            snapshotRevision: snapshot?.revision,
            selectedHost: snapshot?.selectedHost,
            selectedSession: snapshot?.selectedSession,
            hostAliasesRevision: hostAliasesRevision,
            archived: archived,
            provider: provider,
            search: search,
            viewingConversation: viewingConversation,
            archiveOverrides: archiveOverrides
        )
        if let cachedKey, cachedKey == key, let cachedList {
            return cachedList
        }
        let built = SessionIslandList(
            snapshot: snapshot,
            archived: archived,
            provider: provider,
            search: search,
            viewingConversation: viewingConversation,
            archiveOverrides: archiveOverrides,
            hostAlias: hostAlias,
            providerName: providerName,
            hostMatches: hostMatches
        )
        cachedKey = key
        cachedList = built
        return built
    }
}
