package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.AgentNoticeInfo
import io.github.wenshiqi0.kite.core.AgentNoticeKind
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class InboxPresentationTest {
    @Test
    fun inboxBadgeTracksPendingActionsOnlyWithCapAndUrgency() {
        val empty = inboxBadge(0)
        assertFalse(empty.visible)
        assertFalse(empty.urgent)
        assertEquals("", empty.label)

        val pending = inboxBadge(3)
        assertTrue(pending.visible)
        assertTrue(pending.urgent)
        assertEquals(3, pending.total)
        assertEquals(3, pending.pendingActionCount)
        assertEquals("3", pending.label)

        val capped = inboxBadge(120)
        assertEquals("99+", capped.label)

        val clampedNegative = inboxBadge(-2)
        assertFalse(clampedNegative.visible)
        assertFalse(clampedNegative.urgent)
        assertEquals(0, clampedNegative.total)
        assertEquals(InboxBadgeTone.NONE, clampedNegative.tone)
    }

    @Test
    fun drawerInboxBadgeShowsLinkUnreadWhenPendingZeroAndWarningWhenPendingPositive() {
        val none = drawerInboxBadge(pendingActionCount = 0, unreadTotal = 0)
        assertFalse(none.visible)
        assertEquals(InboxBadgeTone.NONE, none.tone)

        val unreadOnly = drawerInboxBadge(pendingActionCount = 0, unreadTotal = 5)
        assertTrue(unreadOnly.visible)
        assertFalse(unreadOnly.urgent)
        assertEquals(InboxBadgeTone.LINK, unreadOnly.tone)
        assertEquals(5, unreadOnly.total)
        assertEquals("5", unreadOnly.label)

        val unreadCapped = drawerInboxBadge(pendingActionCount = 0, unreadTotal = 140)
        assertEquals(InboxBadgeTone.LINK, unreadCapped.tone)
        assertEquals("99+", unreadCapped.label)

        val pendingWins = drawerInboxBadge(pendingActionCount = 2, unreadTotal = 9)
        assertTrue(pendingWins.visible)
        assertTrue(pendingWins.urgent)
        assertEquals(InboxBadgeTone.WARNING, pendingWins.tone)
        assertEquals(2, pendingWins.total)
        assertEquals("2", pendingWins.label)
    }

    @Test
    fun inboxDropsUnreadFilterAndShowsPendingThenHistoryNewestFirst() {
        assertEquals(listOf(InboxFilter.ALL, InboxFilter.PENDING), InboxFilter.entries)
        assertEquals(InboxFilter.ALL, defaultInboxFilter())

        assertTrue(showPendingActionsSection(InboxFilter.PENDING, pendingCount = 1))
        assertTrue(showPendingActionsSection(InboxFilter.ALL, pendingCount = 1))
        assertFalse(showPendingActionsSection(InboxFilter.PENDING, pendingCount = 0))
        assertFalse(showPendingActionsSection(InboxFilter.ALL, pendingCount = 0))
    }

    @Test
    fun filterInboxNoticesShowsNewestFirstHistoryForAllAndNoneForPendingOnly() {
        val notices = listOf(
            AgentNoticeInfo("h1/1", "h1", "s1", "Older completed", AgentNoticeKind.COMPLETED, 80L, true, true, hostLabel = "wen-h255"),
            AgentNoticeInfo("h1/2", "h1", "s2", "Newest approval", AgentNoticeKind.ATTENTION, 120L, false, false, hostLabel = "wen-h255"),
            AgentNoticeInfo("h2/3", "h2", "s3", "Middle failed", AgentNoticeKind.FAILED, 100L, false, false, hostLabel = "wen-mini"),
        )

        assertTrue(filterInboxNotices(InboxFilter.PENDING, notices).isEmpty())
        assertEquals(listOf("h1/2", "h2/3", "h1/1"), filterInboxNotices(InboxFilter.ALL, notices).map { it.id })
    }

    @Test
    fun inboxHostLabelsUseAliasFirstStripDomainsAndOmitIps() {
        assertEquals("Studio Mini", formatInboxHostLabel(hostLabel = "100.78.81.1", hostAddress = "100.78.81.1", hostAlias = "Studio Mini"))
        assertEquals("GPU Box 2", formatInboxHostLabel(hostLabel = "100.78.81.1", hostAddress = "100.78.81.1", hostAlias = "GPU Box 2"))
        assertEquals("wenshiqideMac-mini", formatInboxHostLabel(hostLabel = "wenshiqideMac-mini.local"))
        assertEquals("wen-h255", formatInboxHostLabel(hostLabel = "", hostAddress = "wen-h255.ts.net"))
        assertEquals("wen-h255", formatInboxHostLabel(hostLabel = "wen-h255.local", hostAddress = "192.168.1.42", hostAlias = "Lab 192.168.1.42:2222"))
        assertEquals("", formatInboxHostLabel(hostLabel = "192.168.1.42", hostAddress = "192.168.1.42", hostAlias = "Lab 192.168.1.42:2222"))
        assertEquals("", formatInboxHostLabel(hostLabel = "Lab 192.168.1.42", hostAddress = "192.168.1.42"))
        assertEquals("", formatInboxHostLabel(hostLabel = "100.78.81.1", hostAddress = "100.78.81.1"))
        assertEquals("", formatInboxHostLabel(hostLabel = "[fe80::1]:22"))
        // B-5: Full-width / CJK punctuation (incl. U+FF0E dots with ASCII digits & IP:host:port prefixes) must be rejected.
        assertEquals("studio", formatInboxHostLabel(hostLabel = "A （10.0.0.1）", hostAddress = "studio.local"))
        assertEquals("studio", formatInboxHostLabel(hostLabel = "A（10．0．0．1）", hostAddress = "studio.local"))
        assertEquals("studio", formatInboxHostLabel(hostLabel = "A（１０．０．０．１）", hostAddress = "studio.local"))
        assertEquals("studio", formatInboxHostLabel(hostLabel = "服务器（IP：10.0.0.1:22）", hostAddress = "studio.local"))
        assertEquals("studio", formatInboxHostLabel(hostLabel = "主机：192.168.1.2", hostAddress = "studio.local"))
        assertEquals("studio", formatInboxHostLabel(hostLabel = "节点（[fe80::1]）", hostAddress = "studio.local"))
        assertEquals("studio", formatInboxHostLabel(hostLabel = "foo（user@10.0.0.1）", hostAddress = "studio.local"))
        assertEquals("", formatInboxHostLabel(hostLabel = "foo（user@10.0.0.1）", hostAddress = "10.0.0.1"))
        assertEquals("Studio Box", formatInboxHostLabel(hostLabel = "Studio Box", hostAddress = "10.0.0.1"))
        assertEquals("Mac Studio 2", formatInboxHostLabel(hostLabel = "Mac Studio 2", hostAddress = "10.0.0.1"))
        assertEquals("研发主机（主力）", formatInboxHostLabel(hostLabel = "研发主机（主力）", hostAddress = "10.0.0.1"))
        assertEquals("主机：北京", formatInboxHostLabel(hostLabel = "主机：北京", hostAddress = "10.0.0.1"))
        assertEquals("Work: Dev", formatInboxHostLabel(hostLabel = "Work: Dev", hostAddress = "10.0.0.1"))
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
