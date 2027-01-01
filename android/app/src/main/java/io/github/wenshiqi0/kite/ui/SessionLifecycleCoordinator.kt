package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.ConnectionStatus
import io.github.wenshiqi0.kite.core.CoreSnapshot
import io.github.wenshiqi0.kite.core.SessionInfo
import io.github.wenshiqi0.kite.core.WorkspaceSessionKey
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.withTimeout

internal const val SESSION_ARCHIVE_TIMEOUT_MS = 30_000L

internal data class SessionListFilterCriteria(
    val showArchived: Boolean = false,
    val filter: SessionListFilter = SessionListFilter.ALL,
    val groupByProject: Boolean = false,
    val query: String = "",
)

internal fun sessionMatchesSearchQuery(
    hostAddress: String,
    session: SessionInfo,
    query: String,
): Boolean =
    query.isEmpty() ||
        listOf(
            hostAddress,
            session.title,
            session.preview,
            session.provider,
            session.gitWorkspace?.repoName.orEmpty(),
            session.gitWorkspace?.branch.orEmpty(),
        ).any { it.contains(query, ignoreCase = true) } ||
        session.subagents.any { task ->
            listOf(task.name, task.task, task.machine.orEmpty(), task.provider.orEmpty())
                .any { it.contains(query, ignoreCase = true) }
        }

/**
 * Computes the exact visually ordered list of visible sessions in the drawer, accounting for
 * cross-host ordering, optimistic archive overrides, search, status filter, and project grouping.
 */
internal fun computeVisibleWorkspaceSessionOrder(
    state: CoreSnapshot?,
    criteria: SessionListFilterCriteria,
    archiveOverrides: Map<WorkspaceSessionKey, Boolean>,
    sending: Boolean,
    selectionCleared: Boolean = false,
): List<WorkspaceSessionKey> {
    if (state == null) return emptyList()
    val search = criteria.query.trim()
    val hosts = state.hosts.associateBy { it.id }
    val workspaces = state.hostConnections.associateBy { it.hostId }
    val sessionsByHost = workspaces.mapValues { (_, workspace) -> workspace.sessions.associateBy { it.id } }
    val selectedLive = if (selectionCleared) null else selectedSessionLiveStatus(state, sending)

    data class VisibleItem(
        val key: WorkspaceSessionKey,
        val session: SessionInfo,
        val effectiveStatus: SessionStatus,
    )

    val baseRows = state.workspaceSessionOrder.mapNotNull { key ->
        val host = hosts[key.hostId] ?: return@mapNotNull null
        val session = sessionsByHost[key.hostId]?.get(key.sessionId) ?: return@mapNotNull null
        val effectiveArchived = archiveOverrides[key] ?: session.archived
        val selected = !selectionCleared &&
            state.selectedHost == host.id &&
            state.selectedSession == session.id
        val visible = effectiveArchived == criteria.showArchived &&
            (search.isNotEmpty() || !session.delegatedChild || selected)
        if (!visible) return@mapNotNull null
        val connected = workspaces[host.id]?.connection == ConnectionStatus.CONNECTED
        val effectiveStatus = resolveEffectiveSessionStatus(
            hostId = host.id,
            sessionId = session.id,
            rawStatus = session.status,
            connected = connected,
            selectedLive = selectedLive,
        )
        if (!sessionMatchesSearchQuery(host.host, session, search)) return@mapNotNull null
        VisibleItem(key = key, session = session, effectiveStatus = effectiveStatus)
    }

    val filtered = if (criteria.showArchived || criteria.filter == SessionListFilter.ALL) {
        baseRows
    } else {
        baseRows.filter { sessionMatchesFilter(it.effectiveStatus, criteria.filter) }
    }

    if (criteria.groupByProject && filtered.isNotEmpty()) {
        return groupSessionsByProject(filtered) { it.session.gitWorkspace }
            .flatMap { group -> group.items.map { it.key } }
    }
    return filtered.map { it.key }
}

/**
 * Pure visible-list neighbor selection when removing/archiving [removedKey]:
 * prefers the next visible item, falls back to the previous item when [removedKey] is last,
 * and returns `null` when no other visible session remains.
 */
internal fun computeNextSessionCandidate(
    visibleKeys: List<WorkspaceSessionKey>,
    removedKey: WorkspaceSessionKey,
): WorkspaceSessionKey? {
    val index = visibleKeys.indexOf(removedKey)
    if (index < 0) return null
    for (i in (index + 1) until visibleKeys.size) {
        if (visibleKeys[i] != removedKey) return visibleKeys[i]
    }
    for (i in (index - 1) downTo 0) {
        if (visibleKeys[i] != removedKey) return visibleKeys[i]
    }
    return null
}

/**
 * Resolves the next session to switch to when archiving the currently selected session.
 * Uses the caller's visible list (drawer filter/search/grouping/cross-host order) first, and
 * falls back to the unfiltered active workspace order only when [targetKey] was not present
 * in the currently active drawer filter (for example, archiving from the top bar while a
 * drawer filter excluded the active session).
 */
internal fun resolveNextSessionCandidateForArchive(
    state: CoreSnapshot?,
    targetKey: WorkspaceSessionKey,
    targetArchived: Boolean,
    criteria: SessionListFilterCriteria,
    archiveOverrides: Map<WorkspaceSessionKey, Boolean>,
    sending: Boolean,
    explicitVisibleOrder: List<WorkspaceSessionKey>? = null,
    selectionCleared: Boolean = false,
): WorkspaceSessionKey? {
    if (!targetArchived) return null
    val primaryList = explicitVisibleOrder ?: computeVisibleWorkspaceSessionOrder(
        state = state,
        criteria = criteria.copy(showArchived = false),
        archiveOverrides = archiveOverrides,
        sending = sending,
        selectionCleared = selectionCleared,
    )
    if (targetKey in primaryList) {
        return computeNextSessionCandidate(primaryList, targetKey)
    }
    val unfilteredActive = computeVisibleWorkspaceSessionOrder(
        state = state,
        criteria = SessionListFilterCriteria(
            showArchived = false,
            filter = SessionListFilter.ALL,
            groupByProject = criteria.groupByProject,
            query = "",
        ),
        archiveOverrides = archiveOverrides,
        sending = sending,
        selectionCleared = selectionCleared,
    )
    return computeNextSessionCandidate(unfilteredActive, targetKey)
}

/**
 * Holds the client's empty-state lock after archiving the last visible session (e.g. under an active
 * filter or search). Does NOT unlock when Core auto-switches to an out-of-filter non-null session;
 * unlocks only when Core itself reports `selectedSession == null`, the user completes an explicit
 * navigation/creation, or the triggering archive fails/times out while its nav token is still current.
 */
internal class ClearedSelectionLock {
    var isActive: Boolean = false
        private set
    var navToken: Long? = null
        private set

    fun enter(navToken: Long) {
        isActive = true
        this.navToken = navToken
    }

    fun reconcileWithSnapshot(selectedHost: String?, selectedSession: String?): Boolean {
        if (!isActive) return false
        if (selectedHost.isNullOrEmpty() || selectedSession.isNullOrEmpty()) {
            isActive = false
            navToken = null
            return true
        }
        return false
    }

    fun releaseOnNavigation(): Boolean {
        if (!isActive) return false
        isActive = false
        navToken = null
        return true
    }

    fun restoreOnArchiveFailure(
        expectedNavToken: Long,
        isTokenCurrent: (Long) -> Boolean,
    ): Boolean {
        if (!isActive || navToken != expectedNavToken || !isTokenCurrent(expectedNavToken)) {
            return false
        }
        isActive = false
        navToken = null
        return true
    }
}

internal enum class SessionArchiveOutcome {
    SUCCEEDED,
    DUPLICATE_IGNORED,
    TIMED_OUT,
    FAILED,
}

internal data class SessionArchiveResult(
    val outcome: SessionArchiveOutcome,
    val generation: Long = 0L,
    val nextCandidate: WorkspaceSessionKey? = null,
    val clearedSelection: Boolean = false,
    val rolledBack: Boolean = false,
    val snapshotAlreadyMatched: Boolean = false,
    val error: Throwable? = null,
)

/**
 * Per-session optimistic archive tracker and coordinator.
 *
 * - Uses per-key [archivingKeys] instead of a global busy lock so archiving one session never
 *   blocks switching to or interacting with other sessions.
 * - Maintains [pendingArchiveOverrides] keyed by [WorkspaceSessionKey] with monotonic per-key
 *   generations for instant (<16ms) UI updates, clean snapshot reconciliation, and failure rollback.
 * - Coordinates latest-wins next-session switching and respects newer user navigation tokens so
 *   a late archive completion or failure never overwrites a user-initiated switch.
 */
internal class SessionArchiveCoordinator {
    private data class Entry(
        val targetArchived: Boolean,
        val generation: Long,
        val inFlight: Boolean,
    )

    private val entries = linkedMapOf<WorkspaceSessionKey, Entry>()
    private var nextGeneration: Long = 0L

    val archivingKeys: Set<WorkspaceSessionKey>
        get() = entries.filterValues { it.inFlight }.keys.toSet()

    val pendingArchiveOverrides: Map<WorkspaceSessionKey, Boolean>
        get() = entries.mapValues { it.value.targetArchived }

    fun isArchiving(key: WorkspaceSessionKey): Boolean = entries[key]?.inFlight == true

    fun effectiveArchived(key: WorkspaceSessionKey, coreArchived: Boolean): Boolean =
        entries[key]?.targetArchived ?: coreArchived

    fun begin(key: WorkspaceSessionKey, targetArchived: Boolean): Long? {
        val existing = entries[key]
        if (existing != null && existing.inFlight) return null
        val generation = ++nextGeneration
        entries[key] = Entry(
            targetArchived = targetArchived,
            generation = generation,
            inFlight = true,
        )
        return generation
    }

    fun completeSuccess(
        key: WorkspaceSessionKey,
        generation: Long,
        snapshotAlreadyMatches: Boolean,
    ): Boolean {
        val existing = entries[key] ?: return false
        if (existing.generation != generation) return false
        if (snapshotAlreadyMatches) {
            entries.remove(key)
        } else {
            entries[key] = existing.copy(inFlight = false)
        }
        return true
    }

    fun completeFailure(key: WorkspaceSessionKey, generation: Long): Boolean {
        val existing = entries[key] ?: return false
        if (existing.generation != generation) return false
        entries.remove(key)
        return true
    }

    fun reconcileWithSnapshot(snapshot: CoreSnapshot?): Boolean {
        if (snapshot == null || entries.isEmpty()) return false
        val byKey = hashMapOf<WorkspaceSessionKey, SessionInfo>()
        for (conn in snapshot.hostConnections) {
            for (session in conn.sessions) {
                byKey[WorkspaceSessionKey(conn.hostId, session.id)] = session
            }
        }
        val toRemove = mutableListOf<WorkspaceSessionKey>()
        for ((key, entry) in entries) {
            if (entry.inFlight) continue
            val session = byKey[key]
            if (session == null || session.archived == entry.targetArchived) {
                toRemove.add(key)
            }
        }
        if (toRemove.isEmpty()) return false
        for (key in toRemove) entries.remove(key)
        return true
    }

    fun clearSettledIfGeneration(key: WorkspaceSessionKey, generation: Long): Boolean {
        val existing = entries[key] ?: return false
        if (existing.inFlight || existing.generation != generation) return false
        entries.remove(key)
        return true
    }

    suspend fun archiveWithOptimisticUpdate(
        targetKey: WorkspaceSessionKey,
        targetArchived: Boolean,
        isCurrentlySelected: Boolean,
        nextCandidate: WorkspaceSessionKey?,
        openCoordinator: SessionOpenCoordinator,
        timeoutMs: Long = SESSION_ARCHIVE_TIMEOUT_MS,
        onStateChanged: () -> Unit,
        onSwitchToNext: (WorkspaceSessionKey) -> Unit,
        onClearSelection: (WorkspaceSessionKey, Long) -> Unit,
        onRestoreClearedSelection: (WorkspaceSessionKey, Long) -> Unit,
        commitArchive: suspend (String, String, Boolean) -> Unit,
        snapshotMatchesTarget: () -> Boolean,
    ): SessionArchiveResult {
        val generation = begin(targetKey, targetArchived)
            ?: return SessionArchiveResult(outcome = SessionArchiveOutcome.DUPLICATE_IGNORED)
        onStateChanged()

        var clearedToken: Long? = null
        var switchedNext: WorkspaceSessionKey? = null
        if (targetArchived && isCurrentlySelected) {
            if (nextCandidate != null) {
                switchedNext = nextCandidate
                onSwitchToNext(nextCandidate)
            } else {
                val token = openCoordinator.beginNavigation()
                clearedToken = token
                onClearSelection(targetKey, token)
            }
        }

        return try {
            if (timeoutMs > 0L) {
                withTimeout(timeoutMs) {
                    commitArchive(targetKey.hostId, targetKey.sessionId, targetArchived)
                }
            } else {
                commitArchive(targetKey.hostId, targetKey.sessionId, targetArchived)
            }
            val matched = snapshotMatchesTarget()
            completeSuccess(targetKey, generation, snapshotAlreadyMatches = matched)
            onStateChanged()
            SessionArchiveResult(
                outcome = SessionArchiveOutcome.SUCCEEDED,
                generation = generation,
                nextCandidate = switchedNext,
                clearedSelection = clearedToken != null,
                snapshotAlreadyMatched = matched,
            )
        } catch (timeout: TimeoutCancellationException) {
            val rolledBack = completeFailure(targetKey, generation)
            if (clearedToken != null && openCoordinator.isCurrent(clearedToken)) {
                onRestoreClearedSelection(targetKey, clearedToken)
            }
            onStateChanged()
            SessionArchiveResult(
                outcome = SessionArchiveOutcome.TIMED_OUT,
                generation = generation,
                nextCandidate = switchedNext,
                clearedSelection = clearedToken != null,
                rolledBack = rolledBack,
                error = timeout,
            )
        } catch (cancelled: CancellationException) {
            completeFailure(targetKey, generation)
            if (clearedToken != null && openCoordinator.isCurrent(clearedToken)) {
                onRestoreClearedSelection(targetKey, clearedToken)
            }
            onStateChanged()
            throw cancelled
        } catch (error: Exception) {
            val rolledBack = completeFailure(targetKey, generation)
            if (clearedToken != null && openCoordinator.isCurrent(clearedToken)) {
                onRestoreClearedSelection(targetKey, clearedToken)
            }
            onStateChanged()
            SessionArchiveResult(
                outcome = SessionArchiveOutcome.FAILED,
                generation = generation,
                nextCandidate = switchedNext,
                clearedSelection = clearedToken != null,
                rolledBack = rolledBack,
                error = error,
            )
        }
    }
}
