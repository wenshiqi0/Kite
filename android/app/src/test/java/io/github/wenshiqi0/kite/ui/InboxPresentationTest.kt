package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.AgentNoticeInfo
import io.github.wenshiqi0.kite.core.AgentNoticeKind
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class InboxPresentationTest {
    @Test
    fun inboxBadgeCombinesPendingActionsAndUnreadCountsWithCapAndUrgency() {
        val empty = inboxBadge(0, 0)
        assertFalse(empty.visible)
        assertFalse(empty.urgent)
        assertEquals("", empty.label)

        val unreadOnly = inboxBadge(0, 4)
        assertTrue(unreadOnly.visible)
        assertFalse(unreadOnly.urgent)
        assertEquals("4", unreadOnly.label)

        val pendingAndUnread = inboxBadge(2, 3)
        assertTrue(pendingAndUnread.visible)
        assertTrue(pendingAndUnread.urgent)
        assertEquals(5, pendingAndUnread.total)
        assertEquals("5", pendingAndUnread.label)

        val capped = inboxBadge(40, 80)
        assertEquals("99+", capped.label)

        val clampedNegative = inboxBadge(-2, -1)
        assertFalse(clampedNegative.visible)
        assertEquals(0, clampedNegative.total)
    }

    @Test
    fun defaultFilterAndSectionVisibilityFollowPendingAndUnreadState() {
        assertEquals(InboxFilter.PENDING, defaultInboxFilter(pendingActionCount = 1, unreadCount = 3))
        assertEquals(InboxFilter.UNREAD, defaultInboxFilter(pendingActionCount = 0, unreadCount = 2))
        assertEquals(InboxFilter.ALL, defaultInboxFilter(pendingActionCount = 0, unreadCount = 0))

        assertTrue(showPendingActionsSection(InboxFilter.PENDING, pendingCount = 1))
        assertTrue(showPendingActionsSection(InboxFilter.ALL, pendingCount = 1))
        assertFalse(showPendingActionsSection(InboxFilter.UNREAD, pendingCount = 1))
        assertFalse(showPendingActionsSection(InboxFilter.PENDING, pendingCount = 0))
    }

    @Test
    fun filterInboxNoticesSeparatesPendingUnreadAndAllCleanly() {
        val notices = listOf(
            AgentNoticeInfo("h1/1", "h1", "s1", "Need approval", AgentNoticeKind.ATTENTION, 100L, false, false, hostLabel = "wen-h255"),
            AgentNoticeInfo("h1/2", "h1", "s2", "Question", AgentNoticeKind.QUESTION, 90L, false, false, hostLabel = "wen-h255"),
            AgentNoticeInfo("h2/3", "h2", "s3", "Done", AgentNoticeKind.COMPLETED, 80L, false, false, hostLabel = "wen-mini"),
            AgentNoticeInfo("h2/4", "h2", "s4", "Old failed", AgentNoticeKind.FAILED, 70L, true, true, hostLabel = "wen-mini"),
        )

        assertEquals(listOf("h1/1", "h1/2"), filterInboxNotices(InboxFilter.PENDING, notices).map { it.id })
        assertEquals(listOf("h1/1", "h1/2", "h2/3"), filterInboxNotices(InboxFilter.UNREAD, notices).map { it.id })
        assertEquals(listOf("h1/1", "h1/2", "h2/3", "h2/4"), filterInboxNotices(InboxFilter.ALL, notices).map { it.id })
    }

    @Test
    fun actionableKindsAndPushChannelMappingStayExplicit() {
        assertTrue(isActionableNoticeKind(AgentNoticeKind.ATTENTION))
        assertTrue(isActionableNoticeKind(AgentNoticeKind.QUESTION))
        assertTrue(isActionableNoticeKind(AgentNoticeKind.FAILED))
        assertFalse(isActionableNoticeKind(AgentNoticeKind.COMPLETED))

        assertEquals(PushChannelOption.FCM, PushChannelOption.fromWireId("fcm"))
        assertEquals(PushChannelOption.NTFY, PushChannelOption.fromWireId("ntfy"))
        assertEquals(PushChannelOption.UNIFIED_PUSH, PushChannelOption.fromWireId("unifiedpush"))
        assertEquals(PushChannelOption.FCM, PushChannelOption.fromWireId("unknown"))
        assertFalse(PushChannelOption.FCM.selfHosted)
        assertTrue(PushChannelOption.NTFY.selfHosted)
        assertTrue(PushChannelOption.UNIFIED_PUSH.selfHosted)
    }

    @Test
    fun pushEndpointErrorClassificationExcludesHostVersionAndTransportErrors() {
        assertTrue(isInvalidPushEndpointDetails("invalid push endpoint"))
        assertTrue(isInvalidPushEndpointDetails("push endpoint must use https:// or local/Tailscale http://"))
        assertTrue(isInvalidPushEndpointDetails("ntfy push endpoint requires a non-empty topic path"))
        assertTrue(isInvalidPushEndpointDetails("http:// push endpoint is only allowed for loopback or Tailscale hosts"))

        assertFalse(isInvalidPushEndpointDetails("host push registration unavailable; check matching host version"))
        assertFalse(isInvalidPushEndpointDetails("invalid push registration response"))
        assertFalse(isInvalidPushEndpointDetails("invalid push registration"))
    }
}
