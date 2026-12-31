package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.ActivityKind
import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemOriginInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.QuestionReplyInfo
import io.github.wenshiqi0.kite.core.ReferenceInfo
import io.github.wenshiqi0.kite.core.ToolDetailInfo
import io.github.wenshiqi0.kite.core.ToolInfo
import io.github.wenshiqi0.kite.core.ToolPhase
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatTranscriptSearchTest {

    private fun item(id: String, role: ItemRole, blocks: List<BlockInfo>) =
        ItemInfo(id, role, blocks, false, null)

    private fun tool(
        kind: ActivityKind = ActivityKind.RUN,
        intent: String? = "Inspect fixtures",
        target: String? = null,
        detail: ToolDetailInfo? = null,
        name: String = "command",
        arguments: String = "",
        output: String = "",
        argumentsFileId: String? = null,
        outputFileId: String? = null,
    ) = ToolInfo(
        kind = kind,
        intent = intent,
        target = target,
        detail = detail,
        phase = ToolPhase.COMPLETED,
        waitsFor = null,
        hidden = false,
        name = name,
        arguments = arguments,
        output = output,
        complete = true,
        failed = false,
        computer = false,
        argumentsFileId = argumentsFileId,
        outputFileId = outputFileId,
    )

    @Test
    fun blankQueryLiteralCaseInsensitiveChineseAndGlobalInstructionExclusion() = runBlocking {
        val globalEnvelope = "# AGENTS.md instructions\n\n<INSTRUCTIONS>\nNeedle 关键字不应命中\n</INSTRUCTIONS>"
        val rows = chatEntries(
            listOf(
                item("global", ItemRole.USER, listOf(BlockInfo.Text(globalEnvelope))),
                item("u1", ItemRole.USER, listOf(BlockInfo.Text("First NEEDLE and needle with regex [a-z]+"))),
                item("a1", ItemRole.ASSISTANT, listOf(BlockInfo.Text("这里包含性能优化的关键字测试"))),
                item(
                    "u2",
                    ItemRole.USER,
                    listOf(
                        BlockInfo.QuestionReply(QuestionReplyInfo("q1", "启用 Needle？", "启用性能优化索引")),
                        BlockInfo.Attachment(AttachmentInfo("f1", "needle-trace.log", "text/plain", 10uL, false)),
                        BlockInfo.SkillSelection(listOf("needle-skill")),
                    ),
                ),
                item(
                    "a2",
                    ItemRole.ASSISTANT,
                    listOf(
                        BlockInfo.Embed(
                            ReferenceInfo.Snapshot(
                                origin = ItemOriginInfo("c", "i"),
                                capturedMs = 1L,
                                blocks = listOf(BlockInfo.Text("Embedded NEEDLE snapshot")),
                            ),
                        ),
                    ),
                ),
            ),
        )

        assertEquals(emptyList<FindHit>(), search(rows, "", includeTools = false))
        assertEquals(emptyList<FindHit>(), search(rows, "  \n\t ", includeTools = true))

        val needleHits = search(rows, "needle", includeTools = false)
        assertEquals(
            listOf(
                FindHit("message:a2", 1, setOf("a2")),
                FindHit("message:u2", 3, setOf("u2")),
                FindHit("message:u1", 2, setOf("u1")),
            ),
            needleHits,
        )

        // Literal matching must not treat regex syntax specially.
        val literalRegexHits = search(rows, "[a-z]+", includeTools = false)
        assertEquals(listOf(FindHit("message:u1", 1, setOf("u1"))), literalRegexHits)

        val chineseHits = search(rows, "性能优化", includeTools = false)
        assertEquals(listOf("message:u2", "message:a1"), chineseHits.map { it.rowKey })

        // Global instructions stay excluded even when includeTools = true.
        assertEquals(emptyList<FindHit>(), search(rows, "关键字不应命中", includeTools = true))
    }

    @Test
    fun includeToolsScansToolsAndSkillContextAndRecordsOnlyMatchedItemIds() = runBlocking {
        val callA = item("a", ItemRole.TOOL, listOf(BlockInfo.Tool(tool(name = "ls", output = "clean"))))
        val callB = item(
            "b",
            ItemRole.TOOL,
            listOf(
                BlockInfo.Tool(
                    tool(
                        name = "bash",
                        intent = "Run needle check",
                        target = "bash", // same as name ignoring case -> deduped
                        arguments = "echo NEEDLE",
                        output = "needle ok",
                        argumentsFileId = "remote-arg-file",
                        outputFileId = "remote-out-file",
                    ),
                ),
            ),
        )
        val callC = item("c", ItemRole.TOOL, listOf(BlockInfo.Tool(tool(name = "grep", output = "other"))))
        val callD = item("d", ItemRole.TOOL, listOf(BlockInfo.Tool(tool(name = "cat", output = "needle tail"))))
        val mergedGroup = ChatEntry.Work(messages = listOf(callA, callB, callC, callD), stableKey = "work:c")
        val skillContextRow = ChatEntry.Message(
            item("sc", ItemRole.USER, listOf(BlockInfo.SkillContext("needle-ctx", "/skills/needle", "body"))),
        )
        val inlineToolRow = ChatEntry.Message(
            item(
                "mixed",
                ItemRole.ASSISTANT,
                listOf(
                    BlockInfo.Text("Checked"),
                    BlockInfo.Tool(tool(name = "desktop_click", output = "clicked needle")),
                ),
            ),
        )
        val rows = listOf(mergedGroup, skillContextRow, inlineToolRow)

        assertEquals(emptyList<FindHit>(), search(rows, "needle", includeTools = false))

        val withTools = search(rows, "needle", includeTools = true)
        assertEquals(
            listOf(
                FindHit("message:mixed", 1, setOf("mixed")),
                FindHit("message:sc", 2, setOf("sc")),
                // Only `b` (3 hits: summary + args + output) and `d` (1 hit: output) matched; `a` & `c` excluded!
                FindHit("work:c", 4, setOf("b", "d")),
            ),
            withTools,
        )

        // Metadata deduplication: label "Bash" == name "bash" counts once, not twice.
        val bashHits = search(rows, "bash", includeTools = true)
        assertEquals(listOf(FindHit("work:c", 1, setOf("b"))), bashHits)

        // Deferred file IDs are never scanned or fetched.
        assertEquals(emptyList<FindHit>(), search(rows, "remote-arg-file", includeTools = true))
        assertEquals(emptyList<FindHit>(), search(rows, "remote-out-file", includeTools = true))
    }

    @Test
    fun searchHonorsCoroutineCancellation() = runBlocking {
        val hugeWork = ChatEntry.Work(
            messages = (1..2000).map { i ->
                item("t$i", ItemRole.TOOL, listOf(BlockInfo.Tool(tool(output = "line $i needle"))))
            },
        )
        val rows = listOf(hugeWork)
        var cancelled = false
        val job = launch {
            cancel()
            try {
                search(rows, "needle", includeTools = true)
            } catch (_: CancellationException) {
                cancelled = true
            }
        }
        job.join()
        assertTrue(cancelled)
    }

    @Test
    fun cyclicSteppingWrapsInBothDirections() {
        assertNull(steppedHitIndex(null, 0, forward = true))
        assertNull(steppedHitIndex(0, 0, forward = false))

        assertEquals(0, steppedHitIndex(null, 3, forward = true))
        assertEquals(2, steppedHitIndex(null, 3, forward = false))

        assertEquals(1, steppedHitIndex(0, 3, forward = true))
        assertEquals(2, steppedHitIndex(1, 3, forward = true))
        assertEquals(0, steppedHitIndex(2, 3, forward = true))

        assertEquals(2, steppedHitIndex(0, 3, forward = false))
        assertEquals(1, steppedHitIndex(2, 3, forward = false))
        assertEquals(0, steppedHitIndex(1, 3, forward = false))
    }
}
