package io.github.wenshiqi0.kite

import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Rect
import android.os.Build
import android.os.SystemClock
import android.view.InputDevice
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.ViewTreeObserver
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.FrameLayout
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModelProvider
import androidx.test.platform.app.InstrumentationRegistry
import io.github.wenshiqi0.kite.core.*
import io.github.wenshiqi0.kite.ui.*
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import io.github.wenshiqi0.kite.ui.theme.KiteTheme
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.flow.MutableStateFlow

/** Owned display records only. No host, credentials, model turn or real conversation is used. */
class AssociatedTaskPresentationTest {
    private val test get() = InstrumentationRegistry.getInstrumentation()
    private val task = SubagentInfo("owned-task", "owned-origin", "Fling validation", "fling-check", "done", 0)
    private val history = SubagentInspectionInfo((0..79).map { index ->
        ItemInfo("owned-message-$index", ItemRole.ASSISTANT,
            listOf(BlockInfo.Text("Owned record $index\n\n" + (1..4).joinToString("\n") { "Public task detail line $it." })), false, null)
    }, true)

    @Test fun taskPanelStaysFlatAndKeepsOriginalReadTargets() {
        val tasks = listOf(
            SubagentInfo("owned-linked", "owned-worker", "Verifier", "research/verify", "done", 1),
            SubagentInfo("owned-worker", "owned-origin", "Worker", "research", "working", 2),
            SubagentInfo("owned-audit", "owned-origin", "Auditor", "audit", "failed", 3),
        )
        val selected = mutableStateOf<SubagentInfo?>(null)
        overlay({
            AssociatedTaskPanel(AssociatedTaskList(tasks, false, true), "codex", false,
                onClose = {}, inspect = { selected.value = it })
        }) {
            waitFor("Task list opens directly") { find(text = "关联任务 · 3") != null && find(text = "audit") != null }
            assertNotNull(find(text = "1 个已完成"))
            assertNotNull(find(text = "1 个运行中"))
            assertEquals(bounds(text = "verify").left, bounds(text = "research").left)
            assertNotNull(find(text = "运行失败"))
            click(text = "verify")
            assertEquals("Inspection retains the actual provider thread and source edge", tasks[0], selected.value)
            click(text = "audit")
            assertEquals(tasks[2], selected.value)
            screenshot("associated-tasks-list.png")
        }
    }

    @Test fun readonlyDetailsExposeMessagesToolsAndResultsWithoutChangingTheConversation() {
        val open = mutableStateOf(true)
        val reads = AtomicInteger()
        val records = SubagentInspectionInfo(listOf(
            ItemInfo("owned-recent", ItemRole.ASSISTANT, listOf(BlockInfo.Text("Owned recent message")), false, null),
            ItemInfo("owned-tool", ItemRole.TOOL, listOf(BlockInfo.Tool(ToolInfo(ActivityKind.RUN, "Owned process", "owned --read-only", null, 0u, null, ToolPhase.COMPLETED, null, null, 0u, false, "exec_command", "owned --read-only", "Owned tool output", true, false, false))), false, null),
            ItemInfo("owned-final", ItemRole.ASSISTANT, listOf(BlockInfo.Text("Owned final result")), false, null),
        ), true)
        overlay({
            Text("Original conversation remains selected")
            if (open.value) AssociatedTaskInspector(task, true, load = { reads.incrementAndGet(); records }, dismiss = { open.value = false })
        }) {
            waitFor("Readonly final result") { find(text = "Owned final result") != null }
            assertNotNull(find(text = "关联任务"))
            assertNotNull(find(text = "只读 · 最近记录"))
            assertNotNull(find(text = "Owned recent message"))
            assertNull(find(description = "消息输入框"))
            SystemClock.sleep(900)
            val metrics = test.targetContext.resources.displayMetrics
            assertTrue("Details leave at least a quarter of the workspace above", bounds(text = "关联任务").top > metrics.heightPixels * .25f)
            click(description = "展开 1 次调用")
            waitFor("Tool process can be expanded") { find(text = "运行 owned --read-only") != null }
            click(text = "运行 owned --read-only")
            waitFor("Readonly arguments and output") { find(text = "owned --read-only") != null && find(text = "Owned tool output") != null }
            click(text = "关闭")
            click(text = "刷新记录")
            waitFor("Refresh only reads the same task") { reads.get() == 2 }
            screenshot("associated-task-readonly.png")
            click(description = "关闭")
            waitFor("Dismiss returns to the unchanged conversation") { !open.value && find(text = "Original conversation remains selected") != null }
        }
    }

    @Test fun refreshingDoesNotPullAReaderBackToTheLatestMessage() {
        val reads = AtomicInteger()
        overlay({ AssociatedTaskInspector(task, true, load = {
            if (reads.incrementAndGet() == 1) history else history.copy(items = history.items +
                ItemInfo("owned-new-result", ItemRole.ASSISTANT, listOf(BlockInfo.Text("Owned refreshed final result")), false, null))
        }, dismiss = {}) }) {
            waitFor("Latest result is initially visible") { find(text = "Owned record 79") != null }
            SystemClock.sleep(700)
            fastSwipe(bounds(description = "只读记录"), upward = false)
            waitForStableMessage()
            assertNull("The fast downward history gesture must reach older messages", find(text = "Owned record 79"))
            val reading = requireNotNull(find(text = "Owned record ")).text.toString()
            val before = bounds(text = reading)
            val headerBefore = bounds(text = task.name)
            click(text = "刷新记录")
            waitFor("Refresh completes") { reads.get() == 2 && requireNotNull(find(text = "刷新记录")).isEnabled }
            SystemClock.sleep(300)
            assertNotNull("Refresh keeps the same message visible", find(text = reading))
            File(test.targetContext.getExternalFilesDir(null), "associated-task-refresh-position.json").writeText("""{"beforeTop":${before.top},"afterTop":${bounds(text = reading).top},"headerBefore":${headerBefore.top},"headerAfter":${bounds(text = task.name).top}}""")
            assertEquals(before.top.toFloat(), bounds(text = reading).top.toFloat(), 1f)
            assertNull("Refresh does not jump to the appended final result", find(text = "Owned refreshed final result"))
            screenshot("associated-task-refresh-reading.png")
        }
    }

    @Test fun fastUpwardFlingAtTheHistoryEndSettlesWithoutMovingTheSheetAgain() {
        overlay({ AssociatedTaskInspector(task, true, load = { history }, dismiss = {}) }) {
            waitFor("Recent task result is initially visible") { find(text = "Owned record 79") != null }
            SystemClock.sleep(1200)
            val header = bounds(text = task.name)
            val list = bounds(description = "只读记录")
            val positions = mutableListOf<Int>()
            repeat(3) {
                fastSwipe(list, upward = true)
                repeat(100) {
                    positions += bounds(text = task.name).top
                    SystemClock.sleep(40)
                }
                val settled = positions.takeLast(50)
                File(test.targetContext.getExternalFilesDir(null), "associated-task-fling-$it.json")
                    .writeText("""{"initialTop":${header.top},"headerPositions":$positions}""")
                assertTrue("Residual upward velocity must not move an already expanded sheet: $positions", positions.max() - positions.min() <= 1)
                assertTrue("Sheet must settle after a fast upward fling: $settled", settled.max() - settled.min() <= 1)
                assertEquals("Upward list flings retain the expanded sheet anchor", header.top.toFloat(), settled.last().toFloat(), 1f)
            }
            screenshot("associated-task-fling-settled.png")
        }
    }

    @Test fun fastFlingThroughAnExpandedToolListAlsoSettlesAtTheSheetBoundary() {
        val tools = (0..39).map { index ->
            ItemInfo("owned-tool-$index", ItemRole.TOOL, listOf(BlockInfo.Tool(
                ToolInfo(ActivityKind.RUN, "Owned tool $index", "owned command", null, 0u, null, ToolPhase.COMPLETED, null, null, 0u, false, "exec_command", "owned command", "owned output", true, false, false)
            )), false, null)
        }
        val records = SubagentInspectionInfo(tools + ItemInfo("owned-tool-result", ItemRole.ASSISTANT, listOf(BlockInfo.Text("Owned tool final result")), false, null), false)
        overlay({ AssociatedTaskInspector(task, true, load = { records }, dismiss = {}) }) {
            waitFor("Task tool group and final result are visible") { find(description = "展开 40 次调用") != null && find(text = "Owned tool final result") != null }
            click(description = "展开 40 次调用")
            waitFor("Expanded nested tool list") { find(text = "Owned tool 0") != null }
            val firstTool = requireNotNull(find(text = "Owned tool 0"))
            val toolsList = actionNode(firstTool, AccessibilityNodeInfo.ACTION_SCROLL_FORWARD)
            repeat(10) { toolsList.performAction(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD); SystemClock.sleep(120) }
            waitFor("Nested list reaches the final tool") { find(text = "Owned tool 39") != null }
            val rect = Rect().also(toolsList::getBoundsInScreen)
            SystemClock.sleep(500)
            val top = bounds(text = task.name).top
            repeat(3) { fastSwipe(rect, upward = true); SystemClock.sleep(80) }
            val positions = (1..100).map { bounds(text = task.name).top.also { SystemClock.sleep(40) } }
            File(test.targetContext.getExternalFilesDir(null), "associated-task-nested-fling.json").writeText("""{"headerPositions":$positions}""")
            assertTrue("Nested flings must settle without repeatedly moving the sheet", positions.takeLast(50).all { kotlin.math.abs(it - top) <= 1 })
            screenshot("associated-task-nested-fling.png")
        }
    }

    @Test fun realWorkspaceTailFollowingSettlesAfterFastFlings() {
        assumeTrue(InstrumentationRegistry.getArguments().getString("qa_native_history") == "true")
        val activity = test.startActivitySync(Intent(test.targetContext, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) as MainActivity
        lateinit var vm: HostCheckViewModel
        main { vm = ViewModelProvider(activity)[HostCheckViewModel::class.java] }
        waitFor("Core initialized") { vm.engine.state.value?.initialized == true }
        assumeTrue("The workspace fixture requires an empty, isolated app", vm.engine.state.value?.hosts?.isEmpty() == true)
        val saved = runBlocking { vm.engine.core.conversationSince("owned-fling-workspace", 0uL) }
        val context = requireNotNull(vm.engine.state.value).conversationContext
        val records = (0..80).map { index -> ItemInfo("owned-workspace-$index", ItemRole.ASSISTANT,
            listOf(BlockInfo.Text(if (index == 80) "Owned workspace tail" else "Owned workspace record $index\n\n" + (1..8).joinToString("\n\n") { "Owned paragraph $it for fast-fling verification." })), false, null) }
        try {
            main {
                vm.settingsVisible = false
                vm.engine.timeline.prepareContext(context)
                vm.engine.timeline.apply(ConversationDeltaInfo(context, 100000uL, true, listOf(ConversationEditInfo(0uL, 0uL, records))))
            }
            waitFor("Actual workspace follows its tail") { find(text = "Owned workspace tail") != null }
            SystemClock.sleep(700)
            val rect = bounds(description = "聊天记录")
            repeat(3) { fastSwipe(rect, upward = true); SystemClock.sleep(80) }
            val positions = (1..100).map { bounds(text = "Owned workspace tail").top.also { SystemClock.sleep(40) } }
            File(test.targetContext.getExternalFilesDir(null), "associated-task-workspace-fling.json").writeText("""{"tailPositions":$positions}""")
            val settled = positions.takeLast(50)
            assertTrue("Automatic tail following must stop after a fling", settled.max() - settled.min() <= 1)
            assertEquals(records.size, vm.engine.timeline.messages.size)
            screenshot("associated-task-workspace-fling.png")
        } finally {
            main { vm.engine.timeline.prepareContext(saved.context); vm.engine.timeline.apply(saved); activity.finish() }
        }
    }

    @Test fun taskPanelKeepsTheChatTailInPlaceOnEveryDraw() = withRelatedTaskWorkspace { activity, _ ->
        val root = activity.findViewById<View>(android.R.id.content)
        fun reply(): MarkdownTextView? {
            fun visit(view: View): MarkdownTextView? {
                if (view is MarkdownTextView && view.text.startsWith("Owned expansion tail")) return view
                if (view is ViewGroup) for (index in 0 until view.childCount) visit(view.getChildAt(index))?.let { return it }
                return null
            }
            return visit(root)
        }
        lateinit var original: MarkdownTextView
        var initialTop = 0
        main {
            original = requireNotNull(reply())
            initialTop = IntArray(2).also(original::getLocationOnScreen)[1]
        }
        val positions = mutableListOf<Int>()
        val missing = AtomicInteger()
        val observer = ViewTreeObserver.OnDrawListener {
            positions += IntArray(2).also(original::getLocationOnScreen)[1]
            if (reply() !== original || !original.isShown) missing.incrementAndGet()
        }
        main { root.viewTreeObserver.addOnDrawListener(observer) }
        try {
            repeat(2) {
                visitTaskPanel()
                waitFor("Tail is visible again") { find(text = "Owned expansion tail") != null }
                main { root.invalidate() }
                test.waitForIdleSync()
            }
            main {
                File(test.targetContext.getExternalFilesDir(null), "associated-task-expansion-draws.json")
                    .writeText("""{"initialTop":$initialTop,"drawnTops":$positions,"missingDraws":${missing.get()}}""")
                assertTrue("Each panel transition reaches an Android draw", positions.size >= 4)
                assertEquals("Every draw retains the complete native reply", 0, missing.get())
                assertTrue("Expanding tasks must not displace the chat before correcting its scroll: $positions", positions.all { kotlin.math.abs(it - initialTop) <= 1 })
            }
            screenshot("associated-task-expansion-stable-tail.png")
        } finally {
            main { root.viewTreeObserver.removeOnDrawListener(observer) }
        }
    }

    @Test fun taskPanelKeepsTheReaderInHistory() = withRelatedTaskWorkspace { activity, vm ->
        fastSwipe(bounds(description = "聊天记录"), upward = false)
        waitFor("The reader is viewing earlier messages") { find(text = "Owned expansion record ") != null && find(text = "Owned expansion tail") == null }
        var previous: Pair<String, Int>? = null
        var unchanged = 0
        waitFor("The history gesture settles before toggling tasks") {
            val next = find(text = "Owned expansion record ")?.let { it.text.toString() to Rect().also(it::getBoundsInScreen).top }
            unchanged = if (next != null && next == previous) unchanged + 1 else 0
            previous = next
            unchanged >= 8
        }
        val reading = requireNotNull(find(text = "Owned expansion record ")).text.toString()
        val root = activity.findViewById<View>(android.R.id.content)
        fun reply(view: View): MarkdownTextView? {
            if (view is MarkdownTextView && view.text.toString() == reading) return view
            if (view is ViewGroup) for (index in 0 until view.childCount) reply(view.getChildAt(index))?.let { return it }
            return null
        }
        lateinit var original: MarkdownTextView
        main { original = requireNotNull(reply(root)) }
        fun position(): Int {
            var top = 0
            // Accessibility clips a partly visible reply's bounds to the screen edge.
            main { top = IntArray(2).also(original::getLocationOnScreen)[1] }
            return top - bounds(description = "聊天记录").top
        }
        val before = position()
        val positions = mutableListOf(before)
        screenshot("associated-task-expansion-history-before.png")
        repeat(2) {
            visitTaskPanel()
            waitFor("Returning retains the same historical message") { find(text = reading) != null }
            assertNull("Expansion must not resume tail following", find(text = "Owned expansion tail"))
            main { assertSame("Expansion retains the native historical reply", original, reply(root)) }
            positions += position()
            File(test.targetContext.getExternalFilesDir(null), "associated-task-expansion-history.json").writeText("""{"relativeTops":$positions}""")
            assertEquals(before.toFloat(), positions.last().toFloat(), 1f)
        }
        assertEquals(81, vm.engine.timeline.messages.size)
        screenshot("associated-task-expansion-history.png")
    }

    private fun visitTaskPanel() {
        click(description = "打开关联任务")
        waitFor("Task panel opens directly to the list") { find(text = "expand-check") != null }
        SystemClock.sleep(550)
        click(description = if (find(description = "收起关联任务") != null) "收起关联任务" else "返回聊天")
        waitFor("Task panel closed") { find(text = "expand-check") == null && find(description = "打开关联任务") != null }
        SystemClock.sleep(500)
    }

    @Test fun chatHeaderLeavesRoomForTheTitleAndOpensNativeCodexSwarm() = withRelatedTaskWorkspace { _, vm ->
        @Suppress("UNCHECKED_CAST")
        val display = vm.engine.javaClass.getDeclaredField("current").apply { isAccessible = true }.get(vm.engine) as MutableStateFlow<CoreSnapshot?>
        val saved = requireNotNull(display.value)
        val title = "优化 Android 聊天布局和原生子代理任务状态，检查所有屏幕尺寸的可读性"
        val native = listOf(
            task.copy(id = "a", name = "Scout", task = "review", status = "working"),
            task.copy(id = "b", parentId = "a", name = "Scout", task = "review/layout", status = "blocked"),
            task.copy(id = "c", name = "Checks", task = "tests", status = "done"),
            task.copy(id = "acp", name = "External worker", hostId = "other", sessionId = "remote",
                provider = "claude", connected = true, status = "starting"),
        )
        val session = saved.sessions.single().copy(title = title, subagents = native)
        main { display.value = saved.copy(sessions = listOf(session), pendingActionCount = 2u, unreadTotal = 12u) }
        waitFor("The new title, icon and bee are visible") {
            find(text = title) != null && find(description = "Codex") != null && find(description = "打开 Swarm 编排面板") != null
        }
        val density = test.targetContext.resources.displayMetrics.density
        val titleBounds = bounds(text = title)
        assertTrue("Title keeps usable width: $titleBounds", titleBounds.width() / density >= 130f)
        val button = actionNode(requireNotNull(find(description = "打开关联任务")), AccessibilityNodeInfo.ACTION_CLICK)
        if (Build.VERSION.SDK_INT >= 30) {
            assertEquals("2 个运行中", button.stateDescription?.toString())
            val swarmButton = actionNode(requireNotNull(find(description = "打开 Swarm 编排面板")), AccessibilityNodeInfo.ACTION_CLICK)
            assertEquals("1 个运行中 · 需要关注", swarmButton.stateDescription?.toString())
        }
        assertTrue(Rect().also(button::getBoundsInScreen).height() / density >= 47f)
        assertTrue(titleBounds.right <= bounds(description = "打开关联任务").left)
        assertNull(find(text = "关联任务 · 4"))
        screenshot("chat-title.png")
        click(text = title)
        waitFor("Full title can be read in Session Info sheet") {
            find(text = title) != null && find(text = "会话信息") != null && find(description = "关闭") != null
        }
        click(description = "关闭")
        waitFor("Session Info sheet closed") { find(text = "会话信息") == null }
        click(description = "更多操作")
        waitFor("Spec-bounded session actions remain reachable") {
            find(text = "在会话中查找") != null &&
                find(text = "轮次与书签…") != null &&
                find(text = "删除…") != null
        }
        assertNull("§3.4 pruned New Session from More menu", find(text = "新建会话"))
        assertNull("§3.4 pruned Control Room from More menu", find(text = "总控台"))
        if (test.targetContext.resources.configuration.screenWidthDp < 600) {
            assertNotNull(find(text = "远程桌面"))
            assertNotNull(find(text = "收件箱"))
        }
        test.uiAutomation.performGlobalAction(android.accessibilityservice.AccessibilityService.GLOBAL_ACTION_BACK)
        click(description = "打开关联任务")
        waitFor("Full task panel includes native and delegated tasks") {
            find(text = "关联任务 · 4") != null && find(text = "External worker") != null && find(description = "Claude") != null
        }
        SystemClock.sleep(550)
        assertNull(find(text = "Claude"))
        screenshot("chat-associated-tasks.png")
        click(text = "External worker")
        waitFor("Delegated task keeps its takeover route") { find(text = "打开并接管子会话") != null }
        click(description = "关闭")
        waitFor("Inspector returns to the list") { find(text = "打开并接管子会话") == null && find(text = "External worker") != null }
        val partial = session.copy(
            subagents = listOf(native.last().copy(status = "blocked")),
            subagentsError = true,
            workflowSummary = WorkflowStageSummaryInfo(
                total = 1u, running = 0u, waitingApproval = 1u, waitingQuestion = 0u, completed = 0u, failed = 0u,
            ),
        )
        main { display.value = saved.copy(sessions = listOf(partial)) }
        waitFor("A native read failure leaves the delegated approval stage visible") {
            find(text = "暂时无法更新关联任务状态") != null && find(text = "待审批 1") != null && find(text = "External worker") != null
        }
        screenshot("chat-associated-tasks-partial.png")
        test.uiAutomation.performGlobalAction(android.accessibilityservice.AccessibilityService.GLOBAL_ACTION_BACK)
        waitFor("System back returns to chat") { find(description = "打开关联任务") != null && find(text = "External worker") == null }
        main { display.value = saved.copy(sessions = listOf(session)) }
        click(description = "打开 Swarm 编排面板")
        waitFor("Only native Codex threads are counted") {
            find(text = "3 个子代理 · 1 运行中 · 1 已完成") != null && find(text = "蜂巢视图") != null
        }
        SystemClock.sleep(550)
        screenshot("codex-swarm-overview.png")
        assertNull(find(text = "留言板"))
        assertNull(vm.swarmSnapshot)
        assertNull(vm.swarmError)
        click(text = "成员")
        waitFor("All status types in the native list") {
            // Only the Members tab lists the completed worker's nickname.
            find(text = "Checks") != null && find(text = "review/layout") != null &&
                find(text = "待处理") != null && find(text = "已完成") != null
        }
        assertNull(find(text = "External worker"))
        screenshot("codex-swarm-members.png")
        click(text = "review/layout")
        waitFor("Member opens its own read-only inspector") { find(text = "只读记录") != null }
        assertNull(find(text = "打开并接管子会话"))
        click(description = "关闭")
        waitFor("Member inspector dismissed") { find(text = "Codex 子代理") != null }
        main { display.value = saved.copy(sessions = listOf(session.copy(subagents = native.takeLast(1)))) }
        waitFor("Live empty state explains native workers") { find(text = "当前会话还没有子代理") != null }
        main { display.value = saved.copy(sessions = listOf(session.copy(provider = "claude"))) }
        waitFor("Switching harness hides the panel and entry") {
            find(text = title) != null && find(description = "打开 Swarm 编排面板") == null && find(description = "打开关联任务") != null
        }
    }

    private fun withRelatedTaskWorkspace(check: (MainActivity, HostCheckViewModel) -> Unit) {
        assumeTrue(InstrumentationRegistry.getArguments().getString("qa_native_history") == "true")
        val activity = test.startActivitySync(Intent(test.targetContext, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) as MainActivity
        lateinit var vm: HostCheckViewModel
        main { vm = ViewModelProvider(activity)[HostCheckViewModel::class.java] }
        waitFor("Core initialized") { vm.engine.state.value?.initialized == true }
        val saved = requireNotNull(vm.engine.state.value)
        assumeTrue("The workspace fixture requires an empty isolated app", saved.hosts.isEmpty())
        val savedHistory = runBlocking { vm.engine.core.conversationSince(saved.conversationContext, 0uL) }
        // Replace only the native display mirror; no host, provider or persisted state is changed.
        @Suppress("UNCHECKED_CAST")
        val display = vm.engine.javaClass.getDeclaredField("current").apply { isAccessible = true }.get(vm.engine) as MutableStateFlow<CoreSnapshot?>
        val tasks = (0..2).map { task.copy(id = "owned-expansion-task-$it", task = if (it == 0) "expand-check" else "expansion-task-$it") }
        val records = (0..80).map { index -> ItemInfo("owned-expansion-$index", ItemRole.ASSISTANT,
            listOf(BlockInfo.Text(if (index == 80) "Owned expansion tail\n\nThe latest reply stays above the composer." else
                "Owned expansion record $index\n\n" + (1..5).joinToString("\n\n") { "Owned paragraph $it for expansion verification." })), false, null) }
        try {
            main {
                vm.settingsVisible = false
                display.value = saved.copy(connection = ConnectionStatus.CONNECTED, selectedHost = "owned-expansion-host", selectedSession = "owned-expansion-session",
                    sessions = listOf(SessionInfo("owned-expansion-session", "codex", "Owned expansion conversation", "", null, false, 0, null, "done", true, tasks, false)))
                vm.engine.timeline.prepareContext(saved.conversationContext)
                vm.engine.timeline.apply(ConversationDeltaInfo(saved.conversationContext, 100000uL, true, listOf(ConversationEditInfo(0uL, 0uL, records))))
            }
            waitFor("The actual workspace shows its related tasks and latest reply") { find(description = "打开关联任务") != null && find(text = "Owned expansion tail") != null }
            SystemClock.sleep(500)
            check(activity, vm)
        } catch (error: Throwable) {
            runCatching { screenshot("associated-task-expansion-failure.png") }
            throw error
        } finally {
            main { display.value = saved; vm.engine.timeline.prepareContext(savedHistory.context); vm.engine.timeline.apply(savedHistory); activity.finish() }
        }
    }

    @Test fun downwardHandleFlingStillDismissesTheDetails() {
        val open = mutableStateOf(true)
        overlay({
            Text("Original conversation remains selected")
            if (open.value) AssociatedTaskInspector(task, true, load = { history }, dismiss = { open.value = false })
        }) {
            waitFor("Task details loaded") { find(text = "Owned record 79") != null }
            SystemClock.sleep(700)
            val header = bounds(text = "关联任务")
            val metrics = test.targetContext.resources.displayMetrics
            fastSwipe(Rect(40, header.top - 32, metrics.widthPixels - 40, metrics.heightPixels - 100), upward = false,
                startY = header.top - 24 * metrics.density)
            waitFor("Downward sheet gesture still dismisses and returns to the conversation") {
                !open.value && find(text = "Original conversation remains selected") != null
            }
        }
    }

    private fun fastSwipe(rect: Rect, upward: Boolean, startY: Float? = null) {
        val down = SystemClock.uptimeMillis()
        val from = startY ?: if (upward) rect.bottom - rect.height() * .1f else rect.top + rect.height() * .1f
        val to = if (upward) rect.top + rect.height() * .1f else rect.bottom - rect.height() * .1f
        fun send(action: Int, y: Float) {
            val event = MotionEvent.obtain(down, SystemClock.uptimeMillis(), action, rect.exactCenterX(), y, 0)
            event.source = InputDevice.SOURCE_TOUCHSCREEN
            try { assertTrue(test.uiAutomation.injectInputEvent(event, action == MotionEvent.ACTION_DOWN)) } finally { event.recycle() }
        }
        send(MotionEvent.ACTION_DOWN, from)
        for (step in 1..6) {
            SystemClock.sleep(4)
            send(MotionEvent.ACTION_MOVE, from + (to - from) * step / 6)
        }
        // Lift immediately to retain the fling velocity; do not turn this into a slow drag.
        send(MotionEvent.ACTION_UP, to)
    }

    private fun main(block: () -> Unit) {
        var error: Throwable? = null
        test.runOnMainSync { try { block() } catch (caught: Throwable) { error = caught } }
        error?.let { throw it }
    }

    private fun waitFor(label: String, condition: () -> Boolean) {
        val end = SystemClock.uptimeMillis() + 15000
        while (SystemClock.uptimeMillis() < end) {
            if (condition()) return
            SystemClock.sleep(60)
        }
        fail(label)
    }

    private fun waitForStableMessage() {
        var previous: Pair<String, Int>? = null
        var unchanged = 0
        waitFor("The history fling stops before testing a refresh") {
            val node = find(text = "Owned record ")
            val next = node?.let { it.text.toString() to Rect().also(it::getBoundsInScreen).top }
            unchanged = if (next != null && next == previous) unchanged + 1 else 0
            previous = next
            unchanged >= 8
        }
    }

    private fun find(text: String? = null, description: String? = null): AccessibilityNodeInfo? {
        fun walk(node: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
            node ?: return null
            if (node.isVisibleToUser && (text != null && node.text?.contains(text) == true ||
                    description != null && node.contentDescription?.toString() == description)) return node
            for (index in 0 until node.childCount) walk(node.getChild(index))?.let { return it }
            return null
        }
        if (Build.VERSION.SDK_INT >= 33) test.uiAutomation.clearCache()
        return walk(test.uiAutomation.rootInActiveWindow)
    }

    private fun bounds(text: String? = null, description: String? = null) = Rect().also {
        requireNotNull(find(text, description)) { "Missing node: $text / $description" }.getBoundsInScreen(it)
    }

    private fun actionNode(node: AccessibilityNodeInfo, action: Int): AccessibilityNodeInfo {
        var current: AccessibilityNodeInfo? = node
        while (current != null) {
            if (current.actionList.any { it.id == action }) return current
            current = current.parent
        }
        error("No actionable ancestor for ${node.text}: $action")
    }

    private fun click(text: String? = null, description: String? = null) {
        waitFor("Action is visible: $text / $description") { find(text, description) != null }
        assertTrue(actionNode(requireNotNull(find(text, description)), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
    }

    private fun screenshot(name: String) {
        val bitmap = test.uiAutomation.takeScreenshot()
        File(test.targetContext.getExternalFilesDir(null), name).outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
        bitmap.recycle()
    }

    private fun overlay(content: @Composable () -> Unit, check: () -> Unit) {
        val activity = test.startActivitySync(Intent(test.targetContext, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        val root = activity.findViewById<FrameLayout>(android.R.id.content)
        val original = mutableListOf<View>()
        lateinit var panel: ComposeView
        try {
            main {
                for (index in 0 until root.childCount) root.getChildAt(index).let { original += it; it.visibility = View.INVISIBLE }
                panel = ComposeView(activity).apply {
                    setContent { KiteTheme { Box(Modifier.fillMaxSize().background(KiteColors.Background)) { content() } } }
                }
                root.addView(panel, FrameLayout.LayoutParams(-1, -1))
            }
            test.waitForIdleSync()
            check()
        } catch (error: Throwable) {
            runCatching { screenshot("associated-task-failure.png") }
            throw error
        } finally {
            main { panel.disposeComposition(); root.removeView(panel); original.forEach { it.visibility = View.VISIBLE }; activity.finish() }
        }
    }
}
