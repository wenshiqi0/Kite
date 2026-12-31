package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.ActivityKind
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ConversationDeltaInfo
import io.github.wenshiqi0.kite.core.ConversationEditInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.ToolInfo
import io.github.wenshiqi0.kite.core.ToolPhase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatAnchorTest {
    private fun message(id: String) = ItemInfo(
        id = id,
        role = ItemRole.ASSISTANT,
        blocks = listOf(BlockInfo.Text("text-$id")),
        intermediate = false,
        origin = null,
    )

    private fun tool(id: String) = ItemInfo(
        id = id,
        role = ItemRole.TOOL,
        blocks = listOf(
            BlockInfo.Tool(
                ToolInfo(
                    kind = ActivityKind.RUN,
                    intent = id,
                    target = null,
                    detail = null,
                    phase = ToolPhase.COMPLETED,
                    waitsFor = null,
                    hidden = false,
                    name = "exec",
                    arguments = id,
                    output = "ok",
                    complete = true,
                    failed = false,
                    computer = false,
                ),
            ),
        ),
        intermediate = false,
        origin = null,
    )

    private fun simulatedTopPxAfterPlacement(placement: ChatPlacement, beforePaddingPx: Int): Int {
        // Compose LazyColumn places item[index] at offset = -scrollOffset with viewportStartOffset = -beforePaddingPx.
        val itemOffset = -placement.scrollOffset
        val viewportStartOffset = -beforePaddingPx
        return itemTopPx(itemOffset, viewportStartOffset)
    }

    @Test fun signedPixelRoundTripForPositiveZeroAndNegativeFirstRowOffsets() {
        val beforePaddingPx = 30
        val viewportStartOffset = -beforePaddingPx

        // Partially clipped first row (20 px above viewport top).
        val clippedYPx = itemTopPx(itemOffset = -50, viewportStartOffset = viewportStartOffset)
        assertEquals(-20, clippedYPx)
        val clippedPlacement = requireNotNull(
            resolveAnchor(ChatAnchor("message:m5", clippedYPx), rowIndex = 105, leadingRows = 1, beforePaddingPx = beforePaddingPx),
        )
        assertEquals(ChatPlacement(index = 106, scrollOffset = 50), clippedPlacement)
        assertEquals(clippedYPx, simulatedTopPxAfterPlacement(clippedPlacement, beforePaddingPx))

        // Row flush with viewport top edge (yPx == 0).
        val flushYPx = itemTopPx(itemOffset = -30, viewportStartOffset = viewportStartOffset)
        assertEquals(0, flushYPx)
        val flushPlacement = requireNotNull(
            resolveAnchor(ChatAnchor("message:m6", flushYPx), rowIndex = 106, leadingRows = 1, beforePaddingPx = beforePaddingPx),
        )
        assertEquals(ChatPlacement(index = 107, scrollOffset = 30), flushPlacement)
        assertEquals(0, simulatedTopPxAfterPlacement(flushPlacement, beforePaddingPx))

        // Row below leading button (positive yPx > beforePaddingPx -> negative scrollOffset).
        val belowButtonYPx = itemTopPx(itemOffset = 120, viewportStartOffset = viewportStartOffset)
        assertEquals(150, belowButtonYPx)
        val belowButtonPlacement = requireNotNull(
            resolveAnchor(ChatAnchor("message:m0", belowButtonYPx), rowIndex = 40, leadingRows = 0, beforePaddingPx = beforePaddingPx),
        )
        assertEquals(ChatPlacement(index = 40, scrollOffset = -120), belowButtonPlacement)
        assertEquals(belowButtonYPx, simulatedTopPxAfterPlacement(belowButtonPlacement, beforePaddingPx))
    }

    @Test fun leadingAuxiliaryRowChangesPreserveContentPosition() {
        val beforePaddingPx = 24
        val anchor = ChatAnchor("message:m0", yPx = 144)

        // Before prepend: error card + history:older -> leadingRows = 2, rowIndex = 0.
        val before = requireNotNull(resolveAnchor(anchor, rowIndex = 0, leadingRows = 2, beforePaddingPx = beforePaddingPx))
        assertEquals(ChatPlacement(index = 2, scrollOffset = -120), before)

        // After final page prepend: history:older removed, error card dismissed -> leadingRows = 0, rowIndex = 50.
        val afterRemoval = requireNotNull(resolveAnchor(anchor, rowIndex = 50, leadingRows = 0, beforePaddingPx = beforePaddingPx))
        assertEquals(ChatPlacement(index = 50, scrollOffset = -120), afterRemoval)
        assertEquals(anchor.yPx, simulatedTopPxAfterPlacement(afterRemoval, beforePaddingPx))

        // Error card appears while history:older remains -> leadingRows increases to 2.
        val afterErrorAppears = requireNotNull(resolveAnchor(anchor, rowIndex = 50, leadingRows = 2, beforePaddingPx = beforePaddingPx))
        assertEquals(ChatPlacement(index = 52, scrollOffset = -120), afterErrorAppears)
        assertEquals(anchor.yPx, simulatedTopPxAfterPlacement(afterErrorAppears, beforePaddingPx))
    }

    @Test fun missingOrInvalidTargetReturnsNullAndNeverFallsBackToZero() {
        val anchor = ChatAnchor("message:deleted", yPx = 40)
        assertNull(resolveAnchor(anchor, rowIndex = null, leadingRows = 1, beforePaddingPx = 30))
        assertNull(resolveAnchor(anchor, rowIndex = -1, leadingRows = 1, beforePaddingPx = 30))
        assertNull(resolveAnchor(anchor, rowIndex = 5, leadingRows = -1, beforePaddingPx = 30))
    }

    @Test fun captureSkipsAuxiliaryAndFullyOffscreenItemsAndRetainsNegativeFirstRow() {
        val viewportStartOffset = -30
        val rowMap = mapOf("message:m0" to 0, "message:m1" to 1, "work:t1" to 2)
        val visible = listOf(
            // Unnamed error card (Int key) and load-older button must never be anchored.
            VisibleChatItem(index = 0, key = 0, offset = -200, size = 80),
            VisibleChatItem(index = 1, key = "history:older", offset = -110, size = 80),
            // Content row completely scrolled above top edge (offset + size == -30 == viewportStartOffset).
            VisibleChatItem(index = 2, key = "message:m0", offset = -150, size = 120),
            // Partially clipped content row intersecting viewport (-45 + 100 = 55 > -30).
            VisibleChatItem(index = 3, key = "message:m1", offset = -45, size = 100),
            VisibleChatItem(index = 4, key = "work:t1", offset = 79, size = 90),
            VisibleChatItem(index = 5, key = "conversation-tail", offset = 193, size = 24),
        )

        val primary = captureVisibleAnchor(visible, viewportStartOffset, rowMap::get)
        assertEquals(ChatAnchor("message:m1", yPx = -15), primary)

        val anchors = captureVisibleAnchors(visible, viewportStartOffset, rowMap::get)
        assertEquals(
            listOf(
                ChatAnchor("message:m1", yPx = -15),
                ChatAnchor("work:t1", yPx = 109),
            ),
            anchors,
        )
    }

    @Test fun deletedPrimaryAnchorFallsBackToSurvivingVisibleNeighbor() {
        val tracker = ChatAnchorTracker()
        val beforePaddingPx = 30
        val viewportStartOffset = -beforePaddingPx
        val initialMap = mapOf("message:m1" to 1, "message:m2" to 2, "message:m3" to 3)
        val visibleBefore = listOf(
            VisibleChatItem(index = 1, key = "message:m1", offset = -10, size = 90),
            VisibleChatItem(index = 2, key = "message:m2", offset = 104, size = 90),
            VisibleChatItem(index = 3, key = "message:m3", offset = 218, size = 90),
        )

        val captured = tracker.capture(visibleBefore, viewportStartOffset, initialMap::get)
        assertEquals(ChatAnchor("message:m1", yPx = 20), captured)
        assertTrue(tracker.hasPending)

        // Primary row m1 is deleted; m2 survives at new row index 10.
        val afterMap = mapOf("message:m2" to 10, "message:m3" to 11)
        val correction = tracker.consumeCorrection(
            rowIndexOf = afterMap::get,
            leadingRows = 1,
            beforePaddingPx = beforePaddingPx,
            visibleItems = visibleBefore,
            viewportStartOffset = viewportStartOffset,
        )
        assertEquals(ChatPlacement(index = 11, scrollOffset = beforePaddingPx - 134), correction)
        assertFalse("Pending anchor must be consumed once", tracker.hasPending)
        // Second call must never double-compensate.
        assertNull(
            tracker.consumeCorrection(
                rowIndexOf = afterMap::get,
                leadingRows = 1,
                beforePaddingPx = beforePaddingPx,
                visibleItems = visibleBefore,
                viewportStartOffset = viewportStartOffset,
            ),
        )

        // When all anchored rows are deleted, return null (never jump to 0).
        tracker.capture(visibleBefore, viewportStartOffset, initialMap::get)
        assertNull(
            tracker.consumeCorrection(
                rowIndexOf = { null },
                leadingRows = 1,
                beforePaddingPx = beforePaddingPx,
                visibleItems = visibleBefore,
                viewportStartOffset = viewportStartOffset,
            ),
        )
    }

    @Test fun keyboardShrinkAndAutomaticRetentionAvoidRedundantCompensation() {
        val beforePaddingPx = 30
        val viewportStartOffset = -beforePaddingPx
        val anchor = ChatAnchor("message:m5", yPx = -20)

        // Case 1: Keyboard shrinks viewport, Compose already kept m5 at index 6 and offset -50 (yPx = -20).
        val retainedVisible = listOf(
            VisibleChatItem(index = 6, key = "message:m5", offset = -50, size = 180),
        )
        assertNull(
            anchorCorrectionNeeded(
                anchor = anchor,
                rowIndex = 5,
                leadingRows = 1,
                beforePaddingPx = beforePaddingPx,
                visibleItems = retainedVisible,
                viewportStartOffset = viewportStartOffset,
            ),
        )

        // Case 2: Keyboard shrink shifted m5 down to offset -80 (yPx = -50 != -20) -> single correction needed.
        val driftedVisible = listOf(
            VisibleChatItem(index = 6, key = "message:m5", offset = -80, size = 180),
        )
        val placement = anchorCorrectionNeeded(
            anchor = anchor,
            rowIndex = 5,
            leadingRows = 1,
            beforePaddingPx = beforePaddingPx,
            visibleItems = driftedVisible,
            viewportStartOffset = viewportStartOffset,
        )
        assertEquals(ChatPlacement(index = 6, scrollOffset = 50), placement)
        assertEquals(-20, simulatedTopPxAfterPlacement(placement!!, beforePaddingPx))

        // Case 3: Pre-measure check after 500-row prepend where layoutInfo still shows old index 1 at yPx = -20.
        val preMeasureVisible = listOf(
            VisibleChatItem(index = 1, key = "message:m5", offset = -50, size = 180),
        )
        val prependCorrection = anchorCorrectionNeeded(
            anchor = anchor,
            rowIndex = 505,
            leadingRows = 1,
            beforePaddingPx = beforePaddingPx,
            visibleItems = preMeasureVisible,
            viewportStartOffset = viewportStartOffset,
        )
        assertEquals(ChatPlacement(index = 506, scrollOffset = 50), prependCorrection)
    }

    @Test fun userMovementCancelsPendingAnchorCompensation() {
        val tracker = ChatAnchorTracker()
        val beforePaddingPx = 30
        val viewportStartOffset = -beforePaddingPx
        val visible = listOf(
            VisibleChatItem(index = 1, key = "message:m0", offset = 120, size = 100),
        )
        assertNotNull(tracker.capture(visible, viewportStartOffset) { if (it == "message:m0") 0 else null })
        assertTrue(tracker.hasPending)

        // User drags or scrolls before the older page arrives -> compensation must be cancelled.
        tracker.onUserMoved()
        assertFalse(tracker.hasPending)
        assertNull(
            tracker.consumeCorrection(
                rowIndexOf = { if (it == "message:m0") 50 else null },
                leadingRows = 1,
                beforePaddingPx = beforePaddingPx,
                visibleItems = visible,
                viewportStartOffset = viewportStartOffset,
            ),
        )

        // Direct pure helper check with userMoved = true.
        assertNull(
            anchorCorrectionNeeded(
                anchor = ChatAnchor("message:m0", yPx = 150),
                rowIndex = 50,
                leadingRows = 1,
                beforePaddingPx = beforePaddingPx,
                visibleItems = visible,
                viewportStartOffset = viewportStartOffset,
                userMoved = true,
            ),
        )
    }

    @Test fun timelinePrependWithBoundaryMergeAndButtonRemovalResolvesZeroDriftPlacement() {
        val timeline = ChatTimelineState()
        timeline.prepareContext("host/anchor")
        timeline.apply(
            ConversationDeltaInfo(
                context = "host/anchor",
                revision = 1uL,
                reset = true,
                edits = listOf(ConversationEditInfo(0uL, 0uL, listOf(tool("c"), tool("d"), message("m1")))),
            ),
        )

        val beforePaddingPx = 30
        val viewportStartOffset = -beforePaddingPx
        val tracker = ChatAnchorTracker()
        val visibleBefore = listOf(
            VisibleChatItem(index = 0, key = "history:older", offset = 0, size = 96),
            VisibleChatItem(index = 1, key = "work:c", offset = 120, size = 140),
            VisibleChatItem(index = 2, key = "message:m1", offset = 284, size = 100),
        )

        // Capture ignores history:older and anchors on work:c.
        val anchor = tracker.capture(visibleBefore, viewportStartOffset, timeline::rowIndexOf)
        assertEquals(ChatAnchor("work:c", yPx = 150), anchor)

        // Prepend [m0, a, b] where [a, b] merges into work:c (net +1 row before work:c),
        // and final page removes history:older (leadingRows 1 -> 0).
        timeline.apply(
            ConversationDeltaInfo(
                context = "host/anchor",
                revision = 2uL,
                reset = false,
                edits = listOf(ConversationEditInfo(0uL, 0uL, listOf(message("m0"), tool("a"), tool("b")))),
            ),
        )
        assertEquals(1, timeline.rowIndexOf("work:c"))
        // leadingRows dropped 1 -> 0 while rowIndex shifted 0 -> 1, so final LazyColumn index is 0 + 1 = 1.
        val placement = resolveAnchor(anchor!!, timeline.rowIndexOf(anchor.key), leadingRows = 0, beforePaddingPx = beforePaddingPx)
        assertEquals(ChatPlacement(index = 1, scrollOffset = -120), placement)
        assertEquals(150, simulatedTopPxAfterPlacement(placement!!, beforePaddingPx))
    }
}
