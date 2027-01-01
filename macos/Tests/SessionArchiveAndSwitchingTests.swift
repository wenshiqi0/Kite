import AppKit
import SwiftUI
import XCTest
@testable import Kite

final class SessionArchiveAndSwitchingTests: XCTestCase {
    // MARK: - 1. Pure visible-list nextCandidate calculation

    func testNextSessionAfterRemovingCoversSingleMultiHostFilterGroupingAndExclusions() {
        let h1s1 = WorkspaceSessionKey(hostId: "h1", sessionId: "s1")
        let h1s2 = WorkspaceSessionKey(hostId: "h1", sessionId: "s2")
        let h2s1 = WorkspaceSessionKey(hostId: "h2", sessionId: "s1")
        let h2s2 = WorkspaceSessionKey(hostId: "h2", sessionId: "s2")

        // Middle item -> selects next item.
        XCTAssertEqual(
            SessionIslandList.nextSessionAfterRemoving(h1s1, in: [h1s1, h1s2, h2s1]),
            h1s2
        )
        // Cross-host transition when archiving last item on h1 while h2 follows.
        XCTAssertEqual(
            SessionIslandList.nextSessionAfterRemoving(h1s2, in: [h1s1, h1s2, h2s1]),
            h2s1
        )
        // Last item -> falls back to previous visible item.
        XCTAssertEqual(
            SessionIslandList.nextSessionAfterRemoving(h2s1, in: [h1s1, h1s2, h2s1]),
            h1s2
        )
        // Single remaining item -> nil.
        XCTAssertNil(
            SessionIslandList.nextSessionAfterRemoving(h1s1, in: [h1s1])
        )
        // Skips keys already archiving in `excluding`.
        XCTAssertEqual(
            SessionIslandList.nextSessionAfterRemoving(h1s1, in: [h1s1, h1s2, h2s1, h2s2], excluding: [h1s2]),
            h2s1
        )
        // Skips excluded trailing items and falls back to previous eligible item.
        XCTAssertEqual(
            SessionIslandList.nextSessionAfterRemoving(h1s2, in: [h1s1, h1s2, h2s1], excluding: [h2s1]),
            h1s1
        )
        // All other rows excluded -> nil.
        XCTAssertNil(
            SessionIslandList.nextSessionAfterRemoving(h1s1, in: [h1s1, h1s2], excluding: [h1s2])
        )
        // Removing a key hidden by active filter/search -> picks first eligible visible key.
        XCTAssertEqual(
            SessionIslandList.nextSessionAfterRemoving(h1s1, in: [h2s1, h2s2], excluding: [h2s1]),
            h2s2
        )
    }

    func testNextSessionRespectsVisibleFilteredSearchedAndProjectGroupedOrder() throws {
        let base = try makeMultiHostSnapshot()
        // Filter to codex only -> h1/s1 (repo-alpha), h2/s1 (repo-beta), h1/s3 (repo-alpha).
        let codexList = SessionIslandList(
            snapshot: base,
            archived: false,
            provider: "codex",
            search: "",
            providerName: HarnessIcon.name(for:),
            hostMatches: { host, query in host.host.localizedCaseInsensitiveContains(query) }
        )
        let flatRows = codexList.rows(for: .all)
        XCTAssertEqual(
            flatRows.map(\.id),
            [
                WorkspaceSessionKey(hostId: "h1", sessionId: "s1"),
                WorkspaceSessionKey(hostId: "h2", sessionId: "s1"),
                WorkspaceSessionKey(hostId: "h1", sessionId: "s3")
            ]
        )
        // When project-grouped, repo-alpha groups h1/s1 + h1/s3 together before repo-beta (h2/s1).
        let grouped = SessionProjectGrouper.group(
            flatRows,
            otherTitle: tr("project_group_other"),
            workspaceOf: { $0.session.gitWorkspace }
        )
        let groupedKeys = grouped.flatMap(\.rows).map(\.id)
        XCTAssertEqual(
            groupedKeys,
            [
                WorkspaceSessionKey(hostId: "h1", sessionId: "s1"),
                WorkspaceSessionKey(hostId: "h1", sessionId: "s3"),
                WorkspaceSessionKey(hostId: "h2", sessionId: "s1")
            ]
        )
        XCTAssertEqual(
            SessionIslandList.nextSessionAfterRemoving(
                WorkspaceSessionKey(hostId: "h1", sessionId: "s1"),
                in: groupedKeys
            ),
            WorkspaceSessionKey(hostId: "h1", sessionId: "s3")
        )
        // Removing last item of repo-alpha advances into repo-beta on h2.
        XCTAssertEqual(
            SessionIslandList.nextSessionAfterRemoving(
                WorkspaceSessionKey(hostId: "h1", sessionId: "s3"),
                in: groupedKeys
            ),
            WorkspaceSessionKey(hostId: "h2", sessionId: "s1")
        )
    }

    // MARK: - 2. Optimistic archive, rollback on failure, and per-key deduplication

    @MainActor
    func testOptimisticArchiveUpdatesListImmediatelyDeduplicatesSameKeyAndRollsBackOnFailure() async throws {
        let state = try makeMultiHostSnapshot()
        let core = ArchiveSwitchFixtureCore(state)
        let model = ClientModel(core: core)
        core.onStateChanged = { snap in
            Task { @MainActor in model.accept(snap) }
        }
        model.accept(state)

        let keyA = WorkspaceSessionKey(hostId: "h1", sessionId: "s1")
        let keyB = WorkspaceSessionKey(hostId: "h1", sessionId: "s2")

        let archiveStarted = XCTestExpectation(description: "archive A entered FFI")
        core.holdArchive(for: keyA, started: archiveStarted, result: .failure(KiteError.Connection(details: "ssh reset")))

        let task1 = try XCTUnwrap(model.startArchiveSession(keyA, archived: true))
        // Duplicate archive for the SAME key while in flight must be deduplicated.
        XCTAssertNil(model.startArchiveSession(keyA, archived: true))
        // Synchronously (<16ms) hides keyA from active list via pendingArchiveOverrides without setting global model.busy.
        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.isArchiving(keyA))
        XCTAssertEqual(model.pendingArchiveOverrides[keyA], true)

        let optimisticActive = SessionIslandList(
            snapshot: model.snapshot,
            archived: false,
            provider: nil,
            search: "",
            archiveOverrides: model.pendingArchiveOverrides,
            providerName: HarnessIcon.name(for:),
            hostMatches: model.hostMatches
        )
        XCTAssertFalse(optimisticActive.rows(for: .all).map(\.id).contains(keyA))
        XCTAssertTrue(optimisticActive.rows(for: .all).map(\.id).contains(keyB))

        // Different keyB can still archive concurrently without being blocked by keyA.
        let taskB = try XCTUnwrap(model.startArchiveSession(keyB, archived: true))
        let outcomeB = await taskB.value
        XCTAssertEqual(outcomeB, .completed)
        XCTAssertFalse(model.isArchiving(keyB))
        XCTAssertNil(model.pendingArchiveOverrides[keyB])
        XCTAssertEqual(keyB.session(in: model.snapshot)?.archived, true)

        await fulfillment(of: [archiveStarted], timeout: 2)
        core.releaseArchive(for: keyA)
        let outcomeA = await task1.value
        guard case .failed = outcomeA else {
            return XCTFail("Expected failed outcome for keyA, got \(outcomeA)")
        }

        // Failure rolls back optimistic override, clears archivingKeys, and reports error + toast.
        XCTAssertFalse(model.isArchiving(keyA))
        XCTAssertNil(model.pendingArchiveOverrides[keyA])
        XCTAssertEqual(keyA.session(in: model.snapshot)?.archived, false)
        XCTAssertNotNil(model.nativeError)
        XCTAssertEqual(model.workspaceToast, tr("archive_session_failed"))
        XCTAssertEqual(core.archiveCalls.filter { $0.0 == keyA }.count, 1)
    }

    @MainActor
    func testArchiveSessionTimeoutRefreshesSnapshotRollsBackOptimisticStateAndAllowsRetry() async throws {
        let state = try makeMultiHostSnapshot()
        let core = ArchiveSwitchFixtureCore(state)
        let model = ClientModel(core: core)
        model.archiveSessionTimeout = .milliseconds(80)
        model.accept(state)

        let keyA = WorkspaceSessionKey(hostId: "h1", sessionId: "s1")
        let hungStarted = XCTestExpectation(description: "hung archive A entered FFI")
        core.hangArchiveForever(for: keyA, started: hungStarted)

        let task = try XCTUnwrap(model.startArchiveSession(keyA, archived: true))
        XCTAssertTrue(model.isArchiving(keyA))
        XCTAssertEqual(model.pendingArchiveOverrides[keyA], true)
        await fulfillment(of: [hungStarted], timeout: 2)

        let outcome = await task.value
        XCTAssertEqual(outcome, .timedOut)
        XCTAssertFalse(model.isArchiving(keyA), "Timeout must clear archivingKeys so keyA is never stuck")
        XCTAssertNil(model.pendingArchiveOverrides[keyA], "Timeout must roll back pendingArchiveOverrides")
        XCTAssertEqual(keyA.session(in: model.snapshot)?.archived, false)
        XCTAssertEqual(model.workspaceToast, tr("archive_session_timed_out"))
        XCTAssertEqual(model.nativeError, tr("archive_session_timed_out"))

        // Retrying archive on keyA succeeds cleanly after timeout recovery.
        core.clearHungArchive(for: keyA)
        let retryOutcome = await model.archiveSession(keyA, archived: true)
        XCTAssertEqual(retryOutcome, .completed)
        XCTAssertFalse(model.isArchiving(keyA))
        XCTAssertNil(model.pendingArchiveOverrides[keyA])
        XCTAssertEqual(keyA.session(in: model.snapshot)?.archived, true)
    }

    // MARK: - 3. Clicking B during archive A (latest-wins, no overwrite, C works afterward)

    @MainActor
    func testClickingSessionBDuringArchiveASwitchesImmediatelyAndNeverLocksSubsequentClicks() async throws {
        let state = try makeMultiHostSnapshot()
        let core = ArchiveSwitchFixtureCore(state)
        let model = ClientModel(core: core)
        core.onStateChanged = { snap in
            Task { @MainActor in model.accept(snap) }
        }
        model.accept(state)

        let keyA = WorkspaceSessionKey(hostId: "h1", sessionId: "s1")
        let keyB = WorkspaceSessionKey(hostId: "h2", sessionId: "s1")
        let keyC = WorkspaceSessionKey(hostId: "h1", sessionId: "s3")

        let archiveStarted = XCTestExpectation(description: "archive A in flight")
        core.holdArchive(for: keyA, started: archiveStarted, result: .success(()))

        let controls = SessionIslandControls()
        controls.presentation = .interactive
        let workspace = WorkspaceView(
            model: model,
            openDesktop: {},
            openLocalHost: {},
            openSettings: {},
            island: controls
        )
        let (window, view) = mount(workspace, size: NSSize(width: 444, height: 560))
        defer { window.close() }

        // Open conversation A first.
        model.requestShowActiveConversation()
        try await wait(for: "conversation A visible") {
            view.layoutSubtreeIfNeeded()
            return model.isViewingConversation && model.selectedSessionKey == keyA
        }

        // Trigger archive on A from the chat header menu.
        let menuButton = try XCTUnwrap(popup("chat-session-actions", in: view))
        let menu = try XCTUnwrap(menuButton.menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        let archiveItem = try XCTUnwrap(menu.item(withTitle: tr("archive_action")))
        let action = try XCTUnwrap(archiveItem.action)
        XCTAssertTrue(NSApp.sendAction(action, to: archiveItem.target, from: archiveItem))

        await fulfillment(of: [archiveStarted], timeout: 2)
        // Archive A is still in flight; model.busy must remain false and optimistic override is active.
        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.isArchiving(keyA))

        // While archive A is still in flight, user explicitly navigates to session B (cross-host).
        model.requestNavigation(hostId: keyB.hostId, sessionId: keyB.sessionId)
        try await wait(for: "session B opened while archive A in flight") {
            view.layoutSubtreeIfNeeded()
            return model.selectedSessionKey == keyB && model.isViewingConversation
        }

        // Now archive A completes (and even clears h1 selection in core); it must NOT overwrite B or kick back to list!
        core.releaseArchive(for: keyA)
        try await wait(for: "archive A finished") {
            view.layoutSubtreeIfNeeded()
            return !model.isArchiving(keyA)
        }
        try await Task.sleep(for: .milliseconds(60))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(model.selectedSessionKey, keyB, "Completing archive A must never overwrite user's switch to B")
        XCTAssertTrue(model.isViewingConversation, "Completing archive A must never return to list after switching to B")
        XCTAssertFalse(model.busy)

        // Subsequent click/navigation to session C works immediately (never permanently locked).
        model.requestNavigation(hostId: keyC.hostId, sessionId: keyC.sessionId)
        try await wait(for: "session C opened after archive A finished") {
            view.layoutSubtreeIfNeeded()
            return model.selectedSessionKey == keyC && model.isViewingConversation
        }
        XCTAssertFalse(model.busy)
    }

    // MARK: - 4. Open session timeout & backToSessions self-healing

    @MainActor
    func testOpenSessionTimeoutSelfHealsAndAllowsSubsequentSwitch() async throws {
        let state = try makeMultiHostSnapshot()
        let core = ArchiveSwitchFixtureCore(state)
        let model = ClientModel(core: core)
        model.openSessionTimeout = .milliseconds(80)
        model.accept(state)

        let keyB = WorkspaceSessionKey(hostId: "h1", sessionId: "s2")
        let keyC = WorkspaceSessionKey(hostId: "h2", sessionId: "s1")

        // Simulate a hung openWorkspaceSession on B that never returns.
        core.hangOpenForever(for: keyB)
        let outcomeB = await model.openSessionWithOutcome(keyB)
        XCTAssertEqual(outcomeB, .timedOut)
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.activeOpeningSession)

        // Clicking C immediately succeeds after B timed out.
        let outcomeC = await model.openSessionWithOutcome(keyC)
        XCTAssertEqual(outcomeC, .opened)
        XCTAssertEqual(model.selectedSessionKey, keyC)
        XCTAssertFalse(model.busy)
    }

    @MainActor
    func testBackToSessionsCancelsHungOpenAndAllowsImmediateSwitchToC() async throws {
        let state = try makeMultiHostSnapshot()
        let core = ArchiveSwitchFixtureCore(state)
        let model = ClientModel(core: core)
        model.openSessionTimeout = .seconds(10)
        model.accept(state)

        let keyB = WorkspaceSessionKey(hostId: "h1", sessionId: "s2")
        let keyC = WorkspaceSessionKey(hostId: "h2", sessionId: "s1")

        let openBStarted = XCTestExpectation(description: "hung open B started")
        core.hangOpenForever(for: keyB, started: openBStarted)

        let controls = SessionIslandControls()
        controls.presentation = .interactive
        let workspace = WorkspaceView(
            model: model,
            openDesktop: {},
            openLocalHost: {},
            openSettings: {},
            island: controls
        )
        let (window, view) = mount(workspace, size: NSSize(width: 444, height: 560))
        defer { window.close() }

        // Start opening B via WorkspaceView (which shows the opening spinner).
        view.layoutSubtreeIfNeeded()
        model.requestNavigation(hostId: keyB.hostId, sessionId: keyB.sessionId)
        await fulfillment(of: [openBStarted], timeout: 2)
        try await Task.sleep(for: .milliseconds(50))
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(model.busy, "Slow open must not lock global model.busy")
        XCTAssertEqual(model.activeOpeningSession, keyB)

        // User clicks `<` Back to sessions while B is hung (top-left of compact 2-row header: x=29, down=21).
        if accessibilityElement("workspace-back-to-sessions", in: view)?.accessibilityPerformPress() != true {
            let y = view.isFlipped ? view.bounds.minY + 21 : view.bounds.maxY - 21
            let point = view.convert(NSPoint(x: view.bounds.minX + 29, y: y), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 0
                ))
                window.sendEvent(event)
            }
        }
        try await wait(for: "backToSessions cancels hung open") {
            view.layoutSubtreeIfNeeded()
            return model.activeOpeningSession == nil
        }
        XCTAssertFalse(model.busy)

        // User now switches to C -> succeeds immediately!
        model.requestNavigation(hostId: keyC.hostId, sessionId: keyC.sessionId)
        try await wait(for: "switch to C after backToSessions") {
            view.layoutSubtreeIfNeeded()
            return model.selectedSessionKey == keyC && model.isViewingConversation
        }
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.activeOpeningSession)
    }

    @MainActor
    func testBackgroundSelectionPreemptingInFlightOpenClearsWorkspaceOpeningAndAllowsReopeningSameSession() async throws {
        let state = try makeMultiHostSnapshot()
        let core = ArchiveSwitchFixtureCore(state)
        let model = ClientModel(core: core)
        model.openSessionTimeout = .seconds(10)
        model.accept(state)

        let keyX = WorkspaceSessionKey(hostId: "h1", sessionId: "s2")
        let keyOther = WorkspaceSessionKey(hostId: "h2", sessionId: "s1")
        let openXStarted = XCTestExpectation(description: "hung open X started in WorkspaceView")
        core.hangOpenForever(for: keyX, started: openXStarted)

        let controls = SessionIslandControls()
        controls.presentation = .interactive
        let workspace = WorkspaceView(
            model: model,
            openDesktop: {},
            openLocalHost: {},
            openSettings: {},
            island: controls
        )
        let (window, view) = mount(workspace, size: NSSize(width: 444, height: 560))
        defer { window.close() }

        // 1. Start opening X via WorkspaceView so WorkspaceView.opening == X.
        view.layoutSubtreeIfNeeded()
        model.requestNavigation(hostId: keyX.hostId, sessionId: keyX.sessionId)
        await fulfillment(of: [openXStarted], timeout: 2)
        try await Task.sleep(for: .milliseconds(40))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(model.activeOpeningSession, keyX)

        // 2. Preempt X via a newer open generation (e.g. background selection during archive):
        //    WorkspaceView.opening must NOT stay stuck on X!
        let bgGen = model.beginSessionOpen(for: keyOther)
        let bgOutcome = await model.openSessionWithOutcome(keyOther, generation: bgGen)
        XCTAssertEqual(bgOutcome, .opened)
        XCTAssertNil(model.activeOpeningSession)
        try await Task.sleep(for: .milliseconds(40))
        view.layoutSubtreeIfNeeded()

        // 3. Re-opening the exact same session X via WorkspaceView must succeed immediately
        //    (previously blocked forever when WorkspaceView.opening remained stuck on X).
        core.clearHungOpen(for: keyX)
        model.requestNavigation(hostId: keyX.hostId, sessionId: keyX.sessionId)
        try await wait(for: "reopening previously superseded session X succeeds") {
            view.layoutSubtreeIfNeeded()
            return model.selectedSessionKey == keyX && model.isViewingConversation
        }
        XCTAssertNil(model.activeOpeningSession)
        XCTAssertFalse(model.busy)
    }

    @MainActor
    func testArchivingSelectedConversationImmediatelySwitchesToNextVisibleSessionAndReturnsToListWhenLast() async throws {
        let state = try makeMultiHostSnapshot()
        let core = ArchiveSwitchFixtureCore(state)
        let model = ClientModel(core: core)
        core.onStateChanged = { snap in
            Task { @MainActor in model.accept(snap) }
        }
        model.accept(state)

        let keyA = WorkspaceSessionKey(hostId: "h1", sessionId: "s1")
        let keyNext = WorkspaceSessionKey(hostId: "h1", sessionId: "s2")

        let archiveStarted = XCTestExpectation(description: "archive A started while switching to next")
        core.holdArchive(for: keyA, started: archiveStarted, result: .success(()))

        let controls = SessionIslandControls()
        controls.presentation = .interactive
        let workspace = WorkspaceView(
            model: model,
            openDesktop: {},
            openLocalHost: {},
            openSettings: {},
            island: controls
        )
        let (window, view) = mount(workspace, size: NSSize(width: 444, height: 560))
        defer { window.close() }

        model.requestShowActiveConversation()
        try await wait(for: "conversation A visible") {
            view.layoutSubtreeIfNeeded()
            return model.isViewingConversation && model.selectedSessionKey == keyA
        }

        // Archive A from conversation header menu -> immediately switches to next visible row (h1/s2)
        // BEFORE remote archive A even finishes!
        let menuButton = try XCTUnwrap(popup("chat-session-actions", in: view))
        let menu = try XCTUnwrap(menuButton.menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        let archiveItem = try XCTUnwrap(menu.item(withTitle: tr("archive_action")))
        let action = try XCTUnwrap(archiveItem.action)
        XCTAssertTrue(NSApp.sendAction(action, to: archiveItem.target, from: archiveItem))

        await fulfillment(of: [archiveStarted], timeout: 2)
        try await wait(for: "immediate switch to next visible session h1/s2") {
            view.layoutSubtreeIfNeeded()
            return model.selectedSessionKey == keyNext && model.isViewingConversation
        }
        // Release remote archive A; selection stays on h1/s2.
        XCTAssertTrue(core.openCalls.isEmpty, "Archive auto-switch must go through archiveSession preferredNext, not an extra openWorkspaceSession")
        XCTAssertEqual(core.archiveCalls.first?.preferredNext, keyNext)
        core.releaseArchive(for: keyA)
        try await wait(for: "archive A completed") {
            view.layoutSubtreeIfNeeded()
            return !model.isArchiving(keyA)
        }
        XCTAssertEqual(model.selectedSessionKey, keyNext)
        XCTAssertTrue(model.isViewingConversation)
    }

    // MARK: - 4b. B-2: Single-generation preferredNext rollback vs user navigation

    @MainActor
    func testB2ArchiveFailureWithoutUserNavigationRestoresOriginalSessionAWithNoExtraOpen() async throws {
        let state = try makeMultiHostSnapshot()
        let core = ArchiveSwitchFixtureCore(state)
        let model = ClientModel(core: core)
        core.onStateChanged = { snap in
            Task { @MainActor in model.accept(snap) }
        }
        model.accept(state)

        let keyA = WorkspaceSessionKey(hostId: "h1", sessionId: "s1")
        let keyNext = WorkspaceSessionKey(hostId: "h1", sessionId: "s2")
        let archiveStarted = XCTestExpectation(description: "archive A with preferredNext entered FFI")
        core.holdArchive(for: keyA, started: archiveStarted, result: .failure(KiteError.Connection(details: "remote ssh failure")))

        let controls = SessionIslandControls()
        controls.presentation = .interactive
        let workspace = WorkspaceView(
            model: model,
            openDesktop: {},
            openLocalHost: {},
            openSettings: {},
            island: controls
        )
        let (window, view) = mount(workspace, size: NSSize(width: 444, height: 560))
        defer { window.close() }

        model.requestShowActiveConversation()
        try await wait(for: "conversation A visible") {
            view.layoutSubtreeIfNeeded()
            return model.isViewingConversation && model.selectedSessionKey == keyA
        }

        let openGenBeforeArchive = model.openGeneration
        let menuButton = try XCTUnwrap(popup("chat-session-actions", in: view))
        let menu = try XCTUnwrap(menuButton.menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        let archiveItem = try XCTUnwrap(menu.item(withTitle: tr("archive_action")))
        let action = try XCTUnwrap(archiveItem.action)
        XCTAssertTrue(NSApp.sendAction(action, to: archiveItem.target, from: archiveItem))

        await fulfillment(of: [archiveStarted], timeout: 2)
        // Optimistic switch to preferredNext happened inside Core's archive generation without extra openSession.
        try await wait(for: "optimistic switch to next visible session h1/s2") {
            view.layoutSubtreeIfNeeded()
            return model.selectedSessionKey == keyNext && model.isViewingConversation
        }
        XCTAssertEqual(model.openGeneration, openGenBeforeArchive, "Archive preferredNext must not bump openGeneration")
        XCTAssertTrue(core.openCalls.isEmpty, "Archive must not issue a separate openWorkspaceSession call")
        XCTAssertEqual(core.archiveCalls.first?.preferredNext, keyNext)

        // Remote archive fails with no user clicks -> Core restores selection back to A and unarchives A.
        core.releaseArchive(for: keyA)
        try await wait(for: "failed archive restores selection back to A") {
            view.layoutSubtreeIfNeeded()
            return !model.isArchiving(keyA) && model.selectedSessionKey == keyA
        }
        XCTAssertTrue(model.isViewingConversation)
        XCTAssertEqual(keyA.session(in: model.snapshot)?.archived, false)
        XCTAssertNil(model.pendingArchiveOverrides[keyA])
        XCTAssertEqual(model.workspaceToast, tr("archive_session_failed"))
        XCTAssertTrue(core.openCalls.isEmpty)
    }

    @MainActor
    func testB2ArchiveFailureAfterUserClicksSessionCKeepsSessionCAndRestoresSessionAInList() async throws {
        let state = try makeMultiHostSnapshot()
        let core = ArchiveSwitchFixtureCore(state)
        let model = ClientModel(core: core)
        core.onStateChanged = { snap in
            Task { @MainActor in model.accept(snap) }
        }
        model.accept(state)

        let keyA = WorkspaceSessionKey(hostId: "h1", sessionId: "s1")
        let keyNext = WorkspaceSessionKey(hostId: "h1", sessionId: "s2")
        let keyC = WorkspaceSessionKey(hostId: "h2", sessionId: "s1")
        let archiveStarted = XCTestExpectation(description: "archive A gated to fail")
        core.holdArchive(for: keyA, started: archiveStarted, result: .failure(KiteError.Connection(details: "remote ssh failure")))

        let controls = SessionIslandControls()
        controls.presentation = .interactive
        let workspace = WorkspaceView(
            model: model,
            openDesktop: {},
            openLocalHost: {},
            openSettings: {},
            island: controls
        )
        let (window, view) = mount(workspace, size: NSSize(width: 444, height: 560))
        defer { window.close() }

        model.requestShowActiveConversation()
        try await wait(for: "conversation A visible") {
            view.layoutSubtreeIfNeeded()
            return model.isViewingConversation && model.selectedSessionKey == keyA
        }

        let menuButton = try XCTUnwrap(popup("chat-session-actions", in: view))
        let menu = try XCTUnwrap(menuButton.menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        let archiveItem = try XCTUnwrap(menu.item(withTitle: tr("archive_action")))
        let action = try XCTUnwrap(archiveItem.action)
        XCTAssertTrue(NSApp.sendAction(action, to: archiveItem.target, from: archiveItem))

        await fulfillment(of: [archiveStarted], timeout: 2)
        try await wait(for: "optimistic switch to next visible session h1/s2") {
            view.layoutSubtreeIfNeeded()
            return model.selectedSessionKey == keyNext && model.isViewingConversation
        }

        // User explicitly clicks cross-host session C while archive A is still in flight.
        model.requestNavigation(hostId: keyC.hostId, sessionId: keyC.sessionId)
        try await wait(for: "user switched to session C") {
            view.layoutSubtreeIfNeeded()
            return model.selectedSessionKey == keyC && model.isViewingConversation
        }
        XCTAssertEqual(core.openCalls, [keyC])

        // Remote archive A fails -> A is restored unarchived in list, but selection STAYS on C!
        core.releaseArchive(for: keyA)
        try await wait(for: "archive A failure settled") {
            view.layoutSubtreeIfNeeded()
            return !model.isArchiving(keyA)
        }
        try await Task.sleep(for: .milliseconds(50))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(model.selectedSessionKey, keyC, "Failed archive A must NEVER yank user back from C to A")
        XCTAssertTrue(model.isViewingConversation)
        XCTAssertEqual(keyA.session(in: model.snapshot)?.archived, false)
        XCTAssertNil(model.pendingArchiveOverrides[keyA])
        XCTAssertEqual(model.workspaceToast, tr("archive_session_failed"))
    }

    @MainActor
    func testB2ArchiveLastVisibleSessionFailureReturnsToListThenCleanlyRestoresUnarchived() async throws {
        var state = try makeMultiHostSnapshot()
        // Keep only a single active session (h1/s1) so nextCandidate == nil.
        let onlySession = try XCTUnwrap(state.hostConnections[0].sessions.first(where: { $0.id == "s1" }))
        state.hostConnections[0].sessions = [onlySession]
        state.hostConnections[1].sessions = []
        state.sessions = [onlySession]
        state.workspaceSessionOrder = [WorkspaceSessionKey(hostId: "h1", sessionId: "s1")]

        let core = ArchiveSwitchFixtureCore(state)
        let model = ClientModel(core: core)
        core.onStateChanged = { snap in
            Task { @MainActor in model.accept(snap) }
        }
        model.accept(state)

        let keyA = WorkspaceSessionKey(hostId: "h1", sessionId: "s1")
        let archiveStarted = XCTestExpectation(description: "archive last session gated to fail")
        core.holdArchive(for: keyA, started: archiveStarted, result: .failure(KiteError.Connection(details: "remote failure")))

        let controls = SessionIslandControls()
        controls.presentation = .interactive
        let workspace = WorkspaceView(
            model: model,
            openDesktop: {},
            openLocalHost: {},
            openSettings: {},
            island: controls
        )
        let (window, view) = mount(workspace, size: NSSize(width: 444, height: 560))
        defer { window.close() }

        model.requestShowActiveConversation()
        try await wait(for: "conversation A visible") {
            view.layoutSubtreeIfNeeded()
            return model.isViewingConversation && model.selectedSessionKey == keyA
        }

        let menuButton = try XCTUnwrap(popup("chat-session-actions", in: view))
        let menu = try XCTUnwrap(menuButton.menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        let archiveItem = try XCTUnwrap(menu.item(withTitle: tr("archive_action")))
        let action = try XCTUnwrap(archiveItem.action)
        XCTAssertTrue(NSApp.sendAction(action, to: archiveItem.target, from: archiveItem))

        await fulfillment(of: [archiveStarted], timeout: 2)
        // With nextCandidate == nil, UI immediately returns to list and passes preferredNext == nil.
        try await wait(for: "returned to list when archiving last visible session") {
            view.layoutSubtreeIfNeeded()
            return !model.isViewingConversation
        }
        XCTAssertNil(core.archiveCalls.first?.preferredNext)
        XCTAssertTrue(core.openCalls.isEmpty)

        // Remote archive fails -> A is cleanly restored unarchived and reappears in active list.
        core.releaseArchive(for: keyA)
        try await wait(for: "failed archive cleans up optimistic override") {
            view.layoutSubtreeIfNeeded()
            return !model.isArchiving(keyA)
        }
        XCTAssertNil(model.pendingArchiveOverrides[keyA])
        XCTAssertEqual(keyA.session(in: model.snapshot)?.archived, false)
        XCTAssertEqual(model.selectedSessionKey, keyA)
        let activeList = SessionIslandList(
            snapshot: model.snapshot,
            archived: false,
            provider: nil,
            search: "",
            archiveOverrides: model.pendingArchiveOverrides,
            providerName: HarnessIcon.name(for:),
            hostMatches: model.hostMatches
        )
        XCTAssertEqual(activeList.rows(for: .all).map(\.id), [keyA])
    }

    // MARK: - 5. returnToListIfEmpty handles archived sessions

    func testShouldReturnToListHandlesNilAndArchivedSessions() {
        let activeSession = SessionInfo(
            id: "s1", provider: "codex", title: "Active", preview: "", cwd: nil,
            archived: false, updatedMs: 1, agentId: "a1", status: "idle",
            recorded: true, subagents: [], subagentsError: false
        )
        var archivedSession = activeSession
        archivedSession.archived = true

        // Nil selected session -> return to list unless actively opening.
        XCTAssertTrue(WorkspaceView.shouldReturnToList(
            selectedSession: nil, isSelectedSessionArchived: false, showArchived: false, isOpeningSession: false
        ))
        XCTAssertFalse(WorkspaceView.shouldReturnToList(
            selectedSession: nil, isSelectedSessionArchived: false, showArchived: false, isOpeningSession: true
        ))

        // Active selected session -> stay in conversation.
        XCTAssertFalse(WorkspaceView.shouldReturnToList(
            selectedSession: activeSession, isSelectedSessionArchived: false, showArchived: false, isOpeningSession: false
        ))

        // Archived selected session while browsing active list -> return to list!
        XCTAssertTrue(WorkspaceView.shouldReturnToList(
            selectedSession: archivedSession, isSelectedSessionArchived: true, showArchived: false, isOpeningSession: false
        ))
        // Optimistically archived selected session while browsing active list -> return to list!
        XCTAssertTrue(WorkspaceView.shouldReturnToList(
            selectedSession: activeSession, isSelectedSessionArchived: true, showArchived: false, isOpeningSession: false
        ))

        // Archived selected session while explicitly in Archived view -> stay in conversation.
        XCTAssertFalse(WorkspaceView.shouldReturnToList(
            selectedSession: archivedSession, isSelectedSessionArchived: true, showArchived: true, isOpeningSession: false
        ))

        // Actively opening next session -> do not yank back to list.
        XCTAssertFalse(WorkspaceView.shouldReturnToList(
            selectedSession: archivedSession, isSelectedSessionArchived: true, showArchived: false, isOpeningSession: true
        ))
    }

    // MARK: - 6. Off-MainActor synchronizeConversation generation safety

    @MainActor
    func testAsyncSynchronizeConversationDiscardsStaleDeltaOnRapidSwitch() async throws {
        var stateA = try makeMultiHostSnapshot()
        stateA.conversationAvailable = true
        stateA.conversationContext = "h1/s1"
        stateA.conversationRevision = 1

        let core = ArchiveSwitchFixtureCore(stateA)
        let deltaAStarted = XCTestExpectation(description: "conversationSince A started on background thread")
        core.setConversationItems(for: "h1/s1", items: [
            ItemInfo(id: "stale-a", role: .assistant, blocks: [.text(text: "Stale A")], intermediate: false, origin: nil)
        ])
        core.setConversationItems(for: "h2/s1", items: [
            ItemInfo(id: "fresh-b", role: .assistant, blocks: [.text(text: "Fresh B")], intermediate: false, origin: nil)
        ])
        core.holdConversationSync(for: "h1/s1", started: deltaAStarted)

        let model = ClientModel(core: core)
        model.accept(stateA)
        await fulfillment(of: [deltaAStarted], timeout: 2)
        // Confirm conversationSince ran off the main thread.
        XCTAssertFalse(core.lastConversationSyncWasMainThread)

        // Rapidly switch to h2/s1 before h1/s1 finishes.
        var stateB = stateA
        stateB.revision += 1
        stateB.selectedHost = "h2"
        stateB.selectedSession = "s1"
        stateB.conversationContext = "h2/s1"
        stateB.conversationRevision = 1
        core.setSnapshot(stateB)
        model.accept(stateB)

        try await wait(for: "fresh B entries applied") {
            model.chatEntries.map(\.id) == [.message("fresh-b")]
        }

        // Now release stale h1/s1 background call -> must NOT overwrite h2/s1!
        core.releaseConversationSync(for: "h1/s1")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.chatEntries.map(\.id), [.message("fresh-b")])
    }

    @MainActor
    func testB6SlowInitialConversationSyncSurvivesContinuousSameSessionSnapshotsWithoutCancellation() async throws {
        var stateA = try makeMultiHostSnapshot()
        stateA.conversationAvailable = true
        stateA.conversationContext = "h1/s1"
        stateA.conversationRevision = 1

        let core = ArchiveSwitchFixtureCore(stateA)
        core.setConversationItems(for: "h1/s1", items: [
            ItemInfo(id: "a-1", role: .assistant, blocks: [.text(text: "Session A")], intermediate: false, origin: nil)
        ], revision: 1)
        core.setConversationItems(for: "h1/s2", items: [
            ItemInfo(id: "b-1", role: .assistant, blocks: [.text(text: "Initial B")], intermediate: false, origin: nil)
        ], revision: 1)
        // Simulate a slow (140ms) initial conversationSince read for session B.
        core.setConversationSyncDelay(for: "h1/s2", delayMs: 140)

        let model = ClientModel(core: core)
        model.accept(stateA)
        try await wait(for: "session A loaded") {
            model.chatEntries.map(\.id) == [.message("a-1")]
        }
        core.clearConversationSyncCalls()

        // Switch to session B: starts the slow initial conversationSince(context: "h1/s2", revision: 0).
        var snapB = stateA
        snapB.revision = 10
        snapB.selectedHost = "h1"
        snapB.selectedSession = "s2"
        snapB.selectedAgent = "a2"
        snapB.conversationContext = "h1/s2"
        snapB.conversationRevision = 1
        core.setSnapshot(snapB)
        model.accept(snapB)

        // While initial read (140ms) is in flight, fire continuous snapshots for the SAME session B every 20ms:
        // 2 duplicate-revision snapshots + 2 newer-revision snapshots (same conversationRevision)
        // + 2 newer-revision snapshots advancing conversationRevision to 2.
        for step in 1...6 {
            try await Task.sleep(for: .milliseconds(20))
            if step <= 2 {
                // Same-or-older snapshot revision while initial sync is in flight.
                model.accept(snapB)
            } else if step <= 4 {
                snapB.revision += 1
                core.setSnapshot(snapB)
                model.accept(snapB)
            } else {
                snapB.revision += 1
                snapB.conversationRevision = 2
                core.setConversationItems(for: "h1/s2", items: [
                    ItemInfo(id: "b-1", role: .assistant, blocks: [.text(text: "Initial B")], intermediate: false, origin: nil),
                    ItemInfo(id: "b-2", role: .assistant, blocks: [.text(text: "Follow-up B")], intermediate: false, origin: nil)
                ], revision: 2)
                core.setConversationSyncDelay(for: "h1/s2", delayMs: 0)
                core.setSnapshot(snapB)
                model.accept(snapB)
            }
        }

        // Initial load must NEVER have been cancelled/restarted; transcript renders B cleanly and converges to rev 2!
        try await wait(for: "session B transcript converges to rev 2") {
            model.chatEntries.map(\.id) == [.message("b-1"), .message("b-2")] && model.messageRevision == 2
        }
        let bCalls = core.conversationSyncCalls.filter { $0.context == "h1/s2" }
        let initialResetCalls = bCalls.filter { $0.revision == 0 }
        XCTAssertEqual(
            initialResetCalls.count,
            1,
            "Continuous same-session snapshots must not cancel and restart the in-flight initial conversationSince read; calls=\(bCalls)"
        )
        XCTAssertLessThanOrEqual(bCalls.count, 2, "Expected at most 1 initial load + 1 coalesced incremental sync; calls=\(bCalls)")
    }

    // MARK: - Helpers

    private func makeMultiHostSnapshot() throws -> CoreSnapshot {
        let base = try KiteCore(secretStore: ArchiveTestSecrets(), observer: ArchiveTestObserver())
        var state = try base.snapshot()
        state.revision = 1
        state.initialized = true
        state.connection = .connected

        let h1 = HostRecord(id: "h1", host: "studio.local", port: 22, username: "dev",
                            terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        let h2 = HostRecord(id: "h2", host: "mini.local", port: 22, username: "dev",
                            terminalPath: nil, streamHost: nil, sunshinePort: 47989)

        let alpha = GitWorkspaceInfo(repoName: "repo-alpha", repoRoot: "/work/alpha", branch: "main",
                                     linked: false, writeLocked: false)
        let beta = GitWorkspaceInfo(repoName: "repo-beta", repoRoot: "/work/beta", branch: "main",
                                    linked: false, writeLocked: false)

        let h1s1 = SessionInfo(
            id: "s1", provider: "codex", title: "Session A", preview: "A preview", cwd: "/work/alpha",
            archived: false, updatedMs: 3_000, agentId: "a1", status: "idle", recorded: true,
            subagents: [], subagentsError: false, gitWorkspace: alpha
        )
        let h1s2 = SessionInfo(
            id: "s2", provider: "claude", title: "Session Claude", preview: "Claude preview", cwd: "/work/alpha",
            archived: false, updatedMs: 2_500, agentId: "a2", status: "working", recorded: true,
            subagents: [], subagentsError: false, gitWorkspace: alpha
        )
        let h1s3 = SessionInfo(
            id: "s3", provider: "codex", title: "Session C", preview: "C preview", cwd: "/work/alpha",
            archived: false, updatedMs: 1_000, agentId: "a3", status: "idle", recorded: true,
            subagents: [], subagentsError: false, gitWorkspace: alpha
        )
        let h2s1 = SessionInfo(
            id: "s1", provider: "codex", title: "Session B (Mini)", preview: "B preview", cwd: "/work/beta",
            archived: false, updatedMs: 2_000, agentId: "b1", status: "idle", recorded: true,
            subagents: [], subagentsError: false, gitWorkspace: beta
        )

        let codex = ProviderInfo(id: "codex", managedChat: true, models: true, attachments: true, skills: true,
                                 usage: true, pause: true, terminal: true, release: true)
        let claude = ProviderInfo(id: "claude", managedChat: true, models: true, attachments: true, skills: true,
                                  usage: true, pause: true, terminal: false, release: true)

        state.hosts = [h1, h2]
        state.hostConnections = [
            HostConnectionInfo(hostId: "h1", connection: .connected, terminalBackend: .herdrCore, resources: nil,
                               sessions: [h1s1, h1s2, h1s3], selectedSession: "s1",
                               providers: [codex, claude], sessionSort: .newest),
            HostConnectionInfo(hostId: "h2", connection: .connected, terminalBackend: .herdrCore, resources: nil,
                               sessions: [h2s1], selectedSession: "s1",
                               providers: [codex], sessionSort: .newest)
        ]
        state.workspaceSessionOrder = [
            WorkspaceSessionKey(hostId: "h1", sessionId: "s1"),
            WorkspaceSessionKey(hostId: "h1", sessionId: "s2"),
            WorkspaceSessionKey(hostId: "h2", sessionId: "s1"),
            WorkspaceSessionKey(hostId: "h1", sessionId: "s3")
        ]
        state.selectedHost = "h1"
        state.selectedSession = "s1"
        state.selectedAgent = "a1"
        state.sessions = [h1s1, h1s2, h1s3]
        state.providers = [codex, claude]
        state.agents = [
            AgentInfo(id: "a1", name: nil, agent: "codex", title: nil, status: "idle", paneId: "p1",
                      cwd: "/work/alpha", canPause: true, launchPending: false, managedReady: true),
            AgentInfo(id: "a2", name: nil, agent: "claude", title: nil, status: "working", paneId: "p2",
                      cwd: "/work/alpha", canPause: true, launchPending: false, managedReady: true),
            AgentInfo(id: "a3", name: nil, agent: "codex", title: nil, status: "idle", paneId: "p3",
                      cwd: "/work/alpha", canPause: true, launchPending: false, managedReady: true)
        ]
        state.conversationContext = "h1/s1"
        return state
    }

    @MainActor
    private func mount<Content: View>(_ content: Content, size: NSSize) -> (NSWindow, NSView) {
        let view = NSHostingView(rootView: content
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .preferredColorScheme(.dark))
        let window = NSWindow(contentRect: NSRect(x: -2_000, y: -2_000, width: size.width, height: size.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        return (window, view)
    }

    @MainActor
    private func wait(for expected: String, until ready: () -> Bool) async throws {
        for _ in 0..<60 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for \(expected)")
    }

    @MainActor
    private func popup(_ identifier: String, in view: NSView) -> NSPopUpButton? {
        if let popup = view as? NSPopUpButton, popup.accessibilityIdentifier() == identifier { return popup }
        return view.subviews.lazy.compactMap { self.popup(identifier, in: $0) }.first
    }

    @MainActor
    private func accessibilityElement(_ id: String, in source: Any) -> NSAccessibilityProtocol? {
        guard let element = source as? NSAccessibilityProtocol else { return nil }
        if element.accessibilityIdentifier() == id { return element }
        return (element.accessibilityChildren() ?? []).lazy.compactMap { self.accessibilityElement(id, in: $0) }.first
    }
}

private final class ArchiveTestSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Test fixture does not write secrets")
    }
}

private final class ArchiveTestObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}

private final class ArchiveSwitchFixtureCore: KiteCore, @unchecked Sendable {
    private let lock = NSLock()
    private var state: CoreSnapshot
    private var selectionGeneration: UInt64 = 0
    private var recordedArchives: [(key: WorkspaceSessionKey, archived: Bool, preferredNext: WorkspaceSessionKey?)] = []
    private var recordedOpens: [WorkspaceSessionKey] = []
    private var recordedConversationSyncs: [(context: String, revision: UInt64)] = []
    private var archiveGates: [WorkspaceSessionKey: (started: XCTestExpectation?, result: Result<Void, Error>, continuation: CheckedContinuation<Result<Void, Error>, Never>?, released: Bool)] = [:]
    private var hungArchiveKeys: [WorkspaceSessionKey: XCTestExpectation?] = [:]
    private var hungArchiveContinuations: [CheckedContinuation<Void, Never>] = []
    private var hungOpenKeys: [WorkspaceSessionKey: XCTestExpectation?] = [:]
    private var hungOpenContinuations: [CheckedContinuation<Void, Never>] = []
    private var itemsByContext: [String: (items: [ItemInfo], revision: UInt64)] = [:]
    private var syncDelaysMs: [String: UInt64] = [:]
    private var syncSemaphores: [String: (semaphore: DispatchSemaphore, started: XCTestExpectation)] = [:]
    private var lastSyncMainThread = true
    private var stateChangedHandler: (@Sendable (CoreSnapshot) -> Void)?

    init(_ state: CoreSnapshot) {
        self.state = state
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError("Handle-less fixture") }

    deinit {
        let (leakedOpen, leakedArchive): ([CheckedContinuation<Void, Never>], [CheckedContinuation<Void, Never>]) = lock.withLock {
            let opens = hungOpenContinuations
            let archives = hungArchiveContinuations
            hungOpenContinuations.removeAll()
            hungArchiveContinuations.removeAll()
            return (opens, archives)
        }
        for cont in leakedOpen { cont.resume() }
        for cont in leakedArchive { cont.resume() }
    }

    var onStateChanged: (@Sendable (CoreSnapshot) -> Void)? {
        get { lock.withLock { stateChangedHandler } }
        set { lock.withLock { stateChangedHandler = newValue } }
    }

    var archiveCalls: [(key: WorkspaceSessionKey, archived: Bool, preferredNext: WorkspaceSessionKey?)] {
        lock.withLock { recordedArchives }
    }
    var openCalls: [WorkspaceSessionKey] { lock.withLock { recordedOpens } }
    var conversationSyncCalls: [(context: String, revision: UInt64)] { lock.withLock { recordedConversationSyncs } }
    var lastConversationSyncWasMainThread: Bool { lock.withLock { lastSyncMainThread } }

    func clearConversationSyncCalls() { lock.withLock { recordedConversationSyncs.removeAll() } }
    func setSnapshot(_ next: CoreSnapshot) { lock.withLock { state = next } }
    func setConversationItems(for context: String, items: [ItemInfo], revision: UInt64 = 1) {
        lock.withLock { itemsByContext[context] = (items, revision) }
    }
    func setConversationSyncDelay(for context: String, delayMs: UInt64) {
        lock.withLock { syncDelaysMs[context] = delayMs }
    }

    func holdConversationSync(for context: String, started: XCTestExpectation) {
        lock.withLock {
            syncSemaphores[context] = (DispatchSemaphore(value: 0), started)
        }
    }

    func releaseConversationSync(for context: String) {
        let sem = lock.withLock { syncSemaphores.removeValue(forKey: context)?.semaphore }
        sem?.signal()
    }

    func holdArchive(for key: WorkspaceSessionKey, started: XCTestExpectation, result: Result<Void, Error>) {
        lock.withLock {
            archiveGates[key] = (started: started, result: result, continuation: nil, released: false)
        }
    }

    func releaseArchive(for key: WorkspaceSessionKey) {
        let payload: (CheckedContinuation<Result<Void, Error>, Never>, Result<Void, Error>)? = lock.withLock {
            guard var gate = archiveGates[key] else { return nil }
            gate.released = true
            let cont = gate.continuation
            gate.continuation = nil
            archiveGates[key] = gate
            if let cont { return (cont, gate.result) }
            return nil
        }
        if let (cont, result) = payload {
            cont.resume(returning: result)
        }
    }

    func hangOpenForever(for key: WorkspaceSessionKey, started: XCTestExpectation? = nil) {
        lock.withLock { hungOpenKeys[key] = started }
    }

    func clearHungOpen(for key: WorkspaceSessionKey) {
        lock.withLock { _ = hungOpenKeys.removeValue(forKey: key) }
    }

    func hangArchiveForever(for key: WorkspaceSessionKey, started: XCTestExpectation? = nil) {
        lock.withLock { hungArchiveKeys[key] = started }
    }

    func clearHungArchive(for key: WorkspaceSessionKey) {
        lock.withLock { _ = hungArchiveKeys.removeValue(forKey: key) }
    }

    override func snapshot() throws -> CoreSnapshot { lock.withLock { state } }
    override func notifications() -> [AgentNoticeInfo] { [] }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}
    override func markSessionNotificationsRead(hostId: String, sessionId: String) async throws {}

    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        let onMain = Thread.isMainThread
        let (gate, delayMs, snapshotEntry): ((DispatchSemaphore, XCTestExpectation)?, UInt64, (items: [ItemInfo], revision: UInt64)?) = lock.withLock {
            lastSyncMainThread = onMain
            recordedConversationSyncs.append((context: context, revision: revision))
            return (syncSemaphores[context], syncDelaysMs[context] ?? 0, itemsByContext[context])
        }
        if let (sem, started) = gate {
            started.fulfill()
            _ = sem.wait(timeout: .now() + .seconds(5))
        }
        if delayMs > 0 {
            Thread.sleep(forTimeInterval: Double(delayMs) / 1_000.0)
        }
        // Return the state as of when this call began if delayed (simulating snapshot-at-read time),
        // or the latest state when un-delayed.
        let entry = delayMs > 0 ? snapshotEntry : lock.withLock { itemsByContext[context] }
        let items = entry?.items ?? []
        let targetRev = entry?.revision ?? (items.isEmpty ? revision : max(1, revision))
        return ConversationDeltaInfo(
            context: context,
            revision: targetRev,
            reset: true,
            edits: items.isEmpty ? [] : [ConversationEditInfo(at: 0, remove: 0, items: items)]
        )
    }

    override func openWorkspaceSession(hostId: String, sessionId: String) async throws {
        let key = WorkspaceSessionKey(hostId: hostId, sessionId: sessionId)
        lock.withLock { recordedOpens.append(key) }
        let shouldHang: (Bool, XCTestExpectation?) = lock.withLock {
            if let exp = hungOpenKeys[key] {
                return (true, exp)
            }
            return (false, nil)
        }
        if shouldHang.0 {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                lock.withLock { hungOpenContinuations.append(cont) }
                shouldHang.1?.fulfill()
            }
            return
        }
        let (emitted, handler): (CoreSnapshot, (@Sendable (CoreSnapshot) -> Void)?) = try lock.withLock {
            guard let hostIndex = state.hostConnections.firstIndex(where: { $0.hostId == hostId }),
                  let session = state.hostConnections[hostIndex].sessions.first(where: { $0.id == sessionId }) else {
                throw KiteError.InvalidState(details: "session not found")
            }
            selectionGeneration &+= 1
            state.selectedHost = hostId
            state.selectedSession = sessionId
            state.selectedAgent = session.agentId
            state.sessions = state.hostConnections[hostIndex].sessions
            state.conversationContext = "\(hostId)/\(sessionId)"
            state.revision += 1
            return (state, stateChangedHandler)
        }
        handler?(emitted)
    }

    private func selectSessionLocked(_ target: WorkspaceSessionKey?) {
        guard let target,
              let hostIndex = state.hostConnections.firstIndex(where: { $0.hostId == target.hostId }),
              let session = state.hostConnections[hostIndex].sessions.first(where: { $0.id == target.sessionId }) else {
            state.selectedSession = nil
            state.selectedAgent = nil
            state.conversationContext = ""
            return
        }
        state.selectedHost = target.hostId
        state.selectedSession = target.sessionId
        state.selectedAgent = session.agentId
        state.sessions = state.hostConnections[hostIndex].sessions
        state.conversationContext = "\(target.hostId)/\(target.sessionId)"
    }

    private func resolveArchiveNextLocked(removing key: WorkspaceSessionKey, preferredNext: WorkspaceSessionKey?) -> WorkspaceSessionKey? {
        func isValid(_ candidate: WorkspaceSessionKey) -> Bool {
            guard candidate != key,
                  let conn = state.hostConnections.first(where: { $0.hostId == candidate.hostId }),
                  let session = conn.sessions.first(where: { $0.id == candidate.sessionId }) else {
                return false
            }
            return !session.archived
        }
        if let preferredNext, isValid(preferredNext) {
            return preferredNext
        }
        return state.workspaceSessionOrder.first(where: isValid)
    }

    override func archiveSession(
        hostId: String,
        sessionId: String,
        archived: Bool,
        preferredNext: WorkspaceSessionKey?
    ) async throws {
        let key = WorkspaceSessionKey(hostId: hostId, sessionId: sessionId)
        lock.withLock { recordedArchives.append((key: key, archived: archived, preferredNext: preferredNext)) }

        let shouldHangArchive: (Bool, XCTestExpectation?) = lock.withLock {
            if let exp = hungArchiveKeys[key] {
                return (true, exp)
            }
            return (false, nil)
        }
        if shouldHangArchive.0 {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                lock.withLock { hungArchiveContinuations.append(cont) }
                shouldHangArchive.1?.fulfill()
            }
            return
        }

        // Optimistic phase: mirrors ClientCore::archive_session switching within a single archive generation.
        struct OptimisticRecord {
            let prevHost: String?
            let prevSession: String?
            let prevAgent: String?
            let prevContext: String
            let switchedSelection: Bool
            let postSelectionGen: UInt64
        }
        let (record, optimisticSnap, handler): (OptimisticRecord, CoreSnapshot, (@Sendable (CoreSnapshot) -> Void)?) = lock.withLock {
            let prevHost = state.selectedHost
            let prevSession = state.selectedSession
            let prevAgent = state.selectedAgent
            let prevContext = state.conversationContext
            let wasSelected = (prevHost == hostId && prevSession == sessionId)

            if let hostIndex = state.hostConnections.firstIndex(where: { $0.hostId == hostId }),
               let sIndex = state.hostConnections[hostIndex].sessions.firstIndex(where: { $0.id == sessionId }) {
                state.hostConnections[hostIndex].sessions[sIndex].archived = archived
                if state.selectedHost == hostId {
                    state.sessions = state.hostConnections[hostIndex].sessions
                }
            }

            var switched = false
            if archived && wasSelected {
                let target = resolveArchiveNextLocked(removing: key, preferredNext: preferredNext)
                selectSessionLocked(target)
                selectionGeneration &+= 1
                switched = true
            }
            state.revision += 1
            return (
                OptimisticRecord(
                    prevHost: prevHost,
                    prevSession: prevSession,
                    prevAgent: prevAgent,
                    prevContext: prevContext,
                    switchedSelection: switched,
                    postSelectionGen: selectionGeneration
                ),
                state,
                stateChangedHandler
            )
        }
        handler?(optimisticSnap)

        let gatePresent: Bool = lock.withLock { archiveGates[key] != nil }
        if gatePresent {
            let outcome: Result<Void, Error> = await withCheckedContinuation { cont in
                let immediate: (XCTestExpectation?, Result<Void, Error>?) = lock.withLock {
                    guard var gate = archiveGates[key] else { return (nil, .success(())) }
                    let exp = gate.started
                    gate.started = nil
                    if gate.released {
                        archiveGates.removeValue(forKey: key)
                        return (exp, gate.result)
                    }
                    gate.continuation = cont
                    archiveGates[key] = gate
                    return (exp, nil)
                }
                immediate.0?.fulfill()
                if let res = immediate.1 {
                    cont.resume(returning: res)
                }
            }
            lock.withLock { _ = archiveGates.removeValue(forKey: key) }
            if case .failure(let error) = outcome {
                let (rollbackSnap, rollbackHandler): (CoreSnapshot, (@Sendable (CoreSnapshot) -> Void)?) = lock.withLock {
                    if let hostIndex = state.hostConnections.firstIndex(where: { $0.hostId == hostId }),
                       let sIndex = state.hostConnections[hostIndex].sessions.firstIndex(where: { $0.id == sessionId }) {
                        state.hostConnections[hostIndex].sessions[sIndex].archived = !archived
                    }
                    if record.switchedSelection && selectionGeneration == record.postSelectionGen {
                        state.selectedHost = record.prevHost
                        state.selectedSession = record.prevSession
                        state.selectedAgent = record.prevAgent
                        state.conversationContext = record.prevContext
                        if let prevHost = record.prevHost,
                           let hostIndex = state.hostConnections.firstIndex(where: { $0.hostId == prevHost }) {
                            state.sessions = state.hostConnections[hostIndex].sessions
                        }
                    } else if let currentHost = state.selectedHost,
                              let hostIndex = state.hostConnections.firstIndex(where: { $0.hostId == currentHost }) {
                        state.sessions = state.hostConnections[hostIndex].sessions
                    }
                    state.revision += 1
                    return (state, stateChangedHandler)
                }
                rollbackHandler?(rollbackSnap)
                throw error
            }
        }
    }
}
