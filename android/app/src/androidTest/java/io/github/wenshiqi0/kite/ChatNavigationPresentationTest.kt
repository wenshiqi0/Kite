package io.github.wenshiqi0.kite

import android.content.Context
import android.content.Intent
import android.os.SystemClock
import android.view.View
import android.view.ViewTreeObserver
import android.widget.FrameLayout
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.unit.dp
import androidx.test.platform.app.InstrumentationRegistry
import io.github.wenshiqi0.kite.core.ActivityKind
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ConversationDeltaInfo
import io.github.wenshiqi0.kite.core.ConversationEditInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.ToolInfo
import io.github.wenshiqi0.kite.core.ToolPhase
import io.github.wenshiqi0.kite.ui.CHAT_ROW_SPACING_DP
import io.github.wenshiqi0.kite.ui.CHAT_TAIL_SPACER_DP
import io.github.wenshiqi0.kite.ui.ChatAnchor
import io.github.wenshiqi0.kite.ui.ChatAnchorTracker
import io.github.wenshiqi0.kite.ui.ChatEntry
import io.github.wenshiqi0.kite.ui.ChatEntryContent
import io.github.wenshiqi0.kite.ui.ChatFindBar
import io.github.wenshiqi0.kite.ui.ChatFindController
import io.github.wenshiqi0.kite.ui.ChatHistoryCacheWindow
import io.github.wenshiqi0.kite.ui.ChatPerformanceHud
import io.github.wenshiqi0.kite.ui.ChatPerformanceStats
import io.github.wenshiqi0.kite.ui.ChatPlacement
import io.github.wenshiqi0.kite.ui.ChatTailFollow
import io.github.wenshiqi0.kite.ui.ChatTimelineState
import io.github.wenshiqi0.kite.ui.ChatTurnSheet
import io.github.wenshiqi0.kite.ui.ChatViewport
import io.github.wenshiqi0.kite.ui.FindPage
import io.github.wenshiqi0.kite.ui.InMemoryBookmarkStore
import io.github.wenshiqi0.kite.ui.MarkdownRenderer
import io.github.wenshiqi0.kite.ui.MarkdownTextView
import io.github.wenshiqi0.kite.ui.SharedPrefsBookmarkStore
import io.github.wenshiqi0.kite.ui.TimelineChange
import io.github.wenshiqi0.kite.ui.TimelineSnapshot
import io.github.wenshiqi0.kite.ui.TimelineVersion
import io.github.wenshiqi0.kite.ui.chatEntries
import io.github.wenshiqi0.kite.ui.chatLayoutMetrics
import io.github.wenshiqi0.kite.ui.itemTopPx
import io.github.wenshiqi0.kite.ui.search
import io.github.wenshiqi0.kite.ui.tool
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import io.github.wenshiqi0.kite.ui.theme.KiteTheme
import java.util.Locale
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.abs
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Isolated offline Compose presentation tests and native long-transcript benchmarks covering
 * N1–N4, H1, pixel anchor stability (`max_drift_px == 0`), and `scope=native` `[KITE-BENCH]` runs.
 * Self-contained: never connects to a real host and never imports `src/test` fixtures.
 */
@OptIn(ExperimentalFoundationApi::class)
class ChatNavigationPresentationTest {
    private val test get() = InstrumentationRegistry.getInstrumentation()

    private fun main(block: () -> Unit) {
        var error: Throwable? = null
        test.runOnMainSync {
            try {
                block()
            } catch (caught: Throwable) {
                error = caught
            }
        }
        error?.let { throw it }
    }

    private fun waitFor(label: String, timeoutMs: Long = 15_000L, condition: () -> Boolean) {
        val end = SystemClock.uptimeMillis() + timeoutMs
        while (!condition() && SystemClock.uptimeMillis() < end) {
            SystemClock.sleep(30)
        }
        assertTrue(label, condition())
    }

    private fun withIsolatedPanel(
        content: @Composable () -> Unit,
        block: (activity: MainActivity, root: FrameLayout, panel: ComposeView) -> Unit,
    ) {
        val activity = test.startActivitySync(
            Intent(test.targetContext, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        ) as MainActivity
        val root = activity.findViewById<FrameLayout>(android.R.id.content)
        val originalViews = mutableListOf<View>()
        lateinit var panel: ComposeView
        try {
            main {
                for (i in 0 until root.childCount) {
                    root.getChildAt(i).let {
                        originalViews += it
                        it.visibility = View.INVISIBLE
                    }
                }
                panel = ComposeView(activity).apply {
                    setContent { KiteTheme { content() } }
                }
                root.addView(panel, FrameLayout.LayoutParams(-1, -1))
            }
            block(activity, root, panel)
        } finally {
            main {
                panel.disposeComposition()
                root.removeView(panel)
                originalViews.forEach { it.visibility = View.VISIBLE }
                activity.finish()
            }
        }
    }

    @Test
    fun findBarTurnsSheetPassiveRefreshAndHudLifecycle() {
        val prefsName = "kite_nav_test_bookmarks_${System.nanoTime()}"
        val contextId = "isolated-host/nav-session"
        val timeline = ChatTimelineState().apply {
            prepareContext(contextId)
            apply(
                ConversationDeltaInfo(
                    context = contextId,
                    revision = 1uL,
                    reset = true,
                    edits = listOf(ConversationEditInfo(0uL, 0uL, buildTurnsFixture(turnCount = 30))),
                ),
            )
        }

        val following = mutableStateOf(false)
        val hudEnabled = mutableStateOf(false)
        val perfStats = ChatPerformanceStats()
        val jumps = mutableListOf<String>()
        lateinit var listState: LazyListState
        lateinit var controller: ChatFindController
        lateinit var scope: CoroutineScope
        val bookmarkStore = SharedPrefsBookmarkStore(test.targetContext, prefsName = prefsName)

        try {
            withIsolatedPanel(
                content = {
                    listState = rememberLazyListState(cacheWindow = ChatHistoryCacheWindow)
                    scope = rememberCoroutineScope()
                    controller = remember(bookmarkStore) {
                        ChatFindController(
                            scope = scope,
                            store = bookmarkStore,
                            onJump = { key ->
                                jumps.add(key)
                                val rowIdx = timeline.rowIndexOf(key) ?: return@ChatFindController
                                following.value = false
                                scope.launch { listState.scrollToItem(rowIdx, 0) }
                            },
                            debounceMs = 0L,
                        ).also { it.resetForContext(contextId) }
                    }
                    val lastVersion = remember { arrayOf<TimelineVersion?>(null) }
                    val version = timeline.version
                    LaunchedEffect(version) {
                        if (lastVersion[0] != version) {
                            val snap = timeline.snapshotSince(lastVersion[0])
                            lastVersion[0] = version
                            controller.refresh(snap)
                        }
                    }

                    val onSample: ((Long) -> Unit)? = remember(hudEnabled.value) {
                        if (hudEnabled.value) {
                            { ns -> perfStats.recordLayout(ns, timeline.rows.size) }
                        } else {
                            null
                        }
                    }

                    Column(Modifier.fillMaxSize().background(KiteColors.Surface)) {
                        ChatFindBar(
                            controller = controller,
                            hasOlder = false,
                            loading = false,
                            onContinue = {},
                        )
                        ChatViewport(
                            state = listState,
                            context = contextId,
                            following = { following.value },
                            modifier = Modifier.weight(1f).fillMaxWidth().background(KiteColors.Background),
                        ) {
                            LazyColumn(
                                modifier = Modifier.fillMaxSize().chatLayoutMetrics(onSample),
                                state = listState,
                                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 10.dp),
                                verticalArrangement = Arrangement.spacedBy(CHAT_ROW_SPACING_DP.dp),
                            ) {
                                items(timeline.rows, key = { it.key }, contentType = { if (it is ChatEntry.Work) "work" else "item" }) { entry ->
                                    ChatEntryContent(entry) { _, _ -> }
                                }
                                item(key = "conversation-tail") { Spacer(Modifier.height(CHAT_TAIL_SPACER_DP.dp)) }
                            }
                            if (hudEnabled.value) {
                                ChatPerformanceHud(
                                    enabled = true,
                                    stats = perfStats,
                                    rowCount = timeline.rows.size,
                                    modifier = Modifier.align(Alignment.TopEnd).padding(8.dp),
                                )
                            }
                        }
                        ChatTurnSheet(
                            controller = controller,
                            onJump = { key ->
                                jumps.add(key)
                                val rowIdx = timeline.rowIndexOf(key) ?: return@ChatTurnSheet
                                following.value = false
                                scope.launch { listState.scrollToItem(rowIdx, 0) }
                            },
                        )
                    }
                },
            ) { _, root, _ ->
                waitFor("Turns indexed") { controller.turns.size == 30 }

                // H1: HUD disabled records zero samples and nil FPS.
                assertEquals(0, perfStats.sampleCount)
                assertNull(perfStats.fps)
                assertNull(perfStats.heapMiB)

                // Enable HUD -> layout samples recorded, heap populated, FPS remains null.
                main { hudEnabled.value = true; root.requestLayout() }
                waitFor("HUD captures layout and heap samples") {
                    perfStats.sampleCount > 0 && perfStats.heapMiB != null
                }
                assertNull("Layout passes must never synthesize FPS", perfStats.fps)

                // Disable HUD -> polling stops and stats reset cleanly.
                main { hudEnabled.value = false }
                waitFor("HUD reset after disable") { perfStats.sampleCount == 0 && perfStats.heapMiB == null }

                // Position reader in middle history and capture anchor before toggling find bar.
                main { scope.launch { listState.scrollToItem(15, 0) } }
                waitFor("Scrolled to row 15") { listState.firstVisibleItemIndex == 15 }
                var anchorBefore: ChatAnchor? = null
                main {
                    val info = listState.layoutInfo
                    val item = info.visibleItemsInfo.first { it.index == 15 }
                    anchorBefore = ChatAnchor(item.key as String, itemTopPx(item.offset, info.viewportStartOffset))
                }
                val expectedAnchor = requireNotNull(anchorBefore)

                // Open find bar without query: anchor stays at exact top pixel (max_drift_px == 0).
                val sampledFrames = AtomicInteger(0)
                val missingAnchorFrames = AtomicInteger(0)
                val maxFindOpenDriftPx = AtomicInteger(0)
                var drawListener: ViewTreeObserver.OnDrawListener? = null
                main {
                    drawListener = ViewTreeObserver.OnDrawListener {
                        sampledFrames.incrementAndGet()
                        val info = listState.layoutInfo
                        val current = info.visibleItemsInfo.firstOrNull { it.key == expectedAnchor.key }
                        if (current == null) {
                            missingAnchorFrames.incrementAndGet()
                        } else {
                            val drift = abs(itemTopPx(current.offset, info.viewportStartOffset) - expectedAnchor.yPx)
                            maxFindOpenDriftPx.accumulateAndGet(drift, ::maxOf)
                        }
                    }.also { root.viewTreeObserver.addOnDrawListener(it) }
                    controller.openFind()
                }
                test.waitForIdleSync()
                SystemClock.sleep(100)
                main {
                    drawListener?.let { root.viewTreeObserver.removeOnDrawListener(it) }
                    drawListener = null
                }
                assertTrue("Expected drawn frames on find bar open", sampledFrames.get() > 0)
                assertEquals("Anchor disappeared on find bar open frames", 0, missingAnchorFrames.get())
                assertEquals("Opening find bar must keep anchor top stable", 0, maxFindOpenDriftPx.get())

                // Run explicit query -> jumps once to latest match.
                main { controller.setQuery("NEEDLE_TOKEN", includeTools = false) }
                waitFor("Find query finishes") { !controller.isSearching && controller.hits.size == 3 }
                assertEquals(1, jumps.size)
                val jumpsAfterSearch = jumps.size

                // Step next -> jumps to second hit.
                main { controller.step(forward = true) }
                waitFor("Stepped to second hit") { controller.selectedIndex == 1 }
                assertEquals(jumpsAfterSearch + 1, jumps.size)
                val jumpsBeforePassive = jumps.size

                // Passive refresh adding a new matching tail message must emit ZERO jumps (N2).
                main {
                    timeline.apply(
                        ConversationDeltaInfo(
                            context = contextId,
                            revision = 2uL,
                            reset = false,
                            edits = listOf(
                                ConversationEditInfo(
                                    timeline.messages.size.toULong(),
                                    0uL,
                                    listOf(
                                        ItemInfo(
                                            id = "passive-tail-hit",
                                            role = ItemRole.ASSISTANT,
                                            blocks = listOf(BlockInfo.Text("Passive tail NEEDLE_TOKEN update")),
                                            intermediate = false,
                                            origin = null,
                                        ),
                                    ),
                                ),
                            ),
                        ),
                    )
                }
                waitFor("Passive refresh updates hits to 4") { !controller.isSearching && controller.hits.size == 4 }
                assertEquals("Passive refresh must never navigate", jumpsBeforePassive, jumps.size)

                // Turn sheet & persistent bookmark across SharedPrefsBookmarkStore restart (N1).
                val turnKey = controller.turns[5].key
                main {
                    controller.openTurns()
                    controller.toggleBookmark(turnKey)
                }
                waitFor("Bookmark toggled") { turnKey in controller.bookmarks }
                val persistedAfterRestart = runBlocking {
                    SharedPrefsBookmarkStore(test.targetContext, prefsName = prefsName).read(contextId)
                }
                assertTrue("Bookmark must persist across store recreation", turnKey in persistedAfterRestart)

                main { controller.close() }
                waitFor("Overlays closed") { !controller.hasOpenOverlay }
            }
        } finally {
            test.targetContext.getSharedPreferences(prefsName, Context.MODE_PRIVATE).edit().clear().apply()
        }
    }

    @Test
    fun explicitContinueMergedWorkGroupAndZeroDriftPrependDraws() {
        // Part A: N3/N4 cross-page merged boundary work group (0 net rows) + tail-hit-first race.
        val mergeCtx = "isolated-host/n3-merge"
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
        val hitTool = plainTool.copy(output = "matched MERGE_NEEDLE")
        fun toolItem(id: String, tool: ToolInfo) = ItemInfo(id, ItemRole.TOOL, listOf(BlockInfo.Tool(tool)), false, null)

        val mergeTimeline = ChatTimelineState().apply {
            prepareContext(mergeCtx)
            apply(
                ConversationDeltaInfo(
                    context = mergeCtx,
                    revision = 1uL,
                    reset = true,
                    edits = listOf(
                        ConversationEditInfo(
                            0uL,
                            0uL,
                            listOf(
                                toolItem("c", plainTool),
                                toolItem("d", plainTool),
                                ItemInfo("a2", ItemRole.ASSISTANT, listOf(BlockInfo.Text("initial tail")), false, null),
                            ),
                        ),
                    ),
                ),
            )
        }

        val mergeJumps = mutableListOf<String>()
        lateinit var mergeList: LazyListState
        lateinit var mergeController: ChatFindController
        lateinit var mergeScope: CoroutineScope

        withIsolatedPanel(
            content = {
                mergeList = rememberLazyListState(cacheWindow = ChatHistoryCacheWindow)
                mergeScope = rememberCoroutineScope()
                mergeController = remember {
                    ChatFindController(
                        scope = mergeScope,
                        store = InMemoryBookmarkStore(),
                        onJump = { key ->
                            mergeJumps.add(key)
                            val rowIdx = mergeTimeline.rowIndexOf(key) ?: return@ChatFindController
                            mergeScope.launch { mergeList.scrollToItem(rowIdx, 0) }
                        },
                        debounceMs = 0L,
                    ).also { it.resetForContext(mergeCtx) }
                }
                val lastVersion = remember { arrayOf<TimelineVersion?>(null) }
                val version = mergeTimeline.version
                LaunchedEffect(version) {
                    if (lastVersion[0] != version) {
                        val snap = mergeTimeline.snapshotSince(lastVersion[0])
                        lastVersion[0] = version
                        mergeController.refresh(snap)
                    }
                }
                LazyColumn(Modifier.fillMaxSize(), state = mergeList) {
                    items(mergeTimeline.rows, key = { it.key }) { entry ->
                        ChatEntryContent(entry) { _, _ -> }
                    }
                }
            },
        ) { _, _, _ ->
            waitFor("Merge timeline mounted") { mergeTimeline.rows.size == 2 }
            main {
                mergeController.openFind()
                mergeController.setQuery("MERGE_NEEDLE", includeTools = true)
            }
            waitFor("Initial search finished") { !mergeController.isSearching }
            assertTrue(mergeJumps.isEmpty())

            lateinit var page: FindPage
            main {
                page = requireNotNull(mergeController.beginContinue(mergeTimeline.version))
                // Tail match arrives first: must NOT jump or consume pending continue.
                mergeTimeline.apply(
                    ConversationDeltaInfo(
                        context = mergeCtx,
                        revision = 2uL,
                        reset = false,
                        edits = listOf(
                            ConversationEditInfo(
                                2uL,
                                1uL,
                                listOf(ItemInfo("a2", ItemRole.ASSISTANT, listOf(BlockInfo.Text("tail MERGE_NEEDLE")), false, null)),
                            ),
                        ),
                    ),
                )
            }
            waitFor("Tail update scanned") { !mergeController.isSearching && mergeController.hits.size == 1 }
            assertTrue("Tail match must not trigger continue jump", mergeJumps.isEmpty())
            assertTrue("Continue intent must stay pending across tail delta", mergeController.isContinuePending)

            // Prepend [a, b] into work:c with 0 net added rows (only b matches).
            main {
                mergeTimeline.apply(
                    ConversationDeltaInfo(
                        context = mergeCtx,
                        revision = 3uL,
                        reset = false,
                        edits = listOf(ConversationEditInfo(0uL, 0uL, listOf(toolItem("a", plainTool), toolItem("b", hitTool)))),
                    ),
                )
                assertEquals("Boundary merge adds 0 net rows", 2, mergeTimeline.rows.size)
                mergeController.finishContinue(page, mergeTimeline.snapshotSince(page.base))
            }
            waitFor("Continue jumps once to merged work:c") { mergeJumps == listOf("work:c") && !mergeController.isContinuePending }
        }

        // Part B: Pixel-exact zero-drift prepend draws including final batch removing history:older.
        val prependCtx = "isolated-host/pixel-prepend"
        val fullEntries = chatEntries(DeviceSyntheticTranscript.makeItemsForExactRows(180))
        val prependTimeline = ChatTimelineState().apply {
            prepareContext(prependCtx)
            apply(
                ConversationDeltaInfo(
                    context = prependCtx,
                    revision = 1uL,
                    reset = true,
                    edits = listOf(
                        ConversationEditInfo(0uL, 0uL, DeviceSyntheticTranscript.expandEntries(fullEntries.subList(120, 180))),
                    ),
                ),
            )
        }
        val hasOlder = mutableStateOf(true)
        val anchorTracker = ChatAnchorTracker()
        var pendingBaseVersion: TimelineVersion? = null
        lateinit var prependList: LazyListState
        lateinit var prependScope: CoroutineScope

        withIsolatedPanel(
            content = {
                prependList = rememberLazyListState(cacheWindow = ChatHistoryCacheWindow)
                prependScope = rememberCoroutineScope()
                val leadingRows = if (hasOlder.value) 1 else 0
                val correction: () -> ChatPlacement? = {
                    val base = pendingBaseVersion
                    if (base != null && prependTimeline.version != base) {
                        pendingBaseVersion = null
                        anchorTracker.consumeCorrection(prependTimeline::rowIndexOf, leadingRows, prependList.layoutInfo)
                    } else {
                        null
                    }
                }
                ChatViewport(
                    state = prependList,
                    context = prependCtx,
                    following = { false },
                    modifier = Modifier.fillMaxSize().background(KiteColors.Background),
                    anchorCorrection = correction,
                ) {
                    LazyColumn(
                        modifier = Modifier.fillMaxSize(),
                        state = prependList,
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 10.dp),
                        verticalArrangement = Arrangement.spacedBy(CHAT_ROW_SPACING_DP.dp),
                    ) {
                        if (hasOlder.value) {
                            item(key = "history:older") {
                                Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                                    TextButton(onClick = {}) { Text("Load older") }
                                }
                            }
                        }
                        items(prependTimeline.rows, key = { it.key }, contentType = { if (it is ChatEntry.Work) "work" else "item" }) { entry ->
                            ChatEntryContent(entry) { _, _ -> }
                        }
                        item(key = "conversation-tail") { Spacer(Modifier.height(CHAT_TAIL_SPACER_DP.dp)) }
                    }
                }
            },
        ) { _, root, _ ->
            waitFor("Prepend list settled") { prependList.layoutInfo.visibleItemsInfo.isNotEmpty() }
            var currentStart = 120
            var revision = 2uL
            var maxDriftPx = 0

            for (batch in 0 until 3) {
                val isFinal = batch == 2
                val nextStart = if (isFinal) 0 else currentStart - 40
                val pageItems = DeviceSyntheticTranscript.expandEntries(fullEntries.subList(nextStart, currentStart))

                main { prependScope.launch { prependList.scrollToItem(0, 12) } }
                waitFor("Positioned near top before batch $batch") {
                    prependList.layoutInfo.visibleItemsInfo.any { it.key is String && prependTimeline.rowIndexOf(it.key as String) != null }
                }
                test.waitForIdleSync()

                lateinit var anchor: ChatAnchor
                val sampledFrames = AtomicInteger(0)
                val missingAnchorFrames = AtomicInteger(0)
                val batchMaxDriftPx = AtomicInteger(0)
                var listener: ViewTreeObserver.OnDrawListener? = null
                main {
                    anchor = requireNotNull(anchorTracker.capture(prependList.layoutInfo, prependTimeline::rowIndexOf))
                    pendingBaseVersion = prependTimeline.version
                    listener = ViewTreeObserver.OnDrawListener {
                        sampledFrames.incrementAndGet()
                        val info = prependList.layoutInfo
                        val item = info.visibleItemsInfo.firstOrNull { it.key == anchor.key }
                        if (item == null) {
                            missingAnchorFrames.incrementAndGet()
                        } else {
                            val drift = abs(itemTopPx(item.offset, info.viewportStartOffset) - anchor.yPx)
                            batchMaxDriftPx.accumulateAndGet(drift, ::maxOf)
                        }
                    }.also { root.viewTreeObserver.addOnDrawListener(it) }

                    prependTimeline.apply(
                        ConversationDeltaInfo(
                            context = prependCtx,
                            revision = revision,
                            reset = false,
                            edits = listOf(ConversationEditInfo(0uL, 0uL, pageItems)),
                        ),
                    )
                    revision += 1uL
                    if (isFinal) hasOlder.value = false
                }
                currentStart = nextStart
                waitFor("Batch $batch applied and drawn") {
                    prependTimeline.rows.size == 180 - currentStart && sampledFrames.get() > 0
                }
                test.waitForIdleSync()
                SystemClock.sleep(80)
                main {
                    listener?.let { root.viewTreeObserver.removeOnDrawListener(it) }
                    listener = null
                }
                assertTrue("Batch $batch expected drawn frames", sampledFrames.get() > 0)
                assertEquals("Batch $batch had missing anchor frames", 0, missingAnchorFrames.get())
                val batchMax = batchMaxDriftPx.get()
                maxDriftPx = maxOf(maxDriftPx, batchMax)
                assertEquals("Batch $batch drifted reading anchor by $batchMax px", 0, batchMax)
                assertTrue("Batch $batch must not snap back to tail", prependList.canScrollForward)
            }
            assertEquals("Expected zero max pixel drift across all prepend draws", 0, maxDriftPx)
        }
    }

    @Test
    fun offlineNativeLongTranscriptBenchmarks() {
        runNative20kOpenBenchmark()
        runNative5kPrependBenchmark()
        runNative6kStreamingMarkdownBenchmark()
        runNative5kScrollUpBenchmark()
        runNative20kFindBenchmark()
    }

    private fun runNative20kOpenBenchmark() {
        val targetRows = 20_000
        val items = DeviceSyntheticTranscript.makeItemsForExactRows(targetRows)
        val timeline = ChatTimelineState()
        val ctx = "native-bench/20k-open"
        timeline.prepareContext(ctx)

        val timelineStartNs = System.nanoTime()
        timeline.apply(
            ConversationDeltaInfo(ctx, 1uL, true, listOf(ConversationEditInfo(0uL, 0uL, items))),
        )
        val timelineMs = (System.nanoTime() - timelineStartNs) / 1_000_000.0
        assertEquals(targetRows, timeline.rows.size)

        val appeared = LinkedHashSet<String>()
        lateinit var listState: LazyListState
        val openStartNs = System.nanoTime()

        withIsolatedPanel(
            content = {
                listState = rememberLazyListState(cacheWindow = ChatHistoryCacheWindow)
                ChatTailFollow(listState, ctx) { true }
                ChatViewport(listState, ctx, { true }, Modifier.fillMaxSize().background(KiteColors.Background)) {
                    LazyColumn(
                        modifier = Modifier.fillMaxSize(),
                        state = listState,
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 10.dp),
                        verticalArrangement = Arrangement.spacedBy(CHAT_ROW_SPACING_DP.dp),
                    ) {
                        items(timeline.rows, key = { it.key }, contentType = { if (it is ChatEntry.Work) "work" else "item" }) { entry ->
                            DisposableEffect(entry.key) {
                                appeared.add(entry.key)
                                onDispose {}
                            }
                            ChatEntryContent(entry) { _, _ -> }
                        }
                        item(key = "conversation-tail") { Spacer(Modifier.height(CHAT_TAIL_SPACER_DP.dp)) }
                    }
                }
            },
        ) { _, _, _ ->
            waitFor("20k transcript settled at latest row", timeoutMs = 20_000L) {
                !listState.canScrollForward &&
                    listState.layoutInfo.visibleItemsInfo.any { it.key == "message:bench-latest-row" }
            }
            val openMs = (System.nanoTime() - openStartNs) / 1_000_000.0
            assertTrue("20k offscreen rows must stay lazy (appeared=${appeared.size})", appeared.size < targetRows / 50)
            val heapMiB = ChatPerformanceStats.readRuntimeHeapMiB()
            val fields = buildList {
                add("items=${items.size}")
                add("rows=${timeline.rows.size}")
                add(String.format(Locale.ROOT, "timeline_ms=%.2f", timelineMs))
                add(String.format(Locale.ROOT, "open_ms=%.2f", openMs))
                add("appeared=${appeared.size}")
                heapMiB?.let { add(String.format(Locale.ROOT, "heap_mib=%.1f", it)) }
            }
            emitNativeBench("stress_20k_open_and_timeline", fields)
        }
    }

    private fun runNative5kPrependBenchmark() {
        val totalRows = 5_000
        val initialTail = 300
        val batchCount = 10
        val batchSize = (totalRows - initialTail) / batchCount
        val fullEntries = chatEntries(DeviceSyntheticTranscript.makeItemsForExactRows(totalRows))
        val ctx = "native-bench/prepend-5k"
        var currentStart = totalRows - initialTail

        val timeline = ChatTimelineState().apply {
            prepareContext(ctx)
            apply(
                ConversationDeltaInfo(
                    ctx,
                    1uL,
                    true,
                    listOf(ConversationEditInfo(0uL, 0uL, DeviceSyntheticTranscript.expandEntries(fullEntries.subList(currentStart, totalRows)))),
                ),
            )
        }
        val hasOlder = mutableStateOf(true)
        val tracker = ChatAnchorTracker()
        var pendingBase: TimelineVersion? = null
        lateinit var listState: LazyListState
        lateinit var scope: CoroutineScope

        withIsolatedPanel(
            content = {
                listState = rememberLazyListState(cacheWindow = ChatHistoryCacheWindow)
                scope = rememberCoroutineScope()
                val leading = if (hasOlder.value) 1 else 0
                val correction: () -> ChatPlacement? = {
                    val base = pendingBase
                    if (base != null && timeline.version != base) {
                        pendingBase = null
                        tracker.consumeCorrection(timeline::rowIndexOf, leading, listState.layoutInfo)
                    } else {
                        null
                    }
                }
                ChatViewport(listState, ctx, { false }, Modifier.fillMaxSize().background(KiteColors.Background), anchorCorrection = correction) {
                    LazyColumn(
                        modifier = Modifier.fillMaxSize(),
                        state = listState,
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 10.dp),
                        verticalArrangement = Arrangement.spacedBy(CHAT_ROW_SPACING_DP.dp),
                    ) {
                        if (hasOlder.value) {
                            item(key = "history:older") {
                                Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                                    TextButton(onClick = {}) { Text("Load older") }
                                }
                            }
                        }
                        items(timeline.rows, key = { it.key }, contentType = { if (it is ChatEntry.Work) "work" else "item" }) { entry ->
                            ChatEntryContent(entry) { _, _ -> }
                        }
                        item(key = "conversation-tail") { Spacer(Modifier.height(CHAT_TAIL_SPACER_DP.dp)) }
                    }
                }
            },
        ) { _, root, _ ->
            waitFor("5k prepend view mounted") { listState.layoutInfo.visibleItemsInfo.isNotEmpty() }
            val durationsMs = ArrayList<Double>(batchCount)
            var maxDriftPx = 0
            var rev = 2uL

            for (batch in 0 until batchCount) {
                val isFinal = batch == batchCount - 1
                val nextStart = if (isFinal) 0 else maxOf(0, currentStart - batchSize)
                val pageItems = DeviceSyntheticTranscript.expandEntries(fullEntries.subList(nextStart, currentStart))

                main { scope.launch { listState.scrollToItem(0, 10) } }
                test.waitForIdleSync()
                waitFor("Top anchored row visible") {
                    listState.layoutInfo.visibleItemsInfo.any { it.key is String && timeline.rowIndexOf(it.key as String) != null }
                }

                lateinit var anchor: ChatAnchor
                val sampledFrames = AtomicInteger(0)
                val missingAnchorFrames = AtomicInteger(0)
                val batchMaxDriftPx = AtomicInteger(0)
                var listener: ViewTreeObserver.OnDrawListener? = null
                val startNs = System.nanoTime()
                main {
                    anchor = requireNotNull(tracker.capture(listState.layoutInfo, timeline::rowIndexOf))
                    pendingBase = timeline.version
                    listener = ViewTreeObserver.OnDrawListener {
                        sampledFrames.incrementAndGet()
                        val info = listState.layoutInfo
                        val item = info.visibleItemsInfo.firstOrNull { it.key == anchor.key }
                        if (item == null) {
                            missingAnchorFrames.incrementAndGet()
                        } else {
                            val drift = abs(itemTopPx(item.offset, info.viewportStartOffset) - anchor.yPx)
                            batchMaxDriftPx.accumulateAndGet(drift, ::maxOf)
                        }
                    }.also { root.viewTreeObserver.addOnDrawListener(it) }
                    timeline.apply(ConversationDeltaInfo(ctx, rev, false, listOf(ConversationEditInfo(0uL, 0uL, pageItems))))
                    rev += 1uL
                    if (isFinal) hasOlder.value = false
                }
                currentStart = nextStart
                waitFor("5k prepend batch $batch settled") {
                    timeline.rows.size == totalRows - currentStart && sampledFrames.get() > 0
                }
                test.waitForIdleSync()
                durationsMs.add((System.nanoTime() - startNs) / 1_000_000.0)
                main {
                    listener?.let { root.viewTreeObserver.removeOnDrawListener(it) }
                    listener = null
                }
                assertTrue("Batch $batch expected drawn frames", sampledFrames.get() > 0)
                assertEquals("Batch $batch had missing anchor frames", 0, missingAnchorFrames.get())
                val batchMax = batchMaxDriftPx.get()
                maxDriftPx = maxOf(maxDriftPx, batchMax)
                assertEquals("Batch $batch drifted by $batchMax px", 0, batchMax)
                assertTrue("Batch $batch must stay away from bottom", listState.canScrollForward)
            }

            val p50 = ChatPerformanceStats.percentile(durationsMs, 0.50)
            val p95 = ChatPerformanceStats.percentile(durationsMs, 0.95)
            val heapMiB = ChatPerformanceStats.readRuntimeHeapMiB()
            val fields = buildList {
                add("rows=$totalRows")
                add("batches=$batchCount")
                add(String.format(Locale.ROOT, "p50_ms=%.2f", p50))
                add(String.format(Locale.ROOT, "p95_ms=%.2f", p95))
                add(String.format(Locale.ROOT, "total_ms=%.2f", durationsMs.sum()))
                add("max_drift_px=$maxDriftPx")
                heapMiB?.let { add(String.format(Locale.ROOT, "heap_mib=%.1f", it)) }
            }
            emitNativeBench("history_prepend_5k_anchor", fields)
        }
    }

    private fun runNative6kStreamingMarkdownBenchmark() {
        val fullMarkdown = DeviceSyntheticTranscript.makeStreamingMarkdown(targetCharacters = 6_000)
        val chunkCount = 150
        val prefixes = DeviceSyntheticTranscript.streamingPrefixes(fullMarkdown, chunkCount)
        val parseSamplesMs = ArrayList<Double>(chunkCount)
        val layoutSamplesMs = ArrayList<Double>(chunkCount)
        var finalReparses = -1
        var totalMs = 0.0

        main {
            MarkdownRenderer.resetCacheForTesting()
            val view = MarkdownTextView(test.targetContext)
            val widthPx = (340 * test.targetContext.resources.displayMetrics.density).toInt()
            val widthSpec = View.MeasureSpec.makeMeasureSpec(widthPx, View.MeasureSpec.EXACTLY)
            val heightSpec = View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED)

            val totalStartNs = System.nanoTime()
            for (prefix in prefixes) {
                val parseStartNs = System.nanoTime()
                val plan = MarkdownRenderer.resolveDocument(
                    context = test.targetContext,
                    value = prefix,
                    streaming = true,
                    allowAttachments = false,
                )
                parseSamplesMs.add((System.nanoTime() - parseStartNs) / 1_000_000.0)

                val layoutStartNs = System.nanoTime()
                view.bindPlan(plan, emptyList()) {}
                view.measure(widthSpec, heightSpec)
                view.layout(0, 0, view.measuredWidth, view.measuredHeight)
                layoutSamplesMs.add((System.nanoTime() - layoutStartNs) / 1_000_000.0)
            }
            totalMs = (System.nanoTime() - totalStartNs) / 1_000_000.0

            val beforeFinalize = MarkdownRenderer.cacheStats()
            view.bind(fullMarkdown, inProgress = false)
            MarkdownRenderer.clearStreamingCacheForTesting()
            MarkdownRenderer.resolveDocument(test.targetContext, fullMarkdown, streaming = false, allowAttachments = false)
            val afterFinalize = MarkdownRenderer.cacheStats()
            finalReparses = (afterFinalize.blocksParsed - beforeFinalize.blocksParsed) +
                (afterFinalize.fullDocumentParses - beforeFinalize.fullDocumentParses)
        }

        assertEquals("Equivalent finalized Markdown must require 0 reparses", 0, finalReparses)
        val sections = fullMarkdown.split("\n\n").count { it.startsWith("## ") }
        val heapMiB = ChatPerformanceStats.readRuntimeHeapMiB()
        val fields = buildList {
            add("chunks=$chunkCount")
            add("chars=${fullMarkdown.length}")
            add("sections=$sections")
            add(String.format(Locale.ROOT, "parse_p50_ms=%.2f", ChatPerformanceStats.percentile(parseSamplesMs, 0.50)))
            add(String.format(Locale.ROOT, "parse_p95_ms=%.2f", ChatPerformanceStats.percentile(parseSamplesMs, 0.95)))
            add(String.format(Locale.ROOT, "layout_p50_ms=%.2f", ChatPerformanceStats.percentile(layoutSamplesMs, 0.50)))
            add(String.format(Locale.ROOT, "layout_p95_ms=%.2f", ChatPerformanceStats.percentile(layoutSamplesMs, 0.95)))
            add("final_reparses=$finalReparses")
            add(String.format(Locale.ROOT, "total_ms=%.2f", totalMs))
            heapMiB?.let { add(String.format(Locale.ROOT, "heap_mib=%.1f", it)) }
        }
        emitNativeBench("streaming_6k_markdown_growth", fields)
    }

    private fun runNative5kScrollUpBenchmark() {
        val totalRows = 5_000
        val scrollSteps = 60
        val ctx = "native-bench/scroll-5k"
        val timeline = ChatTimelineState().apply {
            prepareContext(ctx)
            apply(
                ConversationDeltaInfo(
                    ctx,
                    1uL,
                    true,
                    listOf(ConversationEditInfo(0uL, 0uL, DeviceSyntheticTranscript.makeItemsForExactRows(totalRows))),
                ),
            )
        }
        val appeared = LinkedHashSet<String>()
        val following = mutableStateOf(true)
        lateinit var listState: LazyListState
        lateinit var scope: CoroutineScope

        withIsolatedPanel(
            content = {
                listState = rememberLazyListState(cacheWindow = ChatHistoryCacheWindow)
                scope = rememberCoroutineScope()
                ChatTailFollow(listState, ctx) { following.value }
                ChatViewport(listState, ctx, { following.value }, Modifier.fillMaxSize().background(KiteColors.Background)) {
                    LazyColumn(
                        modifier = Modifier.fillMaxSize(),
                        state = listState,
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 10.dp),
                        verticalArrangement = Arrangement.spacedBy(CHAT_ROW_SPACING_DP.dp),
                    ) {
                        items(timeline.rows, key = { it.key }, contentType = { if (it is ChatEntry.Work) "work" else "item" }) { entry ->
                            DisposableEffect(entry.key) {
                                appeared.add(entry.key)
                                onDispose {}
                            }
                            ChatEntryContent(entry) { _, _ -> }
                        }
                        item(key = "conversation-tail") { Spacer(Modifier.height(CHAT_TAIL_SPACER_DP.dp)) }
                    }
                }
            },
        ) { _, _, _ ->
            waitFor("5k scroll view settled at tail") { !listState.canScrollForward && listState.layoutInfo.visibleItemsInfo.isNotEmpty() }
            val stepPx = 140f * test.targetContext.resources.displayMetrics.density
            val samplesMs = ArrayList<Double>(scrollSteps)
            var overBudgetSteps = 0

            main { following.value = false }
            repeat(scrollSteps) { step ->
                val startNs = System.nanoTime()
                main { scope.launch { listState.scrollBy(-stepPx) } }
                test.waitForIdleSync()
                val stepMs = (System.nanoTime() - startNs) / 1_000_000.0
                samplesMs.add(stepMs)
                if (stepMs > ChatPerformanceStats.OVER_BUDGET_THRESHOLD_MS) overBudgetSteps++
                assertTrue("Expected visible rows at scroll step $step", listState.layoutInfo.visibleItemsInfo.isNotEmpty())
            }
            assertTrue("Scroll up must leave tail", listState.canScrollForward)
            val heapMiB = ChatPerformanceStats.readRuntimeHeapMiB()
            val fields = buildList {
                add("rows=$totalRows")
                add("steps=$scrollSteps")
                add("appeared=${appeared.size}")
                add(String.format(Locale.ROOT, "p50_ms=%.2f", ChatPerformanceStats.percentile(samplesMs, 0.50)))
                add(String.format(Locale.ROOT, "p95_ms=%.2f", ChatPerformanceStats.percentile(samplesMs, 0.95)))
                add("over_budget_steps=$overBudgetSteps")
                heapMiB?.let { add(String.format(Locale.ROOT, "heap_mib=%.1f", it)) }
            }
            emitNativeBench("scroll_up_long_transcript", fields)
        }
    }

    private fun runNative20kFindBenchmark() {
        val targetRows = 20_000
        val queryIterations = 20
        val uniqueToken = "KITE_BENCH_FIND_20K_NEEDLE"
        val entries = chatEntries(DeviceSyntheticTranscript.makeItemsForExactRows(targetRows)).toMutableList()
        val earlyProse = entries.indexOfFirst { it is ChatEntry.Message && it.message.role == ItemRole.ASSISTANT }
        val lateProse = entries.indexOfLast { it is ChatEntry.Message && it.message.role == ItemRole.ASSISTANT }
        for (idx in listOf(earlyProse, lateProse)) {
            val row = entries[idx] as ChatEntry.Message
            entries[idx] = ChatEntry.Message(row.message.copy(blocks = row.message.blocks + BlockInfo.Text("\n$uniqueToken")))
        }
        val workIdx = entries.indexOfFirst { it is ChatEntry.Work && it.calls.size >= 2 }
        val workRow = entries[workIdx] as ChatEntry.Work
        val updated = workRow.messages.toMutableList()
        val firstTool = updated[0].tool!!
        updated[0] = updated[0].copy(blocks = listOf(BlockInfo.Tool(firstTool.copy(output = "${firstTool.output} $uniqueToken"))))
        val lastTool = updated.last().tool!!
        updated[updated.lastIndex] = updated.last().copy(blocks = listOf(BlockInfo.Tool(lastTool.copy(output = "${lastTool.output} $uniqueToken"))))
        entries[workIdx] = workRow.copy(messages = updated)
        val frozen = entries.toList()

        runBlocking {
            for (includeTools in listOf(false, true)) {
                val samplesMs = ArrayList<Double>(queryIterations)
                var matchedRows = 0
                var matches = 0
                withContext(Dispatchers.Default) {
                    repeat(queryIterations) {
                        val startNs = System.nanoTime()
                        val hits = search(frozen, uniqueToken, includeTools)
                        samplesMs.add((System.nanoTime() - startNs) / 1_000_000.0)
                        matchedRows = hits.size
                        matches = hits.sumOf { it.count }
                    }
                }
                assertEquals(if (includeTools) 3 else 2, matchedRows)
                assertEquals(if (includeTools) 4 else 2, matches)

                // Independent of pure scan timing, mount a real ChatFindController and measure
                // passive refresh jump callbacks across 0->1 hit, streaming tail update, and normal prepend.
                var passiveJumpCount = 0
                val passiveCtx = "native-bench/find-20k-passive-$includeTools"
                val controller = ChatFindController(
                    scope = this,
                    store = InMemoryBookmarkStore(),
                    onJump = { passiveJumpCount++ },
                    dispatcher = Dispatchers.Default,
                    debounceMs = 0L,
                )
                val v1 = TimelineVersion(passiveCtx, 1uL, 1L)
                val initialBaseRows = chatEntries(
                    listOf(
                        ItemInfo(
                            id = "bench-passive-base",
                            role = ItemRole.ASSISTANT,
                            blocks = listOf(BlockInfo.Text("initial baseline without match")),
                            intermediate = false,
                            origin = null,
                        ),
                    ),
                )
                controller.resetForContext(passiveCtx)
                controller.refresh(
                    TimelineSnapshot(
                        rows = initialBaseRows,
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
                controller.openFind()
                controller.setQuery(uniqueToken, includeTools = includeTools)
                controller.awaitIdle()
                assertEquals(0, controller.hits.size)
                assertEquals(0, passiveJumpCount)

                // 1) Passive 0 -> 1 match
                val v2 = TimelineVersion(passiveCtx, 2uL, 1L)
                val oneHitRow = ChatEntry.Message(
                    ItemInfo(
                        id = "bench-passive-hit-1",
                        role = ItemRole.ASSISTANT,
                        blocks = listOf(BlockInfo.Text("passive 0->1 match $uniqueToken")),
                        intermediate = false,
                        origin = null,
                    ),
                )
                val rowsV2 = initialBaseRows + oneHitRow
                controller.refresh(
                    TimelineSnapshot(
                        rows = rowsV2,
                        change = TimelineChange(
                            from = v1,
                            to = v2,
                            reset = false,
                            edits = emptyList(),
                            tailOnly = true,
                            prepended = emptyMap(),
                        ),
                    ),
                )
                controller.awaitIdle()
                assertEquals(1, controller.hits.size)
                assertEquals(0, passiveJumpCount)

                // 2) Passive streaming tail update
                val v3 = TimelineVersion(passiveCtx, 3uL, 1L)
                val tailUpdatedRow = ChatEntry.Message(
                    ItemInfo(
                        id = "bench-passive-tail",
                        role = ItemRole.ASSISTANT,
                        blocks = listOf(BlockInfo.Text("streaming tail update $uniqueToken")),
                        intermediate = false,
                        origin = null,
                    ),
                )
                val rowsV3 = rowsV2 + tailUpdatedRow
                controller.refresh(
                    TimelineSnapshot(
                        rows = rowsV3,
                        change = TimelineChange(
                            from = v2,
                            to = v3,
                            reset = false,
                            edits = emptyList(),
                            tailOnly = true,
                            prepended = emptyMap(),
                        ),
                    ),
                )
                controller.awaitIdle()
                assertEquals(2, controller.hits.size)
                assertEquals(0, passiveJumpCount)

                // 3) Passive normal prepend (no beginContinue) incorporating the 20k transcript + older match
                val v4 = TimelineVersion(passiveCtx, 4uL, 1L)
                val olderPrependedRow = ChatEntry.Message(
                    ItemInfo(
                        id = "bench-passive-older",
                        role = ItemRole.USER,
                        blocks = listOf(BlockInfo.Text("older page passive match $uniqueToken")),
                        intermediate = false,
                        origin = null,
                    ),
                )
                val rowsV4 = buildList(frozen.size + rowsV3.size + 1) {
                    add(olderPrependedRow)
                    addAll(frozen)
                    addAll(rowsV3)
                }
                controller.refresh(
                    TimelineSnapshot(
                        rows = rowsV4,
                        change = TimelineChange(
                            from = v3,
                            to = v4,
                            reset = false,
                            edits = emptyList(),
                            tailOnly = false,
                            prepended = mapOf("bench-passive-older" to "message:bench-passive-older"),
                        ),
                    ),
                )
                controller.awaitIdle()
                assertEquals(matchedRows + 3, controller.hits.size)
                assertEquals("Passive refreshes must never invoke onJump", 0, passiveJumpCount)

                emitNativeBench(
                    "find_long_transcript",
                    listOf(
                        "rows=${frozen.size}",
                        "queries=$queryIterations",
                        "include_tools=$includeTools",
                        "matched_rows=$matchedRows",
                        "matches=$matches",
                        String.format(Locale.ROOT, "p50_ms=%.2f", ChatPerformanceStats.percentile(samplesMs, 0.50)),
                        String.format(Locale.ROOT, "p95_ms=%.2f", ChatPerformanceStats.percentile(samplesMs, 0.95)),
                        "passive_jumps=$passiveJumpCount",
                    ),
                )
            }
        }
    }

    private fun buildTurnsFixture(turnCount: Int): List<ItemInfo> = buildList {
        for (i in 0 until turnCount) {
            val marker = if (i in setOf(3, 14, 27)) " NEEDLE_TOKEN" else ""
            add(
                ItemInfo(
                    id = "nav-u-$i",
                    role = ItemRole.USER,
                    blocks = listOf(BlockInfo.Text("Turn $i question$marker")),
                    intermediate = false,
                    origin = null,
                ),
            )
            add(
                ItemInfo(
                    id = "nav-a-$i",
                    role = ItemRole.ASSISTANT,
                    blocks = listOf(BlockInfo.Text("Turn $i assistant response with sample details.")),
                    intermediate = false,
                    origin = null,
                ),
            )
        }
    }

    private fun emitNativeBench(scenario: String, fields: List<String>) {
        val line = "[KITE-BENCH] scenario=$scenario platform=android scope=native " + fields.joinToString(" ")
        println(line)
        System.out.flush()
    }

    /** Self-contained SplitMix64 fixture generator for androidTest (isolated from src/test). */
    private object DeviceSyntheticTranscript {
        private const val DEFAULT_SEED: ULong = 0x4B49_5445_2026_0001uL
        private const val STREAMING_SEED_XOR: ULong = 0x5354_5245_414DuL

        private class SplitMix64(private var state: ULong) {
            fun next(): ULong {
                state += 0x9E37_79B9_7F4A_7C15uL
                var z = state
                z = (z xor ((z.toLong() ushr 30).toULong())) * 0xBF58_476D_1CE4_E5B9uL
                z = (z xor ((z.toLong() ushr 27).toULong())) * 0x94D0_49BB_1331_11EBuL
                return z xor ((z.toLong() ushr 31).toULong())
            }

            fun nextInt(upperBound: Int): Int {
                if (upperBound <= 1) return 0
                return (next() % upperBound.toULong()).toInt()
            }
        }

        private val prompts = listOf(
            "请排查长对话切换和向上翻页时的滚动锚点漂移，顺便核对 20k 行下的内存占用。",
            "Compare incremental Markdown layout time against full reparse during 400 chars/s streaming.",
            "帮我回归一遍中英文混排、代码块缩进与 GFM 表格布局表现。",
            "Verify that prepending older history pages keeps the top visible message anchored cleanly.",
            "检查最近一轮 CI 日志里的布局热点，汇总 P50 与 P95 帧间隔以及堆内存。",
        )

        private val topics = listOf("视口虚拟化", "增量解析缓存", "行高估算收敛", "历史分页锚点", "流式尾行对齐")
        private val tools = listOf("Bash" to "exec_command", "Read" to "read_file", "Search" to "search_code")

        fun makeItemsForExactRows(targetRowCount: Int, seed: ULong = DEFAULT_SEED): List<ItemInfo> {
            val estimated = ((targetRowCount * 9) / 7) + 32
            val rng = SplitMix64(seed)
            val raw = ArrayList<ItemInfo>(estimated)
            for (index in 0 until estimated) {
                when (val phase = index % 9) {
                    0 -> raw.add(
                        ItemInfo(
                            id = String.format(Locale.ROOT, "bench-item-%05d", index),
                            role = ItemRole.USER,
                            blocks = listOf(BlockInfo.Text("[Turn ${index / 9}] ${prompts[rng.nextInt(prompts.size)]}")),
                            intermediate = false,
                            origin = null,
                        ),
                    )
                    in 1..3 -> {
                        val (label, name) = tools[rng.nextInt(tools.size)]
                        val failed = rng.nextInt(37) == 0
                        val ms = 4 + rng.nextInt(42)
                        raw.add(
                            ItemInfo(
                                id = String.format(Locale.ROOT, "bench-item-%05d", index),
                                role = ItemRole.TOOL,
                                blocks = listOf(
                                    BlockInfo.Tool(
                                        ToolInfo(
                                            kind = ActivityKind.READ,
                                            intent = "Step $index: inspect transcript batch",
                                            target = label,
                                            detail = null,
                                            phase = if (failed) ToolPhase.FAILED else ToolPhase.COMPLETED,
                                            waitsFor = null,
                                            hidden = false,
                                            name = name,
                                            arguments = "{\"step\":$index}",
                                            output = if (failed) "exit 1 at $index" else "ok ($ms ms): batch $index",
                                            complete = true,
                                            failed = failed,
                                            computer = false,
                                        ),
                                    ),
                                ),
                                intermediate = false,
                                origin = null,
                            ),
                        )
                    }
                    else -> {
                        val topic = topics[rng.nextInt(topics.size)]
                        val latencyMs = 2 + rng.nextInt(18)
                        val body = if (phase == 4 || phase == 7) {
                            "## ${topic}分析 #$index\n\n已完成**基线采样。**实测 `${latencyMs}ms`。\n\n- [x] 验证第 $index 条记录\n\n| 指标 | 值 |\n| :--- | ---: |\n| 延迟 | ${latencyMs}ms |"
                        } else {
                            "第 $index 条补充说明：**$topic** 增量更新耗时 `${latencyMs}ms`。"
                        }
                        raw.add(
                            ItemInfo(
                                id = String.format(Locale.ROOT, "bench-item-%05d", index),
                                role = ItemRole.ASSISTANT,
                                blocks = listOf(BlockInfo.Text(body)),
                                intermediate = phase == 5,
                                origin = null,
                            ),
                        )
                    }
                }
            }
            val projected = chatEntries(raw).take((targetRowCount - 1).coerceAtLeast(0))
            return buildList(estimated) {
                addAll(expandEntries(projected))
                add(
                    ItemInfo(
                        id = "bench-latest-row",
                        role = ItemRole.ASSISTANT,
                        blocks = listOf(BlockInfo.Text("## 基准尾行\n\n已完成 **$targetRowCount 行** 合成长对话装载。")),
                        intermediate = false,
                        origin = null,
                    ),
                )
            }
        }

        fun expandEntries(entries: List<ChatEntry>): List<ItemInfo> = buildList(entries.size) {
            for (entry in entries) {
                when (entry) {
                    is ChatEntry.Message -> add(entry.message)
                    is ChatEntry.Work -> addAll(entry.messages)
                }
            }
        }

        fun makeStreamingMarkdown(targetCharacters: Int = 6_000, seed: ULong = DEFAULT_SEED): String {
            val rng = SplitMix64(seed xor STREAMING_SEED_XOR)
            val sections = ArrayList<String>()
            var total = 0
            var idx = 1
            while (total < targetCharacters) {
                val topic = topics[rng.nextInt(topics.size)]
                val p50 = 2 + rng.nextInt(6)
                val p95 = p50 + 3 + rng.nextInt(9)
                val section = """
                    ## 第 $idx 节：${topic}回归结论

                    在 **20,000 行长对话。**持续滚动与流式输出场景下，通过分段缓存与增量行高刷新，保持主线程稳定。

                    - [x] 验证第 $idx 轮 CJK 标点规范化
                    - [ ] 复测第 $idx 轮 P95 基线

                    ```kotlin
                    val p50_$idx = $p50.0
                    val p95_$idx = $p95.0
                    ```

                    | 阶段 | P50 | P95 |
                    | :--- | ---: | ---: |
                    | 装载 #$idx | $p50.2 | $p95.4 |
                """.trimIndent()
                sections.add(section)
                total += section.length + 2
                idx++
            }
            return sections.joinToString("\n\n")
        }

        fun streamingPrefixes(source: String, chunkCount: Int): List<String> = (1..chunkCount).map { step ->
            val end = minOf(source.length, maxOf(1, (source.length * step + chunkCount - 1) / chunkCount))
            source.substring(0, end)
        }
    }
}
