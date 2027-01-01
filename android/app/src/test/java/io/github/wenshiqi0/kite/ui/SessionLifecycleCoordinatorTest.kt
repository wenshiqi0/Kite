package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.AccountUsageInfo
import io.github.wenshiqi0.kite.core.AgentPauseStatus
import io.github.wenshiqi0.kite.core.ComposerInfo
import io.github.wenshiqi0.kite.core.ConnectionStatus
import io.github.wenshiqi0.kite.core.ConnectionStep
import io.github.wenshiqi0.kite.core.ControlRoomSummaryInfo
import io.github.wenshiqi0.kite.core.CoreSnapshot
import io.github.wenshiqi0.kite.core.DesktopInfo
import io.github.wenshiqi0.kite.core.DesktopStatus
import io.github.wenshiqi0.kite.core.GitWorkspaceInfo
import io.github.wenshiqi0.kite.core.HistoryInfo
import io.github.wenshiqi0.kite.core.HostConnectionInfo
import io.github.wenshiqi0.kite.core.HostRecord
import io.github.wenshiqi0.kite.core.ResponsePhase
import io.github.wenshiqi0.kite.core.SessionInfo
import io.github.wenshiqi0.kite.core.SessionSortOrder
import io.github.wenshiqi0.kite.core.SkillDraftInfo
import io.github.wenshiqi0.kite.core.TerminalBackendKind
import io.github.wenshiqi0.kite.core.UsageStatus
import io.github.wenshiqi0.kite.core.UsageUnavailable
import io.github.wenshiqi0.kite.core.WorkspaceSessionKey
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SessionLifecycleCoordinatorTest {
    private fun session(
        id: String,
        title: String = id,
        status: String = "idle",
        archived: Boolean = false,
        delegatedChild: Boolean = false,
        repoName: String? = null,
        repoRoot: String? = null,
        branch: String = "main",
    ): SessionInfo = SessionInfo(
        id = id,
        provider = "codex",
        title = title,
        preview = "preview-$id",
        cwd = "/work/$id",
        archived = archived,
        updatedMs = 1_700_000_000_000L,
        agentId = "agent-$id",
        status = status,
        recorded = true,
        subagents = emptyList(),
        subagentsError = false,
        delegatedChild = delegatedChild,
        gitWorkspace = repoName?.let {
            GitWorkspaceInfo(
                repoName = it,
                repoRoot = repoRoot ?: "/work/$it",
                branch = branch,
                linked = false,
                writeLocked = false,
            )
        },
        delegationPolicy = null,
        inheritedFromParent = false,
        role = null,
        label = null,
        handoffOrigin = null,
        workflowSummary = null,
        unreadCount = 0u,
    )

    private fun conn(
        hostId: String,
        sessions: List<SessionInfo>,
        connection: ConnectionStatus = ConnectionStatus.CONNECTED,
    ): HostConnectionInfo = HostConnectionInfo(
        hostId = hostId,
        connection = connection,
        terminalBackend = TerminalBackendKind.HERDR_CORE,
        resources = null,
        sessions = sessions,
        selectedSession = null,
        providers = emptyList(),
        sessionSort = SessionSortOrder.NEWEST,
    )

    private fun snapshot(
        hostConnections: List<HostConnectionInfo>,
        order: List<WorkspaceSessionKey>,
        selectedHost: String? = null,
        selectedSession: String? = null,
    ): CoreSnapshot = CoreSnapshot(
        notificationRevision = 1uL,
        notificationProblem = null,
        pendingActions = emptyList(),
        pendingActionCount = 0u,
        unreadTotal = 0u,
        controlRoom = ControlRoomSummaryInfo(
            connectedHosts = hostConnections.count { it.connection == ConnectionStatus.CONNECTED }.toUInt(),
            totalHosts = hostConnections.size.toUInt(),
            workingSessions = 0u,
            blockedSessions = 0u,
            pendingActionCount = 0u,
            unreadCount = 0u,
            recommendedHostId = null,
            hosts = emptyList(),
        ),
        revision = 1uL,
        initialized = true,
        deviceKey = null,
        deviceId = "dev-1",
        hosts = hostConnections.map { HostRecord(it.hostId, "${it.hostId}.local", 22u, "dev", null, null, 47989u) },
        hostConnections = hostConnections,
        workspaceSessionOrder = order,
        workspaceSessionSort = SessionSortOrder.NEWEST,
        sessionSort = SessionSortOrder.NEWEST,
        selectedHost = selectedHost,
        connection = ConnectionStatus.CONNECTED,
        connectionStep = ConnectionStep.READY,
        pendingHostKey = null,
        terminalBackend = TerminalBackendKind.HERDR_CORE,
        terminalVersion = null,
        terminalPath = null,
        capability = null,
        hostKeyFingerprint = null,
        hostResources = null,
        agents = emptyList(),
        providers = emptyList(),
        selectedAgent = null,
        sessions = hostConnections.firstOrNull { it.hostId == selectedHost }?.sessions.orEmpty(),
        selectedSession = selectedSession,
        agentOutput = "",
        conversationContext = "",
        conversationCount = 0uL,
        conversationRevision = 0uL,
        conversationAvailable = true,
        history = HistoryInfo(
            hasOlder = false,
            loading = false,
            complete = true,
            failed = false,
            waiting = false,
            details = "",
        ),
        composer = ComposerInfo(
            ready = true,
            loading = false,
            details = "",
            models = emptyList(),
            model = "",
            effort = "",
            uploads = emptyList(),
            usage = AccountUsageInfo(
                status = UsageStatus.NOT_LOADED,
                unavailable = UsageUnavailable.NONE,
                loading = false,
                stale = false,
                plan = null,
                buckets = emptyList(),
                ordinaryUsageAllowed = null,
                resetCredits = null,
                updatedMs = null,
            ),
            skills = SkillDraftInfo(
                available = emptyList(),
                selected = emptyList(),
                loaded = true,
                loading = false,
                details = "",
            ),
            settings = emptyList(),
        ),
        approval = null,
        question = null,
        responsePhase = ResponsePhase.IDLE,
        activeTool = null,
        turnIntent = null,
        agentPause = AgentPauseStatus.RUNNING,
        desktop = DesktopInfo(
            status = DesktopStatus.IDLE,
            pin = null,
            pairingName = null,
            stage = 0,
            receivedFrames = 0uL,
            renderedFrames = 0uL,
            takeover = false,
            width = 0u,
            height = 0u,
            sourceWidth = 0u,
            sourceHeight = 0u,
            fps = 0u,
        ),
        failure = null,
    )

    @Test
    fun computeNextSessionCandidatePrefersNextThenPreviousThenNull() {
        val a = WorkspaceSessionKey("h1", "s1")
        val b = WorkspaceSessionKey("h1", "s2")
        val c = WorkspaceSessionKey("h2", "s1")

        assertEquals(b, computeNextSessionCandidate(listOf(a, b, c), a))
        assertEquals(c, computeNextSessionCandidate(listOf(a, b, c), b))
        assertEquals(b, computeNextSessionCandidate(listOf(a, b, c), c))
        assertNull(computeNextSessionCandidate(listOf(a), a))
        assertNull(computeNextSessionCandidate(emptyList(), a))
        assertNull(computeNextSessionCandidate(listOf(b, c), a))
    }

    @Test
    fun visibleOrderRespectsCrossHostFilterSearchGroupingAndOptimisticOverrides() {
        val h1s1 = WorkspaceSessionKey("h1", "s1")
        val h1s2 = WorkspaceSessionKey("h1", "s2")
        val h2s1 = WorkspaceSessionKey("h2", "s1")
        val h2s2 = WorkspaceSessionKey("h2", "s2")
        val snap = snapshot(
            hostConnections = listOf(
                conn(
                    "h1",
                    listOf(
                        session("s1", title = "Alpha build", status = "working", repoName = "Kite"),
                        session("s2", title = "Beta docs", status = "idle", repoName = "Docs"),
                    ),
                ),
                conn(
                    "h2",
                    listOf(
                        session("s1", title = "Alpha test", status = "working", repoName = "Kite"),
                        session("s2", title = "Old archived", status = "done", archived = true, repoName = "Docs"),
                    ),
                ),
            ),
            order = listOf(h1s1, h1s2, h2s1, h2s2),
            selectedHost = "h1",
            selectedSession = "s1",
        )

        // Default unfiltered active order spans both hosts and excludes archived h2/s2.
        val activeOrder = computeVisibleWorkspaceSessionOrder(
            state = snap,
            criteria = SessionListFilterCriteria(),
            archiveOverrides = emptyMap(),
            sending = false,
        )
        assertEquals(listOf(h1s1, h1s2, h2s1), activeOrder)

        // Status filter RUNNING sees [h1/s1, h2/s1]; archiving h1/s1 crosses directly to h2/s1.
        val nextRunning = resolveNextSessionCandidateForArchive(
            state = snap,
            targetKey = h1s1,
            targetArchived = true,
            criteria = SessionListFilterCriteria(filter = SessionListFilter.RUNNING),
            archiveOverrides = emptyMap(),
            sending = false,
        )
        assertEquals(h2s1, nextRunning)

        // Project grouping places both Kite sessions (h1/s1, h2/s1) before Docs (h1/s2).
        val groupedOrder = computeVisibleWorkspaceSessionOrder(
            state = snap,
            criteria = SessionListFilterCriteria(groupByProject = true),
            archiveOverrides = emptyMap(),
            sending = false,
        )
        assertEquals(listOf(h1s1, h2s1, h1s2), groupedOrder)
        assertEquals(
            h2s1,
            resolveNextSessionCandidateForArchive(
                state = snap,
                targetKey = h1s1,
                targetArchived = true,
                criteria = SessionListFilterCriteria(groupByProject = true),
                archiveOverrides = emptyMap(),
                sending = false,
            ),
        )

        // Search query restricts nextCandidate to matching visible rows.
        assertEquals(
            h2s1,
            resolveNextSessionCandidateForArchive(
                state = snap,
                targetKey = h1s1,
                targetArchived = true,
                criteria = SessionListFilterCriteria(query = "Alpha"),
                archiveOverrides = emptyMap(),
                sending = false,
            ),
        )

        // Back-to-back optimistic archive excludes already-overridden h1/s1 when archiving h1/s2.
        assertEquals(
            h2s1,
            resolveNextSessionCandidateForArchive(
                state = snap,
                targetKey = h1s2,
                targetArchived = true,
                criteria = SessionListFilterCriteria(),
                archiveOverrides = mapOf(h1s1 to true),
                sending = false,
            ),
        )

        // Archiving selected idle session h1/s2 from top bar while drawer is filtered to RUNNING
        // falls back to unfiltered active order and picks h2/s1 cleanly.
        val snapIdleSelected = snap.copy(selectedHost = "h1", selectedSession = "s2")
        assertEquals(
            h2s1,
            resolveNextSessionCandidateForArchive(
                state = snapIdleSelected,
                targetKey = h1s2,
                targetArchived = true,
                criteria = SessionListFilterCriteria(filter = SessionListFilter.RUNNING),
                archiveOverrides = emptyMap(),
                sending = false,
            ),
        )

        // Restoring an archived session returns null (stays on session).
        assertNull(
            resolveNextSessionCandidateForArchive(
                state = snap,
                targetKey = h2s2,
                targetArchived = false,
                criteria = SessionListFilterCriteria(showArchived = true),
                archiveOverrides = emptyMap(),
                sending = false,
            ),
        )
    }

    @Test
    fun optimisticArchivePassesPreferredNextWithoutExtraOpenAndRollsBackOnFailure() = runBlocking {
        val nav = SessionOpenCoordinator()
        val archive = SessionArchiveCoordinator()
        val keyA = WorkspaceSessionKey("h1", "s1")
        val keyB = WorkspaceSessionKey("h2", "s2")
        val keyC = WorkspaceSessionKey("h2", "s3")
        val commitGate = CompletableDeferred<Unit>()
        val committedPreferredNext = mutableListOf<WorkspaceSessionKey?>()
        val stateTransitions = mutableListOf<Pair<Set<WorkspaceSessionKey>, Map<WorkspaceSessionKey, Boolean>>>()
        val initialNavGen = nav.currentGeneration

        // Case A (B-2): Archiving selected A with nextCandidate = B passes preferredNext = B directly to
        // commitArchive WITHOUT firing a separate open or advancing openCoordinator.currentGeneration,
        // so Core owns the atomic archive-generation switch & restores A on failure when no user clicks occur.
        val job = async {
            archive.archiveWithOptimisticUpdate(
                targetKey = keyA,
                targetArchived = true,
                isCurrentlySelected = true,
                nextCandidate = keyB,
                openCoordinator = nav,
                onStateChanged = { stateTransitions.add(archive.archivingKeys to archive.pendingArchiveOverrides) },
                onClearSelection = { _, _ -> },
                onRestoreClearedSelection = { _, _ -> },
                commitArchive = { _, _, _, preferredNext ->
                    committedPreferredNext.add(preferredNext)
                    commitGate.await()
                    throw IllegalStateException("remote SSH error")
                },
                snapshotMatchesTarget = { false },
            )
        }

        while (committedPreferredNext.isEmpty()) {
            delay(5)
        }
        assertTrue(archive.isArchiving(keyA))
        assertEquals(mapOf(keyA to true), archive.pendingArchiveOverrides)
        assertEquals(listOf<WorkspaceSessionKey?>(keyB), committedPreferredNext)
        assertEquals(
            "Archive with preferredNext must not bump openCoordinator generation with an extra open",
            initialNavGen,
            nav.currentGeneration,
        )

        // Duplicate archive for the same key while in flight is ignored; a different key is allowed.
        assertNull(archive.begin(keyA, true))
        val otherGen = archive.begin(keyB, true)
        assertTrue(otherGen != null)
        archive.completeFailure(keyB, otherGen!!)

        // Fail A's RPC with zero user clicks -> rolls back override and leaves nav generation untouched so Core restores A.
        commitGate.complete(Unit)
        val result = job.await()
        assertEquals(SessionArchiveOutcome.FAILED, result.outcome)
        assertEquals(keyB, result.preferredNext)
        assertTrue(result.rolledBack)
        assertFalse(archive.isArchiving(keyA))
        assertTrue(archive.pendingArchiveOverrides.isEmpty())
        assertEquals(initialNavGen, nav.currentGeneration)

        // Case B (B-2): User actively clicks session C while archive(A, preferredNext = B) is in flight ->
        // latest-wins open(C) advances nav generation; late archive failure rolls back A's override without clobbering C.
        val commitGate2 = CompletableDeferred<Unit>()
        var committedSecond = false
        var activeSelection: WorkspaceSessionKey = keyA
        val job2 = async {
            archive.archiveWithOptimisticUpdate(
                targetKey = keyA,
                targetArchived = true,
                isCurrentlySelected = true,
                nextCandidate = keyB,
                openCoordinator = nav,
                onStateChanged = {},
                onClearSelection = { _, _ -> },
                onRestoreClearedSelection = { _, _ -> },
                commitArchive = { _, _, _, preferredNext ->
                    assertEquals(keyB, preferredNext)
                    committedSecond = true
                    commitGate2.await()
                    throw IllegalStateException("late archive failure")
                },
                snapshotMatchesTarget = { false },
            )
        }
        while (!committedSecond) delay(5)

        val userToken = nav.beginNavigation()
        val openC = nav.openLatestWithTimeout(
            token = userToken,
            targetHostId = keyC.hostId,
            targetSessionId = keyC.sessionId,
            timeoutMs = 1_000L,
            markReadAction = { _, _ -> },
            openAction = { activeSelection = keyC },
        )
        assertEquals(SessionOpenOutcome.OPENED, openC.outcome)

        commitGate2.complete(Unit)
        val result2 = job2.await()
        assertEquals(SessionArchiveOutcome.FAILED, result2.outcome)
        assertTrue(result2.rolledBack)
        assertTrue(archive.pendingArchiveOverrides.isEmpty())
        assertEquals(keyC, activeSelection)
        assertTrue(nav.isCurrent(userToken))
    }

    @Test
    fun archivingLastSessionClearsSelectionAndNeverOverridesUserSwitchDuringArchive() = runBlocking {
        val nav = SessionOpenCoordinator()
        val archive = SessionArchiveCoordinator()
        val clearedLock = ClearedSelectionLock()
        val keyA = WorkspaceSessionKey("h1", "s1")
        val keyC = WorkspaceSessionKey("h2", "s9")
        val commitGate = CompletableDeferred<Unit>()

        // Case 1: User does NOT navigate while archive fails -> cleared selection is restored.
        val restoreJob = async {
            archive.archiveWithOptimisticUpdate(
                targetKey = keyA,
                targetArchived = true,
                isCurrentlySelected = true,
                nextCandidate = null,
                openCoordinator = nav,
                onStateChanged = {},
                onClearSelection = { _, token -> clearedLock.enter(token) },
                onRestoreClearedSelection = { _, token -> clearedLock.restoreOnArchiveFailure(token, nav::isCurrent) },
                commitArchive = { _, _, _, preferredNext ->
                    assertNull(preferredNext)
                    commitGate.await()
                    throw RuntimeException("write failed")
                },
                snapshotMatchesTarget = { false },
            )
        }
        while (!clearedLock.isActive) delay(5)
        assertTrue(clearedLock.isActive)
        commitGate.complete(Unit)
        val failResult = restoreJob.await()
        assertEquals(SessionArchiveOutcome.FAILED, failResult.outcome)
        assertFalse("Uninterrupted archive failure should restore cleared selection", clearedLock.isActive)

        // Case 2: User switches to C while archive of A is in flight -> failure MUST NOT clobber C!
        val commitGate2 = CompletableDeferred<Unit>()
        var currentSelected: WorkspaceSessionKey? = keyA
        val raceJob = async {
            archive.archiveWithOptimisticUpdate(
                targetKey = keyA,
                targetArchived = true,
                isCurrentlySelected = true,
                nextCandidate = null,
                openCoordinator = nav,
                onStateChanged = {},
                onClearSelection = { _, token -> clearedLock.enter(token) },
                onRestoreClearedSelection = { key, token ->
                    if (clearedLock.restoreOnArchiveFailure(token, nav::isCurrent)) {
                        currentSelected = key
                    }
                },
                commitArchive = { _, _, _, preferredNext ->
                    assertNull(preferredNext)
                    commitGate2.await()
                    throw RuntimeException("late archive failure")
                },
                snapshotMatchesTarget = { false },
            )
        }
        while (!clearedLock.isActive) delay(5)

        // User clicks session C mid-archive: latest-wins token advances and opens C without being blocked!
        val userToken = nav.beginNavigation()
        val openResult = nav.openLatestWithTimeout(
            token = userToken,
            targetHostId = keyC.hostId,
            targetSessionId = keyC.sessionId,
            timeoutMs = 1_000L,
            markReadAction = { _, _ -> },
            openAction = {},
        )
        assertEquals(SessionOpenOutcome.OPENED, openResult.outcome)
        clearedLock.releaseOnNavigation()
        currentSelected = keyC

        // Now A's archive fails -> rolls back A's override, but MUST keep user on C!
        commitGate2.complete(Unit)
        val raceResult = raceJob.await()
        assertEquals(SessionArchiveOutcome.FAILED, raceResult.outcome)
        assertEquals("User switch to C must never be overwritten by late archive failure", keyC, currentSelected)
        assertFalse(archive.isArchiving(keyA))
        assertTrue(archive.pendingArchiveOverrides.isEmpty())
    }

    @Test
    fun filteredEmptyStateLockIgnoresCoreSwitchToOutOfFilterSessionUntilExplicitOpen() = runBlocking {
        val nav = SessionOpenCoordinator()
        val archive = SessionArchiveCoordinator()
        val clearedLock = ClearedSelectionLock()
        val keyA = WorkspaceSessionKey("h1", "s-running")
        val keyC = WorkspaceSessionKey("h1", "s-idle")

        val snapBefore = snapshot(
            hostConnections = listOf(
                conn(
                    "h1",
                    listOf(
                        session("s-running", status = "working"),
                        session("s-idle", status = "idle"),
                    ),
                ),
            ),
            order = listOf(keyA, keyC),
            selectedHost = "h1",
            selectedSession = "s-running",
        )

        // Under RUNNING filter, A is the last visible session -> nextCandidate == null.
        val next = resolveNextSessionCandidateForArchive(
            state = snapBefore,
            targetKey = keyA,
            targetArchived = true,
            criteria = SessionListFilterCriteria(filter = SessionListFilter.RUNNING),
            archiveOverrides = emptyMap(),
            sending = false,
        )
        assertNull(next)

        // Archive A succeeds while Core auto-switches internally to out-of-filter session C.
        val res = archive.archiveWithOptimisticUpdate(
            targetKey = keyA,
            targetArchived = true,
            isCurrentlySelected = true,
            nextCandidate = null,
            openCoordinator = nav,
            onStateChanged = {},
            onClearSelection = { _, token -> clearedLock.enter(token) },
            onRestoreClearedSelection = { _, token -> clearedLock.restoreOnArchiveFailure(token, nav::isCurrent) },
            commitArchive = { _, _, _, preferredNext -> assertNull(preferredNext) },
            snapshotMatchesTarget = { true },
        )
        assertEquals(SessionArchiveOutcome.SUCCEEDED, res.outcome)
        assertTrue(clearedLock.isActive)

        // Core pushes snapshot with selectedSession = C (out of filter): lock MUST stay active (no jump to C)!
        assertFalse(clearedLock.reconcileWithSnapshot("h1", "s-idle"))
        assertTrue("Empty-state lock must not break when Core switches to out-of-filter session C", clearedLock.isActive)

        // Even a failed open attempt on a deleted session D must NOT unlock into C.
        val failToken = nav.beginNavigation()
        val failOpen = nav.openLatestWithTimeout(
            token = failToken,
            targetHostId = "h1",
            targetSessionId = "s-deleted",
            timeoutMs = 500L,
            markReadAction = { _, _ -> },
            openAction = { throw IllegalStateException("missing") },
        )
        assertEquals(SessionOpenOutcome.FAILED, failOpen.outcome)
        assertTrue("Failed open must keep empty-state lock instead of revealing C", clearedLock.isActive)

        // User clears filter and explicitly taps C -> open succeeds -> lock releases cleanly!
        val openCToken = nav.beginNavigation()
        val openC = nav.openLatestWithTimeout(
            token = openCToken,
            targetHostId = "h1",
            targetSessionId = "s-idle",
            timeoutMs = 500L,
            markReadAction = { _, _ -> },
            openAction = {},
        )
        assertEquals(SessionOpenOutcome.OPENED, openC.outcome)
        assertTrue(clearedLock.releaseOnNavigation())
        assertFalse(clearedLock.isActive)

        // When Core itself pushes selectedSession == null, lock also unlocks cleanly.
        val emptyToken = nav.beginNavigation()
        clearedLock.enter(emptyToken)
        assertTrue(clearedLock.reconcileWithSnapshot("h1", null))
        assertFalse(clearedLock.isActive)
    }

    @Test
    fun openAndArchiveTimeoutsRecoverCleanlyWithoutWedgingState() = runBlocking {
        val nav = SessionOpenCoordinator()
        val archive = SessionArchiveCoordinator()
        val keyA = WorkspaceSessionKey("h1", "s1")
        val keyB = WorkspaceSessionKey("h1", "s2")

        // 1. Slow/hung open times out cleanly and does not prevent subsequent opens.
        val hungToken = nav.beginNavigation()
        val timedOutOpen = nav.openLatestWithTimeout(
            token = hungToken,
            targetHostId = keyA.hostId,
            targetSessionId = keyA.sessionId,
            timeoutMs = 40L,
            markReadAction = { _, _ -> },
            openAction = { delay(5_000L) },
        )
        assertEquals(SessionOpenOutcome.TIMED_OUT, timedOutOpen.outcome)

        // Subsequent open succeeds immediately after timeout recovery.
        val nextToken = nav.beginNavigation()
        val recoveredOpen = nav.openLatestWithTimeout(
            token = nextToken,
            targetHostId = keyB.hostId,
            targetSessionId = keyB.sessionId,
            timeoutMs = 500L,
            markReadAction = { _, _ -> delay(5_000L) }, // Slow mark-read also bounded and never blocks open!
            openAction = {},
        )
        assertEquals(SessionOpenOutcome.OPENED, recoveredOpen.outcome)

        // 2. Slow/hung archive times out, rolls back optimistic override, and clears archivingKeys.
        val clearedLock = ClearedSelectionLock()
        val timedOutArchive = archive.archiveWithOptimisticUpdate(
            targetKey = keyA,
            targetArchived = true,
            isCurrentlySelected = true,
            nextCandidate = null,
            openCoordinator = nav,
            timeoutMs = 40L,
            onStateChanged = {},
            onClearSelection = { _, token -> clearedLock.enter(token) },
            onRestoreClearedSelection = { _, token -> clearedLock.restoreOnArchiveFailure(token, nav::isCurrent) },
            commitArchive = { _, _, _, _ -> delay(5_000L) },
            snapshotMatchesTarget = { false },
        )
        assertEquals(SessionArchiveOutcome.TIMED_OUT, timedOutArchive.outcome)
        assertTrue(timedOutArchive.rolledBack)
        assertFalse(archive.isArchiving(keyA))
        assertTrue(archive.pendingArchiveOverrides.isEmpty())
        assertFalse(clearedLock.isActive)

        // Retry archive succeeds and reconciles cleanly when Core snapshot catches up.
        val succeededArchive = archive.archiveWithOptimisticUpdate(
            targetKey = keyA,
            targetArchived = true,
            isCurrentlySelected = false,
            nextCandidate = null,
            openCoordinator = nav,
            timeoutMs = 500L,
            onStateChanged = {},
            onClearSelection = { _, _ -> },
            onRestoreClearedSelection = { _, _ -> },
            commitArchive = { _, _, _, preferredNext -> assertNull(preferredNext) },
            snapshotMatchesTarget = { false },
        )
        assertEquals(SessionArchiveOutcome.SUCCEEDED, succeededArchive.outcome)
        assertFalse(archive.isArchiving(keyA))
        assertEquals(mapOf(keyA to true), archive.pendingArchiveOverrides)

        val convergedSnap = snapshot(
            hostConnections = listOf(conn("h1", listOf(session("s1", archived = true)))),
            order = listOf(keyA),
        )
        assertTrue(archive.reconcileWithSnapshot(convergedSnap))
        assertTrue(archive.pendingArchiveOverrides.isEmpty())
    }

    @Test
    fun concurrentInboxNotificationAndDrawerSwitchesFollowLatestWins() = runBlocking {
        val nav = SessionOpenCoordinator()
        val drawerGate = CompletableDeferred<Unit>()
        val inboxGate = CompletableDeferred<Unit>()
        val events = mutableListOf<String>()

        // 1. Drawer starts opening A (slow/stalled)
        val drawerToken = nav.beginNavigation()
        val drawerOpen = async {
            nav.openLatestWithTimeout(
                token = drawerToken,
                targetHostId = "h1",
                targetSessionId = "s-drawer",
                timeoutMs = 2_000L,
                markReadAction = { h, s -> events.add("markRead:$h/$s") },
                openAction = {
                    events.add("openStart:drawer")
                    drawerGate.await()
                    throw IllegalStateException("late drawer failure")
                },
            )
        }
        while ("openStart:drawer" !in events) delay(5)

        // 2. Inbox tap supersedes drawer open with B
        val inboxToken = nav.beginNavigation()
        val inboxOpen = async {
            nav.openLatestWithTimeout(
                token = inboxToken,
                targetHostId = "h2",
                targetSessionId = "s-inbox",
                timeoutMs = 2_000L,
                markReadAction = { h, s -> events.add("markRead:$h/$s") },
                openAction = {
                    events.add("openStart:inbox")
                    inboxGate.await()
                },
            )
        }
        while ("openStart:inbox" !in events) delay(5)

        // 3. OS notification tap supersedes inbox with C and completes immediately
        val notifToken = nav.beginNavigation()
        val notifResult = nav.openLatestWithTimeout(
            token = notifToken,
            targetHostId = "h3",
            targetSessionId = "s-notif",
            timeoutMs = 2_000L,
            markReadAction = { h, s -> events.add("markRead:$h/$s") },
            openAction = { events.add("openDone:notif") },
        )
        assertEquals(SessionOpenOutcome.OPENED, notifResult.outcome)

        // Release both earlier openings: both MUST report SUPERSEDED (not FAILED / OPENED).
        drawerGate.complete(Unit)
        inboxGate.complete(Unit)
        assertEquals(SessionOpenOutcome.SUPERSEDED, drawerOpen.await().outcome)
        assertEquals(SessionOpenOutcome.SUPERSEDED, inboxOpen.await().outcome)
        assertTrue(nav.isCurrent(notifToken))
    }
}
