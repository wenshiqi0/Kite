package io.github.wenshiqi0.kite.ui

import androidx.annotation.StringRes
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AgentNoticeInfo
import io.github.wenshiqi0.kite.core.AgentNoticeKind

/** UI-only presentation mapping for the unified multi-host Inbox; counts originate from Rust Core. */
enum class InboxFilter(@param:StringRes val label: Int) {
    ALL(R.string.inbox_filter_all),
    PENDING(R.string.inbox_filter_pending),
}

enum class PushChannelOption(val wireId: String, @param:StringRes val label: Int) {
    FCM("fcm", R.string.inbox_push_channel_fcm),
    NTFY("ntfy", R.string.inbox_push_channel_ntfy),
    UNIFIED_PUSH("unifiedpush", R.string.inbox_push_channel_unifiedpush);

    val selfHosted: Boolean get() = this != FCM

    companion object {
        fun fromWireId(value: String?): PushChannelOption =
            entries.firstOrNull { it.wireId == value?.trim()?.lowercase() } ?: FCM
    }
}

enum class InboxBadgeTone { NONE, WARNING, LINK }

/**
 * Inbox badge presentation (§3.2):
 * - Chat top bar uses [inboxBadge] (pending-only, `WARNING` tone, hidden when pending == 0).
 * - Session-list / drawer entry uses [drawerInboxBadge] (`WARNING` when pending > 0, `LINK` unread
 *   badge when pending == 0 && unreadTotal > 0 so unread records remain discoverable).
 */
data class InboxBadge(
    val total: Int,
    val pendingActionCount: Int,
    val label: String,
    val unreadTotal: Int = 0,
    val tone: InboxBadgeTone = if (pendingActionCount > 0) InboxBadgeTone.WARNING else InboxBadgeTone.NONE,
) {
    val visible: Boolean get() = total > 0
    val urgent: Boolean get() = pendingActionCount > 0
}

internal fun inboxBadge(pendingActionCount: Int): InboxBadge {
    val pending = pendingActionCount.coerceAtLeast(0)
    return InboxBadge(
        total = pending,
        pendingActionCount = pending,
        label = formatUnreadCountBadge(pending),
        unreadTotal = 0,
        tone = if (pending > 0) InboxBadgeTone.WARNING else InboxBadgeTone.NONE,
    )
}

internal fun drawerInboxBadge(pendingActionCount: Int, unreadTotal: Int): InboxBadge {
    val pending = pendingActionCount.coerceAtLeast(0)
    val unread = unreadTotal.coerceAtLeast(0)
    return when {
        pending > 0 -> InboxBadge(
            total = pending,
            pendingActionCount = pending,
            label = formatUnreadCountBadge(pending),
            unreadTotal = unread,
            tone = InboxBadgeTone.WARNING,
        )
        unread > 0 -> InboxBadge(
            total = unread,
            pendingActionCount = 0,
            label = formatUnreadCountBadge(unread),
            unreadTotal = unread,
            tone = InboxBadgeTone.LINK,
        )
        else -> InboxBadge(
            total = 0,
            pendingActionCount = 0,
            label = "",
            unreadTotal = 0,
            tone = InboxBadgeTone.NONE,
        )
    }
}

internal fun defaultInboxFilter(): InboxFilter = InboxFilter.ALL

internal fun isActionableNoticeKind(kind: AgentNoticeKind): Boolean =
    kind == AgentNoticeKind.ATTENTION || kind == AgentNoticeKind.QUESTION || kind == AgentNoticeKind.FAILED

internal fun filterInboxNotices(filter: InboxFilter, notices: List<AgentNoticeInfo>): List<AgentNoticeInfo> = when (filter) {
    InboxFilter.PENDING -> emptyList()
    InboxFilter.ALL -> notices.sortedByDescending { it.createdMs }
}

internal fun showPendingActionsSection(filter: InboxFilter, pendingCount: Int): Boolean =
    pendingCount > 0 && (filter == InboxFilter.PENDING || filter == InboxFilter.ALL)

/**
 * Formats compact host labels on Inbox pending and history cards using the same
 * §2.2 alias-first / domain-strip / no-IP rule as session rows.
 */
internal fun formatInboxHostLabel(
    hostLabel: String,
    hostAddress: String? = null,
    hostAlias: String? = null,
): String {
    val candidates = listOfNotNull(
        hostAlias?.trim()?.takeIf { it.isNotEmpty() }?.let { formatSessionRowHostLabel(host = "", alias = it) },
        hostLabel.trim().takeIf { it.isNotEmpty() }?.let { formatSessionRowHostLabel(host = it, alias = it) },
        hostAddress?.trim()?.takeIf { it.isNotEmpty() }?.let { formatSessionRowHostLabel(host = it, alias = null) },
    )
    return candidates.firstOrNull().orEmpty()
}

/** Maps Core InvalidState details strictly for endpoint-validation failures, not host/version errors. */
internal fun isInvalidPushEndpointDetails(details: String): Boolean =
    details.contains("endpoint", ignoreCase = true)
