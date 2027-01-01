package io.github.wenshiqi0.kite.ui

import androidx.annotation.StringRes
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AgentNoticeInfo
import io.github.wenshiqi0.kite.core.AgentPauseStatus
import io.github.wenshiqi0.kite.core.ConnectionStatus
import io.github.wenshiqi0.kite.core.CoreSnapshot
import io.github.wenshiqi0.kite.core.HostConnectionInfo
import io.github.wenshiqi0.kite.core.HostRecord
import io.github.wenshiqi0.kite.core.ResponsePhase
import io.github.wenshiqi0.kite.core.SessionInfo
import io.github.wenshiqi0.kite.core.WorktreeInfo
import io.github.wenshiqi0.kite.core.WorktreeRepoInfo
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlin.math.abs

/** Shared interaction & rendering rules per docs/spec/client-interaction.md. */
internal const val CHAT_TOP_BAR_TABLET_MIN_WIDTH_DP = 600f
internal const val CHAT_TOP_BAR_PHONE_BUDGET = 3
internal const val CHAT_TOP_BAR_TABLET_BUDGET = 5
internal const val CHAT_MORE_MENU_MAX_ITEMS = 8
internal const val CHAT_MORE_MENU_MAX_GROUPS = 3
internal const val SESSION_ROW_HEIGHT_DP = 64
internal const val SESSION_ROW_HOST_MAX_WIDTH_DP = 96f
internal const val SESSION_ROW_HOST_WIDTH_FRACTION = 0.3f
internal const val SESSION_DRAWER_NON_TEXT_WIDTH_DP = 84f // 8*2 list padding + 12*2 row padding + 32 avatar + 12 gap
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
    // U6: "待处理" = Approval + Question only; Paused and Failed are status indicators, not pending.
    SessionListFilter.PENDING -> status == SessionStatus.Question || status == SessionStatus.Attention
}

/**
 * Counts distinct hosts owning at least one non-archived session in the workspace (§2.2).
 * Computed once at workspace level from `state.hostConnections` so filter/search/archived/grouping
 * toggles never cause the executing-machine cue to appear or disappear.
 */
internal fun countHostsWithActiveSessions(hostConnections: List<HostConnectionInfo>): Int =
    hostConnections.asSequence()
        .filter { ws -> ws.sessions.any { !it.archived } }
        .map { it.hostId }
        .distinct()
        .count()

internal fun shouldShowSessionRowHost(hostConnections: List<HostConnectionInfo>): Boolean =
    countHostsWithActiveSessions(hostConnections) >= 2

/** §2.1 L2 host label width cap: `min(96, 0.3 × textColumnWidth)`. */
internal fun sessionRowHostMaxWidthDp(textColumnWidthDp: Float): Float =
    if (textColumnWidthDp <= 0f) 0f
    else minOf(SESSION_ROW_HOST_MAX_WIDTH_DP, textColumnWidthDp * SESSION_ROW_HOST_WIDTH_FRACTION)

private val FORBIDDEN_ALIAS_CHARS = charArrayOf('@', '/', '\\', '[', ']')
private val EMBEDDED_SSH_COMMAND_REGEX = Regex("""(?i)(?:^|[\s\p{P}\p{S}])ssh\s+""")
private val EMBEDDED_HOST_PORT_REGEX = Regex("""[A-Za-z0-9._-]+:[0-9]{1,5}(?![A-Za-z0-9\p{L}])""")

/**
 * Folds full-width ASCII (`U+FF01..U+FF5E`, including `．` `U+FF0E`, `：`, `＠`, `（）`, `０..９`, etc.),
 * ideographic space (`U+3000`), and small full-width punctuation (`﹒`, `﹕`, `﹫`) into ASCII ONCE
 * before scanning for embedded IPs, ports, usernames, or SSH targets (§2.2 B-5).
 */
private fun foldFullWidthForHostCheck(input: String): String = buildString(input.length) {
    for (ch in input) {
        val code = ch.code
        when {
            code in 0xFF01..0xFF5E -> append((code - 0xFEE0).toChar())
            code == 0x3000 -> append(' ')
            code == 0xFE52 -> append('.')
            code == 0xFE55 -> append(':')
            code == 0xFE6B -> append('@')
            else -> append(ch)
        }
    }
}

private fun Char.isAsciiAlphaNumOrDot(): Boolean =
    this in '0'..'9' || this in 'a'..'z' || this in 'A'..'Z' || this == '.'

private fun Char.isAsciiColonRunChar(): Boolean =
    isAsciiAlphaNumOrDot() || this == ':' || this == '%'

private fun Char.isValidRawHostnameChar(): Boolean =
    this in '0'..'9' ||
        this in 'a'..'z' ||
        this in 'A'..'Z' ||
        this == '-' ||
        this == '.' ||
        this == '_'

private fun isHexGroup(group: String): Boolean =
    group.length in 1..4 && group.all { ch ->
        ch in '0'..'9' || ch in 'a'..'f' || ch in 'A'..'F'
    }

private fun isIpv6Literal(withoutZone: String): Boolean {
    if (':' !in withoutZone) return false
    if (!withoutZone.all { ch -> ch in '0'..'9' || ch in 'a'..'f' || ch in 'A'..'F' || ch == ':' || ch == '.' }) {
        return false
    }
    val hasDoubleColon = withoutZone.contains("::")
    if (hasDoubleColon) {
        if (withoutZone.indexOf("::") != withoutZone.lastIndexOf("::")) return false
        val parts = withoutZone.split(':')
        val lastNonEmpty = parts.lastOrNull { it.isNotEmpty() }
        val hasTrailingIpv4 = lastNonEmpty != null && '.' in lastNonEmpty && isDottedNumericIpLiteral(lastNonEmpty)
        val hexParts = if (hasTrailingIpv4) parts.dropLast(1) else parts
        return hexParts.all { it.isEmpty() || isHexGroup(it) }
    }
    val parts = withoutZone.split(':')
    return when {
        parts.size == 8 -> parts.all(::isHexGroup)
        parts.size == 7 -> parts.dropLast(1).all(::isHexGroup) && isDottedNumericIpLiteral(parts.last())
        else -> false
    }
}

private fun isDottedNumericIpLiteral(withoutZone: String): Boolean {
    val parts = withoutZone.split('.')
    if (parts.size < 2) return false
    return parts.all { p -> p.isNotEmpty() && p.all(Char::isDigit) }
}

private fun isIpAddressLiteral(candidate: String, rejectPureDigits: Boolean = true): Boolean {
    val trimmed = candidate.trim()
    if (trimmed.isEmpty()) return false
    // Strip optional brackets and IPv6 zone identifier (e.g. "[fe80::1%en0]" -> "fe80::1").
    val unbracketed = if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
        trimmed.substring(1, trimmed.length - 1)
    } else {
        trimmed
    }
    val withoutZone = unbracketed.substringBefore('%')
    if (withoutZone.isEmpty()) return false
    if (isIpv6Literal(withoutZone)) return true
    if (isDottedNumericIpLiteral(withoutZone)) return true
    if (rejectPureDigits && withoutZone.all(Char::isDigit)) return true
    return false
}

/**
 * Folds full-width ASCII (`0xFF01..0xFF5E`, incl. `．` `U+FF0E`, `：`, `＠`, `（）`, `０..９`) first,
 * then scans embedded IPv4, IPv6 (compressed & full, even after label prefixes like `IP:`),
 * `host:port`, `user@host`, URL schemes, and SSH targets across ANY prefix/colon/punctuation
 * boundary while preserving valid aliases (`Studio Box`, `Mac Studio 2`, `研发主机（主力）`,
 * `主机：北京`, `Work: Dev`, `Build-Box v2.0`) (§2.2 B-5).
 */
private fun containsForbiddenAliasContent(candidate: String): Boolean {
    val folded = foldFullWidthForHostCheck(candidate)
    if (folded.indexOfAny(FORBIDDEN_ALIAS_CHARS) >= 0) return true
    if (folded.contains("::")) return true
    if (EMBEDDED_SSH_COMMAND_REGEX.containsMatchIn(folded)) return true
    if (EMBEDDED_HOST_PORT_REGEX.containsMatchIn(folded)) return true

    val len = folded.length
    // 1. Scan maximal [0-9A-Za-z.] runs across any punctuation/colon/hyphen/CJK boundary for embedded IPv4.
    var i = 0
    while (i < len) {
        while (i < len && !folded[i].isAsciiAlphaNumOrDot()) i++
        if (i >= len) break
        val start = i
        while (i < len && folded[i].isAsciiAlphaNumOrDot()) i++
        val run = folded.substring(start, i).trim('.')
        if (run.isNotEmpty() && isDottedNumericIpLiteral(run)) {
            return true
        }
    }

    // 2. Scan maximal [0-9A-Za-z.:%] runs (checking every colon-delimited suffix) for embedded IPv6
    //    even after label prefixes such as `IP:2001:db8:...`.
    i = 0
    while (i < len) {
        while (i < len && !folded[i].isAsciiColonRunChar()) i++
        if (i >= len) break
        val start = i
        while (i < len && folded[i].isAsciiColonRunChar()) i++
        val run = folded.substring(start, i).trim('.', ':')
        if (':' in run) {
            var suffixStart = 0
            while (suffixStart < run.length) {
                val suffix = run.substring(suffixStart).trim('.', ':')
                if (':' in suffix && isIpAddressLiteral(suffix, rejectPureDigits = false)) {
                    return true
                }
                val nextColon = run.indexOf(':', suffixStart)
                if (nextColon < 0) break
                suffixStart = nextColon + 1
            }
        }
    }
    return false
}

private fun sanitizeHostCandidate(raw: String, allowSpaces: Boolean): String? {
    val trimmed = raw.trim()
    if (trimmed.isEmpty()) return null
    if (trimmed.contains("://")) {
        if (allowSpaces) return null
        val afterScheme = trimmed.substringAfter("://").substringBefore('/').trim()
        if (afterScheme.isEmpty()) return null
        return sanitizeHostCandidate(afterScheme, allowSpaces = false)
    }
    if (allowSpaces) {
        // Every alias (single- or multi-token, with ASCII or CJK punctuation) must be free of
        // embedded IPs, ports, usernames, or SSH targets (§2.2 B-5).
        if (containsForbiddenAliasContent(trimmed)) return null
        if (trimmed.any(Char::isWhitespace)) return trimmed
        // Pure-ASCII hostname-style alias (e.g. "wen-mini.ts.net"): reject pure-digit literals and strip domain suffix.
        if (trimmed.all(Char::isValidRawHostnameChar)) {
            val bare = trimmed.trimEnd('.')
            if (bare.isEmpty() || isIpAddressLiteral(bare, rejectPureDigits = true)) return null
            return bare.substringBefore('.').trim().takeIf { it.isNotEmpty() }
        }
        return trimmed
    }
    if (trimmed.any(Char::isWhitespace)) return null
    // Strip optional user@ prefix (never emit usernames or SSH target strings).
    val hostPort = trimmed.substringAfterLast('@').trim()
    if (hostPort.isEmpty()) return null
    // Strip optional :port on bracketed IPv6 or host:port.
    val bareHost = when {
        hostPort.startsWith('[') -> {
            val endBracket = hostPort.indexOf(']')
            if (endBracket <= 1) return null
            hostPort.substring(0, endBracket + 1)
        }
        hostPort.count { it == ':' } == 1 -> {
            val portPart = hostPort.substringAfter(':')
            if (portPart.isNotEmpty() && portPart.all(Char::isDigit)) {
                hostPort.substringBefore(':')
            } else {
                hostPort
            }
        }
        else -> hostPort
    }.trim().trimEnd('.')
    if (bareHost.isEmpty() ||
        !bareHost.all(Char::isValidRawHostnameChar) ||
        isIpAddressLiteral(bareHost, rejectPureDigits = true)
    ) {
        return null
    }
    // Strip domain suffix (e.g. "wenshiqideMac-mini.local" -> "wenshiqideMac-mini", "wen-h255.tail.ts.net" -> "wen-h255").
    val shortName = bareHost.substringBefore('.').trim()
    return shortName.takeIf { it.isNotEmpty() }
}

/**
 * Formats the §2.2 executing-machine cue for a session row:
 * - User alias / display name first.
 * - Otherwise hostname with domain suffix stripped (`wenshiqideMac-mini.local` -> `wenshiqideMac-mini`).
 * - Never emits an IP address, port, username, or SSH target string.
 * - Returns `null` when only an IP address or blank value is available.
 */
internal fun formatSessionRowHostLabel(
    host: String,
    alias: String? = null,
): String? {
    if (!alias.isNullOrBlank()) {
        sanitizeHostCandidate(alias, allowSpaces = true)?.let { return it }
    }
    return sanitizeHostCandidate(host, allowSpaces = false)
}

/** §1.5 / §2.1 / §3.2 numeric count formatting (`1..99`, `99+`, empty when `<= 0`). */
internal fun formatUnreadCountBadge(count: Int): String = when {
    count <= 0 -> ""
    count > 99 -> "99+"
    else -> count.toString()
}

/**
 * Top-left drawer button unread badge (§3.2 / U2 / U3):
 * `snapshot.unreadTotal - (isViewingConversation ? visibleSession.unreadCount : 0)`
 * strictly equals the sum of row badges in the default unfiltered active session list.
 * Filters and search never change this value.
 */
internal fun computeTopBarDrawerUnreadCount(
    snapshot: CoreSnapshot?,
    isViewingConversation: Boolean,
): Int {
    if (snapshot == null) return 0
    val total = snapshot.unreadTotal.toInt().coerceAtLeast(0)
    if (!isViewingConversation) return total
    val visibleHost = snapshot.selectedHost ?: return total
    val visibleSession = snapshot.selectedSession ?: return total
    val visibleUnread = snapshot.hostConnections
        .firstOrNull { it.hostId == visibleHost }
        ?.sessions
        ?.firstOrNull { it.id == visibleSession && !it.archived && !it.delegatedChild }
        ?.unreadCount?.toInt()
        ?: snapshot.sessions
            .firstOrNull { it.id == visibleSession && !it.archived && !it.delegatedChild }
            ?.unreadCount?.toInt()
        ?: 0
    return (total - visibleUnread).coerceAtLeast(0)
}

/**
 * Session list row unread badge (§2.1 / U2 / U4):
 * Reads `session.unreadCount` directly from Rust Core; suppressed ONLY while that
 * conversation is genuinely visible (`isViewingConversation == true`), NOT merely selected.
 */
internal fun sessionRowUnreadCount(
    session: SessionInfo,
    isSelected: Boolean,
    isViewingConversation: Boolean,
): Int {
    if (isSelected && isViewingConversation) return 0
    return session.unreadCount.toInt().coerceAtLeast(0)
}

/** Validates a user-entered session title for manual rename (Issue 4 / §2.3 / §3.5). */
internal fun validateSessionRenameTitle(raw: String): String? =
    raw.trim().takeIf { it.isNotEmpty() }

internal const val SESSION_OPEN_TIMEOUT_MS = 15_000L
internal const val SESSION_MARK_READ_TIMEOUT_MS = 5_000L

internal enum class SessionOpenOutcome {
    OPENED,
    SUPERSEDED,
    TIMED_OUT,
    FAILED,
}

internal data class SessionOpenResult(
    val outcome: SessionOpenOutcome,
    val token: Long,
    val error: Throwable? = null,
) {
    val opened: Boolean get() = outcome == SessionOpenOutcome.OPENED
}

/**
 * Serializes session-open navigation across drawer, search, handoff, Inbox, and OS notifications
 * with latest-wins generation tracking and bounded timeouts.
 * Per §2.3, opening from any entry calls `markSessionNotificationsRead` BEFORE and independently
 * of the open succeeding so orphaned or deleted sessions never get stuck unread.
 */
internal class SessionOpenCoordinator {
    private var generation: Long = 0L

    val currentGeneration: Long get() = generation

    fun beginNavigation(): Long = ++generation

    fun isCurrent(token: Long): Boolean = token == generation

    suspend fun openMarkingReadFirst(
        token: Long,
        targetHostId: String,
        targetSessionId: String,
        markReadAction: suspend (String, String) -> Unit,
        openAction: suspend () -> Unit,
    ): Boolean {
        if (!isCurrent(token)) return false
        if (targetHostId.isNotEmpty() && targetSessionId.isNotEmpty()) {
            try {
                markReadAction(targetHostId, targetSessionId)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Best-effort mark-read must not block opening the target session.
            }
        }
        if (!isCurrent(token)) return false
        openAction()
        return isCurrent(token)
    }

    /**
     * Latest-wins session open with bounded timeouts for both best-effort mark-read and the
     * underlying open/resume RPC. Returns [SessionOpenOutcome.SUPERSEDED] whenever a newer
     * navigation supersedes [token], ensuring stale or slow callbacks never clobber UI state.
     */
    suspend fun openLatestWithTimeout(
        token: Long,
        targetHostId: String,
        targetSessionId: String,
        timeoutMs: Long = SESSION_OPEN_TIMEOUT_MS,
        markReadAction: suspend (String, String) -> Unit,
        openAction: suspend () -> Unit,
    ): SessionOpenResult {
        if (!isCurrent(token)) {
            return SessionOpenResult(SessionOpenOutcome.SUPERSEDED, token)
        }
        if (targetHostId.isNotEmpty() && targetSessionId.isNotEmpty()) {
            try {
                if (timeoutMs > 0L) {
                    withTimeout(minOf(timeoutMs, SESSION_MARK_READ_TIMEOUT_MS)) {
                        markReadAction(targetHostId, targetSessionId)
                    }
                } else {
                    markReadAction(targetHostId, targetSessionId)
                }
            } catch (_: TimeoutCancellationException) {
                // Best-effort mark-read timeout must not block opening the target session.
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Best-effort mark-read must not block opening the target session.
            }
        }
        if (!isCurrent(token)) {
            return SessionOpenResult(SessionOpenOutcome.SUPERSEDED, token)
        }
        return try {
            if (timeoutMs > 0L) {
                withTimeout(timeoutMs) {
                    openAction()
                }
            } else {
                openAction()
            }
            if (isCurrent(token)) {
                SessionOpenResult(SessionOpenOutcome.OPENED, token)
            } else {
                SessionOpenResult(SessionOpenOutcome.SUPERSEDED, token)
            }
        } catch (timeout: TimeoutCancellationException) {
            if (isCurrent(token)) {
                SessionOpenResult(SessionOpenOutcome.TIMED_OUT, token, timeout)
            } else {
                SessionOpenResult(SessionOpenOutcome.SUPERSEDED, token)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            if (isCurrent(token)) {
                SessionOpenResult(SessionOpenOutcome.FAILED, token, error)
            } else {
                SessionOpenResult(SessionOpenOutcome.SUPERSEDED, token)
            }
        }
    }
}

/**
 * Applies an optimistic unread update to local notices and commits to Core;
 * if the Core write fails or is cancelled, re-syncs from Core (under `NonCancellable` on cancellation)
 * and only falls back to `previous` when no newer state replaced the optimistic list.
 */
internal suspend fun applyOptimisticNoticeUpdateWithRollback(
    readCurrent: () -> List<AgentNoticeInfo>,
    writeCurrent: (List<AgentNoticeInfo>) -> Unit,
    optimisticTransform: (List<AgentNoticeInfo>) -> List<AgentNoticeInfo>,
    commitToCore: suspend () -> Unit,
    resyncFromCore: suspend () -> List<AgentNoticeInfo>,
) {
    val previous = readCurrent()
    val optimistic = optimisticTransform(previous)
    writeCurrent(optimistic)
    try {
        commitToCore()
    } catch (cancelled: CancellationException) {
        val recovered = withContext(NonCancellable) {
            runCatching { resyncFromCore() }.getOrNull()
        }
        if (readCurrent() == optimistic) {
            writeCurrent(recovered ?: previous)
        }
        throw cancelled
    } catch (failure: Exception) {
        val recovered = runCatching { resyncFromCore() }.getOrNull()
        if (readCurrent() == optimistic) {
            writeCurrent(recovered ?: previous)
        }
        throw failure
    }
}

/**
 * Pure presentation model for one session list row (§2.1 / §2.2).
 * Deliberately excludes provider text, model, git repo/branch/worktree/lock,
 * permission policy, handoff origin, session ID, archived pill, and task counts.
 * `hostLabel` is non-null only when the workspace-level multi-host gate holds and a non-IP name exists.
 */
internal data class SessionRowPresentation(
    val provider: String,
    val title: String?,
    val updatedMs: Long,
    val status: SessionStatusIndicator,
    val preview: String,
    val unreadCount: Int = 0,
    val hostLabel: String? = null,
) {
    val unreadBadgeLabel: String get() = formatUnreadCountBadge(unreadCount)
}

internal fun buildSessionRowPresentation(
    session: SessionInfo,
    effectiveStatus: SessionStatus,
    unreadCount: Int = 0,
    hostLabel: String? = null,
): SessionRowPresentation = SessionRowPresentation(
    provider = session.provider,
    title = session.title.trim().takeIf { it.isNotEmpty() },
    updatedMs = session.updatedMs,
    status = sessionStatusIndicator(effectiveStatus),
    preview = session.preview.trim().replace(Regex("\\s+"), " "),
    unreadCount = unreadCount.coerceAtLeast(0),
    hostLabel = hostLabel,
)

internal enum class SessionRowMenuAction { MARK_READ, RENAME, HANDOFF, ARCHIVE_OR_RESTORE, DELETE }

internal data class SessionRowMenuItem(
    val action: SessionRowMenuAction,
    val groupIndex: Int,
    val icon: Mark,
    val destructive: Boolean = false,
)

/** §2.3 fixed row action order: 标为已读 (unread > 0) / 重命名… / 交接到… | 归档/恢复, 删除… */
internal fun buildSessionRowMenuItems(
    unreadCount: Int = 0,
    includeHandoff: Boolean,
    archived: Boolean,
): List<SessionRowMenuItem> = buildList {
    if (unreadCount > 0) {
        add(SessionRowMenuItem(SessionRowMenuAction.MARK_READ, groupIndex = 0, icon = Mark.Check))
    }
    add(SessionRowMenuItem(SessionRowMenuAction.RENAME, groupIndex = 0, icon = Mark.Edit))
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
