package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.QuestionReplyInfo
import io.github.wenshiqi0.kite.core.ToolInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatTurnIndexTest {

    private fun item(
        id: String,
        role: ItemRole,
        blocks: List<BlockInfo>,
        intermediate: Boolean = false,
    ) = ItemInfo(id, role, blocks, intermediate, null)

    private fun text(id: String, role: ItemRole, value: String, intermediate: Boolean = false) =
        item(id, role, listOf(BlockInfo.Text(value)), intermediate)

    private fun toolInfo(name: String = "bash", output: String = "ok") = ToolInfo(
        label = name,
        summary = "Run $name",
        name = name,
        arguments = "cmd",
        output = output,
        complete = true,
        failed = false,
        computer = false,
    )

    private fun toolItem(id: String, name: String = "bash", output: String = "ok") =
        item(id, ItemRole.TOOL, listOf(BlockInfo.Tool(toolInfo(name, output))))

    private fun version(rev: ULong, gen: Long = 1L, context: String = "host-1/session-a") =
        TimelineVersion(context = context, revision = rev, generation = gen)

    @Test
    fun emptyAndNonTurnEntriesProduceNoTurns() {
        assertEquals(emptyList<TurnStop>(), buildTurns(emptyList()))

        val globalEnvelope = "# AGENTS.md instructions\n\n<INSTRUCTIONS>\n规则\n</INSTRUCTIONS>"
        val rows = chatEntries(
            listOf(
                text("global", ItemRole.USER, globalEnvelope),
                item("skill-only", ItemRole.USER, listOf(BlockInfo.SkillContext("perf", "SKILL.md", "body"))),
                item("user-tool-only", ItemRole.USER, listOf(BlockInfo.Tool(toolInfo()))),
                text("blank-user", ItemRole.USER, "   \n\t  "),
                toolItem("t1"),
                text("orphan-assistant", ItemRole.ASSISTANT, "Hello before any turn"),
                text("err", ItemRole.ERROR, "Connection reset"),
            ),
        )
        assertEquals(emptyList<TurnStop>(), buildTurns(rows))
    }

    @Test
    fun buildsTurnsWithNoiseFilteringPreviewFallbacksAndIntermediateFallback() {
        val globalEnvelope = "# AGENTS.md instructions\n\n<INSTRUCTIONS>\n规则\n</INSTRUCTIONS>"
        val rows = chatEntries(
            listOf(
                text("global", ItemRole.USER, globalEnvelope),
                item(
                    "u1",
                    ItemRole.USER,
                    listOf(
                        BlockInfo.SkillContext("perf", "skills/perf/SKILL.md", "hidden"),
                        BlockInfo.Text("  第一轮问题：\n请排查长对话卡顿原因  "),
                    ),
                ),
                text("a1-mid", ItemRole.ASSISTANT, "正在读取日志...", intermediate = true),
                toolItem("t1"),
                toolItem("t2"),
                text("a1-early", ItemRole.ASSISTANT, "初步定位完成。"),
                text("a1-final", ItemRole.ASSISTANT, "最终结论：已修复主线程同步布局。"),
                text("a1-tail-mid", ItemRole.ASSISTANT, "收尾检查中", intermediate = true),
                text("u2", ItemRole.USER, "第二轮：如何验证？"),
                text("a2-only-mid", ItemRole.ASSISTANT, "正在执行回归测试...", intermediate = true),
                item(
                    "u3",
                    ItemRole.USER,
                    listOf(BlockInfo.QuestionReply(QuestionReplyInfo("q1", "是否保留签名？", "保留现有签名"))),
                ),
                item(
                    "a3-attach",
                    ItemRole.ASSISTANT,
                    listOf(BlockInfo.Attachment(AttachmentInfo("att-1", "report.md", "text/markdown", 120uL, false))),
                ),
                item(
                    "u4",
                    ItemRole.USER,
                    listOf(BlockInfo.Attachment(AttachmentInfo("att-2", "trace-log.txt", "text/plain", 60uL, false))),
                ),
                item(
                    "u5",
                    ItemRole.USER,
                    listOf(BlockInfo.SkillSelection(listOf("wf1-pr", "ai-review-gate"))),
                ),
            ),
        )

        val turns = buildTurns(rows)
        assertEquals(
            listOf("message:u1", "message:u2", "message:u3", "message:u4", "message:u5"),
            turns.map { it.key },
        )
        assertEquals("第一轮问题： 请排查长对话卡顿原因", turns[0].question)
        assertEquals("最终结论：已修复主线程同步布局。", turns[0].answer)

        assertEquals("第二轮：如何验证？", turns[1].question)
        assertEquals("正在执行回归测试...", turns[1].answer)

        assertEquals("保留现有签名", turns[2].question)
        assertEquals("report.md", turns[2].answer)

        assertEquals("trace-log.txt", turns[3].question)
        assertEquals("", turns[3].answer)

        assertEquals("wf1-pr, ai-review-gate", turns[4].question)
        assertEquals("", turns[4].answer)
    }

    @Test
    fun collapsesWhitespaceAndTruncatesWithoutSplittingSurrogatePairs() {
        val longQuestion = "😀".repeat(MAX_QUESTION_PREVIEW_LENGTH + 10)
        val longAnswer = "第一行\n\n\t" + "详细回复内容".repeat(30)
        val rows = chatEntries(
            listOf(
                text("u1", ItemRole.USER, longQuestion),
                text("a1", ItemRole.ASSISTANT, longAnswer),
            ),
        )
        val turns = buildTurns(rows)
        assertEquals(1, turns.size)

        val q = turns[0].question
        assertTrue(q.endsWith("…"))
        assertEquals(MAX_QUESTION_PREVIEW_LENGTH + 1, q.codePointCount(0, q.length))
        assertFalse(Character.isHighSurrogate(q[q.length - 2]))

        val a = turns[0].answer
        assertTrue(a.endsWith("…"))
        assertFalse(a.contains('\n'))
        assertFalse(a.contains('\t'))
        assertTrue(a.codePointCount(0, a.length) <= MAX_ANSWER_PREVIEW_LENGTH + 1)
    }

    @Test
    fun t2MatchesFullBuildAcrossNonTailEditsBatchResetVersionGapAndTailOnlyFastPath() {
        val u1 = text("u1", ItemRole.USER, "First question")
        val a1 = text("a1", ItemRole.ASSISTANT, "First answer")
        val u2 = text("u2", ItemRole.USER, "Second question")
        val a2 = text("a2", ItemRole.ASSISTANT, "Second answer v1")

        val v1 = version(1uL, 1L)
        val rows1 = chatEntries(listOf(u1, a1, u2, a2))
        var turns = buildTurns(rows1)
        var indexed = v1

        // 1. Edit a1 in-place (same ID, non-tail) -> must full rebuild and match buildTurns.
        val v2 = version(2uL, 1L)
        val rows2 = chatEntries(listOf(u1, a1.copy(blocks = listOf(BlockInfo.Text("First answer edited"))), u2, a2))
        val snap2 = TimelineSnapshot(
            rows = rows2,
            change = TimelineChange(
                from = v1,
                to = v2,
                reset = false,
                edits = listOf(RowEdit(1 until 2, 1 until 2)),
                tailOnly = false,
                prepended = emptyMap(),
            ),
        )
        val out2 = updateTurnsDetailed(turns, indexed, snap2)
        assertFalse(out2.incremental)
        assertEquals(buildTurns(rows2), out2.turns)
        assertEquals("First answer edited", out2.turns[0].answer)
        turns = out2.turns
        indexed = v2

        // 2. Edit u2 in-place (same ID, non-tail) -> must full rebuild and match buildTurns.
        val v3 = version(3uL, 1L)
        val rows3 = chatEntries(
            listOf(
                u1,
                a1.copy(blocks = listOf(BlockInfo.Text("First answer edited"))),
                u2.copy(blocks = listOf(BlockInfo.Text("Second question edited"))),
                a2,
            ),
        )
        val snap3 = TimelineSnapshot(
            rows = rows3,
            change = TimelineChange(
                from = v2,
                to = v3,
                reset = false,
                edits = listOf(RowEdit(2 until 3, 2 until 3)),
                tailOnly = false,
                prepended = emptyMap(),
            ),
        )
        val out3 = updateTurnsDetailed(turns, indexed, snap3)
        assertFalse(out3.incremental)
        assertEquals(buildTurns(rows3), out3.turns)
        assertEquals("Second question edited", out3.turns[1].question)
        turns = out3.turns
        indexed = v3

        // 3. Edit a1 + a2 in the same batch -> tailOnly = false -> full rebuild.
        val v4 = version(4uL, 1L)
        val rows4 = chatEntries(
            listOf(
                u1,
                a1.copy(blocks = listOf(BlockInfo.Text("First answer batch"))),
                u2.copy(blocks = listOf(BlockInfo.Text("Second question edited"))),
                a2.copy(blocks = listOf(BlockInfo.Text("Second answer batch"))),
            ),
        )
        val snap4 = TimelineSnapshot(
            rows = rows4,
            change = TimelineChange(
                from = v3,
                to = v4,
                reset = false,
                edits = listOf(RowEdit(1 until 2, 1 until 2), RowEdit(3 until 4, 3 until 4)),
                tailOnly = false,
                prepended = emptyMap(),
            ),
        )
        val out4 = updateTurnsDetailed(turns, indexed, snap4)
        assertFalse(out4.incremental)
        assertEquals(buildTurns(rows4), out4.turns)
        turns = out4.turns
        indexed = v4

        // 4. Same-length reset -> must full rebuild even if row count and IDs match.
        val v5 = version(5uL, 2L)
        val rows5 = chatEntries(
            listOf(
                u1,
                a1.copy(blocks = listOf(BlockInfo.Text("Reset answer 1"))),
                u2.copy(blocks = listOf(BlockInfo.Text("Reset question 2"))),
                a2.copy(blocks = listOf(BlockInfo.Text("Reset answer 2"))),
            ),
        )
        val snap5 = TimelineSnapshot(
            rows = rows5,
            change = TimelineChange(
                from = v4,
                to = v5,
                reset = true,
                edits = listOf(RowEdit(0 until 4, 0 until 4)),
                tailOnly = false,
                prepended = emptyMap(),
            ),
        )
        val out5 = updateTurnsDetailed(turns, indexed, snap5)
        assertFalse(out5.incremental)
        assertEquals(buildTurns(rows5), out5.turns)
        turns = out5.turns
        indexed = v5

        // 5. Simulate UI skipping an intermediate version (version gap: from = null).
        val v7 = version(7uL, 2L)
        val rows7 = chatEntries(
            listOf(
                u1,
                a1.copy(blocks = listOf(BlockInfo.Text("After gap answer 1"))),
                u2.copy(blocks = listOf(BlockInfo.Text("Reset question 2"))),
                a2.copy(blocks = listOf(BlockInfo.Text("After gap answer 2"))),
            ),
        )
        val snapGap = TimelineSnapshot(
            rows = rows7,
            change = TimelineChange(
                from = null,
                to = v7,
                reset = false,
                edits = emptyList(),
                tailOnly = true, // Even if a caller mis-sets tailOnly, from == null forces full rebuild.
                prepended = emptyMap(),
            ),
        )
        val outGap = updateTurnsDetailed(turns, indexed, snapGap)
        assertFalse(outGap.incremental)
        assertEquals(buildTurns(rows7), outGap.turns)
        assertEquals(buildTurns(rows7), updateTurns(turns, snapGap))
        turns = outGap.turns
        indexed = v7

        // 5b. Version mismatch (indexed != snapshot.change.from) also forces full rebuild.
        val v8 = version(8uL, 2L)
        val rows8 = chatEntries(
            listOf(
                u1,
                a1.copy(blocks = listOf(BlockInfo.Text("After gap answer 1"))),
                u2.copy(blocks = listOf(BlockInfo.Text("Reset question 2"))),
                a2.copy(blocks = listOf(BlockInfo.Text("Streaming v8"))),
            ),
        )
        val snapMismatch = TimelineSnapshot(
            rows = rows8,
            change = TimelineChange(
                from = version(6uL, 2L),
                to = v8,
                reset = false,
                edits = listOf(RowEdit(3 until 4, 3 until 4)),
                tailOnly = true,
                prepended = emptyMap(),
            ),
        )
        val outMismatch = updateTurnsDetailed(turns, indexed, snapMismatch)
        assertFalse(outMismatch.incremental)
        assertEquals(buildTurns(rows8), outMismatch.turns)
        turns = outMismatch.turns
        indexed = v8

        // 6. Only edit a2 with continuous base version and tailOnly = true -> incremental trailing update!
        val v9 = version(9uL, 2L)
        val rows9 = chatEntries(
            listOf(
                u1,
                a1.copy(blocks = listOf(BlockInfo.Text("After gap answer 1"))),
                u2.copy(blocks = listOf(BlockInfo.Text("Reset question 2"))),
                a2.copy(blocks = listOf(BlockInfo.Text("Streaming final v9"))),
            ),
        )
        val snapTail = TimelineSnapshot(
            rows = rows9,
            change = TimelineChange(
                from = v8,
                to = v9,
                reset = false,
                edits = listOf(RowEdit(3 until 4, 3 until 4)),
                tailOnly = true,
                prepended = emptyMap(),
            ),
        )
        val outTail = updateTurnsDetailed(turns, indexed, snapTail)
        assertTrue(outTail.incremental)
        assertEquals(buildTurns(rows9), outTail.turns)
        assertSame(turns[0], outTail.turns[0])
        assertEquals("Streaming final v9", outTail.turns[1].answer)
        assertEquals(outTail.turns, updateTurns(turns, snapTail))

        // 6b. No-op tail preview edit reuses the exact list instance.
        val v10 = version(10uL, 2L)
        val snapNoChange = TimelineSnapshot(
            rows = rows9,
            change = TimelineChange(
                from = v9,
                to = v10,
                reset = false,
                edits = listOf(RowEdit(3 until 4, 3 until 4)),
                tailOnly = true,
                prepended = emptyMap(),
            ),
        )
        val outNoChange = updateTurnsDetailed(outTail.turns, v9, snapNoChange)
        assertTrue(outNoChange.incremental)
        assertSame(outTail.turns, outNoChange.turns)
    }

    @Test
    fun tailOnlyFallbackToIntermediateAndRoleChangeSafety() {
        val u1 = text("u1", ItemRole.USER, "Question")
        val aMid = text("a1-mid", ItemRole.ASSISTANT, "Working on logs...", intermediate = true)
        val aFinal = text("a1-final", ItemRole.ASSISTANT, "Done")
        val v1 = version(1uL)
        val initial = buildTurns(chatEntries(listOf(u1, aMid, aFinal)))
        assertEquals("Done", initial.single().answer)

        // Clearing the final reply falls back to the intermediate reply on the incremental path.
        val v2 = version(2uL)
        val clearedRows = chatEntries(listOf(u1, aMid, aFinal.copy(blocks = listOf(BlockInfo.Text("   ")))))
        val snapCleared = TimelineSnapshot(
            rows = clearedRows,
            change = TimelineChange(
                from = v1,
                to = v2,
                reset = false,
                edits = listOf(RowEdit(2 until 3, 2 until 3)),
                tailOnly = true,
                prepended = emptyMap(),
            ),
        )
        val outCleared = updateTurnsDetailed(initial, v1, snapCleared)
        assertTrue(outCleared.incremental)
        assertEquals(buildTurns(clearedRows), outCleared.turns)
        assertEquals("Working on logs...", outCleared.turns.single().answer)

        // Role change on the last stop itself (USER -> ASSISTANT with same ID) must never take fast path.
        val rowsWithUserTail = chatEntries(listOf(u1))
        val userTailTurns = buildTurns(rowsWithUserTail)
        val roleFlippedRows = chatEntries(listOf(text("u1", ItemRole.ASSISTANT, "Now assistant")))
        val snapFlipped = TimelineSnapshot(
            rows = roleFlippedRows,
            change = TimelineChange(
                from = v1,
                to = v2,
                reset = false,
                edits = listOf(RowEdit(0 until 1, 0 until 1)),
                tailOnly = true,
                prepended = emptyMap(),
            ),
        )
        val outFlipped = updateTurnsDetailed(userTailTurns, v1, snapFlipped)
        assertFalse(outFlipped.incremental)
        assertEquals(emptyList<TurnStop>(), outFlipped.turns)
    }
}
