import Foundation

func controlRoomText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "ControlRoom", comment: "")
}

func controlRoomFormat(_ key: String, _ values: CVarArg...) -> String {
    String(format: controlRoomText(key), locale: .current, arguments: values)
}

enum ControlRoomUsage {
    struct Source: Identifiable {
        let id: String
        let name: String
        let status: HostAccountUsageStatus

        init(_ host: ControlRoomHostSummaryInfo) {
            id = host.hostId
            name = host.hostLabel.isEmpty ? host.address : host.hostLabel
            status = host.accountUsageStatus
        }

        var statusLabel: String {
            switch status {
            case .ready: tr("usage_host_no_providers")
            case .offline: tr("usage_host_offline")
            case .unavailable: tr("usage_host_unavailable")
            }
        }
    }

    struct Profile: Hashable {
        let provider: String
        let accountLabel: String?
    }

    struct Observation: Identifiable {
        struct ID: Hashable {
            let hostId: String
            let profile: Profile
            let occurrence: Int
        }

        let id: ID
        var usage: AccountUsageInfo
        var sources: [Source]

        var accountLabel: String? { id.profile.accountLabel }
    }

    struct Service: Identifiable {
        let id: String
        let observations: [Observation]
    }

    private struct Reading: Hashable {
        let profile: Profile
        let usage: AccountUsageInfo
        let sourceStatus: HostAccountUsageStatus
    }

    static func services(_ hosts: [ControlRoomHostSummaryInfo]) -> [Service] {
        var observations: [Observation] = []
        var indices: [Reading: Int] = [:]
        for host in hosts {
            let source = Source(host)
            var occurrences: [Profile: Int] = [:]
            for row in host.providersUsage {
                let profile = Profile(provider: row.provider, accountLabel: row.accountLabel)
                let occurrence = occurrences[profile, default: 0]
                occurrences[profile] = occurrence + 1

                var comparableUsage = row.usage
                comparableUsage.updatedMs = nil
                let reading = Reading(profile: profile, usage: comparableUsage, sourceStatus: source.status)
                var usage = row.usage
                if source.status != .ready { usage.stale = true }

                if let index = indices[reading] {
                    if !observations[index].sources.contains(where: { $0.id == source.id }) {
                        observations[index].sources.append(source)
                    }
                    if let updated = usage.updatedMs,
                       observations[index].usage.updatedMs.map({ $0 < updated }) ?? true {
                        observations[index].usage = usage
                    }
                } else {
                    indices[reading] = observations.count
                    // Anchor disclosure state to the first source when its quota changes.
                    let id = Observation.ID(hostId: source.id, profile: profile, occurrence: occurrence)
                    observations.append(Observation(id: id, usage: usage, sources: [source]))
                }
            }
        }

        let grouped = Dictionary(grouping: observations, by: \.id.profile.provider)
        return grouped.map { Service(id: $0.key, observations: $0.value) }
            .sorted { providerOrder($0.id, $1.id) }
    }

    private static func providerOrder(_ lhs: String, _ rhs: String) -> Bool {
        func rank(_ provider: String) -> Int {
            switch provider {
            case "codex": 0
            case "antigravity": 1
            case "claude": 2
            default: 3
            }
        }
        return (rank(lhs), lhs) < (rank(rhs), rhs)
    }
}

struct ControlRoomQuotaReading {
    let provider: String
    let usage: AccountUsageInfo

    var plan: String? {
        guard let value = usage.plan?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value.prefix(1).uppercased() + value.dropFirst()
    }

    var isClaudePlanOnly: Bool {
        provider == "claude" && usage.unavailable == .noData && usage.buckets.isEmpty && plan != nil
    }

    var remainingSummary: String? {
        let buckets = usage.buckets.filter { $0.primary != nil || $0.secondary != nil }
        let values: [String]
        if buckets.count > 1 {
            values = buckets.prefix(2).compactMap { bucket in
                guard let window = bucket.primary ?? bucket.secondary else { return nil }
                return String(format: tr("usage_short_remaining"), bucketTitle(bucket), min(window.remainingPercent, 100))
            }
        } else {
            values = windows.prefix(2).map { window in
                String(format: tr("usage_short_remaining"), windowTitle(window), min(window.remainingPercent, 100))
            }
        }
        guard !values.isEmpty else { return nil }
        return controlRoomFormat(usage.stale ? "previous_remaining" : "remaining", values.joined(separator: " · "))
    }

    var balanceSummary: String? {
        let credits = usage.buckets.lazy.compactMap { bucket in
            bucket.credits.map { credit in
                let balance = creditBalance(credit)
                return usage.buckets.count == 1 ? balance : controlRoomFormat("bucket_credit_balance", bucketTitle(bucket), balance)
            }
        }.first
        let parts = [resetCardsBalance, credits].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var resetCardsBalance: String? {
        usage.resetCredits.map { credits in
            usage.stale ? controlRoomFormat("previous_reset_cards", credits.availableCount)
                : String(format: tr("usage_reset_cards"), credits.availableCount)
        }
    }

    func nextReset(after date: Date) -> Int64? {
        resetTimes.filter { TimeInterval($0) > date.timeIntervalSince1970 }.min()
    }

    func resetSummary(now: Date) -> String? {
        if let next = nextReset(after: now) {
            return controlRoomFormat("next_reset", dateLabel(next))
        }
        return resetTimes.max().map { controlRoomFormat("reset_due", dateLabel($0)) }
    }

    func resetCardsExpiry(now: Date) -> String? {
        guard let credits = usage.resetCredits, credits.availableCount > 0 else { return nil }
        guard let time = credits.earliestExpiresAt, time > 0 else {
            return controlRoomText(credits.expiryComplete ? "cards_no_expiry" : "cards_expiry_unknown")
        }
        if TimeInterval(time) <= now.timeIntervalSince1970 {
            return controlRoomFormat("cards_expired", dateLabel(time))
        }
        return controlRoomFormat(credits.expiryComplete ? "cards_expiry" : "cards_expiry_known", dateLabel(time))
    }

    func creditBalance(_ credit: UsageCreditsInfo) -> String {
        let balance: String
        if credit.unlimited {
            balance = controlRoomText("credit_unlimited")
        } else if let reportedBalance = credit.balance {
            balance = reportedBalance
        } else {
            balance = controlRoomText(credit.hasCredits ? "credit_unknown" : "credit_none")
        }
        return controlRoomFormat(usage.stale ? "previous_credit_balance" : "credit_balance", balance)
    }

    func bucketTitle(_ bucket: UsageBucketInfo) -> String {
        if provider == "antigravity" && (bucket.id == "3p" || bucket.id.hasPrefix("3p-")) {
            return controlRoomText("antigravity_shared_pool")
        }
        if let name = bucket.name, !name.isEmpty { return name }
        return bucket.id.isEmpty ? accountUsageProviderName(provider) : bucket.id
    }

    func windowTitle(_ window: UsageWindowInfo) -> String {
        guard let minutes = window.durationMins else { return tr("usage_window") }
        if minutes > 0 && minutes % 1440 == 0 { return String(format: tr("usage_days"), minutes / 1440) }
        if minutes > 0 && minutes % 60 == 0 { return String(format: tr("usage_hours"), minutes / 60) }
        return String(format: tr("usage_minutes"), minutes)
    }

    func dateLabel(_ seconds: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .abbreviated, time: .shortened)
    }

    private var windows: [UsageWindowInfo] {
        usage.buckets.flatMap { [$0.primary, $0.secondary].compactMap { $0 } }
    }

    private var resetTimes: [Int64] {
        windows.compactMap(\.resetsAt).filter { $0 > 0 }
    }
}
