package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.ResponsePhase
import org.junit.Assert.*
import org.junit.Test

/**
 * Unit tests for docs/spec/client-interaction.md §5.7 (S1–S4, S6):
 * strict single-grapheme streaming reveal, adaptive 24 ms..P tempo curve,
 * dropped-frame resilience, Unicode grapheme safety, lifecycle flushes,
 * shared per-message frame gate, and 6k-char incremental Markdown caching.
 */
class StreamingTextRevealTest {
    private fun assertValidUtf16Boundary(text: String) {
        if (text.isEmpty()) return
        assertFalse("Visible text must never end on a dangling high surrogate", Character.isHighSurrogate(text.last()))
        assertFalse("Visible text must never start on a dangling low surrogate", Character.isLowSurrogate(text.first()))
    }

    @Test
    fun s1_strictSingleGraphemeInvariantAcross60_90_120HzAndLargeBursts() {
        // Verify exact §5.7 tempo curve T(B, P) across 60 / 90 / 120 Hz.
        val p60 = 1000.0 / 60.0
        val p90 = 1000.0 / 90.0
        val p120 = 1000.0 / 120.0
        assertEquals(24.0, computeStreamingRevealIntervalMs(0, p60), 1e-6)
        assertEquals(24.0, computeStreamingRevealIntervalMs(8, p60), 1e-6)
        assertEquals(24.0, computeStreamingRevealIntervalMs(8, p120), 1e-6)
        // Midpoint B=36 -> u=0.5, w=0.5 -> T = (24 + P) / 2
        assertEquals((24.0 + p60) / 2.0, computeStreamingRevealIntervalMs(36, p60), 1e-6)
        assertEquals((24.0 + p90) / 2.0, computeStreamingRevealIntervalMs(36, p90), 1e-6)
        assertEquals((24.0 + p120) / 2.0, computeStreamingRevealIntervalMs(36, p120), 1e-6)
        // Saturated backlog B >= 64 -> T = P
        assertEquals(p60, computeStreamingRevealIntervalMs(64, p60), 1e-6)
        assertEquals(p90, computeStreamingRevealIntervalMs(64, p90), 1e-6)
        assertEquals(p120, computeStreamingRevealIntervalMs(1000, p120), 1e-6)

        // Simulate 240 / 500 / 1,000 grapheme bursts across 60 / 90 / 120 Hz.
        for (periodMs in listOf(p60, p90, p120)) {
            for (burstSize in listOf(240, 500, 1000)) {
                val pacer = StreamingRevealPacer(
                    initialText = "",
                    streaming = true,
                    reduceMotion = false,
                    startFromZero = true,
                )
                // Use CJK + unambiguous non-extensible LF terminator so every grapheme reveals while streaming.
                val burst = "测".repeat(burstSize) + "\n"
                pacer.updateTarget(burst, streaming = true, flushedByUser = false, reduceMotion = false)

                var prevGraphemes = countGraphemesBetween(pacer.visibleText, 0)
                var frames = 0
                val maxFrames = burstSize * 3 + 50
                while (pacer.hasPendingReveal && frames < maxFrames) {
                    val stepped = pacer.stepFrame(elapsedMs = periodMs, framePeriodMs = periodMs)
                    val nowGraphemes = countGraphemesBetween(pacer.visibleText, 0)
                    val delta = nowGraphemes - prevGraphemes
                    assertTrue(
                        "S1 violation at period=${"%.2f".format(periodMs)} burst=$burstSize frame=$frames: delta=$delta must be in {0, 1}",
                        delta == 0 || delta == 1,
                    )
                    assertEquals(stepped, delta == 1)
                    assertValidUtf16Boundary(pacer.visibleText)
                    prevGraphemes = nowGraphemes
                    frames++
                }
                assertFalse("Burst=$burstSize at period=$periodMs must converge cleanly", pacer.hasPendingReveal)
                assertEquals(burst, pacer.visibleText)
                assertTrue("Strict 1-grapheme pacing must take >= burstSize frames (took $frames)", frames >= burstSize)
            }
        }
    }

    @Test
    fun s2_sustained150GraphemesPerSecAndDroppedFramesNeverCauseMultiGraphemeJump() {
        val p60 = 1000.0 / 60.0
        val pacer = StreamingRevealPacer(initialText = "", streaming = true, reduceMotion = false, startFromZero = true)
        var target = ""
        var prevGraphemes = 0
        var totalRevealed = 0
        var simulatedTimeMs = 0.0

        // Feed 150 graphemes/sec (~2.5 graphemes per 16.67ms frame) with severe periodic frame drops (80ms, 180ms, 320ms).
        for (frame in 1..120) {
            val dtMs = when {
                frame % 25 == 0 -> 320.0
                frame % 13 == 0 -> 180.0
                frame % 7 == 0 -> 80.0
                else -> p60
            }
            simulatedTimeMs += dtMs
            val desiredArrived = (simulatedTimeMs * 0.15).toInt()
            if (desiredArrived > target.length) {
                target += "流".repeat(desiredArrived - target.length)
                pacer.updateTarget(target, streaming = true, flushedByUser = false, reduceMotion = false)
            }
            pacer.stepFrame(elapsedMs = dtMs, framePeriodMs = p60)
            val nowGraphemes = countGraphemesBetween(pacer.visibleText, 0)
            val delta = nowGraphemes - prevGraphemes
            assertTrue(
                "S2 dropped-frame violation at frame=$frame dt=$dtMs: delta=$delta must never exceed 1",
                delta == 0 || delta == 1,
            )
            totalRevealed += delta
            prevGraphemes = nowGraphemes
        }
        assertTrue("Expected steady single-grapheme progress across 120 frames (revealed=$totalRevealed)", totalRevealed in 80..120)

        // Verify credit resets when B == 0 and idle restart initializes with 1 display period P (not stale elapsed gap).
        val small = StreamingRevealPacer(initialText = "好", streaming = true, reduceMotion = false, startFromZero = false)
        small.updateTarget("好的。", streaming = true, flushedByUser = false, reduceMotion = false)
        // First tick after idle uses 1 display period P=16.67ms < 24ms -> credit ~0.694 < 1.0 -> 0 graphemes on tick 1.
        assertFalse("Idle restart with 1 period P (16.67ms < 24ms) must not jump immediately", small.stepFrame(elapsedMs = 500.0, framePeriodMs = p60))
        assertEquals("好", small.visibleText)
        assertTrue("Second frame reaches credit >= 1 and reveals strictly 1 grapheme ('的')", small.stepFrame(elapsedMs = p60, framePeriodMs = p60))
        assertEquals("好的", small.visibleText)
        // Under A-C4, ordinary trailing punctuation '。' is NOT unconditionally held back, so 1 grapheme remains!
        assertTrue("Trailing '。' must remain revealable while streaming (A-C4)", small.hasPendingReveal)
        var revealedTail = false
        repeat(3) {
            if (small.stepFrame(elapsedMs = p60, framePeriodMs = p60)) revealedTail = true
        }
        assertTrue(revealedTail)
        assertEquals("好的。", small.visibleText)
        assertFalse(small.hasPendingReveal)
    }

    @Test
    fun s3_unicodeHoldbackProtectsOnlyTrulyIncompleteClustersAndSupportsIdleRelease() {
        val p60 = 1000.0 / 60.0

        // A-C4: Ordinary complete trailing clusters are NEVER unconditionally held back.
        for (complete in listOf("好", "✅", "1", "\nHello", "  Ok", "cafe", "cafe\u0301!", "OK👍", "OK👍🏽", "国旗🇨🇳", "。")) {
            assertEquals(
                "Ordinary complete text '$complete' must not be held back (A-C4)",
                complete.length,
                safeStreamingRevealLimit(complete, streaming = true),
            )
        }

        // Truly incomplete UTF-16/Unicode clusters ARE held back during active streaming:
        assertEquals("Lone high surrogate stripped", 1, safeImmediateSnapshotLimit("A\uD83D"))
        assertEquals("Lone high surrogate stripped in streaming", 1, safeStreamingRevealLimit("A\uD83D", streaming = true))
        assertEquals("Lone high surrogate after emoji keeps complete emoji", 4, safeStreamingRevealLimit("OK👍\uD83C", streaming = true))
        assertEquals("Lone trailing CR held back", 1, safeImmediateSnapshotLimit("A\r"))
        assertEquals("Incomplete ZWJ 'A👨\\u200D' holds back whole cluster to 'A'", 1, safeStreamingRevealLimit("A👨\u200D", streaming = true))
        assertEquals("Incomplete ZWJ 'A👨‍👩\\u200D' holds back whole cluster to 'A'", 1, safeStreamingRevealLimit("A👨‍👩\u200D", streaming = true))
        assertEquals("Dangling high surrogate after ZWJ holds back whole cluster to 'A'", 1, safeStreamingRevealLimit("A👨\u200D\uD83D", streaming = true))
        assertEquals("Trailing ZWNJ holds back cluster", 1, safeStreamingRevealLimit("A👨\u200C", streaming = true))
        assertEquals("Odd Regional Indicator (half flag) held back", 2, safeStreamingRevealLimit("国旗\uD83C\uDDE8", streaming = true))
        assertEquals("Complete Regional Indicator pair reveals immediately", 6, safeStreamingRevealLimit("国旗\uD83C\uDDE8\uD83C\uDDF3", streaming = true))
        assertEquals("Incomplete trailing attachment link held back when atomic", 1, safeStreamingRevealLimit("看[plan.md](kite-attachment:0", streaming = true, atomicAttachmentLinks = true))
        assertEquals("Complete attachment link reveals immediately", "看[plan.md](kite-attachment:0)".length, safeStreamingRevealLimit("看[plan.md](kite-attachment:0)", streaming = true, atomicAttachmentLinks = true))

        // Trailing variation selector holds back briefly during idle window, then releases via holdTrailingVariationSelector=false.
        assertEquals("Trailing variation selector held back while idle window open", 0, safeStreamingRevealLimit("1\uFE0F", streaming = true, holdTrailingVariationSelector = true))
        assertEquals("Trailing variation selector released after 100ms idle timeout", 2, safeStreamingRevealLimit("1\uFE0F", streaming = true, holdTrailingVariationSelector = false))
        assertEquals("Completed keycap '1\\uFE0F\\u20E3' reveals immediately", 3, safeStreamingRevealLimit("1\uFE0F\u20E3", streaming = true, holdTrailingVariationSelector = true))
        assertEquals("Finalization always flushes 100%", 4, safeStreamingRevealLimit("A👨\u200D", streaming = false))

        // Segmented ZWJ + Regional Indicator streaming reveals atomically without corrupting clusters.
        val pacer = StreamingRevealPacer(initialText = "好", streaming = true, reduceMotion = false, startFromZero = false)
        val chunks = listOf(
            "好的！👨\u200D",
            "好的！👨‍👩\u200D👧\u200D",
            "好的！👨‍👩‍👧‍👦！",
            "好的！👨‍👩‍👧‍👦！\uD83C",
            "好的！👨‍👩‍👧‍👦！\uD83C\uDDE8",
            "好的！👨‍👩‍👧‍👦！\uD83C\uDDE8\uD83C\uDDF3完成",
        )
        var prevGraphemes = countGraphemesBetween(pacer.visibleText, 0)
        for (chunk in chunks) {
            pacer.updateTarget(chunk, streaming = true, flushedByUser = false, reduceMotion = false)
            var guard = 0
            while (pacer.hasPendingReveal && guard < 40) {
                pacer.stepFrame(elapsedMs = p60, framePeriodMs = p60)
                val visible = pacer.visibleText
                assertValidUtf16Boundary(visible)
                val nowGraphemes = countGraphemesBetween(visible, 0)
                assertTrue("Each frame adds 0 or 1 grapheme", nowGraphemes - prevGraphemes in 0..1)
                prevGraphemes = nowGraphemes
                if (visible.contains("\uD83D\uDC68")) {
                    assertTrue("ZWJ family emoji 👨‍👩‍👧‍👦 must reveal atomically: '$visible'", visible.contains("👨‍👩‍👧‍👦"))
                }
                if (visible.contains("\uD83C\uDDE8")) {
                    assertTrue("Regional-indicator flag 🇨🇳 must reveal atomically: '$visible'", visible.contains("🇨🇳"))
                }
                guard++
            }
        }
        assertEquals(chunks.last(), pacer.visibleText)
        assertFalse(pacer.hasPendingReveal)

        // Finalizing mid-cluster still preserves 100% of authoritative text.
        val tailIncomplete = "${chunks.last()}👨\u200D"
        assertEquals(tailIncomplete, pacer.updateTarget(tailIncomplete, streaming = false, flushedByUser = false, reduceMotion = false))
    }

    @Test
    fun s4_lifecycleFlushesStartFromZeroVsSnapshotAndSharedFrameGate() {
        val p60 = 1000.0 / 60.0

        // 1. Opening an already-streaming thread renders existing snapshot without replay, pacing only appends.
        val existing = "已存在的流式文本内容"
        val snapshotPacer = StreamingRevealPacer(initialText = existing, streaming = true, reduceMotion = false, startFromZero = false)
        assertEquals(existing, snapshotPacer.visibleText)
        assertFalse(snapshotPacer.hasPendingReveal)
        snapshotPacer.updateTarget("$existing，继续。", streaming = true, flushedByUser = false, reduceMotion = false)
        assertTrue(snapshotPacer.hasPendingReveal)

        // 2. Newly created active streaming message starts from 0 and paces even the first chunk.
        val freshPacer = StreamingRevealPacer(initialText = "你好世界！", streaming = true, reduceMotion = false, startFromZero = true)
        assertEquals("", freshPacer.visibleText)
        assertTrue(freshPacer.hasPendingReveal)
        // Drive 2 frames at 60Hz -> reveals strictly 1 grapheme ("你")!
        freshPacer.stepFrame(p60, p60)
        freshPacer.stepFrame(p60, p60)
        assertEquals("你", freshPacer.visibleText)

        // 3. Finalization / interruption / error (`streaming = false`), selection (`flushedByUser = true`),
        //    non-append rewrite, and Reduced Motion flush 100% immediately.
        val text = "好的，这是一段正在流式输出的长消息内容。"
        val pFin = StreamingRevealPacer("好", streaming = true, reduceMotion = false)
        pFin.updateTarget(text, streaming = true, flushedByUser = false, reduceMotion = false)
        assertEquals(text, pFin.updateTarget(text, streaming = false, flushedByUser = false, reduceMotion = false))
        assertFalse(pFin.hasPendingReveal)

        val pSel = StreamingRevealPacer("好", streaming = true, reduceMotion = false)
        pSel.updateTarget(text, streaming = true, flushedByUser = false, reduceMotion = false)
        assertEquals(text, pSel.updateTarget(text, streaming = true, flushedByUser = true, reduceMotion = false))
        assertFalse(pSel.hasPendingReveal)

        val pRewrite = StreamingRevealPacer("Hello", streaming = true, reduceMotion = false)
        pRewrite.updateTarget("Hello world from stream", streaming = true, flushedByUser = false, reduceMotion = false)
        assertEquals(
            "Hello there revised",
            pRewrite.updateTarget("Hello there revised", streaming = true, flushedByUser = false, reduceMotion = false),
        )
        assertFalse(pRewrite.hasPendingReveal)

        // 4. Reduced Motion toggles ON -> flushes immediately; toggles OFF -> only subsequent appends pace.
        val pRm = StreamingRevealPacer("好", streaming = true, reduceMotion = false)
        pRm.updateTarget(text, streaming = true, flushedByUser = false, reduceMotion = false)
        assertEquals(text, pRm.updateTarget(text, streaming = true, flushedByUser = false, reduceMotion = true))
        assertEquals(text, pRm.updateTarget(text, streaming = true, flushedByUser = false, reduceMotion = false))
        assertFalse(pRm.hasPendingReveal)
        pRm.updateTarget("${text}追加内容。", streaming = true, flushedByUser = false, reduceMotion = false)
        assertTrue(pRm.hasPendingReveal)
        assertEquals(text, pRm.visibleText)

        // 5. Selection end clears flush and resumes single-grapheme pacing on subsequent appends (Blocker 9c).
        val pSelResume = StreamingRevealPacer("好", streaming = true, reduceMotion = false)
        pSelResume.updateTarget("好的消息", streaming = true, flushedByUser = false, reduceMotion = false)
        assertEquals("好的消息", pSelResume.updateTarget("好的消息", streaming = true, flushedByUser = true, reduceMotion = false))
        // Selection ends -> keeps "好的消息" intact, then new append paces single-grapheme!
        assertEquals("好的消息", pSelResume.updateTarget("好的消息", streaming = true, flushedByUser = false, reduceMotion = false))
        assertFalse(pSelResume.hasPendingReveal)
        pSelResume.updateTarget("好的消息继续输出。", streaming = true, flushedByUser = false, reduceMotion = false)
        assertTrue(pSelResume.hasPendingReveal)
        assertEquals("好的消息", pSelResume.visibleText)

        // 6. Inline-attachment text runs pace prose +1 grapheme/step and reveal `[plan.md](kite-attachment:0)` atomically (Blocker 9d).
        val attSource = "查看[plan.md](kite-attachment:0)详情。\n"
        val pAtt = StreamingRevealPacer("", streaming = true, startFromZero = true, atomicAttachmentLinks = true)
        pAtt.updateTarget(attSource, streaming = true, flushedByUser = false, reduceMotion = false)
        val attSteps = mutableListOf<String>()
        var attGuard = 0
        while (pAtt.hasPendingReveal && attGuard < 30) {
            if (pAtt.stepFrame(24.0, p60)) {
                val v = pAtt.visibleText
                assertFalse("Raw attachment URI syntax must never leak partially: '$v'", v.contains("kite-attachment:") && !v.contains("[plan.md](kite-attachment:0)"))
                attSteps.add(v)
            }
            attGuard++
        }
        assertEquals(attSource, pAtt.visibleText)
        assertEquals(listOf("查", "查看", "查看[plan.md](kite-attachment:0)", "查看[plan.md](kite-attachment:0)详", "查看[plan.md](kite-attachment:0)详情", "查看[plan.md](kite-attachment:0)详情。", attSource), attSteps)

        // 7. Message-scoped coordinator enforces scoped `(blockIndex, cursorOffset)` committed-draw gating
        //    (Blocker 7), empty-block-from-0 & branch-swap pacer retention (Blocker 8), message-wide
        //    selection & non-latching modal inspection flush (Blocker 9), and sequential multi-block order.
        val coord = StreamingMessageRevealCoordinator("m-multi", initialMessageStartFromZero = false)
        // Only non-empty initial block 0 is seeded; an initially empty block 2 is NOT seeded (Blocker 8).
        coord.seedInitialBlocksIfNeeded(listOf(0))
        assertFalse("Initial non-empty block 0 starts at snapshot", coord.shouldBlockStartFromZero(0, "cafe"))
        assertTrue("Initially empty block must start from 0 (Blocker 8)", coord.shouldBlockStartFromZero(0, ""))
        assertTrue("Newly appended block 1 on existing streaming snapshot must start from 0", coord.shouldBlockStartFromZero(1, "第二段。"))
        assertTrue("Initially empty snapshot block 2 receiving first chunk must start from 0 (Blocker 8)", coord.shouldBlockStartFromZero(2, "首段突发内容"))

        val b0 = coord.getOrCreatePacer(0, "cafe", streaming = true, reduceMotion = false, atomicAttachmentLinks = false, fallbackStartFromZero = false)
        val b1 = coord.getOrCreatePacer(1, "第二段。", streaming = true, reduceMotion = false, atomicAttachmentLinks = false, fallbackStartFromZero = false)
        // Simulated composable branch swap (adding inline attachment to active block 0) retains exact pacer instance (Blocker 8).
        val ownerOld = Any()
        val ownerNew = Any()
        coord.registerBlock(0, ownerOld, hasPending = false)
        val b0AfterBranchSwap = coord.getOrCreatePacer(0, "cafe[doc.md](kite-attachment:0)", streaming = true, reduceMotion = false, atomicAttachmentLinks = true, fallbackStartFromZero = false)
        assertSame("Branch swap must reuse the exact coordinator-owned pacer without flashing (Blocker 8)", b0, b0AfterBranchSwap)
        assertTrue("Branch swap must enable atomicAttachmentLinks on reused pacer", b0AfterBranchSwap.atomicAttachmentLinks)
        coord.registerBlock(0, ownerNew, hasPending = true)
        coord.unregisterBlock(0, ownerOld) // disposed old branch must NOT clear new branch's pending state!
        assertTrue("Disposing old swapped branch must not wipe new branch's pending registration", coord.isEarlierBlockPending(1))
        coord.registerBlock(0, ownerNew, hasPending = false)

        // Once block 1 exists, block 0 is non-trailing (isTrailingBlock = false) -> does not withhold 'e'.
        b0.updateTarget("cafe", streaming = true, flushedByUser = false, reduceMotion = false, isTrailingBlock = false)
        b1.updateTarget("第二段。", streaming = true, flushedByUser = false, reduceMotion = false, isTrailingBlock = true)
        coord.updateBlockPending(0, b0.hasPendingReveal)
        coord.updateBlockPending(1, b1.hasPendingReveal)
        assertEquals("Non-trailing block 0 keeps complete 'cafe' without withholding 'e'", "cafe", b0.visibleText)
        assertEquals("Newly appended block 1 starts at offset 0", "", b1.visibleText)

        // Scoped committed-draw gate (Blocker 7): idle tick 1 primes credit (16.67ms < 24ms), tick 2 reveals "第"
        // and locks further advances until block 1 paints cursor >= 1!
        val f0 = 0L
        val f1 = 16_666_667L
        val f2 = 33_333_334L
        assertTrue(coord.canRevealOnFrame(f0, blockIndex = 1))
        assertFalse(b1.stepFrame(24.0, p60)) // idle restart clamps first tick to 1 display period P=16.67ms
        assertTrue(coord.canRevealOnFrame(f1, blockIndex = 1))
        assertTrue(b1.stepFrame(24.0, p60))
        coord.markRevealedOnFrame(f1, blockIndex = 1, cursorOffset = b1.revealedOffset)
        assertEquals("第", b1.visibleText)
        assertFalse("Second frame before an actual painted draw MUST be gated", coord.canRevealOnFrame(f2, blockIndex = 1))
        // Unchanged sibling block 0 drawing MUST NOT unlock block 1's gate (Blocker 7)!
        coord.notifyCommittedDraw(blockIndex = 0, cursorOffset = 100)
        assertFalse("Sibling block 0 draw must NOT unlock block 1's draw gate (Blocker 7)", coord.canRevealOnFrame(f2, blockIndex = 1))
        // Stale cursor on block 1 MUST NOT unlock block 1's gate!
        coord.notifyCommittedDraw(blockIndex = 1, cursorOffset = 0)
        assertFalse("Stale cursor draw on block 1 must NOT unlock gate (Blocker 7)", coord.canRevealOnFrame(f2, blockIndex = 1))
        // Newly mounted sibling block 2 calling resetDrawGateForBlock(2) MUST NOT unlock block 1!
        coord.resetDrawGateForBlock(2)
        assertFalse("Newly mounted sibling block must NOT unlock block 1's gate (Blocker 7)", coord.canRevealOnFrame(f2, blockIndex = 1))
        // Matching (blockIndex=1, cursorOffset=1) unlocks cleanly!
        coord.notifyCommittedDraw(blockIndex = 1, cursorOffset = b1.revealedOffset)
        assertTrue("After block 1 paints cursor >= 1, next frame is unlocked", coord.canRevealOnFrame(f2, blockIndex = 1))

        // Message-wide selection flush & non-latching expanded-table modal inspection (Blocker 9).
        assertFalse(coord.messageFlushedByUser)
        coord.setBlockSelectionActive(blockIndex = 0, active = true)
        assertTrue("Selecting block 0 must flush entire message (Blocker 9)", coord.messageFlushedByUser)
        coord.setBlockSelectionActive(blockIndex = 0, active = false)
        assertFalse("Clearing selection must resume pacing on subsequent appends", coord.messageFlushedByUser)
        coord.setModalInspectActive(true)
        assertTrue("Opening expanded table modal must flush entire message", coord.messageFlushedByUser)
        coord.setModalInspectActive(false)
        assertFalse("Dismissing expanded table modal must clear flush flag (never permanently latch, Blocker 9)", coord.messageFlushedByUser)

        // Item 3: Shorter non-append rewrite increments rewriteGeneration and resets the block's draw gate
        // so subsequent appends never stall behind an unreachable old cursor!
        val rewritePacer = StreamingRevealPacer("初始化长文本内容展示超过二十个字符", streaming = true, startFromZero = false)
        val genBeforeRewrite = rewritePacer.rewriteGeneration
        coord.markRevealedOnFrame(frameNanos = 50_000_000L, blockIndex = 0, cursorOffset = 18)
        assertFalse(coord.canRevealOnFrame(frameNanos = 66_000_000L, blockIndex = 0))
        val shorter = rewritePacer.updateTarget("短文", streaming = true, flushedByUser = false, reduceMotion = false)
        assertEquals("短文", shorter)
        assertTrue("Non-append rewrite must increment rewriteGeneration (Item 3)", rewritePacer.rewriteGeneration > genBeforeRewrite)
        coord.resetDrawGateForBlock(0)
        assertTrue("Resetting draw gate on shorter rewrite must unlock subsequent appends (Item 3)", coord.canRevealOnFrame(frameNanos = 66_000_000L, blockIndex = 0))

        // Item 5: An offscreen earlier block (`visible = false`) must NOT starve visible later blocks!
        coord.registerBlock(blockIndex = 0, ownerToken = ownerNew, hasPending = true, visible = true)
        assertTrue("Visible pending block 0 blocks block 1 sequentially", coord.isEarlierBlockPending(1))
        coord.markRevealedOnFrame(frameNanos = 80_000_000L, blockIndex = 0, cursorOffset = 5)
        coord.updateBlockVisibility(blockIndex = 0, visible = false)
        assertFalse("Offscreen earlier block 0 must NOT starve visible later block 1 (Item 5)", coord.isEarlierBlockPending(1))
        assertTrue("Offscreen earlier block 0 must release its pending draw gate so block 1 can advance (Item 5)", coord.canRevealOnFrame(frameNanos = 96_000_000L, blockIndex = 1))
        coord.updateBlockVisibility(blockIndex = 0, visible = true)
        coord.updateBlockPending(blockIndex = 0, hasPending = false)

        // Item 7: Active streaming selection / modal / Reduced Motion flush MUST stop at safeImmediateSnapshotLimit
        // (never exposing lone regional indicator, trailing ZWJ, or dangling high surrogate) and keep cursor aligned!
        val pSan = StreamingRevealPacer("A", streaming = true, startFromZero = false)
        assertEquals("AB", pSan.updateTarget("AB\uD83C\uDDE8", streaming = true, flushedByUser = true, reduceMotion = false))
        assertEquals("Cursor must stay aligned at sanitized offset 2 on AB🇨 flush (Item 7)", 2, pSan.revealedOffset)
        assertEquals("AB", pSan.updateTarget("AB👨\u200D", streaming = true, flushedByUser = true, reduceMotion = false))
        assertEquals("OK👍", pSan.updateTarget("OK👍\uD83C", streaming = true, flushedByUser = false, reduceMotion = true))
        // Dismissing modal/selection on AB🇨 then receiving 🇳 + "abc" reveals 🇨🇳 (+1) then 'a' (+1) without bursting!
        val pFlagResume = StreamingRevealPacer("AB", streaming = true, startFromZero = false)
        assertEquals("AB", pFlagResume.updateTarget("AB\uD83C\uDDE8", streaming = true, flushedByUser = true, reduceMotion = false))
        assertEquals("AB", pFlagResume.updateTarget("AB\uD83C\uDDE8", streaming = true, flushedByUser = false, reduceMotion = false))
        pFlagResume.updateTarget("AB🇨🇳abc!", streaming = true, flushedByUser = false, reduceMotion = false)
        assertEquals("AB", pFlagResume.visibleText)
        // Drive ticks until first grapheme advances -> must reveal ONLY 🇨🇳 (not 🇨🇳a!).
        var flagStep = false
        for (i in 0 until 5) {
            if (pFlagResume.stepFrame(24.0, p60)) { flagStep = true; break }
        }
        assertTrue(flagStep)
        assertEquals("First frame after dismissing AB🇨 inspection must reveal ONLY 🇨🇳 (+1 grapheme, Item 7)", "AB🇨🇳", pFlagResume.visibleText)
        assertTrue(pFlagResume.stepFrame(24.0, p60))
        assertEquals("Second frame reveals ONLY 'a' (+1 grapheme)", "AB🇨🇳a", pFlagResume.visibleText)

        // 8. activeStreamingAssistantMessageId gates strictly on the trailing assistant message item.
        val userMsg = ChatEntry.Message(ItemInfo("u1", ItemRole.USER, listOf(BlockInfo.Text("hi")), false, null))
        val asst1 = ChatEntry.Message(ItemInfo("a1", ItemRole.ASSISTANT, listOf(BlockInfo.Text("one")), false, null))
        val asst2 = ChatEntry.Message(ItemInfo("a2", ItemRole.ASSISTANT, listOf(BlockInfo.Text("two")), false, null))
        assertEquals("a2", activeStreamingAssistantMessageId(listOf(userMsg, asst1, asst2), ResponsePhase.RESPONDING))
        assertNull(activeStreamingAssistantMessageId(listOf(userMsg, asst1, userMsg), ResponsePhase.RESPONDING))
        assertNull(activeStreamingAssistantMessageId(listOf(userMsg, asst1), ResponsePhase.IDLE))
    }

    @Test
    fun s6_sixThousandCharAndOver2048BlockStreamingMarkdownNeverReparsesFrozenPrefix() {
        val frozenParagraphs = (1..65).joinToString("\n\n") { idx ->
            "第 $idx 段冻结正文：这是已经完成的长文本段落，用于验证 6k 字符流式增量缓存不会重复解析已冻结前缀，保持 O(1) 尾部解析开销。" +
                "包含行内代码 `block_$idx` 与状态说明，长度超过一百五十个字符。"
        }
        val activeTail = "\n\n最后活跃段落：正在逐字流式追加尾部验证内容，确保权威文本始终保持不变。\n"
        val authoritativeFull = frozenParagraphs + activeTail
        assertTrue("Test document must be >= 6,000 chars (actual=${authoritativeFull.length})", authoritativeFull.length >= 6000)

        val cache = MarkdownDocumentCache<String>(maxEntries = 128, maxBytes = 4L * 1024L * 1024L)
        val prefixMemo = MarkdownDocumentCache.MessagePrefixMemo<String>()
        val parsedSlices = mutableMapOf<String, Int>()
        fun parseSlice(slice: String): String {
            parsedSlices[slice] = (parsedSlices[slice] ?: 0) + 1
            return slice
        }

        // Seed frozen prefix as already visible, then pace activeTail strictly 1 grapheme at a time.
        val pacer = StreamingRevealPacer(
            initialText = frozenParagraphs,
            streaming = true,
            reduceMotion = false,
            startFromZero = false,
        )
        val initialKey = MarkdownKey(raw = pacer.visibleText, effective = pacer.visibleText, allowAttachments = false)
        cache.document(initialKey, streaming = true, prefixMemo = prefixMemo, parse = ::parseSlice)

        pacer.updateTarget(authoritativeFull, streaming = true, flushedByUser = false, reduceMotion = false)
        val p60 = 1000.0 / 60.0
        var steps = 0
        while (pacer.hasPendingReveal && steps < 200) {
            if (pacer.stepFrame(elapsedMs = 24.0, framePeriodMs = p60)) {
                val visible = pacer.visibleText
                val key = MarkdownKey(raw = visible, effective = visible, allowAttachments = false)
                cache.document(key, streaming = true, prefixMemo = prefixMemo, parse = ::parseSlice)
            }
            steps++
        }
        assertEquals(authoritativeFull, pacer.visibleText)
        assertEquals("Authoritative Core text must never be mutated by reveal pacer", authoritativeFull, pacer.targetText)

        val stats = cache.statsSnapshot()
        assertEquals("Incremental streaming must not trigger full-document parses", 0, stats.fullDocumentParses)
        assertTrue("Frozen prefix blocks must be served from cache (blockHits=${stats.blockHits})", stats.blockHits >= 40 * 10)
        val firstParaSlice = frozenParagraphs.substringBefore("\n\n")
        assertEquals("Frozen prefix block #1 must never be re-parsed during tail streaming", 1, parsedSlices[firstParaSlice])

        // Blocker 10: >2,200 unique frozen blocks exceeding the global 2,048-block LRU cap must STILL
        // have ZERO frozen-prefix reparses thanks to per-message MessagePrefixMemo!
        val tinyGlobalCache = MarkdownDocumentCache<String>(maxEntries = 32, maxBytes = 4L * 1024L * 1024L) // global blockCache cap = 256!
        val bigMemo = MarkdownDocumentCache.MessagePrefixMemo<String>()
        val bigCounts = mutableMapOf<String, Int>()
        val bigFrozen = (1..2200).joinToString("\n\n") { "B$it" }
        val bigKey1 = MarkdownKey(bigFrozen + "\n\nTailA", bigFrozen + "\n\nTailA", false)
        val bigKey2 = MarkdownKey(bigFrozen + "\n\nTailAB", bigFrozen + "\n\nTailAB", false)
        tinyGlobalCache.document(bigKey1, streaming = true, prefixMemo = bigMemo) { s ->
            bigCounts[s] = (bigCounts[s] ?: 0) + 1
            s
        }
        tinyGlobalCache.document(bigKey2, streaming = true, prefixMemo = bigMemo) { s ->
            bigCounts[s] = (bigCounts[s] ?: 0) + 1
            s
        }
        assertEquals("First frozen block among 2,200 must NEVER be re-parsed even past global LRU cap", 1, bigCounts["B1"])
        assertEquals("Last frozen block among 2,200 must NEVER be re-parsed", 1, bigCounts["B2200"])

        // Round 3 Blocker 10: Remounting a cached 2,200-block doc with a brand-new MessagePrefixMemo
        // populates the memo on the whole-document cache hit so the next append causes 0 frozen reparses!
        val remountedMemo = MarkdownDocumentCache.MessagePrefixMemo<String>()
        tinyGlobalCache.document(bigKey2, streaming = true, prefixMemo = remountedMemo) { s ->
            bigCounts[s] = (bigCounts[s] ?: 0) + 1
            s
        }
        val bigKey3 = MarkdownKey(bigFrozen + "\n\nTailABC", bigFrozen + "\n\nTailABC", false)
        tinyGlobalCache.document(bigKey3, streaming = true, prefixMemo = remountedMemo) { s ->
            bigCounts[s] = (bigCounts[s] ?: 0) + 1
            s
        }
        assertEquals("Remounted whole-doc cache hit must populate MessagePrefixMemo with 0 reparses of B1 (Blocker 10)", 1, bigCounts["B1"])
        assertEquals("Remounted whole-doc cache hit must populate MessagePrefixMemo with 0 reparses of B2200 (Blocker 10)", 1, bigCounts["B2200"])
    }

    @Test
    fun s5_livenessOneGraphemeIdleReleaseWatchdogOffscreenAndIdSwapCarryover() {
        val p60 = 1000.0 / 60.0

        // 1. Short & 1-grapheme replies ("\nHello", "好", "  Ok", "✅") reveal while streaming without holdback.
        for (reply in listOf("好", "✅")) {
            val p = StreamingRevealPacer("", streaming = true, startFromZero = true)
            p.updateTarget(reply, streaming = true, flushedByUser = false, reduceMotion = false)
            assertTrue("1-grapheme reply '$reply' must be immediately pending", p.hasPendingReveal)
            p.stepFrame(24.0, p60)
            p.stepFrame(24.0, p60)
            assertEquals("1-grapheme reply '$reply' must become visible while streaming", reply, p.visibleText)
            assertFalse(p.hasPendingReveal)
        }
        for (shortReply in listOf("\nHello", "  Ok")) {
            val p = StreamingRevealPacer("", streaming = true, startFromZero = true)
            p.updateTarget(shortReply, streaming = true, flushedByUser = false, reduceMotion = false)
            var guard = 0
            while (p.hasPendingReveal && guard < 30) {
                p.stepFrame(24.0, p60)
                guard++
            }
            assertEquals("Short reply '$shortReply' must fully reveal while streaming", shortReply, p.visibleText)
        }

        // 2. Trailing variation selector holds back briefly then releases via 100 ms idle release.
        val vsPacer = StreamingRevealPacer("", streaming = true, startFromZero = true)
        vsPacer.updateTarget("1\uFE0F", streaming = true, flushedByUser = false, reduceMotion = false)
        assertTrue(vsPacer.hasIdleHoldback)
        assertFalse(vsPacer.hasPendingReveal)
        assertTrue("100ms idle release must unlock trailing variation selector", vsPacer.releaseIdleHoldback())
        assertFalse(vsPacer.hasIdleHoldback)
        assertTrue(vsPacer.hasPendingReveal)
        vsPacer.stepFrame(24.0, p60)
        vsPacer.stepFrame(24.0, p60)
        assertEquals("1\uFE0F", vsPacer.visibleText)

        // 3. 500 ms watchdog flushes backlog immediately when visible & stalled; resets when offscreen.
        val watchPacer = StreamingRevealPacer("", streaming = true, startFromZero = true)
        watchPacer.updateTarget("流式内容被卡住时的兜底刷新测试", streaming = true, flushedByUser = false, reduceMotion = false)
        assertFalse(watchPacer.checkWatchdogFlush(nowMs = 1_000L, visible = true))
        assertFalse(watchPacer.checkWatchdogFlush(nowMs = 1_499L, visible = true))
        // Going offscreen resets stall timer.
        assertFalse(watchPacer.checkWatchdogFlush(nowMs = 1_500L, visible = false))
        assertFalse(watchPacer.checkWatchdogFlush(nowMs = 2_000L, visible = true))
        assertTrue("Watchdog must flush after >= 500ms visible stall", watchPacer.checkWatchdogFlush(nowMs = 2_500L, visible = true))
        assertEquals("流式内容被卡住时的兜底刷新测试", watchPacer.visibleText)
        assertFalse(watchPacer.hasPendingReveal)

        // 4. Offscreen -> onscreen reveals accumulated text immediately without replay, then paces new appends.
        val offscreenPacer = StreamingRevealPacer("开场", streaming = true, startFromZero = false)
        assertFalse(offscreenPacer.onVisibilityChanged(visible = false))
        val accumulated = "开场" + "积".repeat(120)
        offscreenPacer.updateTarget(accumulated, streaming = true, flushedByUser = false, reduceMotion = false)
        assertEquals("Offscreen text stays buffered until onscreen", "开场", offscreenPacer.visibleText)
        assertTrue("Returning onscreen must catch up immediately", offscreenPacer.onVisibilityChanged(visible = true))
        assertEquals(accumulated, offscreenPacer.visibleText)
        assertFalse(offscreenPacer.hasPendingReveal)
        // New append after returning onscreen paces single-grapheme.
        offscreenPacer.updateTarget("${accumulated}新字", streaming = true, flushedByUser = false, reduceMotion = false)
        assertTrue(offscreenPacer.hasPendingReveal)
        offscreenPacer.stepFrame(24.0, p60)
        offscreenPacer.stepFrame(24.0, p60)
        assertEquals("${accumulated}新", offscreenPacer.visibleText)

        // 5. Live -> persisted ID swap sharing a prefix preserves reveal cursor monotonically (A-C5).
        val liveCoord = StreamingMessageRevealCoordinator("ctx" to "message:live-1", initialMessageStartFromZero = true)
        val liveBlocks = listOf(BlockInfo.Text("Hello world"))
        val livePacer = liveCoord.getOrCreatePacer(0, "Hello world", streaming = true, reduceMotion = false, atomicAttachmentLinks = false, fallbackStartFromZero = true)
        // Advance to "Hello wor" (9 chars).
        var guard = 0
        while (livePacer.revealedOffset < 9 && guard < 30) {
            livePacer.stepFrame(24.0, p60)
            guard++
        }
        assertEquals("Hello wor", livePacer.visibleText)

        val persistedBlocks = listOf(BlockInfo.Text("Hello world from server"))
        val carried = carryOverStreamingCoordinatorOnIdSwap(
            previousCoordinator = liveCoord,
            previousBlocks = liveBlocks,
            nextMessageKey = "ctx" to "message:persisted-42",
            nextBlocks = persistedBlocks,
        )
        assertNotNull("Prefix-matching ID swap must carry over coordinator", carried)
        val carriedPacer = carried!!.getOrCreatePacer(0, "Hello world from server", streaming = true, reduceMotion = false, atomicAttachmentLinks = false, fallbackStartFromZero = true)
        assertEquals("Carried-over pacer must preserve revealed prefix without blanking or replay", "Hello wor", carriedPacer.visibleText)
        assertEquals(9, carriedPacer.revealedOffset)
        carriedPacer.stepFrame(24.0, p60)
        carriedPacer.stepFrame(24.0, p60)
        assertEquals("Hello worl", carriedPacer.visibleText)

        // Unrelated content swap returns null (no bogus carryover).
        val unrelated = carryOverStreamingCoordinatorOnIdSwap(
            previousCoordinator = liveCoord,
            previousBlocks = liveBlocks,
            nextMessageKey = "ctx" to "message:other-99",
            nextBlocks = listOf(BlockInfo.Text("完全不同的消息")),
        )
        assertNull(unrelated)
    }
}
