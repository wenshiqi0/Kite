package io.github.wenshiqi0.kite.ui

import androidx.annotation.StringRes
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AgentNoticeInfo
import io.github.wenshiqi0.kite.core.AgentNoticeKind

/** UI-only presentation mapping for the unified multi-host Inbox; counts originate from Rust Core. */
enum class InboxFilter(@param:StringRes val label: Int) {
    PENDING(R.string.inbox_filter_pending),
    UNREAD(R.string.inbox_filter_unread),
    ALL(R.string.inbox_filter_all),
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

data class InboxBadge(
    val total: Int,
    val pendingActionCount: Int,
    val unreadCount: Int,
    val label: String,
) {
    val visible: Boolean get() = total > 0
    val urgent: Boolean get() = pendingActionCount > 0
}

internal fun inboxBadge(pendingActionCount: Int, unreadCount: Int): InboxBadge {
    val pending = pendingActionCount.coerceAtLeast(0)
    val unread = unreadCount.coerceAtLeast(0)
    val total = pending + unread
    val label = when {
        total <= 0 -> ""
        total > 99 -> "99+"
        else -> total.toString()
    }
    return InboxBadge(total = total, pendingActionCount = pending, unreadCount = unread, label = label)
}

internal fun defaultInboxFilter(pendingActionCount: Int, unreadCount: Int): InboxFilter = when {
    pendingActionCount > 0 -> InboxFilter.PENDING
    unreadCount > 0 -> InboxFilter.UNREAD
    else -> InboxFilter.ALL
}

internal fun isActionableNoticeKind(kind: AgentNoticeKind): Boolean =
    kind == AgentNoticeKind.ATTENTION || kind == AgentNoticeKind.QUESTION || kind == AgentNoticeKind.FAILED

internal fun filterInboxNotices(filter: InboxFilter, notices: List<AgentNoticeInfo>): List<AgentNoticeInfo> = when (filter) {
    InboxFilter.PENDING -> notices.filter { !it.read && isActionableNoticeKind(it.kind) }
    InboxFilter.UNREAD -> notices.filter { !it.read }
    InboxFilter.ALL -> notices
}

internal fun showPendingActionsSection(filter: InboxFilter, pendingCount: Int): Boolean =
    pendingCount > 0 && (filter == InboxFilter.PENDING || filter == InboxFilter.ALL)

/** Maps Core InvalidState details strictly for endpoint-validation failures, not host/version errors. */
internal fun isInvalidPushEndpointDetails(details: String): Boolean =
    details.contains("endpoint", ignoreCase = true)
