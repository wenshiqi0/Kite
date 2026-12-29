package io.github.wenshiqi0.kite.ui

import androidx.compose.ui.graphics.Color
import io.github.wenshiqi0.kite.core.SubagentInfo
import io.github.wenshiqi0.kite.core.SwarmCountsInfo
import io.github.wenshiqi0.kite.core.SwarmMessageInfo
import io.github.wenshiqi0.kite.core.SwarmSnapshotInfo
import io.github.wenshiqi0.kite.core.SwarmStatusInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SwarmPresentationTest {
    @Test
    fun codexUsesNativeIdentitiesAndKeepsOnlyConfirmedCompletions() {
        val first = SubagentInfo("a", "root", "Scout", "review", "working", 1)
        val tasks = listOf(
            first, first,
            first.copy(id = "b", parentId = "a", status = "done"),
            first.copy(id = "c", status = "failed"),
            first.copy(id = "d", status = "question"),
            first.copy(id = "e", status = "blocked"),
            first.copy(id = "f", status = "stopped"),
            first.copy(id = "g", status = "idle"),
            first.copy(id = "h", status = "unknown"),
            first.copy(id = "i", status = "starting"),
            first.copy(id = "delegated", hostId = "other", sessionId = "s"),
        )
        val swarm = codexSwarmPresentation(tasks, failed = false, connected = true)
        assertEquals(9, swarm.members.size)
        assertEquals(SwarmEntry(true, 2, true), swarm.entry)
        assertEquals(listOf("c", "d", "e"), swarm.alerts.map { it.task.id })
        assertEquals(1, swarm.done)
        assertEquals(listOf("b"), swarm.members[1].hiveThread().bees)
        assertEquals("a", swarm.members[1].task.parentId)

        val stale = codexSwarmPresentation(tasks, failed = true, connected = true)
        assertEquals(0, stale.active)
        assertEquals(1, stale.done)
        assertEquals(SessionStatus.Unknown, stale.members.first().status)
        val offline = codexSwarmPresentation(tasks, failed = false, connected = false)
        assertTrue(offline.members.all { it.status == SessionStatus.Disconnected })
        assertEquals(SwarmEntry(false, 0, false), codexSwarmPresentation(listOf(tasks.last()), false, true).entry)
    }

    @Test
    fun associatedTaskBadgeCountsDistinctLiveTasksAtAllDepthsAndOnTheirOwnHosts() {
        val native = SubagentInfo("native", "root", "Scout", "review", "working", 1)
        val remote = native.copy(id = "delegated/mini/check", parentId = "native", hostId = "mini",
            sessionId = "check", provider = "claude", connected = true, status = "starting")
        val tasks = listOf(native, native, remote, remote.copy(id = "offline", connected = false)) +
            listOf("done", "question", "blocked", "failed", "stopped", "idle", "released").map {
                native.copy(id = it, status = it)
            }
        val all = AssociatedTaskList(tasks, failed = false, connected = true)
        assertEquals(10, all.rows.size)
        assertEquals(2, all.activeCount)
        assertEquals(listOf(native, remote), all.rows.filter { it.running }.map { it.task })
        assertEquals(SessionStatus.Disconnected, all.rows[2].status)
        assertEquals(1, AssociatedTaskList(tasks, failed = true, connected = true).activeCount)
        assertEquals(1, AssociatedTaskList(tasks, failed = false, connected = false).activeCount)
        val finished = AssociatedTaskList(listOf(native.copy(status = "done")), false, true)
        assertEquals(0, finished.activeCount)
        assertTrue(finished.hasContent)
        assertFalse(AssociatedTaskList(emptyList(), false, true).hasContent)
        assertTrue(AssociatedTaskList(emptyList(), true, true).hasContent)
    }

    @Test
    fun swarmBadgeShowsBothActivityAndAlerts() {
        assertNull(orchestrationBadgeText(0, false))
        assertEquals("!", orchestrationBadgeText(0, true))
        assertEquals("2", orchestrationBadgeText(2, false))
        assertEquals("2!", orchestrationBadgeText(2, true))
        assertEquals("99+!", orchestrationBadgeText(102, true))
    }

    @Test
    fun associatedTaskEntryStaysQuietWhenIdleAndHighlightsOnlyRunningOrOpen() {
        assertEquals(
            OrchestrationEntryStyle(Color.Transparent, Color.Transparent),
            orchestrationEntryStyle(active = false, open = false, hasAlert = false),
        )
        assertEquals(
            OrchestrationEntryStyle(KiteColors.Selected, KiteColors.Link.copy(alpha = 0.7f)),
            orchestrationEntryStyle(active = false, open = true, hasAlert = false),
        )
        assertEquals(
            OrchestrationEntryStyle(Color.Transparent, Color.Transparent),
            orchestrationEntryStyle(active = true, open = false, hasAlert = false),
        )
        assertEquals(
            OrchestrationEntryStyle(Color.Transparent, Color.Transparent),
            orchestrationEntryStyle(active = true, open = false, hasAlert = true),
        )

        assertEquals(KiteColors.Muted, taskPanelIconColor(running = false, active = false))
        assertEquals(KiteColors.Link, taskPanelIconColor(running = false, active = true))
        assertEquals(KiteColors.Running, taskPanelIconColor(running = true, active = false))
        assertEquals(KiteColors.Running, taskPanelIconColor(running = true, active = true))
        assertEquals(KiteColors.Muted, taskPanelRunningRailColor())
        assertTrue(shouldAnimateTaskRouteFlow(running = true, animatorsEnabled = true))
        assertFalse(shouldAnimateTaskRouteFlow(running = true, animatorsEnabled = false))
        assertFalse(shouldAnimateTaskRouteFlow(running = false, animatorsEnabled = true))
        assertEquals(KiteColors.Muted, taskPanelRailColor(running = true, active = false, animatorsEnabled = true))
        assertEquals(KiteColors.Running, taskPanelRailColor(running = true, active = false, animatorsEnabled = false))
        assertEquals(KiteColors.Running, taskPanelRailColor(running = true, active = true, animatorsEnabled = false))
        assertEquals(KiteColors.Link, taskPanelRailColor(running = false, active = true, animatorsEnabled = false))

        val start = TaskRouteFlowState.sample(0f)
        assertEquals(0f, start.left.end, 0.001f)
        assertTrue(start.right.end > start.right.start)
        assertTrue(start.right.opacity > 0.9f)

        val half = TaskRouteFlowState.sample(0.5f)
        assertEquals(start.right, half.left)
        assertEquals(start.left, half.right)

        val tipArrival = TaskRouteFlowState.sample(0.77f)
        assertTrue(tipArrival.left.tipGlow > 0.9f)
        assertEquals(0f, tipArrival.right.tipGlow, 0.001f)
    }

    private fun msg(
        seq: Int,
        agent: String,
        text: String,
        timeMs: Long = 1_700_000_000_000L + seq * 1_000L,
        channel: String = "main",
        mentions: List<String> = emptyList(),
        isBroadcast: Boolean = false,
        isControl: Boolean = false,
    ) = SwarmMessageInfo(
        seq = seq.toUInt(),
        agent = agent,
        text = text,
        time = "2026-12-10 10:00:00",
        timeMs = timeMs,
        channel = channel,
        mentions = mentions,
        isBroadcast = isBroadcast,
        isDone = false,
        isControl = isControl,
    )

    private fun emptySnap(
        messages: List<SwarmMessageInfo>,
        offset: Int,
        total: Int,
    ) = SwarmSnapshotInfo(
        status = SwarmStatusInfo.READY,
        etag = "tag",
        swarmId = "swarm-1",
        title = "Swarm",
        conversationId = "conv-1",
        currentMember = "coordinator",
        headSeq = total.toUInt(),
        finished = false,
        updatedMs = 1L,
        goal = null,
        headline = "",
        phase = null,
        counts = SwarmCountsInfo(0u, 0u, 0u, 0u, 0u),
        channels = emptyList(),
        members = emptyList(),
        threads = emptyList(),
        alerts = emptyList(),
        messages = messages,
        messagesOffset = offset.toUInt(),
        totalMessages = total.toUInt(),
        unreadAfterSeq = 0u,
        edges = emptyList(),
    )

    @Test
    fun beeHuesAndVisualStatesMatchAntigravitySemantics() {
        assertEquals(46f, swarmBeeHue("coordinator"), 0.001f)
        assertEquals(swarmBeeHue("parser"), swarmBeeHue("parser"), 0.001f)
        assertEquals(BeeVisualState.Working, beeVisualState("working", killed = false, parked = false))
        assertEquals(BeeVisualState.Parked, beeVisualState("waiting", killed = false, parked = true))
        assertEquals(BeeVisualState.Waiting, beeVisualState("waiting_on", killed = false, parked = true))
        assertEquals(BeeVisualState.Retired, beeVisualState("killed", killed = true, parked = false))
    }

    @Test
    fun hiveAxialSlotsStayUniqueAndAvoidCenterOrigin() {
        assertTrue(hiveAxialSlots(0).isEmpty())
        for (n in 1..19) {
            val slots = hiveAxialSlots(n)
            assertEquals(n, slots.size)
            assertEquals(n, slots.toSet().size)
            assertFalse(slots.contains(0 to 0))
        }
    }

    @Test
    fun orchestrationLayoutSplitsOnWideScreensAndSnapsCleanlyOnNarrowScreens() {
        assertFalse(shouldSplitOrchestrationPane(412f))
        assertTrue(shouldSplitOrchestrationPane(900f))

        val (mainClosed, secClosed) = computeSplitWidths(960f, 0f)
        assertEquals(960f, mainClosed, 0.1f)
        assertEquals(0f, secClosed, 0.1f)

        val (mainOpen, secOpen) = computeSplitWidths(960f, 1f)
        assertTrue(secOpen in 360f..540f)
        assertEquals(960f, mainOpen + secOpen, 0.1f)

        assertTrue(resolveOrchestrationSnap(progress = 0.30f, velocityPxPerSec = 0f, wasOpen = false))
        assertFalse(resolveOrchestrationSnap(progress = 0.20f, velocityPxPerSec = 0f, wasOpen = false))
        assertTrue(resolveOrchestrationSnap(progress = 0.10f, velocityPxPerSec = -800f, wasOpen = false))
        assertFalse(resolveOrchestrationSnap(progress = 0.70f, velocityPxPerSec = 0f, wasOpen = true))
        assertTrue(resolveOrchestrationSnap(progress = 0.80f, velocityPxPerSec = 0f, wasOpen = true))
        assertFalse(resolveOrchestrationSnap(progress = 0.90f, velocityPxPerSec = 800f, wasOpen = true))
    }

    @Test
    fun boardCitationsFiltersGroupingAndEarlierMergeWork() {
        assertEquals(listOf(4, 12), extractSeqCitations("check #4 and (#12), ignore #999", maxSeq = 20))

        val m1 = msg(1, "coordinator", "@parser start work", timeMs = 1_000_000L, mentions = listOf("parser"))
        val m2 = msg(2, "coordinator", "@parser follow up", timeMs = 1_120_000L, mentions = listOf("parser"))
        val m3 = msg(3, "verifier", "looks good", timeMs = 1_130_000L, channel = "parser")
        val m4 = msg(4, "coordinator", "@all heads up", timeMs = 2_000_000L, isBroadcast = true)

        assertTrue(shouldGroupBoardMessages(m1, m2))
        assertFalse(shouldGroupBoardMessages(m2, m3))
        assertFalse(shouldGroupBoardMessages(m1, m4))

        val list = listOf(m1, m2, m3, m4)
        assertEquals(listOf(m3), filterSwarmMessages(list, "", null, "parser"))
        assertEquals(listOf(m1, m2, m4), filterSwarmMessages(list, "", "parser", null))
        assertEquals(listOf(m3), filterSwarmMessages(list, "looks", null, null))

        val merged = mergeEarlierSwarmMessages(
            current = emptySnap(listOf(m3, m4), offset = 2, total = 4),
            olderPage = emptySnap(listOf(m1, m2), offset = 0, total = 4),
        )
        assertEquals(listOf(1u, 2u, 3u, 4u), merged.messages.map { it.seq })
        assertEquals(0u, merged.messagesOffset)
    }

    @Test
    fun mergeEarlierPreservesFullPaginationAfter300MessageBurst() {
        fun rangeSnap(startSeq: Int, endSeq: Int, total: Int) = emptySnap(
            messages = (startSeq..endSeq).map { seq -> msg(seq, "parser", "post-$seq") },
            offset = startSeq - 1,
            total = total,
        )

        // Poll 1: [1..200], then 300 new messages arrive -> Poll 2 returns tail [301..500].
        val prev = rangeSnap(1, 200, total = 200)
        val next = rangeSnap(301, 500, total = 500)
        val afterBurst = mergeEarlierSwarmMessages(current = next, olderPage = prev)
        assertEquals(300u, afterBurst.messagesOffset)
        assertEquals(200, afterBurst.messages.size)
        assertEquals(500u, afterBurst.totalMessages)
        assertEquals(afterBurst.totalMessages, afterBurst.messagesOffset + afterBurst.messages.size.toUInt())
        assertEquals(301u, afterBurst.messages.first().seq)
        assertEquals(500u, afterBurst.messages.last().seq)

        // Loading earlier from offset 300 -> [101..300], then offset 100 -> [1..100] restores all 500 messages.
        val pageMid = rangeSnap(101, 300, total = 500)
        val afterMid = mergeEarlierSwarmMessages(current = afterBurst, olderPage = pageMid)
        assertEquals(100u, afterMid.messagesOffset)
        assertEquals(400, afterMid.messages.size)
        assertEquals((101..500).map { it.toUInt() }, afterMid.messages.map { it.seq })

        val pageStart = rangeSnap(1, 100, total = 500)
        val complete = mergeEarlierSwarmMessages(current = afterMid, olderPage = pageStart)
        assertEquals(0u, complete.messagesOffset)
        assertEquals(500, complete.messages.size)
        assertEquals((1..500).map { it.toUInt() }, complete.messages.map { it.seq })
    }

    @Test
    fun mergeEarlierHandlesOverlappingExactBoundaryVariablePagesAndEmptyOlder() {
        fun rangeSnap(startSeq: Int, endSeq: Int, total: Int) = emptySnap(
            messages = (startSeq..endSeq).map { seq -> msg(seq, "parser", "post-$seq") },
            offset = startSeq - 1,
            total = total,
        )

        // Overlapping poll (+150 messages): keeps earlier messages seamlessly.
        val overlap = mergeEarlierSwarmMessages(
            current = rangeSnap(151, 350, total = 350),
            olderPage = rangeSnap(1, 200, total = 200),
        )
        assertEquals(0u, overlap.messagesOffset)
        assertEquals((1..350).map { it.toUInt() }, overlap.messages.map { it.seq })

        // Exact boundary (+200 messages): contiguous touch merges cleanly.
        val exact = mergeEarlierSwarmMessages(
            current = rangeSnap(201, 400, total = 400),
            olderPage = rangeSnap(1, 200, total = 200),
        )
        assertEquals(0u, exact.messagesOffset)
        assertEquals((1..400).map { it.toUInt() }, exact.messages.map { it.seq })

        // Variable byte-bounded pages (e.g., 900-message >8 MiB board in 147-message pages).
        var state = rangeSnap(754, 900, total = 900)
        var cursor = state.messagesOffset.toInt()
        while (cursor > 0) {
            val start = (cursor - 147).coerceAtLeast(0)
            val older = rangeSnap(start + 1, cursor, total = 900)
            state = mergeEarlierSwarmMessages(current = state, olderPage = older)
            assertEquals(start.toUInt(), state.messagesOffset)
            cursor = state.messagesOffset.toInt()
        }
        assertEquals(900, state.messages.size)
        assertEquals((1..900).map { it.toUInt() }, state.messages.map { it.seq })

        // Empty older page must not reset messagesOffset to 0.
        val unchanged = mergeEarlierSwarmMessages(
            current = rangeSnap(301, 500, total = 500),
            olderPage = emptySnap(emptyList(), offset = 0, total = 500),
        )
        assertEquals(300u, unchanged.messagesOffset)
        assertEquals(200, unchanged.messages.size)

        // Stale older page arriving after a concurrent burst must not create a hole.
        val stale = mergeEarlierSwarmMessages(
            current = rangeSnap(601, 800, total = 800),
            olderPage = rangeSnap(101, 300, total = 500),
        )
        assertEquals(600u, stale.messagesOffset)
        assertEquals(200, stale.messages.size)
    }
}
