package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import org.commonmark.ext.gfm.strikethrough.StrikethroughExtension
import org.commonmark.ext.gfm.tables.TablesExtension
import org.commonmark.node.Code
import org.commonmark.node.FencedCodeBlock
import org.commonmark.node.Heading
import org.commonmark.node.IndentedCodeBlock
import org.commonmark.node.Link
import org.commonmark.node.Node
import org.commonmark.node.Paragraph
import org.commonmark.node.Text
import org.commonmark.parser.Parser
import org.junit.Assert.*
import org.junit.Test

class MarkdownDocumentCacheTest {
    private val parser: Parser = Parser.builder()
        .extensions(listOf(TablesExtension.create(), StrikethroughExtension.create()))
        .build()

    private data class ParsedChunk(
        val allowAttachments: Boolean,
        val signature: String,
    )

    private fun parseWithCommonMark(slice: String, allowAttachments: Boolean): ParsedChunk {
        val doc = parser.parse(slice)
        val sig = serializeNode(doc, allowAttachments)
        return ParsedChunk(allowAttachments = allowAttachments, signature = sig)
    }

    @Test fun m1DifferentChunkingsMatchOneShotAndReuseFrozenPrefix() {
        val fullSource = buildLongMultiSectionReply()
        assertTrue("Long fixture should exceed 6,000 chars", fullSource.length >= 6_000)
        val finalRaw = normalizeCjkStrong(fullSource)

        val oneShot = parseWithCommonMark(finalRaw, allowAttachments = true).signature

        for (chunkSize in listOf(19, 37, 97)) {
            val cache = MarkdownDocumentCache<ParsedChunk>(maxEntries = 128, maxBytes = 4L * 1024 * 1024)
            val parseCalls = AtomicInteger(0)
            val parsedChars = AtomicInteger(0)
            var naiveQuadraticChars = 0

            var offset = 0
            while (offset < fullSource.length) {
                var next = minOf(fullSource.length, offset + chunkSize)
                if (next < fullSource.length && Character.isHighSurrogate(fullSource[next - 1])) next++
                val prefix = fullSource.substring(0, next)
                val raw = normalizeCjkStrong(prefix)
                val effective = stabilizeStreamingStrong(raw, streaming = true)
                val key = MarkdownKey(raw = raw, effective = effective, allowAttachments = true)
                cache.document(key, streaming = true) { slice ->
                    parseCalls.incrementAndGet()
                    parsedChars.addAndGet(slice.length)
                    parseWithCommonMark(slice, allowAttachments = true)
                }
                naiveQuadraticChars += prefix.length
                offset = next
            }

            // Finalization on identical key must promote with ZERO new parses!
            val finalKey = MarkdownKey(raw = finalRaw, effective = finalRaw, allowAttachments = true)
            val beforeFinalizeCalls = parseCalls.get()
            val finalized = cache.document(finalKey, streaming = false) { slice ->
                parseCalls.incrementAndGet()
                parsedChars.addAndGet(slice.length)
                parseWithCommonMark(slice, allowAttachments = true)
            }
            assertEquals("Equivalent finalization must perform zero new parses (chunk=$chunkSize)", 0, parseCalls.get() - beforeFinalizeCalls)

            // Clearing streaming cache must keep finalized cache hit at zero new parses!
            cache.clearStreaming()
            val beforeAfterClear = parseCalls.get()
            val afterClear = cache.document(finalKey, streaming = false) { slice ->
                parseCalls.incrementAndGet()
                parseWithCommonMark(slice, allowAttachments = true)
            }
            assertEquals("Finalized cache must still hit after clearStreaming (chunk=$chunkSize)", 0, parseCalls.get() - beforeAfterClear)
            assertSame(finalized, afterClear)

            // Verify semantic equivalence with one-shot CommonMark parse bypassing splitting.
            assertEquals(oneShot, finalized.joinToString("\n") { it.signature })

            val stats = cache.statsSnapshot()
            assertEquals(0, stats.fullDocumentParses)
            assertEquals(1, stats.promotions)
            assertTrue("Expected high block cache hit rate (chunk=$chunkSize): $stats", stats.blockHits > stats.blocksParsed)
            assertTrue(
                "Incremental parsed chars (${parsedChars.get()}) must be far below O(N^2) ($naiveQuadraticChars)",
                parsedChars.get() < naiveQuadraticChars / 3,
            )
        }
    }

    @Test fun m1StreamingWritesNeverEvictFinalizedDocuments() {
        val cache = MarkdownDocumentCache<String>(maxEntries = 24, maxBytes = 512L * 1024)
        val parseCalls = AtomicInteger(0)

        val historical = (0 until 20).map { idx ->
            val text = "## 历史消息 $idx\n\n已完成对话内容第 $idx 条。"
            MarkdownKey(raw = text, effective = text, allowAttachments = false)
        }
        for (key in historical) {
            cache.prewarm(key) { slice ->
                parseCalls.incrementAndGet()
                "parsed:$slice"
            }
        }
        assertEquals(20, cache.statsSnapshot().finalizedEntries)

        // Rapidly stream 60 intermediate frames into streaming cache.
        var active = "## 实时回复\n\n第一段已封闭。\n\n"
        for (step in 0 until 60) {
            active += "片段$step，"
            val key = MarkdownKey(raw = active, effective = active, allowAttachments = false)
            cache.document(key, streaming = true) { slice ->
                parseCalls.incrementAndGet()
                "parsed:$slice"
            }
        }

        // All 20 finalized historical documents must still hit with 0 additional parses.
        val before = parseCalls.get()
        for (key in historical) {
            val result = cache.document(key, streaming = false) { slice ->
                parseCalls.incrementAndGet()
                "parsed:$slice"
            }
            assertEquals(2, result.size)
        }
        assertEquals("Streaming deltas must not evict finalized history", 0, parseCalls.get() - before)
    }

    @Test fun m1AttachmentPermissionIsolationAndEarlyParagraphRewrite() {
        val cache = MarkdownDocumentCache<ParsedChunk>(maxEntries = 32, maxBytes = 256L * 1024)
        val parseCalls = AtomicInteger(0)

        val source = "第一段见 [附件](kite-attachment:0) 与 [官网](https://example.com)。\n\n第二段不变内容。\n\n第三段尾段。"
        val noAttachKey = MarkdownKey(raw = source, effective = source, allowAttachments = false)
        val withAttachKey = MarkdownKey(raw = source, effective = source, allowAttachments = true)

        cache.prewarm(noAttachKey) { slice ->
            parseCalls.incrementAndGet()
            parseWithCommonMark(slice, allowAttachments = false)
        }
        val callsAfterNoAttach = parseCalls.get()
        assertEquals(3, callsAfterNoAttach)

        // Switching allowAttachments to true MUST NOT reuse false-permission blocks or document.
        val withAttach = cache.document(withAttachKey, streaming = false) { slice ->
            parseCalls.incrementAndGet()
            parseWithCommonMark(slice, allowAttachments = true)
        }
        assertEquals("Switching attachment permission must re-parse isolated blocks", 3, parseCalls.get() - callsAfterNoAttach)
        assertTrue(withAttach.first().signature.contains("ATTACH(kite-attachment:0:附件)"))

        val noAttach = cache.document(noAttachKey, streaming = false) { slice ->
            parseCalls.incrementAndGet()
            parseWithCommonMark(slice, allowAttachments = false)
        }
        assertEquals(callsAfterNoAttach + 3, parseCalls.get())
        assertFalse(noAttach.first().signature.contains("ATTACH("))

        // Rewriting an early paragraph re-parses only the changed paragraph and reuses unchanged blocks!
        val edited = "改写第一段。\n\n第二段不变内容。\n\n第三段尾段。"
        val editedKey = MarkdownKey(raw = edited, effective = edited, allowAttachments = true)
        val beforeEdit = parseCalls.get()
        val editedBlocks = cache.document(editedKey, streaming = false) { slice ->
            parseCalls.incrementAndGet()
            parseWithCommonMark(slice, allowAttachments = true)
        }
        assertEquals("Only the single edited paragraph should be re-parsed", 1, parseCalls.get() - beforeEdit)
        assertEquals(3, editedBlocks.size)
        assertSame(withAttach[1], editedBlocks[1])
        assertSame(withAttach[2], editedBlocks[2])
    }

    @Test fun m2ReferenceDefinitionsFallbackAndFakeDefinitionsStayIncremental() {
        val cache = MarkdownDocumentCache<ParsedChunk>(maxEntries = 32, maxBytes = 256L * 1024)

        val fakeSource = "- ~~~md\n  [fake]: /code\n  **完成。**Kite\n  ~~~"
        val fakeKey = MarkdownKey(fakeSource, fakeSource, allowAttachments = false)
        cache.document(fakeKey, streaming = false) { parseWithCommonMark(it, false) }
        assertEquals(0, cache.statsSnapshot().fullDocumentParses)

        val realSources = listOf(
            "[看][r]\n\n> - [r]: /real",
            "注释[^n]\n\n[^n]: note",
            "[看][multi line]\n\n100. [multi\n     line]: /real",
            "[看][r]\n\n- ~~~\n  code\n\n[r]: /real",
        )
        for (source in realSources) {
            cache.clearAll()
            val key = MarkdownKey(source, source, allowAttachments = false)
            val result = cache.document(key, streaming = true) { parseWithCommonMark(it, false) }
            assertEquals(1, cache.statsSnapshot().fullDocumentParses)
            assertEquals(1, result.size)
            assertEquals(parseWithCommonMark(source, false).signature, result.single().signature)
        }
    }

    @Test fun m3TemporaryStrongRevocationReusesFrozenPrefixAndReparsesTailAsLiteral() {
        val cache = MarkdownDocumentCache<ParsedChunk>(maxEntries = 32, maxBytes = 256L * 1024)
        val parseCalls = AtomicInteger(0)

        val raw = "第一段已完成。\n\n**未闭合强调"
        val effectiveStreaming = stabilizeStreamingStrong(raw, streaming = true)
        assertEquals("第一段已完成。\n\n**未闭合强调**", effectiveStreaming)

        val streamingKey = MarkdownKey(raw = raw, effective = effectiveStreaming, allowAttachments = false)
        val streamed = cache.document(streamingKey, streaming = true) { slice ->
            parseCalls.incrementAndGet()
            parseWithCommonMark(slice, false)
        }
        assertEquals(2, parseCalls.get())
        assertTrue(streamed.last().signature.contains("StrongEmphasis"))

        // Finalize without closing '**': frozen prefix hits blockCache, only tail re-parses as literal.
        val finalizedKey = MarkdownKey(raw = raw, effective = raw, allowAttachments = false)
        val beforeFinalize = parseCalls.get()
        val finalized = cache.document(finalizedKey, streaming = false) { slice ->
            parseCalls.incrementAndGet()
            parseWithCommonMark(slice, false)
        }
        assertEquals("Only the changed unclosed tail should re-parse", 1, parseCalls.get() - beforeFinalize)
        assertSame(streamed[0], finalized[0])
        assertFalse(finalized.last().signature.contains("StrongEmphasis"))
        assertTrue(finalized.last().signature.contains("**未闭合强调"))
    }

    @Test fun concurrentPrewarmDoesNotHoldLockDuringParseAndIsThreadSafe() = runBlocking {
        val cache = MarkdownDocumentCache<String>(maxEntries = 64, maxBytes = 512L * 1024)

        // Prove lock is NOT held while `parse` runs: thread A blocks inside parse until thread B completes cache work.
        val enteredParse = CountDownLatch(1)
        val releaseParse = CountDownLatch(1)
        val executor = Executors.newFixedThreadPool(2)
        try {
            val futureA = executor.submit {
                val slowKey = MarkdownKey("Slow block", "Slow block", allowAttachments = false)
                cache.document(slowKey, streaming = false) { slice ->
                    enteredParse.countDown()
                    assertTrue("Timed out waiting for concurrent cache access", releaseParse.await(5, TimeUnit.SECONDS))
                    "parsed:$slice"
                }
            }
            assertTrue(enteredParse.await(5, TimeUnit.SECONDS))
            val fastKey = MarkdownKey("Fast block", "Fast block", allowAttachments = false)
            val fastResult = cache.document(fastKey, streaming = false) { "fast:$it" }
            assertEquals(listOf("fast:Fast block"), fastResult)
            releaseParse.countDown()
            futureA.get(5, TimeUnit.SECONDS)
        } finally {
            executor.shutdownNow()
        }

        // Concurrent coroutine prewarm across multiple Dispatchers.Default workers.
        cache.clearAll()
        val keys = (0 until 32).map { idx ->
            val text = "## 消息 #$idx\n\n正文第 $idx 条。\n\n- 列表 $idx"
            MarkdownKey(raw = text, effective = text, allowAttachments = idx % 2 == 0)
        }
        (keys + keys).map { key ->
            async(Dispatchers.Default) {
                cache.prewarm(key) { slice -> "ok:${key.allowAttachments}:$slice" }
            }
        }.awaitAll()

        val parseCalls = AtomicInteger(0)
        for (key in keys) {
            val doc = cache.document(key, streaming = false) {
                parseCalls.incrementAndGet()
                "unexpected"
            }
            assertEquals(3, doc.size)
        }
        assertEquals("Every prewarmed document must hit with 0 extra parses", 0, parseCalls.get())
    }

    @Test fun boundedLruEnforcesMaxEntriesAndMaxBytes() {
        val entryLimited = MarkdownDocumentCache<String>(maxEntries = 2, maxBytes = 64L * 1024)
        val keys = (0 until 4).map { idx ->
            val text = "Block $idx"
            MarkdownKey(text, text, allowAttachments = false)
        }
        for (key in keys) {
            entryLimited.document(key, streaming = false) { "v:$it" }
        }
        val stats = entryLimited.statsSnapshot()
        assertEquals(2, stats.finalizedEntries)
        assertFalse(entryLimited.containsFinalized(keys[0]))
        assertFalse(entryLimited.containsFinalized(keys[1]))
        assertTrue(entryLimited.containsFinalized(keys[2]))
        assertTrue(entryLimited.containsFinalized(keys[3]))

        // Byte budget evicts both finalized and block caches and refuses oversized single entries.
        val byteLimited = MarkdownDocumentCache<String>(maxEntries = 100, maxBytes = 100L)
        val parseCalls = AtomicInteger(0)
        val smallA = "A".repeat(20) // 40 bytes
        val smallB = "B".repeat(20) // 40 bytes
        val smallC = "C".repeat(20) // 40 bytes -> evicts smallA (40+40+40 > 100)
        val oversized = "X".repeat(80) // 160 bytes > 100 -> must not be stored or evict B/C

        for (text in listOf(smallA, smallB, smallC)) {
            val key = MarkdownKey(text, text, false)
            byteLimited.document(key, streaming = false) {
                parseCalls.incrementAndGet()
                it
            }
        }
        val afterSmall = byteLimited.statsSnapshot()
        assertTrue(afterSmall.finalizedBytes <= 100L)
        assertTrue(afterSmall.blockBytes <= 100L)
        assertFalse(byteLimited.containsFinalized(MarkdownKey(smallA, smallA, false)))

        val oversizedKey = MarkdownKey(oversized, oversized, false)
        byteLimited.document(oversizedKey, streaming = false) { it }
        assertFalse(byteLimited.containsFinalized(oversizedKey))
        assertTrue(byteLimited.containsFinalized(MarkdownKey(smallC, smallC, false)))

        // Requesting evicted smallA must re-parse because both finalized and block caches evicted it.
        val beforeReparse = parseCalls.get()
        byteLimited.document(MarkdownKey(smallA, smallA, false), streaming = false) {
            parseCalls.incrementAndGet()
            it
        }
        assertEquals(1, parseCalls.get() - beforeReparse)
    }

    @Test fun b7PrewarmEnforcesBudgetBeforeNormalizeAndParseAndBoundsCacheHits() = runBlocking {
        fun textItem(id: String, text: String) = ItemInfo(
            id = id,
            role = ItemRole.ASSISTANT,
            blocks = listOf(BlockInfo.Text(text)),
            intermediate = false,
            origin = null,
        )

        // 1. A single 200,000-char run MUST be skipped BEFORE normalization and BEFORE parsing (0 calls, no truncation).
        val cache1 = MarkdownDocumentCache<String>(maxEntries = 32, maxBytes = 2L * 1024 * 1024)
        val normalizeCalls1 = AtomicInteger(0)
        val parseCalls1 = AtomicInteger(0)
        val oversizedItem = textItem("huge", "a".repeat(200_000))

        val outcome1 = runBoundedPrewarm(
            items = listOf(oversizedItem),
            buildKey = { markdown, allowAttachments ->
                normalizeCalls1.incrementAndGet()
                val raw = normalizeCjkStrong(markdown)
                MarkdownKey(raw = raw, effective = raw, allowAttachments = allowAttachments)
            },
            prewarmKey = { key ->
                if (cache1.containsFinalized(key)) return@runBoundedPrewarm false
                cache1.prewarm(key) { slice ->
                    parseCalls1.incrementAndGet()
                    slice
                }
                true
            },
        )
        assertEquals("Oversized 200k run must trigger 0 normalizations", 0, normalizeCalls1.get())
        assertEquals("Oversized 200k run must trigger 0 parses", 0, parseCalls1.get())
        assertEquals(0, outcome1.warmedRuns)
        assertEquals(0, outcome1.warmedChars)
        assertEquals(1, outcome1.skippedOversizedRuns)
        assertEquals(0, cache1.statsSnapshot().finalizedEntries)

        // 2. Oversized 200k run followed by a normal run: oversized skipped, normal warmed;
        //    subsequent runs that would push total over MAX_PREWARM_CHARS are skipped before normalize/parse.
        val cache2 = MarkdownDocumentCache<String>(maxEntries = 32, maxBytes = 2L * 1024 * 1024)
        val normalizeCalls2 = AtomicInteger(0)
        val parsedCharTotal2 = AtomicInteger(0)
        val items2 = listOf(
            textItem("huge-0", "x".repeat(200_000)),
            textItem("med-1", "a".repeat(50_000)),
            textItem("med-2", "b".repeat(50_000)),
            textItem("med-3", "c".repeat(50_000)), // 50k > remaining 28k -> skipped before normalize/parse
            textItem("small-4", "d".repeat(20_000)), // 20k <= remaining 28k -> warmed (total 120k <= 128k)
        )
        val outcome2 = runBoundedPrewarm(
            items = items2,
            buildKey = { markdown, allowAttachments ->
                normalizeCalls2.incrementAndGet()
                val raw = normalizeCjkStrong(markdown)
                MarkdownKey(raw = raw, effective = raw, allowAttachments = allowAttachments)
            },
            prewarmKey = { key ->
                if (cache2.containsFinalized(key)) return@runBoundedPrewarm false
                cache2.prewarm(key) { slice ->
                    parsedCharTotal2.addAndGet(slice.length)
                    slice
                }
                true
            },
        )
        assertEquals(3, normalizeCalls2.get())
        assertEquals(3, outcome2.warmedRuns)
        assertEquals(120_000, outcome2.warmedChars)
        assertTrue(outcome2.warmedChars <= MAX_PREWARM_CHARS)
        assertEquals(120_000, parsedCharTotal2.get())
        assertEquals(2, outcome2.skippedOversizedRuns)

        // 3. CJK expansion that crosses remaining budget after normalization is skipped before parse (no truncation).
        val cjkBoundary = "**已经完成。**Kite**结论：**x" // length 21, expands by +2 spaces -> 23 > 21
        val smallBudget = PrewarmBudget(
            maxWarmedRuns = 8,
            maxWarmedChars = cjkBoundary.length,
            maxScannedRuns = 16,
            maxScannedChars = 64,
        )
        assertEquals(21, cjkBoundary.length)
        assertTrue(normalizeCjkStrong(cjkBoundary).length > smallBudget.maxWarmedChars)
        val parseCalls3 = AtomicInteger(0)
        val outcome3 = runBoundedPrewarm(
            items = listOf(textItem("cjk-edge", cjkBoundary)),
            budget = smallBudget,
            buildKey = { markdown, allowAttachments ->
                val raw = normalizeCjkStrong(markdown)
                MarkdownKey(raw = raw, effective = raw, allowAttachments = allowAttachments)
            },
            prewarmKey = {
                parseCalls3.incrementAndGet()
                true
            },
        )
        assertEquals(0, parseCalls3.get())
        assertEquals(0, outcome3.warmedRuns)
        assertEquals(1, outcome3.skippedOversizedRuns)

        // 4. 100% cache-hit scenario MUST stay strictly bounded by traversal limits (`maxScannedRuns` and `maxScannedChars`).
        val manyCachedItems = (0 until 200).map { idx -> textItem("hit-$idx", "Cached item #$idx") }
        val hitKeyBuilds = AtomicInteger(0)
        val hitPrewarmChecks = AtomicInteger(0)
        val hitOutcome = runBoundedPrewarm(
            items = manyCachedItems,
            buildKey = { markdown, allowAttachments ->
                hitKeyBuilds.incrementAndGet()
                MarkdownKey(raw = markdown, effective = markdown, allowAttachments = allowAttachments)
            },
            prewarmKey = {
                hitPrewarmChecks.incrementAndGet()
                false // simulate 100% cache hit
            },
        )
        assertEquals(MAX_PREWARM_SCANNED_RUNS, hitOutcome.scannedRuns)
        assertEquals(MAX_PREWARM_SCANNED_RUNS, hitOutcome.cacheHitRuns)
        assertEquals(MAX_PREWARM_SCANNED_RUNS, hitKeyBuilds.get())
        assertEquals(MAX_PREWARM_SCANNED_RUNS, hitPrewarmChecks.get())
        assertEquals(0, hitOutcome.warmedRuns)

        // Large 100% cache-hit burst bounded by maxScannedChars before scanning all runs.
        val largeCachedItems = (0 until 20).map { idx -> textItem("large-hit-$idx", "L$idx:" + "z".repeat(49_990)) }
        val largeHitBuilds = AtomicInteger(0)
        val largeHitOutcome = runBoundedPrewarm(
            items = largeCachedItems,
            buildKey = { markdown, allowAttachments ->
                largeHitBuilds.incrementAndGet()
                MarkdownKey(raw = markdown, effective = markdown, allowAttachments = allowAttachments)
            },
            prewarmKey = { false },
        )
        assertTrue("Large cache-hit burst must stop well before all 20 items", largeHitBuilds.get() <= 5)
        assertTrue(largeHitOutcome.scannedChars <= MAX_PREWARM_SCANNED_CHARS)

        // 5. B-7 R2: Huge USER message (both plain and global-instructions-prefixed) skips in O(1) without copying/normalizing.
        val hugeUserPlain = ItemInfo(
            id = "huge-user-plain",
            role = ItemRole.USER,
            blocks = listOf(BlockInfo.Text("u".repeat(500_000))),
            intermediate = false,
            origin = null,
        )
        val hugeUserGlobal = ItemInfo(
            id = "huge-user-global",
            role = ItemRole.USER,
            blocks = listOf(BlockInfo.Text("# AGENTS.md instructions\n<INSTRUCTIONS>\n" + "g".repeat(500_000) + "\n</INSTRUCTIONS>")),
            intermediate = false,
            origin = null,
        )
        val hugeUserBlank = ItemInfo(
            id = "huge-user-blank",
            role = ItemRole.USER,
            blocks = listOf(BlockInfo.Text(" ".repeat(500_000) + "tail")),
            intermediate = false,
            origin = null,
        )
        val hugeUserBuilds = AtomicInteger(0)
        val hugeUserOutcome = runBoundedPrewarm(
            items = listOf(hugeUserPlain, hugeUserGlobal, hugeUserBlank),
            buildKey = { markdown, allowAttachments ->
                hugeUserBuilds.incrementAndGet()
                MarkdownKey(markdown, markdown, allowAttachments)
            },
            prewarmKey = { true },
        )
        assertEquals(0, hugeUserBuilds.get())
        assertEquals(0, hugeUserOutcome.warmedRuns)
        assertEquals(3, hugeUserOutcome.skippedOversizedRuns)
        assertEquals(3, hugeUserOutcome.scannedBlocks)
        assertEquals(0, hugeUserOutcome.scannedChars)

        // Normal Codex global instructions USER envelope (< 128k) is still recognized and skipped cleanly.
        val realGlobalUser = ItemInfo(
            id = "real-global-user",
            role = ItemRole.USER,
            blocks = listOf(BlockInfo.Text("# AGENTS.md instructions\n\n<INSTRUCTIONS>\nRules\n</INSTRUCTIONS>")),
            intermediate = false,
            origin = null,
        )
        val realGlobalBuilds = AtomicInteger(0)
        val realGlobalOutcome = runBoundedPrewarm(
            items = listOf(realGlobalUser),
            buildKey = { markdown, allowAttachments ->
                realGlobalBuilds.incrementAndGet()
                MarkdownKey(markdown, markdown, allowAttachments)
            },
            prewarmKey = { true },
        )
        assertEquals(0, realGlobalBuilds.get())
        assertEquals(0, realGlobalOutcome.warmedRuns)

        // 6. B-7 R2: Single ASSISTANT message with 10,000 consecutive Text blocks stays bounded (never walks 10,000 blocks).
        val tenThousandTexts = ItemInfo(
            id = "assistant-10k-texts",
            role = ItemRole.ASSISTANT,
            blocks = List(10_000) { idx -> BlockInfo.Text("Block #$idx") },
            intermediate = false,
            origin = null,
        )
        val multiBlockBuilds = AtomicInteger(0)
        val multiBlockOutcome = runBoundedPrewarm(
            items = listOf(tenThousandTexts),
            buildKey = { markdown, allowAttachments ->
                multiBlockBuilds.incrementAndGet()
                MarkdownKey(markdown, markdown, allowAttachments)
            },
            prewarmKey = { false }, // 100% cache hit so scannedRuns cap is exercised
        )
        assertEquals(MAX_PREWARM_SCANNED_RUNS, multiBlockOutcome.scannedRuns)
        assertEquals(MAX_PREWARM_SCANNED_RUNS, multiBlockOutcome.scannedBlocks)
        assertEquals(MAX_PREWARM_SCANNED_RUNS, multiBlockBuilds.get())

        // 7. B-7 R2: Non-candidate blocks (SkillContext & non-inline image attachments) consume run/block traversal budgets.
        val tenThousandNonCandidates = ItemInfo(
            id = "assistant-10k-non-candidates",
            role = ItemRole.ASSISTANT,
            blocks = List(10_000) { idx ->
                if (idx % 2 == 0) {
                    BlockInfo.SkillContext("s$idx", "/skills/s$idx/SKILL.md", "b$idx")
                } else {
                    BlockInfo.Attachment(AttachmentInfo(id = "img-$idx", name = "p$idx.png", mime = "image/png", size = 100uL, generatedImage = false))
                }
            },
            intermediate = false,
            origin = null,
        )
        val nonCandidateOutcome = runBoundedPrewarm(
            items = listOf(tenThousandNonCandidates),
            buildKey = { markdown, allowAttachments -> MarkdownKey(markdown, markdown, allowAttachments) },
            prewarmKey = { true },
        )
        assertEquals(MAX_PREWARM_SCANNED_RUNS, nonCandidateOutcome.scannedRuns)
        assertTrue(nonCandidateOutcome.scannedBlocks <= PrewarmBudget().maxScannedBlocks)
        assertEquals(0, nonCandidateOutcome.warmedRuns)

        // 8. B-7 R2: Blank text bursts consume scannedChars/scannedRuns before skipping.
        val blankBurstItems = List(50) { idx -> textItem("blank-$idx", " ".repeat(60_000)) }
        val blankOutcome = runBoundedPrewarm(
            items = blankBurstItems,
            buildKey = { markdown, allowAttachments -> MarkdownKey(markdown, markdown, allowAttachments) },
            prewarmKey = { true },
        )
        assertTrue("Blank burst must stop once scannedChars reaches budget: $blankOutcome", blankOutcome.scannedRuns <= 5)
        assertTrue(blankOutcome.scannedChars <= MAX_PREWARM_SCANNED_CHARS)
        assertTrue(blankOutcome.scannedChars >= 240_000)
        assertEquals(0, blankOutcome.warmedRuns)

        // 9. B-7 R2: Single ASSISTANT message with 10,000 consecutive inline file attachments stops at block budget.
        val tenThousandInlineFiles = ItemInfo(
            id = "assistant-10k-inline-files",
            role = ItemRole.ASSISTANT,
            blocks = List(10_000) { idx ->
                BlockInfo.Attachment(AttachmentInfo(id = "f-$idx", name = "doc-$idx.txt", mime = "text/plain", size = 12uL, generatedImage = false))
            },
            intermediate = false,
            origin = null,
        )
        val inlineFilesBuilds = AtomicInteger(0)
        val inlineFilesOutcome = runBoundedPrewarm(
            items = listOf(tenThousandInlineFiles),
            buildKey = { markdown, allowAttachments ->
                inlineFilesBuilds.incrementAndGet()
                MarkdownKey(markdown, markdown, allowAttachments)
            },
            prewarmKey = { true },
        )
        assertEquals(0, inlineFilesBuilds.get())
        assertTrue(inlineFilesOutcome.scannedBlocks <= PrewarmBudget().maxScannedBlocks)
        assertEquals(0, inlineFilesOutcome.warmedRuns)

        // 10. B-7 R3: Verify `inlineAttachmentMarkdownLength` matches `inlineFileMarkdown` exact emitted length.
        val sampleAttachments = listOf(
            BlockInfo.Attachment(AttachmentInfo("a0", "a.txt", "text/plain", 1uL, false)),
            BlockInfo.Attachment(AttachmentInfo("a1", "file[1](2)_a.b-c!.md", "text/markdown", 1uL, false)),
            BlockInfo.Attachment(AttachmentInfo("a2", "中文\n换行\r名.log", "text/plain", 1uL, false)),
        ) + (3..12).map { idx ->
            BlockInfo.Attachment(AttachmentInfo("a$idx", "doc_$idx.txt", "text/plain", 1uL, false))
        }
        var computedLen = 0
        sampleAttachments.forEachIndexed { idx, block ->
            computedLen += inlineAttachmentMarkdownLength(block.file.name, idx, previousFile = idx > 0)
        }
        assertEquals(inlineFileMarkdown(sampleAttachments).length, computedLen)

        // 11. B-7 R3: 64 mixed Text(127,990) + inline Attachment runs exceed 128k once formatted and must
        //     be rejected BEFORE `inlineFileMarkdown` copies 8.19 MB, with attachment metadata charged.
        val mixedOversizedItems = List(MAX_PREWARM_SCANNED_RUNS) { idx ->
            ItemInfo(
                id = "mixed-over-$idx",
                role = ItemRole.ASSISTANT,
                blocks = listOf(
                    BlockInfo.Text("a".repeat(127_990)),
                    BlockInfo.Attachment(AttachmentInfo("att-$idx", "a.txt", "text/plain", 12uL, false)),
                ),
                intermediate = false,
                origin = null,
            )
        }
        val mixedOversizedBuilds = AtomicInteger(0)
        val mixedOversizedOutcome = runBoundedPrewarm(
            items = mixedOversizedItems,
            buildKey = { markdown, allowAttachments ->
                mixedOversizedBuilds.incrementAndGet()
                MarkdownKey(markdown, markdown, allowAttachments)
            },
            prewarmKey = { true },
        )
        assertEquals(0, mixedOversizedBuilds.get())
        assertEquals(0, mixedOversizedOutcome.warmedRuns)
        assertEquals(MAX_PREWARM_SCANNED_RUNS, mixedOversizedOutcome.skippedOversizedRuns)
        assertTrue("Attachment metadata must be charged to scannedChars", mixedOversizedOutcome.scannedChars >= MAX_PREWARM_SCANNED_RUNS * 15)
        assertTrue(mixedOversizedOutcome.scannedChars <= MAX_PREWARM_SCANNED_CHARS)

        // Punctuation-escaped attachment filename pushing total over 128k is also rejected before copy.
        val escapedOversizedItem = ItemInfo(
            id = "escaped-over",
            role = ItemRole.ASSISTANT,
            blocks = listOf(
                BlockInfo.Text("a".repeat(127_968)),
                BlockInfo.Attachment(AttachmentInfo("att-esc", "a.b.c.d.e.txt", "text/plain", 12uL, false)),
            ),
            intermediate = false,
            origin = null,
        )
        val escapedBuilds = AtomicInteger(0)
        val escapedOutcome = runBoundedPrewarm(
            items = listOf(escapedOversizedItem),
            buildKey = { markdown, allowAttachments ->
                escapedBuilds.incrementAndGet()
                MarkdownKey(markdown, markdown, allowAttachments)
            },
            prewarmKey = { true },
        )
        assertEquals(0, escapedBuilds.get())
        assertEquals(1, escapedOutcome.skippedOversizedRuns)

        // 12. B-7 R3: Oversized attachment MIME/name metadata (inline or non-inline) stops at `maxScannedChars`
        //     before scanning megabytes through `attachmentPreviewKind`.
        val giantMetaItems = List(64) { idx ->
            ItemInfo(
                id = "giant-meta-$idx",
                role = ItemRole.ASSISTANT,
                blocks = listOf(
                    BlockInfo.Attachment(
                        AttachmentInfo(
                            id = "gm-$idx",
                            name = "n".repeat(100_000) + ".png",
                            mime = "image/png;" + "m".repeat(100_000),
                            size = 10uL,
                            generatedImage = false,
                        ),
                    ),
                ),
                intermediate = false,
                origin = null,
            )
        }
        val giantMetaOutcome = runBoundedPrewarm(
            items = giantMetaItems,
            buildKey = { markdown, allowAttachments -> MarkdownKey(markdown, markdown, allowAttachments) },
            prewarmKey = { true },
        )
        assertTrue("Giant attachment metadata must stop early at scan char budget: $giantMetaOutcome", giantMetaOutcome.scannedRuns <= 2)
        assertTrue(giantMetaOutcome.scannedChars <= MAX_PREWARM_SCANNED_CHARS)
        assertEquals(0, giantMetaOutcome.warmedRuns)

        // 13. B-7 R4: Trailing blank text after non-inline media MUST be charged immediately during
        //     lookahead so 32 items of [a.png, Text(" ".repeat(200_000))] stop at `maxScannedChars`
        //     instead of scanning 6.4M chars uncharged.
        val mediaTrailingBlankItems = List(32) { idx ->
            ItemInfo(
                id = "media-blank-$idx",
                role = ItemRole.ASSISTANT,
                blocks = listOf(
                    BlockInfo.Attachment(AttachmentInfo("img-$idx", "a.png", "image/png", 10uL, false)),
                    BlockInfo.Text(" ".repeat(200_000)),
                ),
                intermediate = false,
                origin = null,
            )
        }
        val mediaBlankOutcome = runBoundedPrewarm(
            items = mediaTrailingBlankItems,
            buildKey = { markdown, allowAttachments -> MarkdownKey(markdown, markdown, allowAttachments) },
            prewarmKey = { true },
        )
        assertTrue("Trailing blank lookahead must stop by item 2: $mediaBlankOutcome", mediaBlankOutcome.scannedRuns <= 2)
        assertEquals(MAX_PREWARM_SCANNED_CHARS, mediaBlankOutcome.scannedChars)
        assertEquals(0, mediaBlankOutcome.warmedRuns)

        // 14. B-7 R4: Media lookahead followed by a second giant-metadata media attachment must share
        //     the SAME remaining scan char budget (200k blank + 100k metadata > 256k -> stop before
        //     classifying the second attachment and keep scannedChars <= maxScannedChars).
        val mediaBlankGiantItem = ItemInfo(
            id = "media-blank-giant",
            role = ItemRole.ASSISTANT,
            blocks = listOf(
                BlockInfo.Attachment(AttachmentInfo("img-0", "a.png", "image/png", 10uL, false)),
                BlockInfo.Text(" ".repeat(200_000)),
                BlockInfo.Attachment(AttachmentInfo("img-1", "n".repeat(100_000) + ".png", "image/png", 10uL, false)),
            ),
            intermediate = false,
            origin = null,
        )
        val mediaBlankGiantOutcome = runBoundedPrewarm(
            items = listOf(mediaBlankGiantItem),
            buildKey = { markdown, allowAttachments -> MarkdownKey(markdown, markdown, allowAttachments) },
            prewarmKey = { true },
        )
        assertTrue(
            "Combined blank lookahead + attachment metadata must not exceed maxScannedChars: $mediaBlankGiantOutcome",
            mediaBlankGiantOutcome.scannedChars <= MAX_PREWARM_SCANNED_CHARS,
        )
        assertTrue(mediaBlankGiantOutcome.scannedChars >= 200_014)
        assertEquals(0, mediaBlankGiantOutcome.warmedRuns)

        // 15. B-7 R4: Normalization expansion (`**中文。**x` 8 -> 9 chars) must also respect remaining
        //     `maxScannedChars` budget (two 127,996-char blanks leave 8 chars -> expansion to 9 must
        //     stop without exceeding maxScannedChars or warming the run).
        val normExpansionItems = listOf(
            textItem("blank-a", " ".repeat(127_996)),
            textItem("blank-b", " ".repeat(127_996)),
            textItem("cjk-expand", "**中文。**x"),
        )
        val normExpansionPrewarms = AtomicInteger(0)
        val normExpansionOutcome = runBoundedPrewarm(
            items = normExpansionItems,
            buildKey = { markdown, allowAttachments ->
                val raw = normalizeCjkStrong(markdown)
                MarkdownKey(raw = raw, effective = raw, allowAttachments = allowAttachments)
            },
            prewarmKey = {
                normExpansionPrewarms.incrementAndGet()
                true
            },
        )
        assertEquals(0, normExpansionPrewarms.get())
        assertEquals(0, normExpansionOutcome.warmedRuns)
        assertEquals(1, normExpansionOutcome.skippedOversizedRuns)
        assertTrue(
            "Normalization expansion must never push scannedChars above maxScannedChars: $normExpansionOutcome",
            normExpansionOutcome.scannedChars <= MAX_PREWARM_SCANNED_CHARS,
        )
    }

    // --- Helpers -------------------------------------------------------------

    private fun serializeNode(node: Node, allowAttachments: Boolean): String {
        val children = buildList {
            var child = node.firstChild
            while (child != null) {
                add(serializeNode(child, allowAttachments))
                child = child.next
            }
        }
        return when (node) {
            is org.commonmark.node.Document -> children.joinToString("\n")
            is Heading -> "H${node.level}[${children.joinToString("")}]"
            is Paragraph -> "P[${children.joinToString("")}]"
            is FencedCodeBlock -> "FC(${node.info}:${node.literal})"
            is IndentedCodeBlock -> "IC(${node.literal})"
            is Code -> "C(${node.literal})"
            is Text -> node.literal
            is Link -> {
                val label = children.joinToString("")
                when {
                    allowAttachments && node.destination.startsWith("kite-attachment:") ->
                        "ATTACH(${node.destination}:$label)"
                    node.destination.startsWith("https://") || node.destination.startsWith("http://") ->
                        "URL(${node.destination}:$label)"
                    else -> label
                }
            }
            else -> "${node.javaClass.simpleName}[${children.joinToString(",")}]"
        }
    }

    private fun buildLongMultiSectionReply(): String = (1..12).joinToString("\n\n") { idx ->
        """
        ## 第 $idx 节：长对话增量 Markdown 渲染 🚀

        **结论：**第 $idx 节总结了块边界切分、三级缓存隔离与并发预热策略，详见 [运行日志 $idx](kite-attachment:$idx) 与 [规范说明](https://example.com/spec/$idx)。

        - [x] 已验证第 $idx 节冻结前缀块复用
        - [ ] 待复核第 $idx 节长列表滚动
        - 保留 `inline_code_$idx` 与 **已验证。**Kite 边界行为

        > 引用摘要 #$idx：未闭合围栏与表格留在 `openTail`，其余块直接命中缓存。

        ```kotlin
        fun handleDelta$idx(prefixLen: Int, tailLen: Int): Int {
            // Keep frozen blocks cached across streaming frames.
            return prefixLen + tailLen
        }
        ```

        | 阶段 | 范围 | 复杂度 |
        | :--- | :---: | ---: |
        | 切分 #$idx | 顶层块 | `O(N)` |
        | 解析 #$idx | 变化尾部 | **O(tail)** |
        """.trimIndent()
    }
}
