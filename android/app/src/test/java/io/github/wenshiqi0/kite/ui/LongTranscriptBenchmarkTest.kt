package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.ActivityKind
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ConversationDeltaInfo
import io.github.wenshiqi0.kite.core.ConversationEditInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.ToolInfo
import io.github.wenshiqi0.kite.core.ToolPhase
import java.util.Locale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import org.commonmark.ext.gfm.strikethrough.StrikethroughExtension
import org.commonmark.ext.gfm.tables.TableBlock
import org.commonmark.ext.gfm.tables.TableCell
import org.commonmark.ext.gfm.tables.TableRow
import org.commonmark.ext.gfm.tables.TablesExtension
import org.commonmark.node.Code
import org.commonmark.node.Document
import org.commonmark.node.FencedCodeBlock
import org.commonmark.node.Heading
import org.commonmark.node.IndentedCodeBlock
import org.commonmark.node.Link
import org.commonmark.node.ListItem
import org.commonmark.node.Node
import org.commonmark.node.Paragraph
import org.commonmark.node.Text
import org.commonmark.parser.Parser
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Standardized 5k/20k host-JVM long-transcript benchmarks aligned with `docs/testing.md`
 * and `docs/testing/long-transcript.md`. Emits structured `[KITE-BENCH]` records with
 * `platform=android scope=jvm` without fabricating native UI/draw metrics.
 */
class LongTranscriptBenchmarkTest {

    private val commonMarkParser: Parser = Parser.builder()
        .extensions(listOf(TablesExtension.create(), StrikethroughExtension.create()))
        .build()

    @Test
    fun syntheticTranscriptGeneratorIsDeterministicAndCoversAllRoles() {
        val first = SyntheticTranscript.makeItems(count = 1_000)
        val second = SyntheticTranscript.makeItems(count = 1_000)
        assertEquals("Fixed-seed synthetic transcript must be deterministic", first, second)

        val roles = first.mapTo(HashSet()) { it.role }
        assertTrue(ItemRole.USER in roles)
        assertTrue(ItemRole.ASSISTANT in roles)
        assertTrue(ItemRole.TOOL in roles)
        assertTrue(ItemRole.ERROR in roles)

        val entries = chatEntries(first)
        assertTrue("Consecutive tool calls must collapse into work groups", entries.size < first.size)
        assertTrue(entries.any { it is ChatEntry.Work && it.calls.size == 3 })

        val exact5k = SyntheticTranscript.makeItemsForExactRows(5_000)
        val exact5kRows = chatEntries(exact5k)
        assertEquals(5_000, exact5kRows.size)
        assertEquals("message:bench-latest-row", exact5kRows.last().key)
    }

    // --- Scenario 1: 20k Timeline Projection, Apply, and Lookup/Anchor Model ---

    @Test
    fun benchmarkStress20kOpenAndTimelineJvm() {
        val targetRows = 20_000
        val items = SyntheticTranscript.makeItemsForExactRows(targetRows)

        val timeline = ChatTimelineState()
        timeline.prepareContext("bench/20k-open")
        val delta = ConversationDeltaInfo(
            context = "bench/20k-open",
            revision = 1uL,
            reset = true,
            edits = listOf(ConversationEditInfo(0uL, 0uL, items)),
        )

        val timelineStartNs = System.nanoTime()
        timeline.apply(delta)
        val timelineMs = (System.nanoTime() - timelineStartNs) / 1_000_000.0

        assertEquals(targetRows, timeline.rows.size)
        assertEquals("message:bench-latest-row", timeline.rows.last().key)

        // Benchmark rowIndexOf + resolveAnchor across 200 evenly sampled rows (head, work groups, tail).
        val sampleCount = 200
        val sampleIndices = (0 until sampleCount).map { idx ->
            ((idx.toLong() * (targetRows - 1)) / (sampleCount - 1)).toInt()
        }
        val sampleKeys = sampleIndices.map { timeline.rows[it].key }
        val lookupSamplesMs = ArrayList<Double>(sampleCount)
        val beforePaddingPx = 30
        var anchorErrors = 0

        for (i in 0 until sampleCount) {
            val expectedIndex = sampleIndices[i]
            val key = sampleKeys[i]
            val signedYPx = (i % 7) * 17 - 34 // exercises negative, zero, and positive yPx

            val startNs = System.nanoTime()
            val resolvedIndex = timeline.rowIndexOf(key)
            val placement = resolveAnchor(
                anchor = ChatAnchor(key, signedYPx),
                rowIndex = resolvedIndex,
                leadingRows = 1,
                beforePaddingPx = beforePaddingPx,
            )
            val elapsedMs = (System.nanoTime() - startNs) / 1_000_000.0
            lookupSamplesMs.add(elapsedMs)

            if (resolvedIndex != expectedIndex || placement == null) {
                anchorErrors++
            } else {
                val expectedListIndex = 1 + expectedIndex
                val roundTripYPx = itemTopPx(-placement.scrollOffset, -beforePaddingPx)
                if (placement.index != expectedListIndex || roundTripYPx != signedYPx) {
                    anchorErrors++
                }
            }
        }

        assertEquals("Expected zero anchor/lookup errors across 20k rows", 0, anchorErrors)
        val lookupP50 = ChatPerformanceStats.percentile(lookupSamplesMs, 0.50)
        val lookupP95 = ChatPerformanceStats.percentile(lookupSamplesMs, 0.95)
        val heapMiB = ChatPerformanceStats.readRuntimeHeapMiB()

        val fields = buildList {
            add("stage=timeline_and_lookup")
            add("items=${items.size}")
            add("rows=${timeline.rows.size}")
            add(String.format(Locale.ROOT, "timeline_ms=%.2f", timelineMs))
            add(String.format(Locale.ROOT, "lookup_p50_ms=%.4f", lookupP50))
            add(String.format(Locale.ROOT, "lookup_p95_ms=%.4f", lookupP95))
            add("anchor_errors=$anchorErrors")
            heapMiB?.let { add(String.format(Locale.ROOT, "heap_mib=%.1f", it)) }
        }
        emitBenchReport("stress_20k_open_and_timeline", fields)
    }

    // --- Scenario 2: 5k History Prepend (10 Batches) + Cross-Page Zero-Net Merge + Anchor Model ---

    @Test
    fun benchmarkHistoryPrepend5kAnchorJvm() {
        val totalRows = 5_000
        val initialTailRows = 300
        val batchCount = 10
        val batchSize = (totalRows - initialTailRows) / batchCount // 470 folded rows per batch

        val fullEntries = chatEntries(SyntheticTranscript.makeItemsForExactRows(totalRows))
        assertEquals(totalRows, fullEntries.size)

        val context = "bench/prepend-5k"
        val timeline = ChatTimelineState()
        timeline.prepareContext(context)

        var currentStart = totalRows - initialTailRows
        val initialItems = SyntheticTranscript.expandEntriesToItems(fullEntries.subList(currentStart, totalRows))
        timeline.apply(
            ConversationDeltaInfo(
                context = context,
                revision = 1uL,
                reset = true,
                edits = listOf(ConversationEditInfo(0uL, 0uL, initialItems)),
            ),
        )
        assertEquals(initialTailRows, timeline.rows.size)

        val beforePaddingPx = 30
        val viewportStartOffset = -beforePaddingPx
        val batchDurationsMs = ArrayList<Double>(batchCount)
        var anchorErrors = 0
        var revision = 2uL
        val tracker = ChatAnchorTracker()

        for (batch in 0 until batchCount) {
            val isFinalBatch = batch == batchCount - 1
            val leadingBefore = 1
            val leadingAfter = if (isFinalBatch) 0 else 1
            val nextStart = if (isFinalBatch) 0 else maxOf(0, currentStart - batchSize)
            val pageEntries = fullEntries.subList(nextStart, currentStart)
            val pageItems = SyntheticTranscript.expandEntriesToItems(pageEntries)

            val oldHeadEntry = timeline.rows.first()
            val oldTailEntry = timeline.rows.last()
            val anchorYPx = if (batch % 2 == 0) -18 else 42
            val visibleBefore = listOf(
                VisibleChatItem(index = 0, key = "history:older", offset = -120, size = 90),
                VisibleChatItem(
                    index = leadingBefore,
                    key = oldHeadEntry.key,
                    offset = viewportStartOffset + anchorYPx,
                    size = 140,
                ),
            )
            val captured = tracker.capture(visibleBefore, viewportStartOffset, timeline::rowIndexOf)
            assertEquals(ChatAnchor(oldHeadEntry.key, anchorYPx), captured)

            val baseVersion = timeline.version
            val delta = ConversationDeltaInfo(
                context = context,
                revision = revision,
                reset = false,
                edits = listOf(ConversationEditInfo(0uL, 0uL, pageItems)),
            )
            revision += 1uL

            val startNs = System.nanoTime()
            timeline.apply(delta)
            val placement = tracker.consumeCorrection(
                rowIndexOf = timeline::rowIndexOf,
                leadingRows = leadingAfter,
                beforePaddingPx = beforePaddingPx,
                visibleItems = visibleBefore,
                viewportStartOffset = viewportStartOffset,
            )
            val elapsedMs = (System.nanoTime() - startNs) / 1_000_000.0
            batchDurationsMs.add(elapsedMs)

            // Verify fast-path projection (only new page items projected) & object identity retention.
            assertEquals("Prepend batch $batch must project only newly prepended items", pageItems.size, timeline.lastProjectedItemCount)
            assertSame("Tail row object identity must survive prepend batch $batch", oldTailEntry, timeline.rows.last())
            val expectedRowIndex = timeline.rowIndexOf(oldHeadEntry.key)
            val expectedListIndex = expectedRowIndex?.let { leadingAfter + it }
            if (expectedRowIndex == null || placement == null || placement.index != expectedListIndex) {
                anchorErrors++
            } else {
                val afterYPx = itemTopPx(-placement.scrollOffset, viewportStartOffset)
                if (afterYPx != anchorYPx) {
                    anchorErrors++
                }
            }

            // Confirm prepended attribution is non-empty for every batch.
            val snap = timeline.snapshotSince(baseVersion)
            assertFalse(snap.change.reset)
            assertEquals(pageItems.size, snap.change.prepended.size)
            currentStart = nextStart
        }

        assertEquals(0, currentStart)
        assertEquals(totalRows, timeline.rows.size)

        // Verify cross-page boundary tool-group merge with 0 net added rows preserves work:c identity & attribution.
        val boundaryTimeline = ChatTimelineState()
        val boundaryCtx = "bench/boundary-merge"
        boundaryTimeline.prepareContext(boundaryCtx)
        val baseTool = ToolInfo(
            kind = ActivityKind.RUN,
            intent = "boundary",
            target = null,
            detail = null,
            phase = ToolPhase.COMPLETED,
            waitsFor = null,
            hidden = false,
            name = "exec_command",
            arguments = "{}",
            output = "ok",
            complete = true,
            failed = false,
            computer = false,
        )
        fun toolItem(id: String) = ItemInfo(id, ItemRole.TOOL, listOf(BlockInfo.Tool(baseTool)), false, null)
        boundaryTimeline.apply(
            ConversationDeltaInfo(
                context = boundaryCtx,
                revision = 1uL,
                reset = true,
                edits = listOf(ConversationEditInfo(0uL, 0uL, listOf(toolItem("c"), toolItem("d")))),
            ),
        )
        val boundaryBase = boundaryTimeline.version
        val boundaryRowCountBefore = boundaryTimeline.rows.size
        boundaryTimeline.apply(
            ConversationDeltaInfo(
                context = boundaryCtx,
                revision = 2uL,
                reset = false,
                edits = listOf(ConversationEditInfo(0uL, 0uL, listOf(toolItem("a"), toolItem("b")))),
            ),
        )
        assertEquals("Boundary merge must add 0 net rows", boundaryRowCountBefore, boundaryTimeline.rows.size)
        assertEquals(listOf("work:c"), boundaryTimeline.rows.map { it.key })
        assertEquals(listOf("a", "b", "c", "d"), (boundaryTimeline.rows.single() as ChatEntry.Work).calls.map { it.id })
        val boundarySnap = boundaryTimeline.snapshotSince(boundaryBase)
        assertEquals(mapOf("a" to "work:c", "b" to "work:c"), boundarySnap.change.prepended)
        val mergedPlacement = resolveAnchor(ChatAnchor("work:c", -12), boundaryTimeline.rowIndexOf("work:c"), 1, beforePaddingPx)
        assertNotNull(mergedPlacement)
        assertEquals(-12, itemTopPx(-mergedPlacement!!.scrollOffset, viewportStartOffset))

        assertEquals("Expected zero anchor errors across all 10 prepend batches", 0, anchorErrors)
        val p50 = ChatPerformanceStats.percentile(batchDurationsMs, 0.50)
        val p95 = ChatPerformanceStats.percentile(batchDurationsMs, 0.95)
        val totalMs = batchDurationsMs.sum()
        val heapMiB = ChatPerformanceStats.readRuntimeHeapMiB()

        val fields = buildList {
            add("stage=prepend_and_anchor_model")
            add("rows=$totalRows")
            add("batches=$batchCount")
            add(String.format(Locale.ROOT, "p50_ms=%.2f", p50))
            add(String.format(Locale.ROOT, "p95_ms=%.2f", p95))
            add(String.format(Locale.ROOT, "total_ms=%.2f", totalMs))
            add("anchor_errors=$anchorErrors")
            heapMiB?.let { add(String.format(Locale.ROOT, "heap_mib=%.1f", it)) }
        }
        emitBenchReport("history_prepend_5k_anchor", fields)
    }

    // --- Scenario 3: Streaming 6k-Character Markdown Growth (150 Cumulative Prefixes) ---

    @Test
    fun benchmarkStreaming6kMarkdownGrowthJvm() {
        val fullMarkdown = SyntheticTranscript.makeStreamingMarkdown(targetCharacters = 6_000)
        assertTrue("Expected >= 6,000 chars, got ${fullMarkdown.length}", fullMarkdown.length >= 6_000)

        val chunkCount = 150
        val prefixes = SyntheticTranscript.streamingPrefixes(fullMarkdown, chunkCount)
        assertEquals(chunkCount, prefixes.size)
        assertEquals(fullMarkdown, prefixes.last())

        val cache = MarkdownDocumentCache<Node>(maxEntries = 256, maxBytes = 8L * 1024L * 1024L)
        var parseCalls = 0
        val splitSamplesMs = ArrayList<Double>(chunkCount)
        val parseSamplesMs = ArrayList<Double>(chunkCount)

        val totalStartNs = System.nanoTime()
        var lastStableBlockCount = 0
        for (prefix in prefixes) {
            val splitStartNs = System.nanoTime()
            val raw = normalizeCjkStrong(prefix)
            val effective = stabilizeStreamingStrong(raw, streaming = true)
            val split = splitMarkdown(raw, streaming = true)
            val splitMs = (System.nanoTime() - splitStartNs) / 1_000_000.0
            splitSamplesMs.add(splitMs)
            lastStableBlockCount = split.stableBlocks.size

            val key = MarkdownKey(raw = raw, effective = effective, allowAttachments = false)
            val parseStartNs = System.nanoTime()
            cache.document(key, streaming = true) { slice ->
                parseCalls++
                commonMarkParser.parse(slice)
            }
            val parseMs = (System.nanoTime() - parseStartNs) / 1_000_000.0
            parseSamplesMs.add(parseMs)
        }
        val totalMs = (System.nanoTime() - totalStartNs) / 1_000_000.0

        val statsAfterStreaming = cache.statsSnapshot()
        assertEquals(0, statsAfterStreaming.fullDocumentParses)
        assertTrue(
            "Streaming cache must reuse frozen prefix blocks (hits=${statsAfterStreaming.blockHits}, parsed=${statsAfterStreaming.blocksParsed})",
            statsAfterStreaming.blockHits > statsAfterStreaming.blocksParsed,
        )
        assertTrue("Expected multiple stable blocks, got $lastStableBlockCount", lastStableBlockCount >= 10)

        // Equivalent finalization must promote from streaming cache with final_reparses == 0,
        // and stay cached even after clearStreaming().
        val finalRaw = normalizeCjkStrong(fullMarkdown)
        val finalKey = MarkdownKey(raw = finalRaw, effective = finalRaw, allowAttachments = false)
        val callsBeforeFinalize = parseCalls
        val promoted = cache.document(finalKey, streaming = false) { slice ->
            parseCalls++
            commonMarkParser.parse(slice)
        }
        cache.clearStreaming()
        val afterClear = cache.document(finalKey, streaming = false) { slice ->
            parseCalls++
            commonMarkParser.parse(slice)
        }
        val finalReparses = parseCalls - callsBeforeFinalize
        assertEquals("Equivalent finalization must incur zero reparses", 0, finalReparses)
        assertSame(promoted, afterClear)

        // Verify structural equivalence against a clean one-shot CommonMark parse.
        val oneShotSummary = summarizeAst(commonMarkParser.parse(finalRaw))
        val incrementalSummary = promoted.flatMap(::summarizeAst)
        assertEquals(oneShotSummary, incrementalSummary)

        val sections = fullMarkdown.split("\n\n").count { it.startsWith("## ") }
        assertTrue(sections >= 3)

        val splitP50 = ChatPerformanceStats.percentile(splitSamplesMs, 0.50)
        val splitP95 = ChatPerformanceStats.percentile(splitSamplesMs, 0.95)
        val parseP50 = ChatPerformanceStats.percentile(parseSamplesMs, 0.50)
        val parseP95 = ChatPerformanceStats.percentile(parseSamplesMs, 0.95)
        val heapMiB = ChatPerformanceStats.readRuntimeHeapMiB()

        val fields = buildList {
            add("stage=split_and_parse")
            add("chunks=$chunkCount")
            add("chars=${fullMarkdown.length}")
            add("sections=$sections")
            add(String.format(Locale.ROOT, "split_p50_ms=%.3f", splitP50))
            add(String.format(Locale.ROOT, "split_p95_ms=%.3f", splitP95))
            add(String.format(Locale.ROOT, "parse_p50_ms=%.3f", parseP50))
            add(String.format(Locale.ROOT, "parse_p95_ms=%.3f", parseP95))
            add("final_reparses=$finalReparses")
            add(String.format(Locale.ROOT, "total_ms=%.2f", totalMs))
            heapMiB?.let { add(String.format(Locale.ROOT, "heap_mib=%.1f", it)) }
        }
        emitBenchReport("streaming_6k_markdown_growth", fields)
    }

    // --- Scenario 4: Scroll Up Through 5,000-Row Transcript (60-Step Positioning Model) ---

    @Test
    fun benchmarkScrollUpLongTranscriptJvm() {
        val totalRows = 5_000
        val scrollSteps = 60
        val stepDp = 140f
        val density = 2f
        val stepPx = (stepDp * density).toInt()
        val rowHeightPx = 180
        val rowSpacingPx = (CHAT_ROW_SPACING_DP * density).toInt()
        val rowPitchPx = rowHeightPx + rowSpacingPx
        val viewportHeightPx = 1_600
        val beforePaddingPx = 20
        val viewportStartOffset = -beforePaddingPx

        val timeline = ChatTimelineState()
        val context = "bench/scroll-5k"
        timeline.prepareContext(context)
        timeline.apply(
            ConversationDeltaInfo(
                context = context,
                revision = 1uL,
                reset = true,
                edits = listOf(
                    ConversationEditInfo(0uL, 0uL, SyntheticTranscript.makeItemsForExactRows(totalRows)),
                ),
            ),
        )
        assertEquals(totalRows, timeline.rows.size)

        val totalContentPx = totalRows * rowPitchPx
        var viewportTopPx = (totalContentPx - viewportHeightPx).coerceAtLeast(0)
        val tailMargin = ChatTailMargin()
        val followGate = ChatTailFollowGate()
        val perfStats = ChatPerformanceStats()
        var followTail = true
        var anchorErrors = 0
        val stepSamplesMs = ArrayList<Double>(scrollSteps)

        for (step in 0 until scrollSteps) {
            val startNs = System.nanoTime()

            followTail = false
            viewportTopPx = (viewportTopPx - stepPx).coerceAtLeast(0)
            tailMargin.scrolled(stepDp)

            val firstRow = (viewportTopPx / rowPitchPx).coerceIn(0, totalRows - 1)
            val lastRow = ((viewportTopPx + viewportHeightPx) / rowPitchPx).coerceIn(firstRow, totalRows - 1)
            val visibleItems = ArrayList<VisibleChatItem>(lastRow - firstRow + 1)
            for (r in firstRow..lastRow) {
                val itemTopInViewport = r * rowPitchPx - viewportTopPx
                visibleItems.add(
                    VisibleChatItem(
                        index = r,
                        key = timeline.rows[r].key,
                        offset = viewportStartOffset + itemTopInViewport,
                        size = rowHeightPx,
                    ),
                )
            }

            val anchor = captureVisibleAnchor(visibleItems, viewportStartOffset, timeline::rowIndexOf)
            val resolvedIndex = anchor?.let { timeline.rowIndexOf(it.key) }
            val placement = anchor?.let { resolveAnchor(it, resolvedIndex, leadingRows = 0, beforePaddingPx = beforePaddingPx) }

            val measurement = chatTailMeasurement(
                lastIndex = lastRow,
                totalItems = totalRows + 1,
                lastBottomDp = (visibleItems.last().offset + visibleItems.last().size) / density,
                viewportEndDp = (viewportStartOffset + viewportHeightPx) / density,
                afterPaddingDp = beforePaddingPx / density,
            )
            tailMargin.observe(measurement)
            val resumed = followGate.observe(
                following = followTail,
                scrolling = false,
                canForward = true,
                measurement = measurement,
                hasEntries = true,
            )

            val elapsedNs = (System.nanoTime() - startNs).coerceAtLeast(0L)
            perfStats.recordLayout(elapsedNs, totalRows)
            stepSamplesMs.add(elapsedNs / 1_000_000.0)

            val expectedVisibleRow = visibleItems.first { it.offset + it.size > viewportStartOffset }.index
            if (anchor == null || resolvedIndex != expectedVisibleRow || placement == null || resumed) {
                anchorErrors++
            } else {
                val roundTripYPx = itemTopPx(-placement.scrollOffset, viewportStartOffset)
                if (placement.index != expectedVisibleRow || roundTripYPx != anchor.yPx) {
                    anchorErrors++
                }
            }
        }

        assertEquals(0, anchorErrors)
        assertFalse("Scrolling up must leave tail-follow mode", followTail)
        assertTrue("Expected latest indicator to become visible after 60 steps", tailMargin.visible)
        assertEquals(scrollSteps, perfStats.sampleCount)
        assertNull("Layout steps must never synthesize FPS", perfStats.fps)

        val p50 = ChatPerformanceStats.percentile(stepSamplesMs, 0.50)
        val p95 = ChatPerformanceStats.percentile(stepSamplesMs, 0.95)
        val heapMiB = ChatPerformanceStats.readRuntimeHeapMiB()

        val fields = buildList {
            add("stage=scroll_anchor_model")
            add("rows=$totalRows")
            add("steps=$scrollSteps")
            add(String.format(Locale.ROOT, "p50_ms=%.4f", p50))
            add(String.format(Locale.ROOT, "p95_ms=%.4f", p95))
            add("over_budget_steps=${perfStats.overBudgetCount}")
            add("anchor_errors=$anchorErrors")
            heapMiB?.let { add(String.format(Locale.ROOT, "heap_mib=%.1f", it)) }
        }
        emitBenchReport("scroll_up_long_transcript", fields)
    }

    // --- Scenario 5: Find Across 20,000-Row Long Transcript ---

    @Test
    fun benchmarkFindLongTranscriptJvm() = runBlocking {
        val targetRows = 20_000
        val queryIterations = 20
        val uniqueToken = "KITE_BENCH_FIND_20K_NEEDLE"

        val entries = chatEntries(SyntheticTranscript.makeItemsForExactRows(targetRows)).toMutableList()
        assertEquals(targetRows, entries.size)

        // Inject uniqueToken into 2 prose assistant rows (early & late) and 2 calls of the same tool group.
        val earlyProseIndex = entries.indexOfFirst { it is ChatEntry.Message && it.message.role == ItemRole.ASSISTANT }
        val lateProseIndex = entries.indexOfLast { it is ChatEntry.Message && it.message.role == ItemRole.ASSISTANT }
        assertTrue(earlyProseIndex >= 0 && lateProseIndex > earlyProseIndex)

        for (idx in listOf(earlyProseIndex, lateProseIndex)) {
            val row = entries[idx] as ChatEntry.Message
            entries[idx] = ChatEntry.Message(
                row.message.copy(blocks = row.message.blocks + BlockInfo.Text("\nMarker: $uniqueToken")),
            )
        }

        val workIndex = entries.indexOfFirst { it is ChatEntry.Work && it.calls.size >= 2 }
        assertTrue(workIndex >= 0)
        val workRow = entries[workIndex] as ChatEntry.Work
        val updatedMessages = workRow.messages.toMutableList()
        val firstTool = updatedMessages.first().tool!!
        updatedMessages[0] = updatedMessages[0].copy(
            blocks = listOf(BlockInfo.Tool(firstTool.copy(output = "${firstTool.output} $uniqueToken"))),
        )
        val lastToolIdx = updatedMessages.lastIndex
        val lastTool = updatedMessages[lastToolIdx].tool!!
        updatedMessages[lastToolIdx] = updatedMessages[lastToolIdx].copy(
            blocks = listOf(BlockInfo.Tool(lastTool.copy(output = "${lastTool.output} $uniqueToken"))),
        )
        entries[workIndex] = workRow.copy(messages = updatedMessages)

        val frozenEntries = entries.toList()

        suspend fun runScan(includeTools: Boolean): ScanSummary {
            val samplesMs = ArrayList<Double>(queryIterations)
            var matchedRows = 0
            var totalMatches = 0
            repeat(queryIterations) {
                val startNs = System.nanoTime()
                val hits = search(frozenEntries, uniqueToken, includeTools)
                samplesMs.add((System.nanoTime() - startNs) / 1_000_000.0)
                matchedRows = hits.size
                totalMatches = hits.sumOf { it.count }
            }
            return ScanSummary(
                matchedRows = matchedRows,
                totalMatches = totalMatches,
                p50Ms = ChatPerformanceStats.percentile(samplesMs, 0.50),
                p95Ms = ChatPerformanceStats.percentile(samplesMs, 0.95),
            )
        }

        val proseOnly = runScan(includeTools = false)
        assertEquals(2, proseOnly.matchedRows)
        assertEquals(2, proseOnly.totalMatches)

        val withTools = runScan(includeTools = true)
        assertEquals(3, withTools.matchedRows)
        assertEquals(4, withTools.totalMatches)

        // Verify passive refresh on 20k rows triggers passive_jumps == 0.
        var passiveJumps = 0
        val controller = ChatFindController(
            scope = this,
            store = InMemoryBookmarkStore(),
            onJump = { passiveJumps++ },
            dispatcher = Dispatchers.Default,
            debounceMs = 0L,
        )
        val ctx = "bench/find-20k"
        controller.resetForContext(ctx)
        controller.openFind()
        controller.setQuery(uniqueToken, includeTools = false)
        controller.awaitIdle()
        assertEquals(0, passiveJumps)

        val v1 = TimelineVersion(ctx, 1uL, 1L)
        controller.refresh(
            TimelineSnapshot(
                rows = frozenEntries,
                change = TimelineChange(
                    from = null,
                    to = v1,
                    reset = true,
                    edits = emptyList(),
                    tailOnly = false,
                    prepended = emptyMap(),
                ),
            ),
        )
        controller.awaitIdle()
        assertEquals(2, controller.hits.size)
        assertEquals("Passive refresh on 20k transcript must never jump", 0, passiveJumps)

        // Verify cross-page boundary tool merge in continue-find jumps once to work:c.
        val mergeTimeline = ChatTimelineState()
        val mergeCtx = "bench/find-merge"
        mergeTimeline.prepareContext(mergeCtx)
        val plainTool = ToolInfo(
            kind = ActivityKind.RUN,
            intent = "check",
            target = null,
            detail = null,
            phase = ToolPhase.COMPLETED,
            waitsFor = null,
            hidden = false,
            name = "exec_command",
            arguments = "{}",
            output = "plain",
            complete = true,
            failed = false,
            computer = false,
        )
        val hitTool = plainTool.copy(output = "found $uniqueToken")
        mergeTimeline.apply(
            ConversationDeltaInfo(
                context = mergeCtx,
                revision = 1uL,
                reset = true,
                edits = listOf(
                    ConversationEditInfo(
                        0uL,
                        0uL,
                        listOf(
                            ItemInfo("c", ItemRole.TOOL, listOf(BlockInfo.Tool(plainTool)), false, null),
                            ItemInfo("d", ItemRole.TOOL, listOf(BlockInfo.Tool(plainTool)), false, null),
                        ),
                    ),
                ),
            ),
        )
        val mergeJumps = mutableListOf<String>()
        val mergeController = ChatFindController(
            scope = this,
            store = InMemoryBookmarkStore(),
            onJump = { mergeJumps.add(it) },
            dispatcher = Dispatchers.Default,
            debounceMs = 0L,
        )
        mergeController.resetForContext(mergeCtx)
        mergeController.refresh(mergeTimeline.snapshotSince(null))
        mergeController.openFind()
        mergeController.setQuery(uniqueToken, includeTools = true)
        mergeController.awaitIdle()
        assertTrue(mergeJumps.isEmpty())

        val page = mergeController.beginContinue(mergeTimeline.version)
        assertNotNull(page)
        mergeTimeline.apply(
            ConversationDeltaInfo(
                context = mergeCtx,
                revision = 2uL,
                reset = false,
                edits = listOf(
                    ConversationEditInfo(
                        0uL,
                        0uL,
                        listOf(
                            ItemInfo("a", ItemRole.TOOL, listOf(BlockInfo.Tool(plainTool)), false, null),
                            ItemInfo("b", ItemRole.TOOL, listOf(BlockInfo.Tool(hitTool)), false, null),
                        ),
                    ),
                ),
            ),
        )
        val mergeSnap = mergeTimeline.snapshotSince(page!!.base)
        mergeController.finishContinue(page, mergeSnap)
        mergeController.awaitIdle()
        assertEquals(listOf("work:c"), mergeJumps)

        emitBenchReport(
            "find_long_transcript",
            listOf(
                "rows=${frozenEntries.size}",
                "queries=$queryIterations",
                "include_tools=false",
                "matched_rows=${proseOnly.matchedRows}",
                "matches=${proseOnly.totalMatches}",
                String.format(Locale.ROOT, "p50_ms=%.2f", proseOnly.p50Ms),
                String.format(Locale.ROOT, "p95_ms=%.2f", proseOnly.p95Ms),
                "passive_jumps=$passiveJumps",
            ),
        )
        emitBenchReport(
            "find_long_transcript",
            listOf(
                "rows=${frozenEntries.size}",
                "queries=$queryIterations",
                "include_tools=true",
                "matched_rows=${withTools.matchedRows}",
                "matches=${withTools.totalMatches}",
                String.format(Locale.ROOT, "p50_ms=%.2f", withTools.p50Ms),
                String.format(Locale.ROOT, "p95_ms=%.2f", withTools.p95Ms),
                "passive_jumps=$passiveJumps",
            ),
        )
    }

    private data class ScanSummary(
        val matchedRows: Int,
        val totalMatches: Int,
        val p50Ms: Double,
        val p95Ms: Double,
    )

    private fun emitBenchReport(scenario: String, fields: List<String>) {
        val line = "[KITE-BENCH] scenario=$scenario platform=android scope=jvm " + fields.joinToString(" ")
        println(line)
        System.out.flush()
    }

    private fun summarizeAst(doc: Node): List<String> {
        val out = ArrayList<String>()
        fun describe(node: Node): String = when (node) {
            is Document -> childrenOf(node).joinToString(";") { describe(it) }
            is Heading -> "H${node.level}(${childrenOf(node).joinToString("") { describe(it) }})"
            is Paragraph -> "P(${childrenOf(node).joinToString("") { describe(it) }})"
            is FencedCodeBlock -> "FC(${node.info}:${node.literal})"
            is IndentedCodeBlock -> "IC(${node.literal})"
            is TableBlock -> "TBL(${childrenOf(node).joinToString("|") { describe(it) }})"
            is TableRow -> "TR(${childrenOf(node).joinToString(",") { describe(it) }})"
            is TableCell -> "TC(${node.alignment}:${childrenOf(node).joinToString("") { describe(it) }})"
            is ListItem -> "LI(${childrenOf(node).joinToString(";") { describe(it) }})"
            is Link -> "A(${node.destination}:${childrenOf(node).joinToString("") { describe(it) }})"
            is Code -> "C(${node.literal})"
            is Text -> "T(${node.literal})"
            else -> "${node.javaClass.simpleName}(${childrenOf(node).joinToString(",") { describe(it) }})"
        }
        for (child in childrenOf(doc)) {
            out.add(describe(child))
        }
        return out
    }

    private fun childrenOf(node: Node): List<Node> = buildList {
        var child = node.firstChild
        while (child != null) {
            add(child)
            child = child.next
        }
    }
}
