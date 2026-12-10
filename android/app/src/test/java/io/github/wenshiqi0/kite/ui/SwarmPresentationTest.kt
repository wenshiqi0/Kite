package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.SwarmCountsInfo
import io.github.wenshiqi0.kite.core.SwarmMessageInfo
import io.github.wenshiqi0.kite.core.SwarmSnapshotInfo
import io.github.wenshiqi0.kite.core.SwarmStatusInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SwarmPresentationTest {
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
}
