package io.github.wenshiqi0.kite.ui

import org.junit.Assert.*
import org.junit.Test

class ChatTailMarginTest {
    @Test fun aTouchOrSmallDragDoesNotShowLatest() {
        val margin = ChatTailMargin()
        assertFalse(margin.visible)
        margin.scrolled(120f); margin.scrolled(119f)
        assertFalse(margin.visible)
        margin.scrolled(1f); assertTrue(margin.visible)
    }

    @Test fun onlyMeasuredTailProximityCanHideTheButton() {
        val margin = ChatTailMargin(); margin.scrolled(400f)
        margin.scrolled(-800f)
        assertTrue("Scroll deltas cannot prove that later rows are gone", margin.visible)
        margin.observeTail(97f); assertTrue(margin.visible)
        margin.observeTail(96f); assertFalse(margin.visible)
        margin.observeTail(180f); assertFalse(margin.visible)
        margin.observeTail(240f); assertTrue(margin.visible)
    }

    @Test fun aTallHistoricalUserReplyCannotResetTheDistanceToTheNewestReply() {
        val margin = ChatTailMargin(); margin.scrolled(8000f)
        margin.observe(chatTailMeasurement(40, 102, 900f, 600f, 10f))
        assertEquals(8000f, margin.distanceDp, 0f)
        margin.scrolled(-7900f)
        margin.observe(chatTailMeasurement(41, 102, 610f, 600f, 10f))
        assertTrue(margin.visible)
        margin.scrolled(-1000f)
        margin.observe(chatTailMeasurement(90, 102, 600f, 600f, 10f))
        assertTrue("Still has unmeasured history after this reply", margin.visible)
        margin.observe(chatTailMeasurement(100, 102, 700f, 600f, 10f))
        assertTrue(margin.visible)
        margin.observe(chatTailMeasurement(100, 102, 670f, 600f, 10f))
        assertFalse("Only the final content row plus spacer fits the hide margin", margin.visible)
    }

    @Test fun penultimateContentAndTheActualSpacerMeasureTheSameTail() {
        val content = chatTailMeasurement(100, 102, 680f, 600f, 10f)
        val spacer = chatTailMeasurement(101, 102, 696f, 600f, 10f)
        assertEquals(106f, content.tailDistanceDp!!, 0f)
        assertEquals(content.tailDistanceDp, spacer.tailDistanceDp)
        assertNull(chatTailMeasurement(99, 102, 680f, 600f, 10f).tailDistanceDp)
        assertNull(chatTailMeasurement(100, 103, 680f, 600f, 10f).tailDistanceDp)
    }

    @Test fun aGrowingReplyCanShowTheButtonBeforeItsLaterRowsAreVisible() {
        val margin = ChatTailMargin(); margin.scrolled(36f)
        margin.observe(chatTailMeasurement(499, 502, 1000f, 600f, 10f))
        assertTrue(margin.visible)
        margin.observe(chatTailMeasurement(499, 502, 620f, 600f, 10f))
        assertTrue(margin.visible)
    }

    @Test fun aTemporaryCannotScrollFlagDoesNotResumeFollowInHistory() {
        val history = chatTailMeasurement(40, 102, 610f, 600f, 10f)
        assertFalse(history.canResumeFollow(false, false))
        val tail = chatTailMeasurement(101, 102, 590f, 600f, 10f)
        assertFalse(tail.canResumeFollow(true, false))
        assertFalse(tail.canResumeFollow(false, true))
        assertTrue(tail.canResumeFollow(false, false))
    }

    @Test fun invalidTransientLayoutNeverConfirmsArrivalAtTheTail() {
        val margin = ChatTailMargin(); margin.scrolled(800f)
        val invalid = chatTailMeasurement(20, 0, 100f, 600f, 10f)
        assertNull(invalid.tailDistanceDp)
        margin.observe(invalid); assertTrue(margin.visible)
        margin.reset(); assertFalse(margin.visible); assertEquals(0f, margin.distanceDp, 0f)
    }

    @Test fun pausedFollowShowsLatestOnceSubstantiveReplyOverflowsBelowFold() {
        assertFalse(shouldShowLatestIndicator(true, false, 150f))
        assertFalse(shouldShowLatestIndicator(false, false, 96f))
        assertTrue(shouldShowLatestIndicator(false, false, 140f))
        assertTrue(shouldShowLatestIndicator(false, true, null))
        assertFalse(shouldShowLatestIndicator(false, false, null, 36f))
        assertTrue(shouldShowLatestIndicator(false, false, null, 140f))
    }

    @Test fun inspectionPauseAtTailStaysPausedUntilUserScrollsOrJumpsBack() {
        val gate = ChatTailFollowGate()
        val atTail = chatTailMeasurement(101, 102, 590f, 600f, 10f)
        val overflow = chatTailMeasurement(101, 102, 740f, 600f, 10f)
        assertFalse(gate.observe(true, false, false, atTail, true))
        // Pausing for text selection at the bottom must not immediately auto-resume.
        assertFalse(gate.observe(false, false, false, atTail, true))
        assertFalse(gate.observe(false, false, false, atTail, true))
        // Streaming grows below the fold while paused.
        assertFalse(gate.observe(false, false, true, overflow, true))
        assertTrue(shouldShowLatestIndicator(false, false, overflow.tailDistanceDp, overflow.lowerBoundDp))
        // Manually scrolling all the way back to the bottom resumes tail following.
        assertFalse(gate.observe(false, true, true, overflow, true))
        assertTrue(gate.observe(false, false, false, atTail, true))
    }

    @Test fun draggingAtBottomResumesFollowAfterRelease() {
        val gate = ChatTailFollowGate()
        val atTail = chatTailMeasurement(101, 102, 590f, 600f, 10f)
        assertFalse(gate.observe(false, true, false, atTail, true))
        assertTrue(gate.observe(false, false, false, atTail, true))
    }

    @Test fun layoutClampingWhilePausedNeverResumesFollowAutomatically() {
        val gate = ChatTailFollowGate()
        val history = chatTailMeasurement(40, 102, 610f, 600f, 10f)
        val overflow = chatTailMeasurement(101, 102, 740f, 600f, 10f)
        val atTail = chatTailMeasurement(101, 102, 590f, 600f, 10f)

        // Scenario 1: Paused with content overflowing below fold, then viewport expands / keyboard closes.
        assertFalse(gate.observe(true, false, false, atTail, true))
        assertFalse(gate.observe(false, false, true, overflow, true))
        assertFalse(
            "Viewport growth or content shrink clamping to tail must not auto-resume follow",
            gate.observe(false, false, false, atTail, true),
        )

        // Scenario 2: User scrolled upward into history, stopped, then passive resize/shrink clamps to tail.
        assertFalse(gate.observe(false, true, true, history, true))
        assertFalse(gate.observe(false, false, true, history, true))
        assertFalse(
            "Stationary history reading must not auto-resume follow after passive layout clamp",
            gate.observe(false, false, false, atTail, true),
        )
    }

    @Test fun programmaticJumpNearTailDoesNotAutoResumeFollow() {
        val gate = ChatTailFollowGate()
        val history = chatTailMeasurement(40, 102, 610f, 600f, 10f)
        val atTail = chatTailMeasurement(101, 102, 590f, 600f, 10f)

        // User is paused in history.
        assertFalse(gate.observe(true, false, false, atTail, true))
        assertFalse(gate.observe(false, true, true, history, true))
        assertFalse(gate.observe(false, false, true, history, true))

        // Programmatic animated scroll (e.g. Find hit or Turn navigation near bottom).
        gate.onProgrammaticNavigation()
        assertFalse(gate.observe(false, scrolling = true, canForward = true, measurement = history, hasEntries = true, programmaticScroll = true))
        assertFalse(gate.observe(false, scrolling = false, canForward = false, measurement = atTail, hasEntries = true, programmaticScroll = false))

        // Instant programmatic scrollToItem near bottom without user gesture.
        assertFalse(gate.observe(false, scrolling = false, canForward = false, measurement = atTail, hasEntries = true))

        // Only a subsequent user scroll landing at the tail resumes follow.
        assertFalse(gate.observe(false, scrolling = true, canForward = false, measurement = atTail, hasEntries = true))
        assertTrue(gate.observe(false, scrolling = false, canForward = false, measurement = atTail, hasEntries = true))
    }
}
