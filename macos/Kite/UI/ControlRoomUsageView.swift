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
                        .foregroundStyle(KitePalette.muted)
                }
                ForEach(services) { service in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 7) {
                            HarnessIcon(provider: service.id, size: 17)
                            Text(accountUsageProviderName(service.id))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(KitePalette.text)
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
                        .foregroundStyle(KitePalette.muted)
                        .padding(.top, 4)
                    }
                    .font(.callout)
                    .foregroundStyle(KitePalette.text)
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
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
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
        .background(KitePalette.surface, in: shape)
        .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
    }

    private func summary(_ reading: ControlRoomQuotaReading, now: Date) -> some View {
        let statusColor: Color = if usage.status == .failed {
            KitePalette.error
        } else if usage.stale {
            KitePalette.warning
        } else {
            KitePalette.muted
        }
        return VStack(alignment: .leading, spacing: 4) {
            summaryHeading(plan: reading.plan)
            if let status = statusText(reading) {
                Text(status).foregroundStyle(statusColor)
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
            Text(remaining).foregroundStyle(usage.stale ? KitePalette.muted : KitePalette.text)
        }
        if let balance = reading.balanceSummary {
            Text(balance).foregroundStyle(KitePalette.muted)
        }
        let timing = [reading.resetSummary(now: now), reading.resetCardsExpiry(now: now)].compactMap { $0 }
        if !timing.isEmpty {
            Text(timing.joined(separator: " · ")).foregroundStyle(KitePalette.muted)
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
            Text(self.title).font(.callout.weight(.medium)).foregroundStyle(KitePalette.text)
        }
        let tokens = [accountLabel, plan].compactMap { $0 }.filter { !$0.isEmpty }
        if tokens.isEmpty {
            title.lineLimit(expanded ? nil : 1)
        } else {
            let metadata = Text(tokens.joined(separator: " · ")).foregroundStyle(KitePalette.muted)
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
                Text(tr("usage_claude_plan_only")).foregroundStyle(KitePalette.muted)
            }
            if usage.ordinaryUsageAllowed == false {
                Text(controlRoomText("included_unavailable")).foregroundStyle(KitePalette.warning)
            }
            ForEach(Array(usage.buckets.enumerated()), id: \.offset) { _, bucket in
                VStack(alignment: .leading, spacing: 5) {
                    Text(reading.bucketTitle(bucket)).fontWeight(.medium).foregroundStyle(KitePalette.text)
                    ForEach(Array([bucket.primary, bucket.secondary].compactMap { $0 }.enumerated()), id: \.offset) { _, window in
                        let remaining = min(window.remainingPercent, 100)
                        Text(String(format: tr(usage.stale ? "usage_window_previous" : "usage_window_detail"),
                                    reading.windowTitle(window), remaining, 100 - remaining))
                            .foregroundStyle(KitePalette.text)
                        ProgressView(value: Double(remaining), total: 100)
                            .tint(usage.stale ? KitePalette.muted : KitePalette.link)
                            .accessibilityHidden(true)
                        if let reset = window.resetsAt, reset > 0 {
                            Text(String(format: tr("usage_resets"), reading.dateLabel(reset)))
                                .foregroundStyle(KitePalette.muted)
                        }
                    }
                    if let credits = bucket.credits {
                        Text(reading.creditBalance(credits)).foregroundStyle(KitePalette.muted)
                    }
                    if bucket.limitReached { Text(tr("usage_limit_reached")).foregroundStyle(KitePalette.warning) }
                    if bucket.spendControlReached { Text(tr("usage_spend_limit")).foregroundStyle(KitePalette.warning) }
                }
            }
            if let count = reading.resetCardsBalance { Text(count).foregroundStyle(KitePalette.text) }
            if let expiry = reading.resetCardsExpiry(now: now) { Text(expiry).foregroundStyle(KitePalette.muted) }
            if let updated = usage.updatedMs {
                Text(String(format: tr("usage_updated"), reading.dateLabel(updated / 1000)))
                    .foregroundStyle(KitePalette.muted)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
