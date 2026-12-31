import SwiftUI
import XCTest
@testable import Kite

final class ControlRoomParityTests: XCTestCase {
    func testEqualReadingsKeepAllUniqueSourcesAndLatestCollectionTimeWithoutAddingQuota() throws {
        let original = usage(updated: nil)
        var recent = original
        recent.updatedMs = 2_000
        var older = original
        older.updatedMs = 1_000
        let hostA = host("a", [row("codex", recent, label: "work")])
        let hostB = host("b", [row("codex", older, label: "work")])
        var fallback = host("c", [row("codex", original, label: "work")])
        fallback.hostLabel = ""

        let services = ControlRoomUsage.services([hostA, hostB, fallback, hostB])
        let service = try XCTUnwrap(services.first)
        XCTAssertEqual(services.map(\.id), ["codex"])
        XCTAssertEqual(service.observations.count, 1)
        let observation = try XCTUnwrap(service.observations.first)
        XCTAssertEqual(observation.sources.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(observation.sources.last?.name, "c.example")
        XCTAssertEqual(observation.usage, recent)
        XCTAssertEqual(observation.usage.buckets[0].primary?.remainingPercent, 73)
        XCTAssertEqual(observation.usage.resetCredits?.availableCount, 2)
        XCTAssertNil(original.updatedMs)
    }

    func testDifferentQuotaFactsLabelsAndFailureReasonsKeepSeparateRows() {
        let original = usage()
        var differentRemaining = original
        differentRemaining.buckets[0].primary?.remainingPercent = 12
        var differentReset = original
        differentReset.buckets[0].primary?.resetsAt = 9_001
        var differentCreditBalance = original
        differentCreditBalance.buckets[0].credits?.balance = "16"
        var differentExpiry = original
        differentExpiry.resetCredits?.earliestExpiresAt = 19_001
        var differentExpiryCompleteness = original
        differentExpiryCompleteness.resetCredits?.expiryComplete = false
        var differentPlan = original
        differentPlan.plan = "team"
        var differentEligibility = original
        differentEligibility.ordinaryUsageAllowed = false
        var stale = original
        stale.stale = true
        var failed = original
        failed.status = .failed
        var unsupported = original
        unsupported.status = .unavailable
        unsupported.unavailable = .unsupportedAuth
        var notSignedIn = unsupported
        notSignedIn.unavailable = .noAccount

        let first = host("a", [row("codex", original, label: "work")])
        for second in [differentRemaining, differentReset, differentCreditBalance, differentExpiry, differentExpiryCompleteness,
                       differentPlan, differentEligibility, stale, failed, unsupported] {
            let services = ControlRoomUsage.services([first, host("b", [row("codex", second, label: "work")])])
            XCTAssertEqual(services.first?.observations.map(\.usage), [original, second])
        }
        let errors = ControlRoomUsage.services([
            host("a", [row("codex", unsupported, label: "work")]),
            host("b", [row("codex", notSignedIn, label: "work")])
        ])
        XCTAssertEqual(errors.first?.observations.map(\.usage.unavailable), [.unsupportedAuth, .noAccount])

        let labels = ControlRoomUsage.services([
            first, host("b", [row("codex", original, label: "personal"), row("codex", original)])
        ])
        XCTAssertEqual(labels.first?.observations.map(\.accountLabel), ["work", "personal", nil])
    }

    func testOfflineAndUnavailableSourcesKeepTheirCachedStatus() throws {
        let original = usage()
        let observations = try XCTUnwrap(ControlRoomUsage.services([
            host("a", [row("codex", original)]),
            host("b", [row("codex", original)], status: .offline),
            host("c", [row("codex", original)], status: .unavailable)
        ]).first).observations
        XCTAssertEqual(observations.map(\.usage.stale), [false, true, true])
        XCTAssertEqual(observations.compactMap { $0.sources.first?.status }, [.ready, .offline, .unavailable])
        XCTAssertTrue(ControlRoomUsage.services([host("empty", [], status: .offline)]).isEmpty)
    }

    func testProviderOrderingAndRowIdentityStayStableWhenQuotaChanges() throws {
        let original = usage()
        let first = host("a", [row("unknown", original), row("claude", claudePlan()),
                               row("codex", original), row("antigravity", original)])
        var second = host("b", [row("codex", original)])
        let initial = ControlRoomUsage.services([first, second])
        XCTAssertEqual(initial.map(\.id), ["codex", "antigravity", "claude", "unknown"])
        let initialId = try XCTUnwrap(initial[0].observations.first).id

        var changedFirst = first
        changedFirst.providersUsage[2].usage.buckets[0].primary?.remainingPercent = 55
        second.providersUsage[0].usage.updatedMs = 2_000
        let refreshed = ControlRoomUsage.services([changedFirst, second])
        XCTAssertEqual(refreshed[0].observations.count, 2)
        XCTAssertEqual(refreshed[0].observations[0].id, initialId)
        XCTAssertEqual(refreshed[0].observations.map { $0.sources.map(\.id) }, [["a"], ["b"]])
    }

    func testClaudePlanOnlyProvidesNoInventedBalanceOrReset() {
        let reading = ControlRoomQuotaReading(provider: "claude", usage: claudePlan())
        XCTAssertTrue(reading.isClaudePlanOnly)
        XCTAssertEqual(reading.plan, "Max")
        XCTAssertNil(reading.remainingSummary)
        XCTAssertNil(reading.balanceSummary)
        XCTAssertNil(reading.nextReset(after: Date(timeIntervalSince1970: 0)))
    }

    func testNextResetAndCardExpiryUseReportedTimestamps() {
        let reading = ControlRoomQuotaReading(provider: "codex", usage: usage())
        let betweenWindows = Date(timeIntervalSince1970: 10_000)
        let afterExpiry = Date(timeIntervalSince1970: 20_000)
        XCTAssertEqual(reading.nextReset(after: Date(timeIntervalSince1970: 1)), 9_000)
        XCTAssertEqual(reading.nextReset(after: betweenWindows), 18_000)
        XCTAssertNil(reading.nextReset(after: afterExpiry))
        XCTAssertEqual(reading.resetCardsExpiry(now: betweenWindows), controlRoomFormat("cards_expiry", reading.dateLabel(19_000)))
        XCTAssertEqual(reading.resetCardsExpiry(now: afterExpiry), controlRoomFormat("cards_expired", reading.dateLabel(19_000)))

        var partial = usage()
        partial.resetCredits?.expiryComplete = false
        let partialReading = ControlRoomQuotaReading(provider: "codex", usage: partial)
        XCTAssertEqual(partialReading.resetCardsExpiry(now: betweenWindows), controlRoomFormat("cards_expiry_known", reading.dateLabel(19_000)))
        partial.resetCredits?.earliestExpiresAt = nil
        XCTAssertEqual(ControlRoomQuotaReading(provider: "codex", usage: partial).resetCardsExpiry(now: betweenWindows),
                       controlRoomText("cards_expiry_unknown"))
    }

    @MainActor
    func testRenderBothTabsAtCompactAndExpandedWorkspaceWidths() async throws {
        let core = try ControlRoomFixtureCore(summary: presentationFixture())
        let domain = "KiteTests.ControlRoom.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let model = ClientModel(defaults: defaults, core: core)
        model.accept(try core.snapshot())

        let usage = ControlRoomView(model: model, onBack: {}, openHostResources: { _ in })
        let hosts = ControlRoomView(model: model, onBack: {}, openHostResources: { _ in }, initialTab: .hosts)
        try await capture(usage, name: "control-room-usage-compact", width: 272, height: 508)
        try await capture(usage, name: "control-room-usage-expanded", width: 756, height: 640)
        try await capture(hosts, name: "control-room-hosts-compact", width: 272, height: 508)
        try await capture(hosts, name: "control-room-hosts-expanded", width: 756, height: 640)
    }

    @MainActor
    func testWorkspaceAutomaticallyRefreshesThenHandlesCommandROnlyWhileControlRoomIsOpen() async throws {
        let core = try ControlRoomFixtureCore(summary: presentationFixture())
        let domain = "KiteTests.ControlRoom.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let model = ClientModel(defaults: defaults, core: core)
        let state = try core.snapshot()
        model.accept(state)

        let (view, window) = presentTranscriptFixture(WorkspaceView(
            model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}
        ))
        defer { window.close() }
        try await waitForLayout(view) { window.isKeyWindow }
        model.requestControlRoom()
        try await waitForLayout(view) { model.snapshot?.revision == state.revision + 1 }
        XCTAssertEqual(core.refreshCount, 1)
        XCTAssertNil(window.attachedSheet)

        // The snapshot advances before SwiftUI re-enables the refresh shortcut.
        // Let the next layout commit and the page's asynchronous focus handoff finish.
        let back = try XCTUnwrap(nativeView(NSButton.self, in: view) { $0.accessibilityIdentifier() == "workspace-page-back" })
        try await waitForLayout(view, describing: "Control Room did not acquire keyboard focus") {
            NSApp.keyWindow === window && window.firstResponder === back
        }
        try await Task.sleep(for: .milliseconds(100))
        view.layoutSubtreeIfNeeded()
        @MainActor func sendRefresh() throws {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "r", charactersIgnoringModifiers: "r",
                isARepeat: false, keyCode: 15
            )))
        }
        try sendRefresh()
        try await waitForLayout(view, describing: "Command-R did not refresh the active Control Room") {
            model.snapshot?.revision == state.revision + 2
        }
        XCTAssertEqual(core.refreshCount, 2)

        back.performClick(nil)
        try await waitForLayout(view) { back.window == nil && NSApp.keyWindow === window }
        try sendRefresh()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(core.refreshCount, 2)
    }

    private func usage(updated: Int64? = 1_000) -> AccountUsageInfo {
        let bucket = UsageBucketInfo(
            id: "codex", name: "Codex",
            primary: UsageWindowInfo(remainingPercent: 73, durationMins: 300, resetsAt: 9_000),
            secondary: UsageWindowInfo(remainingPercent: 52, durationMins: 10_080, resetsAt: 18_000),
            credits: UsageCreditsInfo(hasCredits: true, unlimited: false, balance: "42"),
            limitReached: false, spendControlReached: false
        )
        return AccountUsageInfo(status: .ready, unavailable: .none, loading: false, stale: false,
                                plan: "pro", buckets: [bucket], ordinaryUsageAllowed: true,
                                resetCredits: UsageResetCreditsInfo(availableCount: 2, earliestExpiresAt: 19_000, expiryComplete: true),
                                updatedMs: updated)
    }

    private func claudePlan() -> AccountUsageInfo {
        AccountUsageInfo(status: .unavailable, unavailable: .noData, loading: false, stale: false, plan: "max",
                         buckets: [], ordinaryUsageAllowed: nil, resetCredits: nil, updatedMs: nil)
    }

    private func row(_ provider: String, _ usage: AccountUsageInfo, label: String? = nil) -> ProviderAccountUsageInfo {
        ProviderAccountUsageInfo(provider: provider, accountLabel: label, usage: usage)
    }

    private func host(_ id: String, _ rows: [ProviderAccountUsageInfo], status: HostAccountUsageStatus = .ready) -> ControlRoomHostSummaryInfo {
        ControlRoomHostSummaryInfo(hostId: id, hostLabel: "fixture-\(id)", address: "\(id).example",
                                   connection: status == .offline ? .disconnected : .connected, terminalBackend: .herdrCore,
                                   activeSessions: 3, workingSessions: 1, blockedSessions: 1, pendingActionCount: 1, unreadCount: 1,
                                   placementScore: 91, telemetry: nil, accountUsageStatus: status, providersUsage: rows, usageUpdatedMs: nil)
    }

    private func presentationFixture() -> ControlRoomSummaryInfo {
        let now = Int64(Date.now.timeIntervalSince1970)
        var codex = usage(updated: (now - 40) * 1_000)
        codex.buckets[0].primary?.resetsAt = now + 3_600
        codex.buckets[0].secondary?.resetsAt = now + 120_000
        codex.resetCredits?.earliestExpiresAt = now + 200_000
        var codexSecond = codex
        codexSecond.updatedMs = (now - 20) * 1_000

        var antigravity = AccountUsageInfo(status: .ready, unavailable: .none, loading: false, stale: false,
                                          plan: "Google AI Pro", buckets: [], ordinaryUsageAllowed: nil,
                                          resetCredits: nil, updatedMs: (now - 20) * 1_000)
        antigravity.buckets = [
            UsageBucketInfo(id: "gemini", name: "Gemini", primary: UsageWindowInfo(remainingPercent: 65, durationMins: 300, resetsAt: now + 2_700),
                            secondary: nil, credits: nil, limitReached: false, spendControlReached: false),
            UsageBucketInfo(id: "3p", name: nil, primary: UsageWindowInfo(remainingPercent: 38, durationMins: 300, resetsAt: now + 3_000),
                            secondary: nil, credits: nil, limitReached: false, spendControlReached: false)
        ]
        var claude = claudePlan()
        claude.updatedMs = (now - 20) * 1_000
        var primary = host("a", [row("codex", codex, label: "team"), row("antigravity", antigravity)])
        primary.telemetry = ControlRoomTelemetryInfo(
            available: true, sampledAtMs: UInt64(now * 1_000), cpuPercent: 24.5, memoryUsedBytes: 16 * 1_073_741_824,
            memoryTotalBytes: 64 * 1_073_741_824, agentMemoryUsedBytes: 4 * 1_073_741_824,
            agentMemoryLimitBytes: 24 * 1_073_741_824, memoryPressure: .normal, canStartAgents: true,
            cpuTempC: 58, gpuPercent: 12, gpuTempC: 45, packagePowerWatts: 32.5, profileLabel: "balanced"
        )
        var secondary = host("b", [row("codex", codexSecond, label: "team"), row("claude", claude)])
        secondary.terminalBackend = .none
        var disconnected = host("c", [], status: .offline)
        disconnected.activeSessions = 0
        disconnected.workingSessions = 0
        disconnected.blockedSessions = 0
        disconnected.pendingActionCount = 0
        disconnected.placementScore = nil
        return ControlRoomSummaryInfo(connectedHosts: 2, totalHosts: 3, workingSessions: 2, blockedSessions: 2,
                                      pendingActionCount: 2, unreadCount: 3, recommendedHostId: primary.hostId,
                                      hosts: [primary, secondary, disconnected])
    }

    @MainActor
    private func capture(_ content: ControlRoomView, name: String, width: CGFloat, height: CGFloat) async throws {
        let view = NSHostingView(rootView: content
            .frame(width: width, height: height)
            .background(Color(nsColor: .windowBackgroundColor))
            .preferredColorScheme(.dark))
        let window = NSWindow(contentRect: NSRect(x: -2_000, y: -2_000, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        XCTAssertGreaterThanOrEqual(bitmap.pixelsWide, Int(width))
        XCTAssertGreaterThanOrEqual(bitmap.pixelsHigh, Int(height))

        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/presentation", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(to: folder.appendingPathComponent("\(name).png"), options: .atomic)
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private final class ControlRoomFixtureCore: KiteCore, @unchecked Sendable {
    private let lock = NSLock()
    private var state: CoreSnapshot
    private var recordedRefreshes = 0

    init(summary: ControlRoomSummaryInfo) throws {
        let core = try KiteCore(secretStore: ControlRoomFixtureSecrets(), observer: ControlRoomFixtureObserver())
        var state = try core.snapshot()
        state.controlRoom = summary
        self.state = state
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError("Control Room fixtures are handle-less") }
    var refreshCount: Int { lock.withLock { recordedRefreshes } }
    override func snapshot() throws -> CoreSnapshot { lock.withLock { state } }
    override func refreshControlRoom() async throws -> ControlRoomSummaryInfo {
        lock.withLock {
            recordedRefreshes += 1
            state.revision += 1
            return state.controlRoom
        }
    }
    override func notifications() -> [AgentNoticeInfo] { [] }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}
    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        ConversationDeltaInfo(context: context, revision: revision, reset: false, edits: [])
    }
}

private final class ControlRoomFixtureSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Control Room fixtures never create identities")
    }
}

private final class ControlRoomFixtureObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}
