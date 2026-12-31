package io.github.wenshiqi0.kite

import android.content.Intent
import android.os.Build
import android.os.SystemClock
import android.view.View
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.FrameLayout
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.ComposeView
import androidx.test.platform.app.InstrumentationRegistry
import io.github.wenshiqi0.kite.core.ActivityKind
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.SubagentInspectionInfo
import io.github.wenshiqi0.kite.core.SwarmAlertInfo
import io.github.wenshiqi0.kite.core.SwarmChannelInfo
import io.github.wenshiqi0.kite.core.SwarmCountsInfo
import io.github.wenshiqi0.kite.core.SwarmGoalInfo
import io.github.wenshiqi0.kite.core.SwarmMemberInfo
import io.github.wenshiqi0.kite.core.SwarmMessageInfo
import io.github.wenshiqi0.kite.core.SwarmSnapshotInfo
import io.github.wenshiqi0.kite.core.SwarmStatusInfo
import io.github.wenshiqi0.kite.core.SwarmTaskInfo
import io.github.wenshiqi0.kite.core.SwarmThreadInfo
import io.github.wenshiqi0.kite.core.ToolInfo
import io.github.wenshiqi0.kite.core.ToolPhase
import io.github.wenshiqi0.kite.ui.AntigravitySwarmPanel
import io.github.wenshiqi0.kite.ui.HarnessOrchestrationContainer
import io.github.wenshiqi0.kite.ui.SwarmMemberInspector
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import io.github.wenshiqi0.kite.ui.theme.KiteTheme
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Synthetic display records only. No host, credentials, model turn, or real conversation is used. */
class SwarmPanelPresentationTest {
    private val test get() = InstrumentationRegistry.getInstrumentation()

    private fun sampleSnapshot(): SwarmSnapshotInfo {
        val coord = SwarmMemberInfo(
            name = "coordinator",
            conversationId = "11111111-1111-4111-8111-111111111111",
            role = "coordinator",
            status = "waiting",
            waitingOn = null,
            parked = true,
            wakeMode = "mentions",
            model = "gemini-4-neon-xhigh",
            workspaceMode = "inherit",
            killed = false,
            systemRole = false,
            taskTitle = "",
            steps = 20u,
            posts = 3u,
            unread = 0u,
            lastReadSeq = 2u,
            lastPostSeq = 1u,
            lastPostTime = "2026-12-10 10:00:00",
            activity = "",
            activityKind = "",
            issueKind = null,
            issueDetail = null,
            updatedMs = 1_700_000_000_000L,
        )
        val worker = SwarmMemberInfo(
            name = "parser",
            conversationId = "22222222-2222-4222-8222-222222222222",
            role = "worker",
            status = "working",
            waitingOn = null,
            parked = false,
            wakeMode = "working",
            model = "gemini-4-neon-xhigh",
            workspaceMode = "share",
            killed = false,
            systemRole = false,
            taskTitle = "Implement tokenizer",
            steps = 42u,
            posts = 2u,
            unread = 1u,
            lastReadSeq = 1u,
            lastPostSeq = 2u,
            lastPostTime = "2026-12-10 10:02:00",
            activity = "Running unit tests",
            activityKind = "tool",
            issueKind = null,
            issueDetail = null,
            updatedMs = 1_700_000_120_000L,
        )
        val retired = worker.copy(name = "auditor", status = "killed", killed = true, activity = "")
        return SwarmSnapshotInfo(
            status = SwarmStatusInfo.READY,
            etag = "etag-1",
            swarmId = "11111111-1111-4111-8111-111111111111",
            title = "Parser Rewrite Swarm",
            conversationId = coord.conversationId,
            currentMember = "coordinator",
            headSeq = 2u,
            finished = false,
            updatedMs = 1_700_000_120_000L,
            goal = SwarmGoalInfo("Refactor parser cleanly", "Zero-copy tokenizer with full test parity."),
            headline = "Tokenizer running",
            phase = null,
            counts = SwarmCountsInfo(active = 1u, waiting = 1u, killed = 1u, doneTasks = 1u, totalTasks = 2u),
            channels = listOf(SwarmChannelInfo("main", "", false, 2u)),
            members = listOf(worker, coord, retired),
            threads = listOf(
                SwarmThreadInfo(
                    id = "t-core",
                    title = "Tokenizer Core",
                    goal = "Fast streaming lexer",
                    state = "running",
                    doneCount = 1u,
                    totalCount = 2u,
                    members = listOf("parser"),
                    tasks = listOf(
                        SwarmTaskInfo("p-1", "Implement tokenizer", "parser", "running", "In progress", "Running unit tests"),
                    ),
                ),
            ),
            alerts = listOf(
                SwarmAlertInfo("a-1", "review", "med", "Review #2 output", "Parser posted update", "parser", 2u),
            ),
            messages = listOf(
                SwarmMessageInfo(1u, "coordinator", "@parser Start tokenizer rewrite", "2026-12-10 10:00:00", 1_700_000_000_000L, "main", listOf("parser"), false, false, false),
                SwarmMessageInfo(2u, "parser", "@coordinator Working on #1 now", "2026-12-10 10:02:00", 1_700_000_120_000L, "main", listOf("coordinator"), false, false, false),
            ),
            messagesOffset = 0u,
            totalMessages = 2u,
            unreadAfterSeq = 1u,
            edges = emptyList(),
        )
    }

    @Test
    fun swarmPanelSwitchesBetweenOverviewBoardMembersAndInspector() {
        val snapshot = sampleSnapshot()
        val inspected = mutableStateOf<SwarmMemberInfo?>(null)
        val open = mutableStateOf(true)
        val records = SubagentInspectionInfo(
            items = listOf(
                ItemInfo("m-1", ItemRole.ASSISTANT, listOf(BlockInfo.Text("Tokenizer tests are passing.")), false, null),
            ),
            hasOlder = false,
        )
        overlay({
            HarnessOrchestrationContainer(
                enabled = true,
                open = open.value,
                gestureAllowed = true,
                onOpenChange = { open.value = it },
                mainContent = { Text("Main Antigravity Chat") },
                secondaryContent = {
                    AntigravitySwarmPanel(
                        snapshot = snapshot,
                        connected = true,
                        loading = false,
                        loadingEarlier = false,
                        error = null,
                        splitMode = false,
                        onClose = { open.value = false },
                        onRefresh = {},
                        onLoadEarlier = {},
                        onInspectMember = { inspected.value = it },
                    )
                },
            )
            inspected.value?.let { member ->
                SwarmMemberInspector(
                    member = member,
                    connected = true,
                    load = { records },
                    dismiss = { inspected.value = null },
                )
            }
        }) {
            waitFor("Swarm header and Hive overview visible") {
                find(text = "Parser Rewrite Swarm") != null && find(text = "蜂巢视图") != null
            }
            click(text = "留言板")
            waitFor("Board messages rendered") { find(text = "Working on #1 now") != null }
            click(text = "成员")
            waitFor("Active member visible") { find(text = "Running unit tests") != null }
            click(text = "parser")
            waitFor("Member readonly transcript visible") { find(text = "Tokenizer tests are passing.") != null }
            assertNotNull(find(text = "Swarm 成员只读记录"))
        }
    }

    @Test
    fun initialReadFailureStopsSpinnerShowsErrorAndAllowsRetry() {
        val snapshot = mutableStateOf<SwarmSnapshotInfo?>(null)
        val loading = mutableStateOf(false)
        val error = mutableStateOf<String?>("swarm request timed out")
        var retryCount = 0
        overlay({
            AntigravitySwarmPanel(
                snapshot = snapshot.value,
                connected = true,
                loading = loading.value,
                loadingEarlier = false,
                error = error.value,
                splitMode = false,
                onClose = {},
                onRefresh = {
                    retryCount++
                    error.value = null
                    snapshot.value = sampleSnapshot()
                },
                onLoadEarlier = {},
                onInspectMember = {},
            )
        }) {
            waitFor("First read failure message and retry button visible") {
                find(text = "无法读取 Swarm 状态") != null &&
                    find(text = "swarm request timed out") != null &&
                    find(text = "重试") != null &&
                    find(description = "刷新 Swarm") != null
            }
            click(text = "重试")
            waitFor("Retry recovers to ready Swarm panel") {
                retryCount == 1 && find(text = "Parser Rewrite Swarm") != null && find(text = "蜂巢视图") != null
            }
        }
    }

    @Test
    fun memberInspectorReverseScrollKeepsShortReplyAndToolVisible() {
        lateinit var list: LazyListState
        lateinit var scope: CoroutineScope
        val density = test.targetContext.resources.displayMetrics.density
        fun reply(id: String, text: String) =
            ItemInfo(id, ItemRole.ASSISTANT, listOf(BlockInfo.Text(text)), true, null)
        val tool = ToolInfo(
            kind = ActivityKind.RUN,
            intent = "检查本地文件",
            target = null,
            detail = null,
            phase = ToolPhase.COMPLETED,
            waitsFor = null,
            hidden = false,
            name = "exec",
            arguments = "{}",
            output = "ok",
            complete = true,
            failed = false,
            computer = false,
        )
        val records = SubagentInspectionInfo(
            items = listOf(
                reply("long", "较长的准备工作。\n\n".repeat(20)),
                reply("middle", "检查进度。\n\n".repeat(26)),
                reply("short", "检查完成。"),
                ItemInfo("call", ItemRole.TOOL, listOf(BlockInfo.Tool(tool)), false, null),
                reply("end", "下一条消息。\n\n".repeat(14)),
            ),
            hasOlder = false,
        )
        val member = sampleSnapshot().members.first()
        overlay({
            scope = rememberCoroutineScope()
            SwarmMemberInspector(
                member = member,
                connected = true,
                load = { records },
                dismiss = {},
                onListState = { list = it },
            )
        }) {
            waitFor("Initial tail positioning") {
                list.layoutInfo.visibleItemsInfo.any { it.index == 4 }
            }
            SystemClock.sleep(300)
            fun act(op: suspend () -> Unit) {
                runBlocking { scope.launch { op() }.join() }
                SystemClock.sleep(200)
            }
            act { list.scrollToItem(1, (220 * density).toInt()) }
            act { list.scrollBy(-20 * density) }
            act { list.scrollBy(100 * density) }
            val mid = list.layoutInfo.visibleItemsInfo.single { it.index == 1 }
            val target = mid.offset + mid.size - list.layoutInfo.viewportEndOffset + 190 * density
            act { list.scrollBy(target) }
            val short = list.layoutInfo.visibleItemsInfo.single { it.index == 2 }
            assertTrue("Short reply height stayed single-line: ${short.size}", short.size in 1..(90 * density).toInt())
        }
    }

    private fun main(block: () -> Unit) = test.runOnMainSync(block)

    private fun waitFor(reason: String, timeoutMs: Long = 10_000L, predicate: () -> Boolean) {
        val deadline = SystemClock.uptimeMillis() + timeoutMs
        while (SystemClock.uptimeMillis() < deadline) {
            if (predicate()) return
            SystemClock.sleep(100)
        }
        assertTrue(reason, predicate())
    }

    private fun find(text: String? = null, description: String? = null): AccessibilityNodeInfo? {
        fun walk(node: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
            node ?: return null
            if (node.isVisibleToUser && ((text != null && node.text?.contains(text) == true) ||
                    (description != null && node.contentDescription?.toString() == description))) return node
            for (index in 0 until node.childCount) walk(node.getChild(index))?.let { return it }
            return null
        }
        if (Build.VERSION.SDK_INT >= 33) test.uiAutomation.clearCache()
        return walk(test.uiAutomation.rootInActiveWindow)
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
        } finally {
            main { panel.disposeComposition(); root.removeView(panel); original.forEach { it.visibility = View.VISIBLE }; activity.finish() }
        }
    }
}
