package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.*
import org.junit.Assert.*
import org.junit.Test

class ChatTimelineTest {
    private fun text(id: String, user: Boolean = false, intermediate: Boolean = false) = ItemInfo(id = id, role = if (user) ItemRole.USER else ItemRole.ASSISTANT, blocks = listOf(BlockInfo.Text(id)), intermediate = intermediate, origin = null)
    private fun tool(id: String, complete: Boolean = true, hidden: Boolean = false) = ItemInfo(
        id = id,
        role = ItemRole.TOOL,
        blocks = listOf(
            BlockInfo.Tool(
                ToolInfo(
                    kind = ActivityKind.RUN,
                    intent = id,
                    target = null,
                    detail = null,
                    phase = if (complete) ToolPhase.COMPLETED else ToolPhase.RUNNING,
                    waitsFor = null,
                    hidden = hidden,
                    name = "exec_command",
                    arguments = id,
                    output = if (complete) "ok" else "",
                    complete = complete,
                    failed = false,
                    computer = false,
                ),
            ),
        ),
        intermediate = false,
        origin = null,
    )

    @Test fun terminalFailureRemainsVisibleBetweenToolWorkAndTheNextUserTurn() {
        val failure = text("turn-error-owned").copy(role = ItemRole.ERROR, blocks = listOf(BlockInfo.Text("server_overloaded: model unavailable")))
        val entries = chatEntries(listOf(tool("before"), failure, tool("finished-after-error"), text("continue", user = true)))
        assertEquals(listOf("work:before", "message:turn-error-owned", "work:finished-after-error", "message:continue"), entries.map { it.key })
        assertEquals(failure, (entries[1] as ChatEntry.Message).message)
    }

    @Test fun progressTextRemainsVisibleBetweenCollapsedToolGroups() {
        val calls = (1..80).flatMap { listOf(text("progress-$it", intermediate = true), tool("tool-$it")) }
        val entries = chatEntries(listOf(text("user", user = true)) + calls + text("answer"))
        assertEquals(162, entries.size)
        assertEquals(80, entries.filterIsInstance<ChatEntry.Work>().size)
        assertEquals(82, entries.filterIsInstance<ChatEntry.Message>().size)
        assertEquals(calls.filter { it.tool == null }.map { it.id }, entries.filterIsInstance<ChatEntry.Message>().map { it.message.id }.filter { it.startsWith("progress-") })
        assertTrue(entries.filterIsInstance<ChatEntry.Work>().all { group -> group.messages.all { it.tool != null } })
        assertEquals("answer", (entries.last() as ChatEntry.Message).message.id)
    }

    @Test fun userMessagesAndActualRepliesKeepSeparateWorkGroups() {
        val entries = chatEntries(listOf(text("u1", user = true), tool("a"), text("answer1"), text("u2", user = true), tool("b"), tool("c"), text("answer2")))
        assertEquals(listOf("message:u1", "work:a", "message:answer1", "message:u2", "work:b", "message:answer2"), entries.map { it.key })
    }

    @Test fun appendingAndCompletingCallsRetainsTheGroupIdentity() {
        val initial = chatEntries(listOf(tool("a", complete = false))).single()
        val updated = chatEntries(listOf(tool("a"), tool("b", complete = false))).single()
        assertEquals(initial.key, updated.key)
        assertEquals(2, (updated as ChatEntry.Work).calls.size)
        assertEquals("b", updated.calls.last().id)
    }

    @Test fun progressWithoutToolsStaysReadable() {
        val messages = listOf(text("progress", intermediate = true), text("reply"))
        assertEquals(messages, chatEntries(messages).map { (it as ChatEntry.Message).message })
        assertTrue(chatEntries(emptyList()).isEmpty())
    }

    @Test fun anAttachmentOrReplyItemReadsItsOwnBlocksAndStaysOutsideWorkGroups() {
        val file = AttachmentInfo(id = "f", name = "notes.txt", mime = "text/plain", size = 5uL, generatedImage = false)
        val reply = QuestionReplyInfo(id = "q", question = "Which?", answer = "This")
        val sent = ItemInfo(id = "sent", role = ItemRole.USER, blocks = listOf(BlockInfo.Text("Read"), BlockInfo.Attachment(file)), intermediate = false, origin = null)
        val answered = ItemInfo(id = "answered", role = ItemRole.USER, blocks = listOf(BlockInfo.QuestionReply(reply)), intermediate = false, origin = null)
        assertEquals("Read", sent.text)
        assertEquals(listOf(file), sent.attachments)
        assertEquals(listOf(reply), answered.questionReplies)
        assertEquals("", answered.text)
        assertEquals(listOf("message:sent", "work:a", "message:answered"), chatEntries(listOf(sent, tool("a"), answered)).map { it.key })
    }

    @Test fun mixedAndMultipleToolBlocksKeepTheirSurroundingContentVisible() {
        val first = tool("first")
        val second = tool("second")
        val mixed = text("mixed").copy(blocks = listOf(
            BlockInfo.Text("before"), first.blocks.single(),
            BlockInfo.QuestionReply(QuestionReplyInfo("q", "Question", "Answer")),
            BlockInfo.Text("between"), second.blocks.single(), BlockInfo.Text("after"),
        ))
        val multiple = mixed.copy(id = "multiple", blocks = first.blocks + second.blocks)
        assertNull(mixed.tool)
        assertNull(multiple.tool)
        val timeline = ChatTimelineState()
        timeline.prepareContext("host/mixed")
        timeline.apply(ConversationDeltaInfo("host/mixed", 1uL, true, listOf(ConversationEditInfo(0uL, 0uL, listOf(first, mixed, multiple, second)))))
        assertEquals(listOf("work:first", "message:mixed", "message:multiple", "work:second"), timeline.rows.map { it.key })
        assertEquals(mixed.blocks, (timeline.rows[1] as ChatEntry.Message).message.blocks)
        assertEquals(0, timeline.rowIndexOf("work:first"))
        assertEquals(3, timeline.rowIndexOf("work:second"))
        // An existing pure-tool row must leave the collapsed group when it gains text.
        timeline.apply(ConversationDeltaInfo("host/mixed", 2uL, false, listOf(ConversationEditInfo(0uL, 1uL, listOf(mixed.copy(id = "first"))))))
        assertTrue(timeline.rows.first() is ChatEntry.Message)
        assertNull(timeline.rowIndexOf("work:first"))
        assertEquals(0, timeline.rowIndexOf("message:first"))
        assertEquals(3, timeline.rowIndexOf("work:second"))
    }

    @Test fun prependedToolMergingWithOldHeadPreservesOrderAndStableKeyWhenMixedItemFollows() {
        val timeline = ChatTimelineState()
        timeline.prepareContext("host/seam-order")
        val oldTool = tool("old-t")
        val progress = text("commentary", intermediate = true)
        timeline.apply(ConversationDeltaInfo("host/seam-order", 1uL, true, listOf(ConversationEditInfo(0uL, 0uL, listOf(oldTool, progress)))))
        val preservedProgress = timeline.rows[1]

        val prepended = listOf(text("u0", user = true), tool("new-t1"), tool("new-t2"))
        timeline.apply(ConversationDeltaInfo("host/seam-order", 2uL, false, listOf(ConversationEditInfo(0uL, 0uL, prepended))))

        assertEquals(listOf("message:u0", "work:old-t", "message:commentary"), timeline.rows.map { it.key })
        assertEquals(listOf("new-t1", "new-t2", "old-t"), (timeline.rows[1] as ChatEntry.Work).calls.map { it.id })
        assertSame(preservedProgress, timeline.rows[2])
        assertEquals(0, timeline.rowIndexOf("message:u0"))
        assertEquals(1, timeline.rowIndexOf("work:old-t"))
        assertEquals(2, timeline.rowIndexOf("message:commentary"))
    }

    @Test fun collidingItemIdsReceiveDisambiguatedKeysAndKeepBothRowsVisible() {
        val dup1 = text("dup-id").copy(blocks = listOf(BlockInfo.Text("first copy")))
        val dup2 = text("dup-id").copy(blocks = listOf(BlockInfo.Text("second copy")))
        val dup3 = text("dup-id").copy(blocks = listOf(BlockInfo.Text("third copy")))
        val entries = chatEntries(listOf(dup1, dup2, dup3))
        assertEquals(3, entries.size)
        assertEquals(listOf("message:dup-id", "message:dup-id#2", "message:dup-id#3"), entries.map { it.key })
        assertEquals(3, entries.map { it.key }.toSet().size)
        assertEquals(
            listOf("first copy", "second copy", "third copy"),
            entries.map { (it as ChatEntry.Message).message.text },
        )

        val timeline = ChatTimelineState()
        timeline.prepareContext("host/dup")
        timeline.apply(
            ConversationDeltaInfo(
                context = "host/dup",
                revision = 1uL,
                reset = true,
                edits = listOf(ConversationEditInfo(0uL, 0uL, listOf(dup1, dup2, tool("t-dup"), text("mid"), tool("t-dup")))),
            ),
        )
        assertEquals(5, timeline.rows.size)
        assertEquals(5, timeline.rows.map { it.key }.toSet().size)
        assertEquals("message:dup-id", timeline.rows[0].key)
        assertEquals("message:dup-id#2", timeline.rows[1].key)
        assertEquals("work:t-dup", timeline.rows[2].key)
        assertEquals("message:mid", timeline.rows[3].key)
        assertEquals("work:t-dup#2", timeline.rows[4].key)
        timeline.rows.forEachIndexed { idx, row ->
            assertEquals(idx, timeline.rowIndexOf(row.key))
        }
    }

    @Test fun hiddenMetadataToolGroupsAreOmittedAndInteriorGapRowIndexMapsAccurately() {
        val hiddenOnly = tool("title-call", hidden = true)
        val visibleItems = listOf(text("u1", user = true), hiddenOnly, text("a1"), tool("t1"), tool("t2"), text("a2"))
        val entries = chatEntries(visibleItems)
        assertEquals(listOf("message:u1", "message:a1", "work:t1", "message:a2"), entries.map { it.key })
        assertEquals(0, interiorGapRowIndex(visibleItems, entries, 0))
        assertEquals(1, interiorGapRowIndex(visibleItems, entries, 2))
        assertEquals(2, interiorGapRowIndex(visibleItems, entries, 3))
        assertEquals(2, interiorGapRowIndex(visibleItems, entries, 4))
        assertEquals(3, interiorGapRowIndex(visibleItems, entries, 5))
        assertEquals(4, interiorGapRowIndex(visibleItems, entries, 6))
    }
}
