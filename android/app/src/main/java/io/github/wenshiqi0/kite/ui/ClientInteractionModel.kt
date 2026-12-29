package io.github.wenshiqi0.kite.ui

import androidx.annotation.StringRes
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AgentPauseStatus
import io.github.wenshiqi0.kite.core.CoreSnapshot
import io.github.wenshiqi0.kite.core.HostRecord
import io.github.wenshiqi0.kite.core.ResponsePhase
import io.github.wenshiqi0.kite.core.SessionInfo
import io.github.wenshiqi0.kite.core.WorktreeInfo
import io.github.wenshiqi0.kite.core.WorktreeRepoInfo
import kotlin.math.abs

/** Shared interaction & rendering rules per docs/spec/client-interaction.md. */
internal const val CHAT_TOP_BAR_TABLET_MIN_WIDTH_DP = 600f
internal const val CHAT_TOP_BAR_PHONE_BUDGET = 3
internal const val CHAT_TOP_BAR_TABLET_BUDGET = 5
internal const val CHAT_MORE_MENU_MAX_ITEMS = 8
internal const val CHAT_MORE_MENU_MAX_GROUPS = 3
internal const val SESSION_ROW_HEIGHT_DP = 64
internal const val USER_BUBBLE_MAX_WIDTH_DP = 340
internal const val ASSISTANT_BUBBLE_MAX_WIDTH_DP = 640
internal const val RELATIVE_TIME_JUST_NOW_MS = 45_000L
internal const val RADIO_LIST_MAX_INLINE_ITEMS = 8

/**
 * Live overlay state for the currently selected `(hostId, sessionId)` pair so chat header,
 * Session Info, and session drawer (status dot, label, filter, and filter counts) always agree (§1.4, §2.4).
 */
internal data class SelectedSessionLiveStatus(
    val hostId: String,
    val sessionId: String,
    val hasQuestion: Boolean,
    val hasApproval: Boolean,
    val paused: Boolean,
    val responseInProgress: Boolean,
) {
    fun matches(hostId: String, sessionId: String): Boolean =
        this.hostId == hostId && this.sessionId == sessionId
}

internal fun isResponseInProgress(phase: ResponsePhase): Boolean =
    phase == ResponsePhase.SENDING ||
        phase == ResponsePhase.THINKING ||
        phase == ResponsePhase.TOOL ||
        phase == ResponsePhase.RESPONDING

internal fun selectedSessionLiveStatus(
    state: CoreSnapshot?,
    sending: Boolean,
    fallbackSessionId: String? = null,
): SelectedSessionLiveStatus? {
    val hostId = state?.selectedHost ?: return null
    val sessionId = state.selectedSession ?: fallbackSessionId ?: return null
    val phase = responsePresentationPhase(
        phase = state.responsePhase,
        sending = sending,
        hasQuestion = state.question != null,
        hasApproval = state.approval != null,
    )
    return SelectedSessionLiveStatus(
        hostId = hostId,
        sessionId = sessionId,
        hasQuestion = state.question != null,
        hasApproval = state.approval != null,
        paused = state.agentPause == AgentPauseStatus.PAUSED,
        responseInProgress = isResponseInProgress(phase),
    )
}

internal fun resolveEffectiveSessionStatus(
    hostId: String,
    sessionId: String,
    rawStatus: String,
    connected: Boolean,
    selectedLive: SelectedSessionLiveStatus?,
): SessionStatus {
    if (!connected) return SessionStatus.Disconnected
    if (selectedLive != null && selectedLive.matches(hostId, sessionId)) {
        return when {
            selectedLive.hasQuestion -> SessionStatus.Question
            selectedLive.hasApproval -> SessionStatus.Attention
            selectedLive.paused -> SessionStatus.Paused
            selectedLive.responseInProgress -> SessionStatus.Running
            else -> sessionStatus(rawStatus, connected = true)
        }
    }
    return sessionStatus(rawStatus, connected = true)
}

internal enum class SessionListFilter(@param:StringRes val labelRes: Int) {
    ALL(R.string.session_filter_all),
    RUNNING(R.string.session_filter_running),
    PENDING(R.string.session_filter_pending),
}

internal enum class SessionDotTone { RUNNING, WARNING, ERROR }

/** §1.4 unified status presentation for session rows, top bar, and Session Info. */
internal data class SessionStatusIndicator(
    val dotTone: SessionDotTone?,
    @param:StringRes val labelRes: Int?,
    @param:StringRes val dotA11yRes: Int?,
    val offlineDimmed: Boolean,
)

internal fun sessionStatusIndicator(status: SessionStatus): SessionStatusIndicator = when (status) {
    SessionStatus.Running, SessionStatus.Starting -> SessionStatusIndicator(
        dotTone = SessionDotTone.RUNNING,
        labelRes = null,
        dotA11yRes = R.string.session_running,
        offlineDimmed = false,
    )
    SessionStatus.Question -> SessionStatusIndicator(
        dotTone = SessionDotTone.WARNING,
        labelRes = R.string.session_question,
        dotA11yRes = R.string.session_question,
        offlineDimmed = false,
    )
    SessionStatus.Attention -> SessionStatusIndicator(
        dotTone = SessionDotTone.WARNING,
        labelRes = R.string.session_status_approval,
        dotA11yRes = R.string.session_status_approval,
        offlineDimmed = false,
    )
    SessionStatus.Paused -> SessionStatusIndicator(
        dotTone = SessionDotTone.WARNING,
        labelRes = R.string.agent_paused,
        dotA11yRes = R.string.agent_paused,
        offlineDimmed = false,
    )
    SessionStatus.Failed -> SessionStatusIndicator(
        dotTone = SessionDotTone.ERROR,
        labelRes = R.string.session_status_failed,
        dotA11yRes = R.string.session_status_failed,
        offlineDimmed = false,
    )
    SessionStatus.Disconnected -> SessionStatusIndicator(
        dotTone = null,
        labelRes = R.string.session_status_offline,
        dotA11yRes = null,
        offlineDimmed = true,
    )
    SessionStatus.Completed,
    SessionStatus.Idle,
    SessionStatus.Saved,
    SessionStatus.Released,
    SessionStatus.Stopped,
    SessionStatus.Unknown,
    -> SessionStatusIndicator(
        dotTone = null,
        labelRes = null,
        dotA11yRes = null,
        offlineDimmed = false,
    )
}

internal fun sessionMatchesFilter(status: SessionStatus, filter: SessionListFilter): Boolean = when (filter) {
    SessionListFilter.ALL -> true
    SessionListFilter.RUNNING -> status == SessionStatus.Running || status == SessionStatus.Starting
    SessionListFilter.PENDING -> status == SessionStatus.Question ||
        status == SessionStatus.Attention ||
        status == SessionStatus.Paused ||
        status == SessionStatus.Failed
}

/**
 * Pure presentation model for one session list row (§2.1 / §2.2).
 * Deliberately excludes host, provider text, model, git repo/branch/worktree/lock,
 * permission policy, handoff origin, session ID, archived pill, and task counts.
 */
internal data class SessionRowPresentation(
    val provider: String,
    val title: String?,
    val updatedMs: Long,
    val status: SessionStatusIndicator,
    val preview: String,
    val unreadDot: Boolean,
)

internal fun buildSessionRowPresentation(
    session: SessionInfo,
    effectiveStatus: SessionStatus,
    unreadDot: Boolean = false,
): SessionRowPresentation = SessionRowPresentation(
    provider = session.provider,
    title = session.title.trim().takeIf { it.isNotEmpty() },
    updatedMs = session.updatedMs,
    status = sessionStatusIndicator(effectiveStatus),
    preview = session.preview.trim().replace(Regex("\\s+"), " "),
    unreadDot = unreadDot,
)

internal enum class SessionRowMenuAction { HANDOFF, ARCHIVE_OR_RESTORE, DELETE }

internal data class SessionRowMenuItem(
    val action: SessionRowMenuAction,
    val groupIndex: Int,
    val icon: Mark,
    val destructive: Boolean = false,
)

/** §2.3 fixed row action order: 交接到… | 归档/恢复, 删除… */
internal fun buildSessionRowMenuItems(
    includeHandoff: Boolean,
    archived: Boolean,
): List<SessionRowMenuItem> = buildList {
    if (includeHandoff) {
        add(SessionRowMenuItem(SessionRowMenuAction.HANDOFF, groupIndex = 0, icon = Mark.Handoff))
    }
    add(
        SessionRowMenuItem(
            action = SessionRowMenuAction.ARCHIVE_OR_RESTORE,
            groupIndex = 1,
            icon = if (archived) Mark.Refresh else Mark.Archive,
        ),
    )
    add(
        SessionRowMenuItem(
            action = SessionRowMenuAction.DELETE,
            groupIndex = 1,
            icon = Mark.Trash,
            destructive = true,
        ),
    )
}

internal enum class TopBarSlot { INBOX, TASKS, SWARM, DESKTOP, MORE }

/** §3.2 top-bar action budget & right-to-left slot order. */
internal data class ChatTopBarActionLayout(
    val wide: Boolean,
    val inlineSlots: List<TopBarSlot>,
    val overflowInbox: Boolean,
) {
    val maxBudget: Int get() = if (wide) CHAT_TOP_BAR_TABLET_BUDGET else CHAT_TOP_BAR_PHONE_BUDGET
}

internal fun computeChatTopBarActionLayout(
    widthDp: Float,
    inboxVisible: Boolean,
    hasTasks: Boolean,
    hasSwarm: Boolean,
): ChatTopBarActionLayout {
    val wide = widthDp >= CHAT_TOP_BAR_TABLET_MIN_WIDTH_DP
    val budget = if (wide) CHAT_TOP_BAR_TABLET_BUDGET else CHAT_TOP_BAR_PHONE_BUDGET
    val rightAnchored = buildList {
        if (hasTasks) add(TopBarSlot.TASKS)
        if (hasSwarm) add(TopBarSlot.SWARM)
        if (wide) add(TopBarSlot.DESKTOP)
        add(TopBarSlot.MORE)
    }
    val canShowInlineInbox = inboxVisible && (rightAnchored.size + 1 <= budget)
    val slots = buildList {
        if (canShowInlineInbox) add(TopBarSlot.INBOX)
        addAll(rightAnchored)
    }
    return ChatTopBarActionLayout(
        wide = wide,
        inlineSlots = slots,
        overflowInbox = inboxVisible && !canShowInlineInbox,
    )
}

internal enum class ChatMoreMenuAction {
    INBOX_OVERFLOW,
    FIND,
    TURNS_AND_BOOKMARKS,
    REMOTE_DESKTOP,
    HANDOFF,
    PAUSE_OR_RESUME,
    TERMINAL,
    ARCHIVE_OR_RESTORE,
    DELETE,
}

internal data class ChatMoreMenuItem(
    val action: ChatMoreMenuAction,
    @param:StringRes val labelRes: Int,
    val icon: Mark,
    val enabled: Boolean = true,
    val destructive: Boolean = false,
)

/** §3.3 / §3.4 strict main-chat overflow menu model. */
internal data class ChatMoreMenuSpec(
    val overflowInboxItem: ChatMoreMenuItem?,
    val groups: List<List<ChatMoreMenuItem>>,
) {
    val executableItemCount: Int get() = groups.sumOf { it.size }
    val allCoreItems: List<ChatMoreMenuItem> get() = groups.flatten()
}

internal fun buildChatMoreMenuSpec(
    wide: Boolean,
    overflowInbox: Boolean,
    desktopConnected: Boolean,
    desktopVisible: Boolean,
    stopTakeover: Boolean,
    hasSession: Boolean,
    sessionArchived: Boolean,
    sessionBusy: Boolean,
    connected: Boolean,
    canPause: Boolean,
    agentPaused: Boolean,
    hasTerminal: Boolean,
): ChatMoreMenuSpec {
    val inboxItem = if (overflowInbox) {
        ChatMoreMenuItem(
            action = ChatMoreMenuAction.INBOX_OVERFLOW,
            labelRes = R.string.inbox_title,
            icon = Mark.Bell,
            enabled = true,
        )
    } else {
        null
    }

    val group1 = listOf(
        ChatMoreMenuItem(
            action = ChatMoreMenuAction.FIND,
            labelRes = R.string.chat_find_in_session,
            icon = Mark.Search,
        ),
        ChatMoreMenuItem(
            action = ChatMoreMenuAction.TURNS_AND_BOOKMARKS,
            labelRes = R.string.chat_turns_and_bookmarks_menu,
            icon = Mark.Turns,
        ),
    )

    val group2 = buildList {
        if (!wide && desktopConnected) {
            val desktopLabel = when {
                stopTakeover -> R.string.desktop_stop_operate
                desktopVisible -> R.string.desktop_return
                else -> R.string.desktop_title
            }
            add(
                ChatMoreMenuItem(
                    action = ChatMoreMenuAction.REMOTE_DESKTOP,
                    labelRes = desktopLabel,
                    icon = if (stopTakeover) Mark.Pointer else Mark.Monitor,
                    enabled = true,
                ),
            )
        }
        if (hasSession) {
            add(
                ChatMoreMenuItem(
                    action = ChatMoreMenuAction.HANDOFF,
                    labelRes = R.string.handoff_session_menu_action,
                    icon = Mark.Handoff,
                    enabled = connected && !sessionBusy && !sessionArchived,
                ),
            )
        }
        if (canPause) {
            add(
                ChatMoreMenuItem(
                    action = ChatMoreMenuAction.PAUSE_OR_RESUME,
                    labelRes = if (agentPaused) R.string.resume_agent_short else R.string.pause_agent_short,
                    icon = if (agentPaused) Mark.Play else Mark.Pause,
                    enabled = connected,
                ),
            )
        }
        if (hasTerminal) {
            add(
                ChatMoreMenuItem(
                    action = ChatMoreMenuAction.TERMINAL,
                    labelRes = R.string.terminal_output,
                    icon = Mark.Terminal,
                    enabled = connected,
                ),
            )
        }
    }

    val group3 = if (hasSession) {
        listOf(
            ChatMoreMenuItem(
                action = ChatMoreMenuAction.ARCHIVE_OR_RESTORE,
                labelRes = if (sessionArchived) R.string.restore_session_short else R.string.archive_session_short,
                icon = if (sessionArchived) Mark.Refresh else Mark.Archive,
                enabled = connected && !sessionBusy,
            ),
            ChatMoreMenuItem(
                action = ChatMoreMenuAction.DELETE,
                labelRes = R.string.delete_session_menu_action,
                icon = Mark.Trash,
                enabled = connected && !sessionBusy,
                destructive = true,
            ),
        )
    } else {
        emptyList()
    }

    val groups = listOf(group1, group2, group3).filter { it.isNotEmpty() }
    return ChatMoreMenuSpec(overflowInboxItem = inboxItem, groups = groups)
}

internal fun isJustNow(updatedMs: Long, nowMs: Long): Boolean =
    updatedMs > 0L && abs(nowMs - updatedMs) < RELATIVE_TIME_JUST_NOW_MS

internal sealed interface RelativeTimeBucket {
    data object Empty : RelativeTimeBucket
    data object JustNow : RelativeTimeBucket
    data class Minutes(val count: Int) : RelativeTimeBucket
    data class Hours(val count: Int) : RelativeTimeBucket
    data class Days(val count: Int) : RelativeTimeBucket
    data class DateFallback(val updatedMs: Long) : RelativeTimeBucket
}

internal fun classifyRelativeTime(updatedMs: Long, nowMs: Long): RelativeTimeBucket {
    if (updatedMs <= 0L) return RelativeTimeBucket.Empty
    val diffMs = (nowMs - updatedMs).coerceAtLeast(0L)
    return when {
        diffMs < RELATIVE_TIME_JUST_NOW_MS -> RelativeTimeBucket.JustNow
        diffMs < 60L * 60_000L -> RelativeTimeBucket.Minutes((diffMs / 60_000L).toInt().coerceAtLeast(1))
        diffMs < 24L * 60L * 60_000L -> RelativeTimeBucket.Hours((diffMs / (60L * 60_000L)).toInt().coerceAtLeast(1))
        diffMs < 30L * 24L * 60L * 60_000L -> RelativeTimeBucket.Days((diffMs / (24L * 60L * 60_000L)).toInt().coerceAtLeast(1))
        else -> RelativeTimeBucket.DateFallback(updatedMs)
    }
}

/** §4.3 / §4.5 current turn: last turn whose user message top edge is within the viewport's top third. */
internal fun resolveCurrentTurnKey(
    turns: List<TurnStop>,
    visibleItems: List<VisibleChatItem>,
    rowIndexOf: (String) -> Int?,
    leadingRows: Int,
    viewportStartOffset: Int,
    viewportEndOffset: Int,
): String? {
    if (turns.isEmpty() || visibleItems.isEmpty()) return turns.firstOrNull()?.key
    val firstVisibleIndex = visibleItems.minOf { it.index }
    val visibleByKey = visibleItems.associateBy { it.key }
    val topThirdEdge = viewportStartOffset + ((viewportEndOffset - viewportStartOffset) / 3)
    var candidate: String? = null
    for (turn in turns) {
        val rowIdx = rowIndexOf(turn.key) ?: continue
        val listIndex = leadingRows + rowIdx
        val visible = visibleByKey[turn.key]
        if (listIndex < firstVisibleIndex) {
            candidate = turn.key
        } else if (visible != null && visible.offset <= topThirdEdge) {
            candidate = turn.key
        }
    }
    if (candidate != null) return candidate
    // If no turn has crossed the upper third yet, pick the first visible turn (or first turn).
    return turns.firstOrNull { visibleByKey.containsKey(it.key) }?.key ?: turns.first().key
}

/** §5.4 mobile find bar always renders at most 2 rows (input row + tools/load-older row). */
internal const val MOBILE_FIND_BAR_MAX_ROWS = 2

internal data class WorktreePickerEntry(
    val repo: WorktreeRepoInfo,
    val worktree: WorktreeInfo,
)

internal fun filterHosts(hosts: List<HostRecord>, query: String): List<HostRecord> {
    val q = query.trim().lowercase()
    if (q.isEmpty()) return hosts
    val nameMatches = ArrayList<HostRecord>()
    val secondaryMatches = ArrayList<HostRecord>()
    for (host in hosts) {
        if (host.host.lowercase().contains(q)) {
            nameMatches += host
        } else if (host.username.lowercase().contains(q)) {
            secondaryMatches += host
        }
    }
    return nameMatches + secondaryMatches
}

internal fun filterWorktreeEntries(repos: List<WorktreeRepoInfo>, query: String): List<WorktreePickerEntry> {
    val q = query.trim().lowercase()
    val primaryMatches = ArrayList<WorktreePickerEntry>()
    val pathMatches = ArrayList<WorktreePickerEntry>()
    for (repo in repos) {
        val repoNameLower = repo.repoName.lowercase()
        for (wt in repo.worktrees) {
            val entry = WorktreePickerEntry(repo, wt)
            if (q.isEmpty()) {
                primaryMatches += entry
                continue
            }
            val branchLower = wt.branch.lowercase()
            val shaLower = wt.headSha.lowercase()
            val displayPathLower = formatWorktreeDisplayPath(wt.path, repo.repoRoot).lowercase()
            val fullPathLower = wt.path.lowercase()
            if (branchLower.contains(q) || repoNameLower.contains(q) || shaLower.contains(q)) {
                primaryMatches += entry
            } else if (displayPathLower.contains(q) || fullPathLower.contains(q)) {
                pathMatches += entry
            }
        }
    }
    return primaryMatches + pathMatches
}

internal fun filterWorktreeRepos(repos: List<WorktreeRepoInfo>, query: String): List<WorktreeRepoInfo> {
    val q = query.trim().lowercase()
    if (q.isEmpty()) return repos
    val nameMatches = ArrayList<WorktreeRepoInfo>()
    val rootMatches = ArrayList<WorktreeRepoInfo>()
    for (repo in repos) {
        if (repo.repoName.lowercase().contains(q)) {
            nameMatches += repo
        } else if (repo.repoRoot.lowercase().contains(q)) {
            rootMatches += repo
        }
    }
    return nameMatches + rootMatches
}

/**
 * Single-modal internal navigation views for NewSessionDialog and SessionHandoffDialog (§6:
 * at most one modal layer open at a time, preserving all form drafts across sub-view transitions).
 */
internal sealed interface SessionFormSubView {
    data object Main : SessionFormSubView
    data object HostPicker : SessionFormSubView
    data object WorktreePicker : SessionFormSubView
    data object RepoPicker : SessionFormSubView
    data class ConfirmRemoveWorktree(
        val repo: WorktreeRepoInfo,
        val worktree: WorktreeInfo,
        val returnTo: SessionFormSubView = WorktreePicker,
    ) : SessionFormSubView
    data object ConfirmImmediateSend : SessionFormSubView
}

/** Pops one internal sub-view, or returns null when Main should dismiss the single modal sheet. */
internal fun popSessionFormSubView(current: SessionFormSubView): SessionFormSubView? = when (current) {
    SessionFormSubView.Main -> null
    SessionFormSubView.HostPicker,
    SessionFormSubView.WorktreePicker,
    SessionFormSubView.RepoPicker,
    SessionFormSubView.ConfirmImmediateSend,
    -> SessionFormSubView.Main
    is SessionFormSubView.ConfirmRemoveWorktree -> current.returnTo
}
