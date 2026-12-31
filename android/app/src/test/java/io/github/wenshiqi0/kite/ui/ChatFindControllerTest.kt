package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.ActivityKind
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.ToolInfo
import io.github.wenshiqi0.kite.core.ToolPhase
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatFindControllerTest {

    private val defaultContext = "host-1/session-a"

    private fun msg(id: String, role: ItemRole, text: String, intermediate: Boolean = false) =
        ItemInfo(id, role, listOf(BlockInfo.Text(text)), intermediate, null)

    private fun tool(id: String, output: String = "", arguments: String = "") = ItemInfo(
        id = id,
        role = ItemRole.TOOL,
        blocks = listOf(
            BlockInfo.Tool(
                ToolInfo(
                    kind = ActivityKind.RUN,
                    intent = "Run $id",
                    target = null,
                    detail = null,
                    phase = ToolPhase.COMPLETED,
                    waitsFor = null,
                    hidden = false,
                    name = "bash",
                    arguments = arguments,
                    output = output,
                    complete = true,
                    failed = false,
                    computer = false,
                ),
            ),
        ),
        intermediate = false,
        origin = null,
    )

    private fun version(rev: ULong, gen: Long = 1L, context: String = defaultContext) =
        TimelineVersion(context = context, revision = rev, generation = gen)

    private fun snapshot(
        rows: List<ChatEntry>,
        from: TimelineVersion?,
        to: TimelineVersion,
        reset: Boolean = false,
        edits: List<RowEdit> = emptyList(),
        tailOnly: Boolean = false,
        prepended: Map<String, String> = emptyMap(),
    ) = TimelineSnapshot(
        rows = rows,
        change = TimelineChange(
            from = from,
            to = to,
            reset = reset,
            edits = edits,
            tailOnly = tailOnly,
            prepended = prepended,
        ),
    )

    @Test
    fun userSearchJumpsOnceAndSteppingCyclesThroughHits() = runBlocking {
        val jumps = mutableListOf<String>()
        val controller = ChatFindController(
            scope = this,
            store = InMemoryBookmarkStore(),
            onJump = { jumps.add(it) },
            dispatcher = Dispatchers.Default,
            debounceMs = 0L,
        )
        val rows = chatEntries(
            listOf(
                msg("u1", ItemRole.USER, "First alpha"),
                msg("a1", ItemRole.ASSISTANT, "No match"),
                msg("u2", ItemRole.USER, "Second alpha"),
            ),
        )
        controller.refresh(snapshot(rows, from = null, to = version(1uL)))
        controller.openFind()
        assertTrue(controller.findOpen)
        assertEquals(1L, controller.focusRequestToken)

        controller.setQuery("alpha", includeTools = false)
        controller.awaitIdle()

        assertEquals(listOf("message:u2", "message:u1"), controller.hits.map { it.rowKey })
        assertEquals(0, controller.selectedIndex)
        assertEquals(listOf("message:u2"), jumps)

        controller.step(forward = true)
        assertEquals(1, controller.selectedIndex)
        assertEquals(listOf("message:u2", "message:u1"), jumps)

        controller.step(forward = true)
        assertEquals(0, controller.selectedIndex)
        assertEquals(listOf("message:u2", "message:u1", "message:u2"), jumps)

        controller.step(forward = false)
        assertEquals(1, controller.selectedIndex)
        assertEquals("message:u1", jumps.last())
    }

    @Test
    fun n2DebounceCancelsRapidQueriesAndBlocksStaleStepWhilePending() = runBlocking {
        val jumps = mutableListOf<String>()
        val executedQueries = mutableListOf<String>()
        val gate = CompletableDeferred<Unit>()
        val firstScanStarted = CompletableDeferred<Unit>()

        val controller = ChatFindController(
            scope = this,
            store = InMemoryBookmarkStore(),
            onJump = { jumps.add(it) },
            dispatcher = Dispatchers.Default,
            debounceMs = 40L,
            searchFn = { rows, query, includeTools ->
                executedQueries.add(query)
                if (query == "beta") {
                    firstScanStarted.complete(Unit)
                    gate.await()
                }
                search(rows, query, includeTools)
            },
        )
        val rows = chatEntries(
            listOf(
                msg("u1", ItemRole.USER, "alpha beta gamma"),
                msg("u2", ItemRole.USER, "alpha"),
            ),
        )
        controller.refresh(snapshot(rows, from = null, to = version(1uL)))

        // Rapid replacements within debounce window only execute the last query.
        controller.setQuery("a", false)
        controller.setQuery("al", false)
        controller.setQuery("alpha", false)
        controller.awaitIdle()
        assertEquals(listOf("alpha"), executedQueries)
        assertEquals(listOf("message:u2"), jumps)

        // Start a paused query change: stepping must be blocked while query change is pending.
        controller.setQuery("beta", false)
        firstScanStarted.await()
        assertFalse(controller.canStep)
        controller.step(forward = true)
        assertEquals(listOf("message:u2"), jumps)

        // Replace query while `beta` scan is in flight: `beta` must be cancelled and never overwrite `gamma`.
        controller.setQuery("gamma", false)
        gate.complete(Unit)
        controller.awaitIdle()
        assertEquals(listOf("message:u1"), controller.hits.map { it.rowKey })
        assertEquals(listOf("message:u2", "message:u1"), jumps)
    }

    @Test
    fun n2PassiveRefreshNeverJumpsPreservesCommitTimeStepAndCoalescesBursts() = runBlocking {
        val jumps = mutableListOf<String>()
        val scanStarted = CompletableDeferred<Unit>()
        val releaseScan = CompletableDeferred<Unit>()
        val scanCalls = AtomicInteger(0)

        val controller = ChatFindController(
            scope = this,
            store = InMemoryBookmarkStore(),
            onJump = { jumps.add(it) },
            dispatcher = Dispatchers.Default,
            debounceMs = 0L,
            searchFn = { rows, query, includeTools ->
                val callNumber = scanCalls.incrementAndGet()
                if (callNumber == 3) {
                    // Pause the first passive streaming scan to test commit-time step preservation & coalescing.
                    scanStarted.complete(Unit)
                    releaseScan.await()
                }
                search(rows, query, includeTools)
            },
        )

        val v1 = version(1uL)
        val baseRows = chatEntries(listOf(msg("u1", ItemRole.USER, "hello")))
        controller.refresh(snapshot(baseRows, from = null, to = v1))

        // Call #1: 0 matches initially.
        controller.setQuery("needle", false)
        controller.awaitIdle()
        assertTrue(controller.hits.isEmpty())
        assertTrue(jumps.isEmpty())

        // Call #2: Passive streaming refresh transitions 0 -> 2 matches: MUST NOT jump!
        val v2 = version(2uL)
        val twoHitRows = chatEntries(
            listOf(
                msg("u1", ItemRole.USER, "hello needle"),
                msg("a1", ItemRole.ASSISTANT, "reply needle"),
            ),
        )
        controller.refresh(snapshot(twoHitRows, from = v1, to = v2))
        controller.awaitIdle()
        assertEquals(listOf("message:a1", "message:u1"), controller.hits.map { it.rowKey })
        assertEquals(0, controller.selectedIndex)
        assertTrue("Passive 0->N refresh must never jump", jumps.isEmpty())

        // Call #3: Start a passive refresh that pauses mid-scan, while 4 rapid streaming deltas arrive
        // AND the user manually steps to `message:u1`.
        val v3 = version(3uL)
        controller.refresh(
            snapshot(
                chatEntries(
                    listOf(
                        msg("u1", ItemRole.USER, "hello needle"),
                        msg("a1", ItemRole.ASSISTANT, "reply needle"),
                        msg("a2", ItemRole.ASSISTANT, "delta 3 needle"),
                    ),
                ),
                from = v2,
                to = v3,
            ),
        )
        scanStarted.await()

        // User manually steps from `message:a1` to `message:u1` while passive scan #3 is in flight.
        controller.step(forward = true)
        assertEquals("message:u1", controller.selectedHit?.rowKey)
        assertEquals(listOf("message:u1"), jumps)

        // Rapid burst of 4 passive refreshes while scan #3 is in flight -> must coalesce to ONLY latest (v7).
        var prev = v3
        for (rev in 4uL..7uL) {
            val next = version(rev)
            controller.refresh(
                snapshot(
                    chatEntries(
                        listOf(
                            msg("u1", ItemRole.USER, "hello needle"),
                            msg("a1", ItemRole.ASSISTANT, "reply needle"),
                            msg("a2", ItemRole.ASSISTANT, "delta $rev needle"),
                        ),
                    ),
                    from = prev,
                    to = next,
                ),
            )
            prev = next
        }

        releaseScan.complete(Unit)
        controller.awaitIdle()

        // Only scan #3 (in flight) + 1 coalesced scan #4 (for v7) should have run!
        assertEquals(4, scanCalls.get())
        // User's manual step to `message:u1` MUST be preserved after both commits, with 0 extra jumps!
        assertEquals("message:u1", controller.selectedHit?.rowKey)
        assertEquals(listOf("message:u1"), jumps)

        // Passive refresh where the selected row disappears falls back to index 0 with 0 jumps.
        val v8 = version(8uL)
        controller.refresh(
            snapshot(
                chatEntries(listOf(msg("a2", ItemRole.ASSISTANT, "only a2 needle"))),
                from = prev,
                to = v8,
            ),
        )
        controller.awaitIdle()
        assertEquals("message:a2", controller.selectedHit?.rowKey)
        assertEquals(listOf("message:u1"), jumps)

        // Normal upward pagination (with prepended items but NO beginContinue) never jumps.
        val v9 = version(9uL)
        controller.refresh(
            snapshot(
                chatEntries(
                    listOf(
                        msg("u0", ItemRole.USER, "older page needle"),
                        msg("a2", ItemRole.ASSISTANT, "only a2 needle"),
                    ),
                ),
                from = v8,
                to = v9,
                prepended = mapOf("u0" to "message:u0"),
            ),
        )
        controller.awaitIdle()
        assertEquals(2, controller.hits.size)
        assertEquals("message:a2", controller.selectedHit?.rowKey)
        assertEquals(listOf("message:u1"), jumps)
    }

    @Test
    fun n2CloseOrContextSwitchAbortsInFlightScanWithoutLateJump() = runBlocking {
        val jumps = mutableListOf<String>()
        val started = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()

        val controller = ChatFindController(
            scope = this,
            store = InMemoryBookmarkStore(),
            onJump = { jumps.add(it) },
            dispatcher = Dispatchers.Default,
            debounceMs = 0L,
            searchFn = { rows, query, includeTools ->
                started.complete(Unit)
                release.await()
                search(rows, query, includeTools)
            },
        )
        val rows = chatEntries(listOf(msg("u1", ItemRole.USER, "needle")))
        controller.refresh(snapshot(rows, from = null, to = version(1uL)))
        controller.openFind()
        controller.setQuery("needle", false)
        started.await()

        controller.close()
        release.complete(Unit)
        controller.awaitIdle()

        assertFalse(controller.findOpen)
        assertEquals("", controller.query)
        assertTrue(controller.hits.isEmpty())
        assertTrue(jumps.isEmpty())
    }

    @Test
    fun n3MergedWorkGroupAllFourCombinationsAndToolsDisabledAndTailRace() = runBlocking {
        data class Case(
            val name: String,
            val bMatches: Boolean,
            val cMatches: Boolean,
            val includeTools: Boolean,
            val prependU0Matching: Boolean,
            val expectedJump: String?,
        )

        val cases = listOf(
            Case("only-b-matches-tools-on", bMatches = true, cMatches = false, includeTools = true, prependU0Matching = false, expectedJump = "work:c"),
            Case("only-c-matches-tools-on", bMatches = false, cMatches = true, includeTools = true, prependU0Matching = false, expectedJump = null),
            Case("both-b-and-c-match-tools-on", bMatches = true, cMatches = true, includeTools = true, prependU0Matching = false, expectedJump = "work:c"),
            Case("neither-matches-tools-on", bMatches = false, cMatches = false, includeTools = true, prependU0Matching = false, expectedJump = null),
            Case("b-matches-tools-off", bMatches = true, cMatches = false, includeTools = false, prependU0Matching = false, expectedJump = null),
            Case("u0-and-b-match-tools-on-picks-newest-work-c", bMatches = true, cMatches = false, includeTools = true, prependU0Matching = true, expectedJump = "work:c"),
            Case("u0-and-only-c-match-tools-on-picks-u0", bMatches = false, cMatches = true, includeTools = true, prependU0Matching = true, expectedJump = "message:u0"),
            Case("u0-and-b-match-tools-off-picks-u0", bMatches = true, cMatches = false, includeTools = false, prependU0Matching = true, expectedJump = "message:u0"),
        )

        for (tc in cases) {
            val jumps = mutableListOf<String>()
            val controller = ChatFindController(
                scope = this,
                store = InMemoryBookmarkStore(),
                onJump = { jumps.add(it) },
                dispatcher = Dispatchers.Default,
                debounceMs = 0L,
            )

            val itemC = tool("c", output = if (tc.cMatches) "target-token old" else "old-plain")
            val itemD = tool("d", output = "old-plain")
            val v1 = version(1uL)
            val rowsV1 = listOf(
                ChatEntry.Work(listOf(itemC, itemD), stableKey = "work:c"),
                ChatEntry.Message(msg("a2", ItemRole.ASSISTANT, "initial tail")),
            )
            controller.refresh(snapshot(rowsV1, from = null, to = v1))
            controller.setQuery("target-token", includeTools = tc.includeTools)
            controller.awaitIdle()
            jumps.clear()

            // Start explicit continue from v1.
            val page = controller.beginContinue(v1)
            assertNotNull(tc.name, page)
            assertTrue(tc.name, controller.isContinuePending)

            // Tail streaming match arrives FIRST (v1 -> v2): MUST NOT consume continue intent or jump!
            val v2 = version(2uL)
            val tailMatchedMsg = msg("a2", ItemRole.ASSISTANT, "tail arrived first with target-token")
            val rowsV2 = listOf(
                ChatEntry.Work(listOf(itemC, itemD), stableKey = "work:c"),
                ChatEntry.Message(tailMatchedMsg),
            )
            controller.refresh(snapshot(rowsV2, from = v1, to = v2, tailOnly = true))
            controller.awaitIdle()
            assertTrue("${tc.name}: tail delta must not jump", jumps.isEmpty())
            assertTrue("${tc.name}: tail delta must not consume pending continue", controller.isContinuePending)

            // Now older page prepends [a, b] (or [u0, a, b]) merging a, b into existing `work:c`!
            val itemA = tool("a", output = "plain-a")
            val itemB = tool("b", output = if (tc.bMatches) "target-token in b" else "plain-b")
            val mergedWork = ChatEntry.Work(listOf(itemA, itemB, itemC, itemD), stableKey = "work:c")
            val prepended = linkedMapOf("a" to "work:c", "b" to "work:c")
            val rowsV3 = buildList {
                if (tc.prependU0Matching) {
                    add(ChatEntry.Message(msg("u0", ItemRole.USER, "older prompt target-token")))
                    prepended["u0"] = "message:u0"
                }
                add(mergedWork)
                add(ChatEntry.Message(tailMatchedMsg))
            }
            val v3 = version(3uL)

            // Even if timeline observer calls refresh(v2 -> v3) right before finishContinue(page, v1 -> v3):
            controller.refresh(snapshot(rowsV3, from = v2, to = v3, prepended = prepended))
            controller.finishContinue(page!!, snapshot(rowsV3, from = v1, to = v3, prepended = prepended))
            controller.awaitIdle()

            assertFalse("${tc.name}: continue intent must be cleared", controller.isContinuePending)
            val expectedJumps = listOfNotNull(tc.expectedJump)
            assertEquals("${tc.name}: unexpected jumps", expectedJumps, jumps)
            if (tc.expectedJump != null) {
                assertEquals("${tc.name}: selected hit mismatch", tc.expectedJump, controller.selectedHit?.rowKey)
            }
        }
    }

    @Test
    fun n4ContinueIntentLifecycleRejectsDuplicatesClearsOnFailureGapResetAndChange() = runBlocking {
        val jumps = mutableListOf<String>()
        val controller = ChatFindController(
            scope = this,
            store = InMemoryBookmarkStore(),
            onJump = { jumps.add(it) },
            dispatcher = Dispatchers.Default,
            debounceMs = 0L,
        )
        val v1 = version(1uL)
        val baseRows = chatEntries(listOf(msg("u2", ItemRole.USER, "base")))
        controller.refresh(snapshot(baseRows, from = null, to = v1))

        // Rejects empty query.
        assertNull(controller.beginContinue(v1))

        controller.setQuery("needle", false)
        controller.awaitIdle()

        // Rejects duplicate in-flight continue.
        val page1 = controller.beginContinue(v1)
        assertNotNull(page1)
        assertNull(controller.beginContinue(v1))

        // finishContinue(null) clears intent; subsequent normal pagination never jumps.
        controller.finishContinue(page1!!, null)
        assertFalse(controller.isContinuePending)
        val v2 = version(2uL)
        val rowsWithOlder = chatEntries(listOf(msg("u1", ItemRole.USER, "older needle"), msg("u2", ItemRole.USER, "base")))
        controller.refresh(snapshot(rowsWithOlder, from = v1, to = v2, prepended = mapOf("u1" to "message:u1")))
        controller.awaitIdle()
        assertTrue("Cleared intent must not leak to later normal pagination", jumps.isEmpty())

        // Intermediate hole fill (prepended empty) -> 0 jumps & clears intent.
        val page2 = controller.beginContinue(v2)!!
        val v3 = version(3uL)
        val holeRows = chatEntries(
            listOf(
                msg("u1", ItemRole.USER, "older needle"),
                msg("u1b", ItemRole.USER, "middle hole needle"),
                msg("u2", ItemRole.USER, "base"),
            ),
        )
        controller.finishContinue(page2, snapshot(holeRows, from = v2, to = v3, prepended = emptyMap()))
        controller.awaitIdle()
        assertFalse(controller.isContinuePending)
        assertTrue("Intermediate hole fill must not jump", jumps.isEmpty())

        // Version gap (from == null) -> attribution unknown -> 0 jumps & clears intent.
        val page3 = controller.beginContinue(v3)!!
        val v5 = version(5uL)
        val gapRows = chatEntries(listOf(msg("u0", ItemRole.USER, "gap needle")) + holeRows.map { (it as ChatEntry.Message).message })
        controller.finishContinue(page3, snapshot(gapRows, from = null, to = v5, prepended = mapOf("u0" to "message:u0")))
        controller.awaitIdle()
        assertFalse(controller.isContinuePending)
        assertTrue("Version gap must not jump", jumps.isEmpty())

        // Reset snapshot -> 0 jumps & clears intent.
        val page4 = controller.beginContinue(v5)!!
        val v6 = version(6uL, gen = 2L)
        controller.finishContinue(page4, snapshot(gapRows, from = v5, to = v6, reset = true, prepended = mapOf("u0" to "message:u0")))
        controller.awaitIdle()
        assertFalse(controller.isContinuePending)
        assertTrue("Reset must not jump", jumps.isEmpty())

        // Query/option change clears pending intent, and late finishContinue(oldPage) is ignored.
        val page5 = controller.beginContinue(v6)!!
        controller.setQuery("needle", includeTools = true)
        assertFalse(controller.isContinuePending)
        controller.awaitIdle()
        jumps.clear()

        val page6 = controller.beginContinue(v6)!!
        val v7 = version(7uL, gen = 2L)
        val rows7 = chatEntries(listOf(msg("u-old", ItemRole.USER, "very old needle")) + gapRows.map { (it as ChatEntry.Message).message })
        // Late finishContinue for obsolete page5 must NOT consume page6 or jump!
        controller.finishContinue(page5, snapshot(rows7, from = v6, to = v7, prepended = mapOf("u-old" to "message:u-old")))
        assertTrue(controller.isContinuePending)
        assertTrue(jumps.isEmpty())

        // Valid page6 consumes once; duplicate finishContinue(page6) is a no-op.
        val snap7 = snapshot(rows7, from = v6, to = v7, prepended = mapOf("u-old" to "message:u-old"))
        controller.finishContinue(page6, snap7)
        controller.awaitIdle()
        assertEquals(listOf("message:u-old"), jumps)
        controller.finishContinue(page6, snap7)
        controller.awaitIdle()
        assertEquals(listOf("message:u-old"), jumps)
    }

    @Test
    fun n1BookmarksAndTurnsStayIsolatedAcrossSessionSwitches() = runBlocking {
        val store = InMemoryBookmarkStore()
        val controller = ChatFindController(
            scope = this,
            store = store,
            onJump = {},
            dispatcher = Dispatchers.Default,
            debounceMs = 0L,
        )
        val ctxA = "host-a\u001fsession-same"
        val ctxB = "host-b\u001fsession-same"

        controller.resetForContext(ctxA)
        controller.refresh(
            snapshot(
                chatEntries(listOf(msg("u1", ItemRole.USER, "Host A turn"))),
                from = null,
                to = version(1uL, context = ctxA),
            ),
        )
        controller.toggleBookmark("message:u1")
        controller.awaitIdle()
        assertEquals(setOf("message:u1"), controller.bookmarks)
        assertEquals(listOf("message:u1"), controller.turns.map { it.key })

        // Switch to host B with same session name & same turn ID: bookmarks must be empty!
        controller.resetForContext(ctxB)
        controller.refresh(
            snapshot(
                chatEntries(listOf(msg("u1", ItemRole.USER, "Host B turn"))),
                from = null,
                to = version(1uL, context = ctxB),
            ),
        )
        controller.awaitIdle()
        assertEquals(emptySet<String>(), controller.bookmarks)

        // Switch back to host A: persisted bookmark reloads cleanly.
        controller.resetForContext(ctxA)
        controller.awaitIdle()
        assertEquals(setOf("message:u1"), controller.bookmarks)
    }

    @Test
    fun n4ResetDuringInFlightContinueScanAndSessionSwitchCancelJump() = runBlocking {
        val jumps = mutableListOf<String>()
        val scanStarted = CompletableDeferred<Unit>()
        val releaseScan = CompletableDeferred<Unit>()
        val scanCount = AtomicInteger(0)

        val controller = ChatFindController(
            scope = this,
            store = InMemoryBookmarkStore(),
            onJump = { jumps.add(it) },
            dispatcher = Dispatchers.Default,
            debounceMs = 0L,
            searchFn = { rows, query, includeTools ->
                if (scanCount.incrementAndGet() == 2) {
                    scanStarted.complete(Unit)
                    releaseScan.await()
                }
                search(rows, query, includeTools)
            },
        )
        val v1 = version(1uL)
        val baseRows = chatEntries(listOf(msg("u2", ItemRole.USER, "base")))
        controller.refresh(snapshot(baseRows, from = null, to = v1))
        controller.setQuery("needle", false)
        controller.awaitIdle()

        val page = controller.beginContinue(v1)!!
        val v2 = version(2uL)
        val olderRows = chatEntries(listOf(msg("u1", ItemRole.USER, "older needle"), msg("u2", ItemRole.USER, "base")))
        controller.finishContinue(page, snapshot(olderRows, from = v1, to = v2, prepended = mapOf("u1" to "message:u1")))
        scanStarted.await()

        // An authoritative reset arrives while the continue scan is in flight: must abort jump.
        val v3 = version(3uL, gen = 2L)
        controller.refresh(snapshot(olderRows, from = v2, to = v3, reset = true))
        releaseScan.complete(Unit)
        controller.awaitIdle()
        assertTrue("Reset during in-flight continue scan must cancel jump", jumps.isEmpty())

        // Session switch clears pending continue intent; late finishContinue is ignored.
        val page2 = controller.beginContinue(v3)!!
        controller.resetForContext("host-2/session-b")
        assertFalse(controller.isContinuePending)
        controller.finishContinue(page2, snapshot(olderRows, from = v3, to = version(4uL, gen = 2L), prepended = mapOf("u1" to "message:u1")))
        controller.awaitIdle()
        assertTrue(jumps.isEmpty())
    }

    @Test
    fun b4ManualStepOrNavigationDuringContinueYieldsAutoJumpInBothTimings() = runBlocking {
        // Timing A: beginContinue -> step(true) BEFORE older page arrives -> finishContinue
        run {
            val jumps = mutableListOf<String>()
            val controller = ChatFindController(
                scope = this,
                store = InMemoryBookmarkStore(),
                onJump = { jumps.add(it) },
                dispatcher = Dispatchers.Default,
                debounceMs = 0L,
            )
            val v1 = version(1uL)
            val initialRows = chatEntries(
                listOf(
                    msg("u1", ItemRole.USER, "first needle"),
                    msg("u2", ItemRole.USER, "second needle"),
                ),
            )
            controller.refresh(snapshot(initialRows, from = null, to = v1))
            controller.setQuery("needle", includeTools = false)
            controller.awaitIdle()
            assertEquals(listOf("message:u2"), jumps)
            assertEquals("message:u2", controller.selectedHit?.rowKey)

            val page = controller.beginContinue(v1)
            assertNotNull(page)
            assertTrue(controller.isContinuePending)

            // User steps to the second match BEFORE the older page returns.
            controller.step(forward = true)
            assertFalse(controller.isContinuePending)
            assertEquals("message:u1", controller.selectedHit?.rowKey)
            assertEquals(listOf("message:u2", "message:u1"), jumps)

            // Older page arrives with a new older match: must merge into hits with ZERO extra jumps
            // and preserve the user's stepped selection (`message:u1`).
            val v2 = version(2uL)
            val expandedRows = chatEntries(
                listOf(
                    msg("u0", ItemRole.USER, "older page needle"),
                    msg("u1", ItemRole.USER, "first needle"),
                    msg("u2", ItemRole.USER, "second needle"),
                ),
            )
            controller.finishContinue(
                page!!,
                snapshot(expandedRows, from = v1, to = v2, prepended = mapOf("u0" to "message:u0")),
            )
            controller.awaitIdle()

            assertEquals(listOf("message:u2", "message:u1", "message:u0"), controller.hits.map { it.rowKey })
            assertEquals("message:u1", controller.selectedHit?.rowKey)
            assertEquals("Timing A must emit zero extra jumps after user step", listOf("message:u2", "message:u1"), jumps)
        }

        // Timing B: beginContinue -> finishContinue starts suspended Continue scan -> step(true) -> scan resumes
        run {
            val jumps = mutableListOf<String>()
            val continueScanStarted = CompletableDeferred<Unit>()
            val releaseContinueScan = CompletableDeferred<Unit>()
            val scanCount = AtomicInteger(0)

            val controller = ChatFindController(
                scope = this,
                store = InMemoryBookmarkStore(),
                onJump = { jumps.add(it) },
                dispatcher = Dispatchers.Default,
                debounceMs = 0L,
                searchFn = { rows, query, includeTools ->
                    if (scanCount.incrementAndGet() == 2) {
                        continueScanStarted.complete(Unit)
                        releaseContinueScan.await()
                    }
                    search(rows, query, includeTools)
                },
            )
            val v1 = version(1uL)
            val initialRows = chatEntries(
                listOf(
                    msg("u1", ItemRole.USER, "first needle"),
                    msg("u2", ItemRole.USER, "second needle"),
                ),
            )
            controller.refresh(snapshot(initialRows, from = null, to = v1))
            controller.setQuery("needle", includeTools = false)
            controller.awaitIdle()
            assertEquals(listOf("message:u2"), jumps)

            val page = controller.beginContinue(v1)!!
            val v2 = version(2uL)
            val expandedRows = chatEntries(
                listOf(
                    msg("u0", ItemRole.USER, "older page needle"),
                    msg("u1", ItemRole.USER, "first needle"),
                    msg("u2", ItemRole.USER, "second needle"),
                ),
            )
            controller.finishContinue(
                page,
                snapshot(expandedRows, from = v1, to = v2, prepended = mapOf("u0" to "message:u0")),
            )
            continueScanStarted.await()

            // User steps while the Continue scan is suspended in flight.
            controller.step(forward = true)
            assertEquals("message:u1", controller.selectedHit?.rowKey)
            assertEquals(listOf("message:u2", "message:u1"), jumps)

            releaseContinueScan.complete(Unit)
            controller.awaitIdle()

            assertEquals(listOf("message:u2", "message:u1", "message:u0"), controller.hits.map { it.rowKey })
            assertEquals("message:u1", controller.selectedHit?.rowKey)
            assertEquals("Timing B must emit zero extra jumps after user step", listOf("message:u2", "message:u1"), jumps)
        }

        // Manual turn/bookmark navigation (`noteManualNavigation()`) revokes Continue jump in both Timing A & B.
        for (timingB in listOf(false, true)) {
            val jumps = mutableListOf<String>()
            val continueScanStarted = CompletableDeferred<Unit>()
            val releaseContinueScan = CompletableDeferred<Unit>()
            val scanCount = AtomicInteger(0)

            val controller = ChatFindController(
                scope = this,
                store = InMemoryBookmarkStore(),
                onJump = { jumps.add(it) },
                dispatcher = Dispatchers.Default,
                debounceMs = 0L,
                searchFn = { rows, query, includeTools ->
                    if (timingB && scanCount.incrementAndGet() == 2) {
                        continueScanStarted.complete(Unit)
                        releaseContinueScan.await()
                    }
                    search(rows, query, includeTools)
                },
            )
            val v1 = version(1uL)
            val initialRows = chatEntries(
                listOf(
                    msg("u1", ItemRole.USER, "turn 1 needle"),
                    msg("u2", ItemRole.USER, "turn 2 needle"),
                ),
            )
            controller.refresh(snapshot(initialRows, from = null, to = v1))
            controller.setQuery("needle", includeTools = false)
            controller.awaitIdle()
            jumps.clear()

            val page = controller.beginContinue(v1)!!
            val v2 = version(2uL)
            val expandedRows = chatEntries(
                listOf(
                    msg("u0", ItemRole.USER, "older turn needle"),
                    msg("u1", ItemRole.USER, "turn 1 needle"),
                    msg("u2", ItemRole.USER, "turn 2 needle"),
                ),
            )
            if (!timingB) {
                // Timing A: manual turn/bookmark jump before page returns.
                controller.noteManualNavigation()
                assertFalse(controller.isContinuePending)
                controller.finishContinue(
                    page,
                    snapshot(expandedRows, from = v1, to = v2, prepended = mapOf("u0" to "message:u0")),
                )
            } else {
                // Timing B: manual turn/bookmark jump while Continue scan is in flight.
                controller.finishContinue(
                    page,
                    snapshot(expandedRows, from = v1, to = v2, prepended = mapOf("u0" to "message:u0")),
                )
                continueScanStarted.await()
                controller.noteManualNavigation()
                releaseContinueScan.complete(Unit)
            }
            controller.awaitIdle()

            assertEquals(listOf("message:u2", "message:u1", "message:u0"), controller.hits.map { it.rowKey })
            assertEquals("message:u2", controller.selectedHit?.rowKey)
            assertTrue("Manual navigation (timingB=$timingB) must suppress continue jump", jumps.isEmpty())
        }
    }
}
