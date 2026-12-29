package io.github.wenshiqi0.kite.ui

import org.junit.Assert.*
import org.junit.Test

/** Unit tests for docs/spec/client-interaction.md §5.7 grapheme-safe streaming reveal pacer. */
class StreamingTextRevealTest {
    private fun assertValidUtf16Boundary(text: String) {
        if (text.isEmpty()) return
        assertFalse("Visible text must never end on a dangling high surrogate", Character.isHighSurrogate(text.last()))
        assertFalse("Visible text must never start on a dangling low surrogate", Character.isLowSurrogate(text.first()))
    }

    @Test
    fun initialBindingStartsCaughtUpAndPacesOnlySubsequentAppends() {
        val existing = "已存在的流式文本内容"
        val pacer = StreamingRevealPacer(initialText = existing, streaming = true, reduceMotion = false)
        assertEquals("Binding an already-populated streaming message must not replay existing text", existing, pacer.visibleText)
        assertFalse(pacer.hasPendingReveal)

        // Subsequent appended delta glides smoothly from existing text.
        val updated = existing + "，继续追加新内容。"
        pacer.updateTarget(updated, streaming = true, flushedByUser = false, reduceMotion = false)
        assertTrue(pacer.hasPendingReveal)
        assertEquals(existing, pacer.visibleText)

        var frames = 0
        while (pacer.hasPendingReveal && frames < 20) {
            pacer.stepFrame(16.67f)
            frames++
        }
        assertEquals(updated, pacer.visibleText)
        assertTrue("Small append should pace across multiple frames (frames=$frames)", frames in 2..15)
    }

    @Test
    fun pacerAdvancesByCompleteGraphemeClustersAndHandlesSplitFlagAcrossChunks() {
        val pacer = StreamingRevealPacer(initialText = "好", streaming = true, reduceMotion = false)
        assertEquals("好", pacer.visibleText)

        // Chunk 1 ends mid-flag with a lone Regional Indicator U+1F1E8 (first half of 🇨🇳).
        val chunk1 = "好的👨‍👩‍👧‍👦👍🏽e\u0301国旗\uD83C\uDDE8"
        pacer.updateTarget(chunk1, streaming = true, flushedByUser = false, reduceMotion = false)
        val steps = mutableListOf(pacer.visibleText)
        var guard = 0
        while (pacer.hasPendingReveal && guard < 20) {
            val next = pacer.stepFrame(16.67f)
            assertValidUtf16Boundary(next)
            assertFalse("Half regional-indicator flag must be held back while streaming: '$next'", next.contains("\uD83C\uDDE8"))
            if (next.contains("\uD83D\uDC68")) {
                assertTrue("ZWJ family emoji must never be split: '$next'", next.contains("👨‍👩‍👧‍👦"))
            }
            if (next.contains("\uD83D\uDC4D")) {
                assertTrue("Skin-tone modifier emoji must never be split: '$next'", next.contains("👍🏽"))
            }
            steps.add(next)
            guard++
        }
        assertEquals("好的👨‍👩‍👧‍👦👍🏽e\u0301国旗", pacer.visibleText)
        assertFalse(pacer.hasPendingReveal)

        // Chunk 2 arrives AFTER prior catch-up completed, delivering the second half of 🇨🇳 + trailing text.
        val chunk2 = "$chunk1\uD83C\uDDF3完成"
        pacer.updateTarget(chunk2, streaming = true, flushedByUser = false, reduceMotion = false)
        assertTrue("New chunk arriving after catch-up must re-arm pending reveal", pacer.hasPendingReveal)
        guard = 0
        while (pacer.hasPendingReveal && guard < 20) {
            val next = pacer.stepFrame(16.67f)
            assertValidUtf16Boundary(next)
            if (next.contains("\uD83C\uDDE8")) {
                assertTrue("Completed regional-indicator flag must reveal atomically: '$next'", next.contains("🇨🇳"))
            }
            guard++
        }
        assertEquals(chunk2, pacer.visibleText)
        assertFalse(pacer.hasPendingReveal)

        // If a stream finalizes on a genuinely lone RI, flushing preserves 100% of authoritative text.
        val loneFlagEnd = "$chunk2\uD83C\uDDE8"
        assertEquals(loneFlagEnd, pacer.updateTarget(loneFlagEnd, streaming = false, flushedByUser = false, reduceMotion = false))
    }

    @Test
    fun linearDeadlineCatchUpConvergesWithin15FramesForLargeBursts() {
        assertEquals(2, computeStreamingRevealGraphemeStep(backlogGraphemes = 6, remainingBudgetMs = 200f, frameDeltaMs = 16.67f))
        assertEquals(1, computeStreamingRevealGraphemeStep(backlogGraphemes = 1, remainingBudgetMs = 200f, frameDeltaMs = 16.67f))

        for (repeatCount in listOf(30, 125)) {
            val pacer = StreamingRevealPacer(initialText = "Start ", streaming = true, reduceMotion = false)
            val largeBurst = "Start " + "流式输出内容测试".repeat(repeatCount) // 240 and 1000 graphemes
            pacer.updateTarget(largeBurst, streaming = true, flushedByUser = false, reduceMotion = false)
            var frames = 0
            while (pacer.hasPendingReveal && frames < 30) {
                pacer.stepFrame(16.67f)
                frames++
            }
            assertFalse("Burst ($repeatCount×8 graphemes) must finish catching up cleanly", pacer.hasPendingReveal)
            assertEquals(largeBurst, pacer.visibleText)
            assertTrue(
                "Linear catch-up must converge within <= 15 frames (<= 250ms at 60Hz), took $frames frames",
                frames in 2..15,
            )
        }
    }

    @Test
    fun finalizationUserSelectionReduceMotionAndFullTargetRewriteFlushImmediately() {
        val base = "好"
        val text = "好的，这是一段正在流式输出的长消息内容，用来测试立刻补齐逻辑。"

        // 1. Finalization (`streaming = false`) snaps immediately.
        val p1 = StreamingRevealPacer(initialText = base, streaming = true, reduceMotion = false)
        p1.updateTarget(text, streaming = true, flushedByUser = false, reduceMotion = false)
        assertTrue(p1.visibleText.length < text.length)
        assertEquals(text, p1.updateTarget(text, streaming = false, flushedByUser = false, reduceMotion = false))
        assertFalse(p1.hasPendingReveal)

        // 2. User text selection (`flushedByUser = true`) snaps immediately.
        val p2 = StreamingRevealPacer(initialText = base, streaming = true, reduceMotion = false)
        p2.updateTarget(text, streaming = true, flushedByUser = false, reduceMotion = false)
        assertEquals(text, p2.updateTarget(text, streaming = true, flushedByUser = true, reduceMotion = false))
        assertFalse(p2.hasPendingReveal)

        // 3. Reduced motion (`reduceMotion = true`) always reveals each delta immediately.
        val p3 = StreamingRevealPacer(initialText = base, streaming = true, reduceMotion = true)
        assertEquals(text, p3.updateTarget(text, streaming = true, flushedByUser = false, reduceMotion = true))
        assertFalse(p3.hasPendingReveal)

        // 4. Non-append rewrite detected against previous FULL targetText even when revealed prefix still matches!
        val p4 = StreamingRevealPacer(initialText = "Hello", streaming = true, reduceMotion = false)
        p4.updateTarget("Hello world from stream", streaming = true, flushedByUser = false, reduceMotion = false)
        assertEquals("Hello", p4.visibleText) // Revealed prefix is still "Hello"
        assertEquals(
            "Non-append rewrite differing after revealed prefix must snap immediately",
            "Hello there revised",
            p4.updateTarget("Hello there revised", streaming = true, flushedByUser = false, reduceMotion = false),
        )
        assertFalse(p4.hasPendingReveal)
    }

    @Test
    fun catchUpDeadlineIsPreservedAcrossMidBurstAppends() {
        val pacer = StreamingRevealPacer(initialText = "Start ", streaming = true, reduceMotion = false)
        var target = "Start " + "流式输出内容测试".repeat(30) // 240 graphemes
        pacer.updateTarget(target, streaming = true, flushedByUser = false, reduceMotion = false)

        var frames = 0
        while (pacer.hasPendingReveal && frames < 30) {
            pacer.stepFrame(16.67f)
            frames++
            if (frames == 3 || frames == 6 || frames == 9) {
                // Mid-burst +1 grapheme appends must NOT reset the outstanding 200ms deadline.
                target += "！"
                pacer.updateTarget(target, streaming = true, flushedByUser = false, reduceMotion = false)
            }
        }
        assertFalse("Burst with mid-catch-up appends must finish cleanly", pacer.hasPendingReveal)
        assertEquals(target, pacer.visibleText)
        assertTrue(
            "Mid-burst appends must preserve the outstanding catch-up deadline (<= 15 frames), took $frames frames",
            frames in 9..15,
        )
    }

    @Test
    fun incompleteZwjClusterIsHeldBackAtomicallyUntilCompletedOrFinalized() {
        assertEquals("A👨\\u200D must hold back entire incomplete cluster to 'A'", 1, safeStreamingRevealLimit("A👨\u200D", streaming = true))
        assertEquals("A👨‍👩\\u200D must hold back entire incomplete cluster to 'A'", 1, safeStreamingRevealLimit("A👨‍👩\u200D", streaming = true))
        assertEquals(
            "Dangling high surrogate after ZWJ must also hold back entire cluster to 'A'",
            1,
            safeStreamingRevealLimit("A👨\u200D\uD83D", streaming = true),
        )
        assertEquals("Finalization flushes 100% even if text ends with ZWJ", 4, safeStreamingRevealLimit("A👨\u200D", streaming = false))

        val pacer = StreamingRevealPacer(initialText = "A", streaming = true, reduceMotion = false)
        assertEquals("A", pacer.visibleText)

        // Chunk 1 & 2 arrive with incomplete ZWJ emoji -> never flash standalone 👨 or 👨‍👩.
        pacer.updateTarget("A👨\u200D", streaming = true, flushedByUser = false, reduceMotion = false)
        assertEquals("A", pacer.visibleText)
        assertFalse(pacer.hasPendingReveal)

        pacer.updateTarget("A👨‍👩\u200D", streaming = true, flushedByUser = false, reduceMotion = false)
        assertEquals("A", pacer.visibleText)
        assertFalse(pacer.hasPendingReveal)

        // Chunk 3 completes the family emoji -> reveals A👨‍👩‍👧‍👦 atomically.
        val completed = "A👨‍👩‍👧‍👦!"
        pacer.updateTarget(completed, streaming = true, flushedByUser = false, reduceMotion = false)
        assertTrue(pacer.hasPendingReveal)
        var guard = 0
        while (pacer.hasPendingReveal && guard < 10) {
            val visible = pacer.stepFrame(16.67f)
            assertValidUtf16Boundary(visible)
            if (visible.contains("\uD83D\uDC68")) {
                assertTrue("Completed ZWJ emoji must reveal atomically: '$visible'", visible.contains("👨‍👩‍👧‍👦"))
            }
            guard++
        }
        assertEquals(completed, pacer.visibleText)
        assertFalse(pacer.hasPendingReveal)

        // Finalizing on an incomplete trailing ZWJ still flushes 100% of authoritative text.
        val finalizedTrailingZwj = "${completed}👨\u200D"
        assertEquals(
            finalizedTrailingZwj,
            pacer.updateTarget(finalizedTrailingZwj, streaming = false, flushedByUser = false, reduceMotion = false),
        )
    }
}
