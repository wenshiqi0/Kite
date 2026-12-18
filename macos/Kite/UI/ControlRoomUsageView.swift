import SwiftUI

struct ControlRoomUsageView: View {
    let hosts: [ControlRoomHostSummaryInfo]
    let hostName: (ControlRoomUsage.Source) -> String

    var body: some View {
        let services = ControlRoomUsage.services(hosts)
        let unavailable = hosts.filter { $0.accountUsageStatus != .ready || $0.providersUsage.isEmpty }
            .map(ControlRoomUsage.Source.init)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if services.isEmpty {
                    Text(controlRoomText("no_readings"))
                        .font(.callout)
                        .foregroundStyle(SessionIslandStyle.secondaryText)
                }
                ForEach(services) { service in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 7) {
                            HarnessIcon(provider: service.id, size: 17)
                            Text(accountUsageProviderName(service.id))
                                .font(.subheadline.weight(.semibold))
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(service.observations) { observation in
                            ControlRoomQuotaRow(
                                provider: service.id,
                                accountLabel: observation.accountLabel,
                                usage: observation.usage,
                                sources: observation.sources.map(hostName)
                            )
                        }
                    }
                }
                if !unavailable.isEmpty {
                    DisclosureGroup(controlRoomFormat("source_status", unavailable.count)) {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(unavailable) { source in
                                Text(controlRoomFormat("source_status_detail", hostName(source), source.statusLabel))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(SessionIslandStyle.secondaryText)
                        .padding(.top, 4)
                    }
                    .font(.callout)
                    .accessibilityIdentifier("control-room-source-status")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("control-room-usage")
    }
}

struct ControlRoomQuotaRow: View {
    let provider: String
    let accountLabel: String?
    let usage: AccountUsageInfo
    var sources: [String] = []
    @State private var expanded = false

    var body: some View {
        let reading = ControlRoomQuotaReading(provider: provider, usage: usage)
        let now = Date.now
        Group {
            if usage.updatedMs != nil || !usage.buckets.isEmpty || usage.resetCredits != nil || usage.ordinaryUsageAllowed == false
                || sources.count > 1 {
                DisclosureGroup(isExpanded: $expanded) {
                    details(reading, now: now)
                        .padding(.top, 8)
                } label: {
                    summary(reading, now: now)
                }
            } else {
                summary(reading, now: now)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SessionIslandStyle.card, in: RoundedRectangle(cornerRadius: 8))
    }

    private func summary(_ reading: ControlRoomQuotaReading, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            summaryHeading(plan: reading.plan)
            if let status = statusText(reading) {
                Text(status).foregroundStyle(usage.stale || usage.status == .failed
                                             ? SessionIslandStyle.pending : SessionIslandStyle.secondaryText)
            }
            if !expanded {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        quotaFacts(reading, now: now)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 3) {
                        quotaFacts(reading, now: now)
                    }
                }
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func quotaFacts(_ reading: ControlRoomQuotaReading, now: Date) -> some View {
        if let remaining = reading.remainingSummary {
            Text(remaining).foregroundStyle(usage.stale ? SessionIslandStyle.secondaryText : SessionIslandStyle.text)
        }
        if let balance = reading.balanceSummary {
            Text(balance).foregroundStyle(SessionIslandStyle.secondaryText)
        }
        let timing = [reading.resetSummary(now: now), reading.resetCardsExpiry(now: now)].compactMap { $0 }
        if !timing.isEmpty {
            Text(timing.joined(separator: " · ")).foregroundStyle(SessionIslandStyle.secondaryText)
        }
    }

    private var title: String {
        if sources.isEmpty { return accountUsageProviderName(provider) }
        return controlRoomFormat(sources.count > 1 ? "same_reading_sources" : "source", sources.joined(separator: "、"))
    }

    @ViewBuilder
    private func summaryHeading(plan: String?) -> some View {
        let title = HStack(spacing: 6) {
            if sources.isEmpty { HarnessIcon(provider: provider, size: 14) }
            Text(self.title).font(.callout.weight(.medium))
        }
        let tokens = [accountLabel, plan].compactMap { $0 }.filter { !$0.isEmpty }
        if tokens.isEmpty {
            title.lineLimit(expanded ? nil : 1)
        } else {
            let metadata = Text(tokens.joined(separator: " · ")).foregroundStyle(SessionIslandStyle.secondaryText)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    title.fixedSize()
                    Spacer(minLength: 2)
                    metadata.fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) {
                    title.lineLimit(expanded ? nil : 1)
                    metadata
                }
            }
        }
    }

    private func statusText(_ reading: ControlRoomQuotaReading) -> String? {
        if reading.isClaudePlanOnly, !usage.stale { return tr("usage_claude_plan_only") }
        if usage.status == .failed {
            return controlRoomText(usage.updatedMs == nil ? "reading_failed" : "reading_failed_previous")
        }
        if usage.stale { return tr("usage_stale_summary") }
        if usage.loading { return tr("usage_loading") }
        if usage.status == .unavailable {
            switch usage.unavailable {
            case .noAccount: return tr("usage_no_account")
            case .unsupportedAuth: return tr("usage_auth_unavailable")
            case .noData, .none: return tr("usage_not_provided")
            }
        }
        return usage.status == .notLoaded ? tr("usage_not_provided") : nil
    }

    private func details(_ reading: ControlRoomQuotaReading, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if reading.isClaudePlanOnly, usage.stale {
                Text(tr("usage_claude_plan_only")).foregroundStyle(.secondary)
            }
            if usage.ordinaryUsageAllowed == false {
                Text(controlRoomText("included_unavailable")).foregroundStyle(.orange)
            }
            ForEach(Array(usage.buckets.enumerated()), id: \.offset) { _, bucket in
                VStack(alignment: .leading, spacing: 5) {
                    Text(reading.bucketTitle(bucket)).fontWeight(.medium)
                    ForEach(Array([bucket.primary, bucket.secondary].compactMap { $0 }.enumerated()), id: \.offset) { _, window in
                        let remaining = min(window.remainingPercent, 100)
                        Text(String(format: tr(usage.stale ? "usage_window_previous" : "usage_window_detail"),
                                    reading.windowTitle(window), remaining, 100 - remaining))
                        ProgressView(value: Double(remaining), total: 100)
                            .tint(usage.stale ? .secondary : .accentColor)
                            .accessibilityHidden(true)
                        if let reset = window.resetsAt, reset > 0 {
                            Text(String(format: tr("usage_resets"), reading.dateLabel(reset)))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let credits = bucket.credits {
                        Text(reading.creditBalance(credits)).foregroundStyle(.secondary)
                    }
                    if bucket.limitReached { Text(tr("usage_limit_reached")).foregroundStyle(.orange) }
                    if bucket.spendControlReached { Text(tr("usage_spend_limit")).foregroundStyle(.orange) }
                }
            }
            if let count = reading.resetCardsBalance { Text(count) }
            if let expiry = reading.resetCardsExpiry(now: now) { Text(expiry).foregroundStyle(.secondary) }
            if let updated = usage.updatedMs {
                Text(String(format: tr("usage_updated"), reading.dateLabel(updated / 1000)))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
