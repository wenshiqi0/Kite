package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.*
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class ChatTimelineStateTest {
    private fun textBlock(text: String) = listOf(BlockInfo.Text(text))
    private fun message(
        i: Int,
        role: ItemRole = ItemRole.ASSISTANT,
        text: String = "message $i",
        intermediate: Boolean = false,
    ) = ItemInfo("m$i", role, textBlock(text), intermediate, null)

    private fun namedMessage(
        id: String,
        role: ItemRole = ItemRole.ASSISTANT,
        text: String = id,
        intermediate: Boolean = false,
    ) = ItemInfo(id, role, textBlock(text), intermediate, null)

    private fun tool(
        id: String,
        info: ToolInfo = ToolInfo(
            kind = ActivityKind.RUN,
            intent = null,
            target = "echo $id",
            detail = null,
            phase = ToolPhase.RUNNING,
            waitsFor = null,
            hidden = false,
            name = "Bash",
            arguments = "echo $id",
            output = "",
            complete = false,
            failed = false,
            computer = false,
        ),
    ) = ItemInfo(id, ItemRole.TOOL, listOf(BlockInfo.Tool(info)), false, null)

    private fun delta(
        revision: ULong,
        reset: Boolean = false,
        at: Int = 0,
        remove: Int = 0,
        items: List<ItemInfo>,
        context: String = "host/thread",
    ) = ConversationDeltaInfo(context, revision, reset, listOf(ConversationEditInfo(at.toULong(), remove.toULong(), items)))

    private fun referenceProjectionPreservingKeys(
        messages: List<ItemInfo>,
        previousRows: List<ChatEntry>,
    ): List<ChatEntry> {
        val anchors = previousRows.filterIsInstance<ChatEntry.Work>().associateBy { it.key.removePrefix("work:") }
        return chatEntries(messages).map { row ->
            if (row !is ChatEntry.Work) row
            else row.messages.firstNotNullOfOrNull { anchors[it.id] }?.let { anchor ->
                val stable = if (anchor.key == row.key) anchor.stableKey else anchor.key
                if (stable == row.stableKey) row else row.copy(stableKey = stable)
            } ?: row
        }
    }

    private fun assertAllRowIndicesSynchronized(timeline: ChatTimelineState) {
        timeline.rows.forEachIndexed { index, entry ->
            assertEquals("rowIndexOf(${entry.key})", index, timeline.rowIndexOf(entry.key))
        }
        assertNull(timeline.rowIndexOf("message:nonexistent"))
        assertNull(timeline.rowIndexOf("work:nonexistent"))
    }

    @Test fun tenThousandMessagesStayAvailableAndTailEditsPreserveOtherRows() {
        val timeline = ChatTimelineState(); timeline.prepareContext("host/thread")
        timeline.apply(delta(1uL, true, items = (0 until 10000).map { message(it) }))
        val first = timeline.rows[0]; val middle = timeline.rows[5000]
        timeline.apply(delta(2uL, at = 9999, remove = 1, items = listOf(message(9999).copy(blocks = textBlock("streamed update")))))
        assertEquals(10000, timeline.messages.size); assertEquals(10000, timeline.rows.size)
        assertSame(first, timeline.rows[0]); assertSame(middle, timeline.rows[5000])
        timeline.apply(delta(3uL, at = 10000, items = listOf(message(10000))))
        assertEquals(10001, timeline.rows.size); assertSame(first, timeline.rows[0])
        assertEquals("streamed update", timeline.messages[9999].text)
        assertEquals(0, timeline.rowIndexOf("message:m0"))
        assertEquals(5000, timeline.rowIndexOf("message:m5000"))
        assertEquals(10000, timeline.rowIndexOf("message:m10000"))
    }

    @Test fun earlierDataAndNewCallsKeepTheSameExpandedWorkGroupKey() {
        val timeline = ChatTimelineState(); timeline.prepareContext("host/thread")
        timeline.apply(delta(1uL, true, items = listOf(tool("call-b"))))
        val key = timeline.rows.single().key
        timeline.apply(delta(2uL, at = 0, items = listOf(tool("call-a"))))
        timeline.apply(delta(3uL, at = 2, items = listOf(tool("call-c"))))
        assertEquals(key, timeline.rows.single().key)
        assertEquals(3, (timeline.rows.single() as ChatEntry.Work).calls.size)
        timeline.apply(delta(4uL, at = 2, remove = 1, items = listOf(tool("call-c").let { tool("call-c", it.tool!!.copy(complete = true, output = "done")) })))
        assertEquals(key, timeline.rows.single().key)
        assertEquals("done", (timeline.rows.single() as ChatEntry.Work).calls.last().tool!!.output)
        assertAllRowIndicesSynchronized(timeline)
    }

    @Test fun changingSessionsRejectsLateDataAndNeverDisplaysThePreviousConversation() {
        val timeline = ChatTimelineState(); timeline.prepareContext("host/thread")
        timeline.apply(delta(1uL, true, items = listOf(message(1))))
        val oldVersion = timeline.version
        timeline.prepareContext("host/other")
        assertTrue(timeline.rows.isEmpty())
        assertNull(timeline.rowIndexOf("message:m1"))
        try {
            timeline.apply(delta(2uL, items = listOf(message(2))))
            fail("stale scope accepted")
        } catch (_: IllegalArgumentException) {
        }
        assertTrue(timeline.messages.isEmpty())
        timeline.apply(delta(3uL, true, items = listOf(message(3)), context = "host/other"))
        assertEquals("m3", timeline.messages.single().id)
        assertEquals(0, timeline.rowIndexOf("message:m3"))
        // A snapshot query from the previous session sees a version gap (reset=true, empty prepended).
        val gap = timeline.snapshotSince(oldVersion)
        assertTrue(gap.change.reset)
        assertFalse(gap.change.tailOnly)
        assertTrue(gap.change.prepended.isEmpty())
        // Re-entering the original session gets a strictly newer generation, never colliding with oldVersion.
        timeline.prepareContext("host/thread")
        assertTrue(timeline.version.generation > oldVersion.generation)
        assertTrue(timeline.snapshotSince(oldVersion).change.reset)
    }

    @Test fun switchingAwayAndBackInvalidatesAnInFlightPrependEvenWhenItFits() = runBlocking {
        val timeline = ChatTimelineState()
        timeline.prepareContext("host/thread")
        timeline.apply(delta(1uL, true, items = listOf(message(2))))

        timeline.synchronize { context, revision ->
            assertEquals("host/thread", context)
            assertEquals(1uL, revision)
            timeline.prepareContext("host/other")
            timeline.prepareContext("host/thread")
            // Index zero fits the empty list too. Accepting this would lose m2
            // and falsely tell Core we already have the complete revision 2.
            delta(2uL, at = 0, items = listOf(message(1)))
        }
        assertTrue(timeline.messages.isEmpty())
        timeline.synchronize { context, revision ->
            assertEquals("", context)
            assertEquals(0uL, revision)
            delta(2uL, true, items = listOf(message(1), message(2)))
        }
        assertEquals(listOf("m1", "m2"), timeline.messages.map { it.id })
    }

    @Test fun lateResetFromFailedDeltaCannotReplaceAReopenedConversation() = runBlocking {
        val timeline = ChatTimelineState()
        timeline.prepareContext("host/thread")
        timeline.apply(delta(1uL, true, items = listOf(message(1))))
        var reads = 0
        timeline.synchronize { context, revision ->
            if (++reads == 1) {
                delta(2uL, at = 3, items = listOf(message(2)))
            } else {
                assertEquals("", context)
                assertEquals(0uL, revision)
                timeline.prepareContext("host/other")
                timeline.prepareContext("host/thread")
                delta(2uL, true, items = listOf(message(1), message(2)))
            }
        }
        assertEquals(2, reads)
        assertTrue(timeline.rows.isEmpty())
        assertEquals("", timeline.appliedContext)
    }

    @Test fun failedDeltaRecoversWithOneFullReadForTheSameSelection() = runBlocking {
        val timeline = ChatTimelineState()
        timeline.prepareContext("host/thread")
        timeline.apply(delta(1uL, true, items = listOf(message(1))))
        val requests = mutableListOf<Pair<String, ULong>>()
        timeline.synchronize { context, revision ->
            requests.add(context to revision)
            if (context.isEmpty()) delta(2uL, true, items = listOf(message(1), message(2)))
            else delta(2uL, at = 3, items = listOf(message(2)))
        }
        assertEquals(listOf("host/thread" to 1uL, "" to 0uL), requests)
        assertEquals(listOf("m1", "m2"), timeline.messages.map { it.id })
        assertEquals(2uL, timeline.revision)
    }

    @Test fun aRepeatedAppendCannotDuplicateAnAnsweredQuestion() {
        val timeline = ChatTimelineState()
        timeline.prepareContext("host/thread")
        val answer = ItemInfo("local-question", ItemRole.USER, listOf(
            BlockInfo.QuestionReply(QuestionReplyInfo("budget", "Budget?", "USD 1")),
        ), false, null)
        timeline.apply(delta(1uL, true, items = listOf(tool("ask"))))
        val append = delta(2uL, at = 1, items = listOf(answer, tool("run"), message(3)))
        timeline.apply(append)
        val version = timeline.version
        timeline.apply(append)
        assertEquals(version, timeline.version)
        timeline.apply(delta(3uL, at = 1, remove = 1, items = listOf(answer.copy(id = "echo"))))
        assertEquals(listOf("work:ask", "message:echo", "work:run", "message:m3"), timeline.rows.map { it.key })
        assertEquals("USD 1", timeline.messages.single { it.role == ItemRole.USER }.questionReplies.single().answer)
        assertAllRowIndicesSynchronized(timeline)
    }

    @Test fun sameConversationResyncRetainsRowsAndExpandedToolKeys() {
        val timeline = ChatTimelineState(); timeline.prepareContext("host/thread")
        timeline.apply(delta(1uL, true, items = listOf(message(1), tool("call-b"), message(2))))
        val original = timeline.rows.first()
        val group = timeline.rows[1].key
        timeline.apply(delta(2uL, true, items = listOf(message(1), tool("call-a"), tool("call-b"), message(2))))
        assertSame("A resync must retain unchanged native rows", original, timeline.rows.first())
        assertEquals("Earlier tool history must not collapse the expanded group", group, timeline.rows[1].key)
        val unchanged = timeline.rows.toList()
        val beforeIdenticalReset = timeline.version
        timeline.apply(delta(3uL, true, items = timeline.messages.toList()))
        unchanged.zip(timeline.rows).forEach { (before, after) -> assertSame(before, after) }
        val resetSnap = timeline.snapshotSince(beforeIdenticalReset)
        assertTrue(resetSnap.change.reset)
        assertFalse(resetSnap.change.tailOnly)
        assertTrue(resetSnap.change.prepended.isEmpty())
        assertAllRowIndicesSynchronized(timeline)
    }

    @Test fun aVisibleCommentaryDoesNotDisappearWhenTheNextToolArrives() {
        val timeline = ChatTimelineState(); timeline.prepareContext("host/thread")
        val progress = message(1).copy(blocks = textBlock("已确认问题，接下来检查配置"), intermediate = true)
        timeline.apply(delta(1uL, true, items = listOf(progress)))
        val original = timeline.rows.single()
        timeline.apply(delta(2uL, at = 1, items = listOf(tool("call-a"))))
        assertEquals(2, timeline.rows.size)
        assertSame(original, timeline.rows.first())
        assertEquals(progress, (timeline.rows.first() as ChatEntry.Message).message)
        val next = message(2).copy(blocks = textBlock("配置已经读取，正在验证"), intermediate = true)
        timeline.apply(delta(3uL, at = 2, items = listOf(next, tool("call-b"))))
        assertEquals(listOf("message:m1", "work:call-a", "message:m2", "work:call-b"), timeline.rows.map { it.key })
        timeline.apply(delta(4uL, true, items = listOf(progress, tool("call-a"), next, tool("call-b"))))
        assertEquals(listOf(progress, next), timeline.rows.filterIsInstance<ChatEntry.Message>().map { it.message })
        assertTrue(timeline.rows.filterIsInstance<ChatEntry.Work>().all { row -> row.messages.all { it.tool != null } })
        assertAllRowIndicesSynchronized(timeline)
    }

    @Test fun veryLongLiteralOutputKeepsAllTextWithoutOneGiantLayoutParagraph() {
        val source = "odd" + "😀".repeat(9000) + "\n" + "complete output\r\n".repeat(10000)
        val chunks = literalChunks(source)
        assertEquals(source, chunks.joinToString(""))
        assertTrue(chunks.all { it.length <= 1024 && !Character.isHighSurrogate(it.last()) })
    }

    // --- T1: Consecutive prepends, seam merge (0 net rows), in-place head/tail call replacement, object reuse ---

    @Test fun t1ConsecutivePrependsMergeBoundaryToolsReuseOldRowsAndSupportInPlaceEdits() {
        val timeline = ChatTimelineState()
        timeline.prepareContext("host/t1")
        val ctx = "host/t1"

        // Initial page: [tool(c), tool(d), assistant(tail1), assistant(tail2)]
        timeline.apply(
            delta(
                revision = 1uL,
                reset = true,
                items = listOf(tool("c"), tool("d"), namedMessage("tail1"), namedMessage("tail2")),
                context = ctx,
            ),
        )
        val v1 = timeline.version
        val preservedTail1 = timeline.rows[1]
        val preservedTail2 = timeline.rows[2]
        assertEquals(listOf("work:c", "message:tail1", "message:tail2"), timeline.rows.map { it.key })

        // Prepend page 1: pure tools [a, b] -> merges into work:c with 0 net added rows!
        val beforeP1 = timeline.rows.toList()
        timeline.apply(delta(revision = 2uL, at = 0, remove = 0, items = listOf(tool("a"), tool("b")), context = ctx))
        val v2 = timeline.version
        assertEquals(2, timeline.lastProjectedItemCount)
        assertEquals(3, timeline.rows.size)
        assertEquals("work:c", timeline.rows[0].key)
        assertEquals(listOf("a", "b", "c", "d"), (timeline.rows[0] as ChatEntry.Work).calls.map { it.id })
        assertSame("Old non-seam rows must be reused by identity", preservedTail1, timeline.rows[1])
        assertSame("Old non-seam rows must be reused by identity", preservedTail2, timeline.rows[2])
        assertEquals(referenceProjectionPreservingKeys(timeline.messages, beforeP1), timeline.rows)
        val snapP1 = timeline.snapshotSince(v1)
        assertFalse(snapP1.change.reset)
        assertFalse(snapP1.change.tailOnly)
        assertEquals(listOf(RowEdit(0 until 1, 0 until 1)), snapP1.change.edits)
        assertEquals(mapOf("a" to "work:c", "b" to "work:c"), snapP1.change.prepended)
        assertAllRowIndicesSynchronized(timeline)

        // Prepend page 2: [user(u0), tool(p0), tool(p1)] -> [p0, p1] merges into work:c, net +1 row!
        val beforeP2 = timeline.rows.toList()
        timeline.apply(
            delta(
                revision = 3uL,
                at = 0,
                remove = 0,
                items = listOf(namedMessage("u0", role = ItemRole.USER), tool("p0"), tool("p1")),
                context = ctx,
            ),
        )
        val v3 = timeline.version
        assertEquals(3, timeline.lastProjectedItemCount)
        assertEquals(4, timeline.rows.size)
        assertEquals(listOf("message:u0", "work:c", "message:tail1", "message:tail2"), timeline.rows.map { it.key })
        assertEquals(listOf("p0", "p1", "a", "b", "c", "d"), (timeline.rows[1] as ChatEntry.Work).calls.map { it.id })
        assertSame(preservedTail1, timeline.rows[2])
        assertSame(preservedTail2, timeline.rows[3])
        assertEquals(referenceProjectionPreservingKeys(timeline.messages, beforeP2), timeline.rows)
        val snapP2 = timeline.snapshotSince(v2)
        assertEquals(listOf(RowEdit(0 until 1, 0 until 2)), snapP2.change.edits)
        assertEquals(mapOf("u0" to "message:u0", "p0" to "work:c", "p1" to "work:c"), snapP2.change.prepended)
        assertAllRowIndicesSynchronized(timeline)

        // Combined snapshot across both prepends maps all prepended item IDs to their final row keys.
        val combinedPrepends = timeline.snapshotSince(v1)
        assertEquals(
            mapOf(
                "a" to "work:c",
                "b" to "work:c",
                "u0" to "message:u0",
                "p0" to "work:c",
                "p1" to "work:c",
            ),
            combinedPrepends.change.prepended,
        )

        // In-place update on FIRST call (p0) and LAST call (d) of the merged seam work group after two prepends.
        val updatedP0 = tool("p0", tool("p0").tool!!.copy(complete = true, output = "p0-done"))
        timeline.apply(delta(revision = 4uL, at = 1, remove = 1, items = listOf(updatedP0), context = ctx))
        assertEquals("work:c", timeline.rows[1].key)
        assertEquals("p0-done", (timeline.rows[1] as ChatEntry.Work).calls.first().tool!!.output)
        assertSame(preservedTail1, timeline.rows[2])
        assertSame(preservedTail2, timeline.rows[3])

        val updatedD = tool("d", tool("d").tool!!.copy(complete = true, output = "d-done"))
        timeline.apply(delta(revision = 5uL, at = 6, remove = 1, items = listOf(updatedD), context = ctx))
        assertEquals("work:c", timeline.rows[1].key)
        assertEquals("d-done", (timeline.rows[1] as ChatEntry.Work).calls.last().tool!!.output)
        assertSame(preservedTail1, timeline.rows[2])
        assertSame(preservedTail2, timeline.rows[3])
        assertEquals(listOf(RowEdit(1 until 2, 1 until 2), RowEdit(1 until 2, 1 until 2)), timeline.snapshotSince(v3).change.edits)
        assertFalse(timeline.snapshotSince(v3).change.tailOnly)

        // Append a new tool call at tail after two prepends (verifies rowOffset in append path).
        timeline.apply(delta(revision = 6uL, at = timeline.messages.size, remove = 0, items = listOf(tool("t-end-1")), context = ctx))
        assertEquals(5, timeline.rows.size)
        assertEquals("work:t-end-1", timeline.rows.last().key)
        assertSame(preservedTail1, timeline.rows[2])
        timeline.apply(delta(revision = 7uL, at = timeline.messages.size, remove = 0, items = listOf(tool("t-end-2")), context = ctx))
        assertEquals(5, timeline.rows.size)
        assertEquals("work:t-end-1", timeline.rows.last().key)
        assertEquals(listOf("t-end-1", "t-end-2"), (timeline.rows.last() as ChatEntry.Work).calls.map { it.id })
        assertAllRowIndicesSynchronized(timeline)
    }

    @Test fun t1PrependProjectionCountDoesNotGrowWithExistingHistorySize() {
        fun measurePrepend(existingCount: Int, pageSize: Int): Int {
            val timeline = ChatTimelineState()
            val ctx = "host/scale-$existingCount"
            timeline.prepareContext(ctx)
            val existing = (0 until existingCount).map { message(it) }
            timeline.apply(delta(1uL, reset = true, items = existing, context = ctx))
            val oldFirst = timeline.rows.first()
            val oldLast = timeline.rows.last()

            val newPage = (0 until pageSize).map { namedMessage("older-$it") }
            timeline.apply(delta(2uL, at = 0, remove = 0, items = newPage, context = ctx))
            assertSame(oldFirst, timeline.rows[pageSize])
            assertSame(oldLast, timeline.rows.last())
            assertEquals(pageSize, timeline.rowIndexOf(oldFirst.key))
            assertEquals(existingCount + pageSize - 1, timeline.rowIndexOf(oldLast.key))
            return timeline.lastProjectedItemCount
        }

        val smallProjected = measurePrepend(existingCount = 50, pageSize = 25)
        val largeProjected = measurePrepend(existingCount = 5000, pageSize = 25)
        assertEquals(25, smallProjected)
        assertEquals(25, largeProjected)
    }

    @Test fun t1InvalidBatchAfterValidEditLeavesNoPartialMutationAndChecksULongOverflow() {
        val timeline = ChatTimelineState()
        val ctx = "host/atomic"
        timeline.prepareContext(ctx)
        timeline.apply(delta(1uL, reset = true, items = listOf(message(0), message(1), message(2)), context = ctx))
        val v1 = timeline.version
        val rowsBefore = timeline.rows.toList()
        val messagesBefore = timeline.messages.toList()

        // Batch 1: valid edit first, then out-of-bounds edit second.
        val badBatch = ConversationDeltaInfo(
            context = "host/atomic",
            revision = 2uL,
            reset = false,
            edits = listOf(
                ConversationEditInfo(0uL, 1uL, listOf(message(0, text = "mutated"))),
                ConversationEditInfo(3uL, 1uL, emptyList()),
            ),
        )
        try {
            timeline.apply(badBatch)
            fail("Expected IllegalArgumentException for out-of-bounds second edit")
        } catch (_: IllegalArgumentException) {
        }

        assertEquals(v1, timeline.version)
        assertEquals(1uL, timeline.revision)
        assertEquals(messagesBefore, timeline.messages)
        rowsBefore.zip(timeline.rows).forEach { (before, after) -> assertSame(before, after) }
        assertAllRowIndicesSynchronized(timeline)

        // Batch 2: ULong values that would truncate or wrap if cast to Int before validation.
        val overflowBatches = listOf(
            ConversationDeltaInfo("host/atomic", 2uL, false, listOf(ConversationEditInfo(1uL shl 32, 0uL, listOf(message(9))))),
            ConversationDeltaInfo("host/atomic", 2uL, false, listOf(ConversationEditInfo(1uL, ULong.MAX_VALUE, emptyList()))),
            ConversationDeltaInfo("host/atomic", 2uL, false, listOf(ConversationEditInfo(ULong.MAX_VALUE, 1uL, emptyList()))),
            ConversationDeltaInfo("host/atomic", 2uL, true, listOf(
                ConversationEditInfo(0uL, 0uL, listOf(message(10))),
                ConversationEditInfo(1uL, 1uL, emptyList()),
            )),
        )
        for (batch in overflowBatches) {
            try {
                timeline.apply(batch)
                fail("Expected IllegalArgumentException for ULong overflow batch: $batch")
            } catch (_: IllegalArgumentException) {
            }
            assertEquals(v1, timeline.version)
            assertEquals(messagesBefore, timeline.messages)
        }
    }

    @Test fun t1DuplicateIdsInPrependPageOrExistingHistoryExitFastPathAndClearAttribution() {
        // Case A: duplicate ID inside prepended page.
        val timeline = ChatTimelineState()
        val ctxA = "host/dup"
        timeline.prepareContext(ctxA)
        timeline.apply(delta(1uL, reset = true, items = listOf(message(1), message(2)), context = ctxA))
        val v1 = timeline.version
        val dupPage = listOf(namedMessage("dup", text = "first"), namedMessage("dup", text = "second"))
        timeline.apply(delta(2uL, at = 0, remove = 0, items = dupPage, context = ctxA))

        // Fast path was exited (projected full 4 items, not just 2), and prepended attribution is empty.
        assertEquals(4, timeline.lastProjectedItemCount)
        assertEquals(4, timeline.messages.size)
        val snapDup = timeline.snapshotSince(v1)
        assertTrue("Duplicate ID prepend must not claim prepended attribution", snapDup.change.prepended.isEmpty())
        assertFalse(snapDup.change.tailOnly)

        // Case B: prepended page collides with an existing item ID.
        val timeline2 = ChatTimelineState()
        val ctxB = "host/collide"
        timeline2.prepareContext(ctxB)
        timeline2.apply(delta(1uL, reset = true, items = listOf(namedMessage("existing"), message(2)), context = ctxB))
        val b1 = timeline2.version
        timeline2.apply(delta(2uL, at = 0, remove = 0, items = listOf(namedMessage("fresh"), namedMessage("existing")), context = ctxB))
        assertEquals(4, timeline2.lastProjectedItemCount)
        assertTrue(timeline2.snapshotSince(b1).change.prepended.isEmpty())
    }

    @Test fun t1EmptyDeltasDoNotRebuildAndPreserveUnconsumedChanges() {
        val timeline = ChatTimelineState()
        val ctx = "host/empty"
        timeline.prepareContext(ctx)
        timeline.apply(delta(1uL, reset = true, items = listOf(tool("c"), namedMessage("a1")), context = ctx))
        val v1 = timeline.version

        // Prepend [a, b] into work:c.
        timeline.apply(delta(2uL, at = 0, remove = 0, items = listOf(tool("a"), tool("b")), context = ctx))
        val v2 = timeline.version
        val rowsAtV2 = timeline.rows.toList()

        // Same-revision empty delta: completely no-op, version unchanged.
        timeline.apply(ConversationDeltaInfo("host/empty", 2uL, false, emptyList()))
        assertEquals(v2, timeline.version)
        rowsAtV2.zip(timeline.rows).forEach { (before, after) -> assertSame(before, after) }

        // Higher-revision empty delta: advances revision/version without rebuilding rows,
        // and preserves unconsumed prepend changes for callers still at v1.
        timeline.apply(ConversationDeltaInfo("host/empty", 3uL, false, listOf(ConversationEditInfo(0uL, 0uL, emptyList()))))
        val v3 = timeline.version
        assertEquals(3uL, v3.revision)
        assertTrue(v3.generation > v2.generation)
        assertEquals(0, timeline.lastProjectedItemCount)
        rowsAtV2.zip(timeline.rows).forEach { (before, after) -> assertSame(before, after) }

        val sinceV1 = timeline.snapshotSince(v1)
        assertFalse(sinceV1.change.reset)
        assertEquals(mapOf("a" to "work:c", "b" to "work:c"), sinceV1.change.prepended)
        assertEquals(listOf(RowEdit(0 until 1, 0 until 1)), sinceV1.change.edits)

        val sinceV2 = timeline.snapshotSince(v2)
        assertFalse(sinceV2.change.reset)
        assertFalse(sinceV2.change.tailOnly)
        assertTrue(sinceV2.change.edits.isEmpty())
        assertTrue(sinceV2.change.prepended.isEmpty())
    }

    @Test fun t1TailGrowthAroundPrependPreservesPrependedMapOnlyForPrependedItems() {
        val timeline = ChatTimelineState()
        val ctx = "host/n3"
        timeline.prepareContext(ctx)
        timeline.apply(delta(1uL, reset = true, items = listOf(tool("c"), tool("d"), namedMessage("a1")), context = ctx))
        val base = timeline.version

        // Tail streaming update arrives BEFORE the older page.
        timeline.apply(delta(2uL, at = 2, remove = 1, items = listOf(namedMessage("a1", text = "a1-stream-1")), context = ctx))
        // Older page prepends [u0, a, b] where [a, b] merges into work:c.
        timeline.apply(delta(3uL, at = 0, remove = 0, items = listOf(namedMessage("u0", role = ItemRole.USER), tool("a"), tool("b")), context = ctx))
        // Another tail streaming update + append arrives AFTER the older page.
        timeline.apply(delta(4uL, at = 5, remove = 1, items = listOf(namedMessage("a1", text = "a1-stream-2")), context = ctx))
        timeline.apply(delta(5uL, at = 6, remove = 0, items = listOf(namedMessage("a2", text = "a2-tail")), context = ctx))

        val snap = timeline.snapshotSince(base)
        assertFalse(snap.change.reset)
        assertFalse(snap.change.tailOnly)
        // Prepended map contains ONLY u0, a, b mapped to their final row keys (never c, d, a1, or a2).
        assertEquals(
            mapOf("u0" to "message:u0", "a" to "work:c", "b" to "work:c"),
            snap.change.prepended,
        )
        assertAllRowIndicesSynchronized(timeline)
    }

    // --- T2: tailOnly invariants, same-length reset, skipped intermediate versions, bounded history gap ---

    @Test fun t2TailOnlyRequiresContinuousInPlaceAssistantTailEditsOnly() {
        val timeline = ChatTimelineState()
        val ctx = "host/t2"
        timeline.prepareContext(ctx)

        val u1 = namedMessage("u1", role = ItemRole.USER, text = "Q1")
        val a1 = namedMessage("a1", role = ItemRole.ASSISTANT, text = "A1")
        val u2 = namedMessage("u2", role = ItemRole.USER, text = "Q2")
        val a2 = namedMessage("a2", role = ItemRole.ASSISTANT, text = "A2")
        timeline.apply(delta(1uL, reset = true, items = listOf(u1, a1, u2, a2), context = ctx))
        val v1 = timeline.version

        // 1. Edit a1 (non-tail assistant, same ID) -> tailOnly = false.
        val a1v2 = a1.copy(blocks = textBlock("A1 edited"))
        timeline.apply(delta(2uL, at = 1, remove = 1, items = listOf(a1v2), context = ctx))
        val v2 = timeline.version
        val s12 = timeline.snapshotSince(v1)
        assertFalse(s12.change.reset)
        assertFalse(s12.change.tailOnly)
        assertEquals(listOf(RowEdit(1 until 2, 1 until 2)), s12.change.edits)

        // 2. Edit u2 (non-tail user, same ID) -> tailOnly = false.
        val u2v2 = u2.copy(blocks = textBlock("Q2 edited"))
        timeline.apply(delta(3uL, at = 2, remove = 1, items = listOf(u2v2), context = ctx))
        val v3 = timeline.version
        val s23 = timeline.snapshotSince(v2)
        assertFalse(s23.change.reset)
        assertFalse(s23.change.tailOnly)
        assertEquals(listOf(RowEdit(2 until 3, 2 until 3)), s23.change.edits)

        // 3. Same batch editing a1 + a2 -> tailOnly = false.
        val a1v3 = a1.copy(blocks = textBlock("A1 batch"))
        val a2v2 = a2.copy(blocks = textBlock("A2 batch"))
        timeline.apply(
            ConversationDeltaInfo(
                context = ctx,
                revision = 4uL,
                reset = false,
                edits = listOf(
                    ConversationEditInfo(1uL, 1uL, listOf(a1v3)),
                    ConversationEditInfo(3uL, 1uL, listOf(a2v2)),
                ),
            ),
        )
        val v4 = timeline.version
        val s34 = timeline.snapshotSince(v3)
        assertFalse(s34.change.reset)
        assertFalse(s34.change.tailOnly)
        assertEquals(listOf(RowEdit(1 until 2, 1 until 2), RowEdit(3 until 4, 3 until 4)), s34.change.edits)

        // 4. Same-length reset (even at the same revision 4uL!) -> generation bumps, reset = true, tailOnly = false.
        val a2v3 = a2.copy(blocks = textBlock("A2 reset"))
        timeline.apply(delta(4uL, reset = true, items = listOf(u1, a1v3, u2v2, a2v3), context = ctx))
        val v5 = timeline.version
        assertEquals(4uL, v5.revision)
        assertTrue(v5.generation > v4.generation)
        val s45 = timeline.snapshotSince(v4)
        assertTrue(s45.change.reset)
        assertFalse(s45.change.tailOnly)

        // 5. Edit a2 only -> tailOnly = true!
        val a2v4 = a2.copy(blocks = textBlock("A2 stream 1"))
        timeline.apply(delta(5uL, at = 3, remove = 1, items = listOf(a2v4), context = ctx))
        val v6 = timeline.version
        val s56 = timeline.snapshotSince(v5)
        assertFalse(s56.change.reset)
        assertTrue(s56.change.tailOnly)
        assertEquals(listOf(RowEdit(3 until 4, 3 until 4)), s56.change.edits)

        // 6. Second consecutive edit of a2 only; simulate UI skipping v6 -> snapshotSince(v5) still tailOnly = true!
        val a2v5 = a2.copy(blocks = textBlock("A2 stream 2"))
        timeline.apply(delta(6uL, at = 3, remove = 1, items = listOf(a2v5), context = ctx))
        val v7 = timeline.version
        val s57 = timeline.snapshotSince(v5)
        assertFalse(s57.change.reset)
        assertTrue(s57.change.tailOnly)
        assertEquals(listOf(RowEdit(3 until 4, 3 until 4), RowEdit(3 until 4, 3 until 4)), s57.change.edits)

        // Simulate UI skipping earlier versions (v3 -> v7 spans batch a1+a2 and reset) -> tailOnly = false, reset = true.
        val s37 = timeline.snapshotSince(v3)
        assertTrue(s37.change.reset)
        assertFalse(s37.change.tailOnly)

        // Empty delta after a2 stream keeps tailOnly = true for unconsumed caller at v5.
        timeline.apply(ConversationDeltaInfo(ctx, 7uL, false, emptyList()))
        assertTrue(timeline.snapshotSince(v5).change.tailOnly)
        assertFalse(timeline.snapshotSince(v7).change.tailOnly)
    }

    @Test fun t2NonAssistantOrRoleChangeAtTailIsNotTailOnly() {
        val timeline = ChatTimelineState()
        val ctx = "host/t2-roles"
        timeline.prepareContext(ctx)

        // Tail is a USER message: editing it in-place is NOT tailOnly.
        val u1 = namedMessage("u1", role = ItemRole.USER, text = "hi")
        timeline.apply(delta(1uL, reset = true, items = listOf(u1), context = ctx))
        val v1 = timeline.version
        timeline.apply(delta(2uL, at = 0, remove = 1, items = listOf(u1.copy(blocks = textBlock("hi edited"))), context = ctx))
        assertFalse(timeline.snapshotSince(v1).change.tailOnly)

        // Tail is an ASSISTANT message whose role changes to ERROR: NOT tailOnly.
        val a1 = namedMessage("a1", role = ItemRole.ASSISTANT, text = "draft")
        timeline.apply(delta(3uL, at = 1, remove = 0, items = listOf(a1), context = ctx))
        val v3 = timeline.version
        timeline.apply(delta(4uL, at = 1, remove = 1, items = listOf(a1.copy(role = ItemRole.ERROR, blocks = textBlock("err"))), context = ctx))
        assertFalse(timeline.snapshotSince(v3).change.tailOnly)

        // Tail is a Work row: editing a tool call in-place is NOT tailOnly.
        timeline.apply(delta(5uL, at = 2, remove = 0, items = listOf(tool("call-1")), context = ctx))
        val v5 = timeline.version
        timeline.apply(delta(6uL, at = 2, remove = 1, items = listOf(tool("call-1", tool("call-1").tool!!.copy(complete = true))), context = ctx))
        assertFalse(timeline.snapshotSince(v5).change.tailOnly)
    }

    @Test fun snapshotSinceReturnsImmutableSnapshotAndFallsBackOnBoundedHistoryGap() {
        val timeline = ChatTimelineState(maxChangeHistory = 3)
        val ctx = "host/gap"
        timeline.prepareContext(ctx)
        timeline.apply(delta(1uL, reset = true, items = listOf(namedMessage("u1", role = ItemRole.USER), namedMessage("a1")), context = ctx))
        val v1 = timeline.version

        // Initial snapshot with null baseline forces reset.
        val initialSnap = timeline.snapshotSince(null)
        assertTrue(initialSnap.change.reset)
        assertFalse(initialSnap.change.tailOnly)
        assertTrue(initialSnap.change.prepended.isEmpty())
        assertEquals(2, initialSnap.rows.size)

        // Prepend at v2, then push 3 more tail edits so v1->v2 is evicted from bounded history (size = 3).
        timeline.apply(delta(2uL, at = 0, remove = 0, items = listOf(namedMessage("p0")), context = ctx))
        val v2 = timeline.version
        val frozenAtV2 = timeline.snapshotSince(v1)
        assertEquals(3, frozenAtV2.rows.size)
        assertEquals(mapOf("p0" to "message:p0"), frozenAtV2.change.prepended)

        timeline.apply(delta(3uL, at = 2, remove = 1, items = listOf(namedMessage("a1", text = "s1")), context = ctx))
        val v3 = timeline.version
        timeline.apply(delta(4uL, at = 2, remove = 1, items = listOf(namedMessage("a1", text = "s2")), context = ctx))
        timeline.apply(delta(5uL, at = 2, remove = 1, items = listOf(namedMessage("a1", text = "s3")), context = ctx))

        // Previously captured snapshot rows remain immutable despite later edits.
        assertEquals("a1", (frozenAtV2.rows.last() as ChatEntry.Message).message.text)
        assertEquals("s3", (timeline.rows.last() as ChatEntry.Message).message.text)

        // v1 was evicted -> version gap: reset = true, tailOnly = false, prepended cleared.
        val gapFromV1 = timeline.snapshotSince(v1)
        assertTrue(gapFromV1.change.reset)
        assertFalse(gapFromV1.change.tailOnly)
        assertTrue(gapFromV1.change.prepended.isEmpty())

        // v2 is still contiguous in history (records v2->v3, v3->v4, v4->v5) -> all tailOnly!
        val contiguousFromV2 = timeline.snapshotSince(v2)
        assertFalse(contiguousFromV2.change.reset)
        assertTrue(contiguousFromV2.change.tailOnly)
        assertEquals(3, contiguousFromV2.change.edits.size)

        // v3 is also contiguous and tailOnly.
        assertTrue(timeline.snapshotSince(v3).change.tailOnly)
    }

    // --- M1 / A-C1: Applied-state sync, coalesced A -> B -> A race, and bounded retry backoff ---

    @Test fun m1NeedsSyncComparesAppliedStateRatherThanRequestedContext() {
        val timeline = ChatTimelineState()
        timeline.prepareContext("host/A")
        assertEquals("host/A", timeline.context)
        assertEquals("", timeline.appliedContext)
        // Even at revision 0, appliedContext != desiredContext so sync is still required.
        assertTrue(timeline.needsSync("host/A", 0uL))

        timeline.apply(delta(0uL, reset = true, items = listOf(message(1)), context = "host/A"))
        assertFalse(timeline.needsSync("host/A", 0uL))
        assertTrue(timeline.needsSync("host/A", 1uL))
        assertTrue(timeline.needsSync("host/B", 0uL))

        // Clearing desired context requires reset while mirror still holds data.
        assertTrue(timeline.needsSync("", 0uL))
        timeline.prepareContext("")
        assertFalse(timeline.needsSync("", 0uL))
    }

    @Test fun m1CoalescedABAContextSwitchRequeuesAndConvergesToLatestRevision() = runBlocking {
        val timeline = ChatTimelineState()
        timeline.prepareContext("host/A")
        timeline.apply(delta(1uL, reset = true, items = listOf(message(1, text = "A-rev1")), context = "host/A"))

        // Simulate coalesced A(1) -> B(1) -> A(2): mirror is prepared for B then back to A,
        // and the first in-flight readDelta returns stale B delta while desired is already A(2).
        timeline.prepareContext("host/B")
        timeline.prepareContext("host/A")
        var reads = 0
        val backoffs = mutableListOf<Long>()
        synchronizeTimelineUntilApplied(
            timeline = timeline,
            readDesired = { "host/A" to 2uL },
            readDelta = { _, _ ->
                reads++
                if (reads == 1) {
                    // Stale delta from B rejected by delta.context != base.context -> returns false -> re-enqueues.
                    delta(1uL, reset = true, items = listOf(message(99, text = "B-stale")), context = "host/B")
                } else {
                    delta(2uL, reset = true, items = listOf(message(1, text = "A-rev1"), message(2, text = "A-rev2")), context = "host/A")
                }
            },
            waitBackoff = { ms -> backoffs.add(ms) },
            maxAttempts = 10,
        )

        assertEquals(2, reads)
        assertEquals(listOf(CONVERSATION_SYNC_MIN_BACKOFF_MS), backoffs)
        assertEquals("host/A", timeline.appliedContext)
        assertEquals(2uL, timeline.revision)
        assertEquals(listOf("A-rev1", "A-rev2"), timeline.messages.map { it.text })
        assertFalse(timeline.needsSync("host/A", 2uL))
    }

    @Test fun m1InjectedConversationSinceErrorRetriesWithBoundedBackoffAndRecovers() = runBlocking {
        val timeline = ChatTimelineState()
        val ctx = "host/retry"
        var calls = 0
        val backoffs = mutableListOf<Long>()
        val errors = mutableListOf<Int>()
        var recovered = 0

        synchronizeTimelineUntilApplied(
            timeline = timeline,
            readDesired = { ctx to 3uL },
            readDelta = { _, _ ->
                calls++
                if (calls <= 6) {
                    throw IllegalStateException("injected conversationSince failure #$calls")
                }
                delta(3uL, reset = true, items = listOf(message(1, text = "recovered")), context = ctx)
            },
            waitBackoff = { ms -> backoffs.add(ms) },
            onError = { _, count -> errors.add(count) },
            onRecovered = { recovered++ },
            maxAttempts = 12,
        )

        assertEquals(7, calls)
        assertEquals(listOf(1, 2, 3, 4, 5, 6), errors)
        assertEquals(listOf(100L, 200L, 400L, 800L, 1600L, 2000L), backoffs)
        assertEquals(1, recovered)
        assertEquals(ctx, timeline.appliedContext)
        assertEquals(3uL, timeline.revision)
        assertEquals(listOf("recovered"), timeline.messages.map { it.text })
        assertFalse(timeline.needsSync(ctx, 3uL))
    }
}
