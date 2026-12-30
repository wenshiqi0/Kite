package io.github.wenshiqi0.kite

import android.content.Intent
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.view.ViewTreeObserver
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.FrameLayout
import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModelProvider
import androidx.test.platform.app.InstrumentationRegistry
import io.github.wenshiqi0.kite.core.*
import io.github.wenshiqi0.kite.ui.*
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import io.github.wenshiqi0.kite.ui.theme.KiteTheme
import org.junit.Assert.*
import org.junit.Test

/**
 * Isolated offline Compose UI tests verifying docs/spec/client-interaction.md §8 on Android:
 * - Session row 2-line / 64dp fixed height, zero banned metadata, long-press menu order, filter & options chrome
 * - ChatTopBar width budgets (360/412/600/840dp), More menu <=8 items / <=3 groups / Delete last / zero §3.4 items
 * - Title tap -> Session Info sheet with demoted metadata
 * - ChatFindBar <= 2 rows even with hasOlder=true
 * - ChatTurnSheet active turn selection vs bookmark icon-only semantics
 */
class ClientInteractionPresentationTest {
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

    private fun waitFor(label: String, timeoutMs: Long = 10_000L, condition: () -> Boolean) {
        val end = SystemClock.uptimeMillis() + timeoutMs
        while (!condition() && SystemClock.uptimeMillis() < end) {
            SystemClock.sleep(50)
        }
        assertTrue(label, condition())
    }

    private fun find(
        text: String? = null,
        description: String? = null,
        exactText: String? = null,
    ): AccessibilityNodeInfo? {
        fun walk(node: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
            node ?: return null
            val t = node.text?.toString()
            val d = node.contentDescription?.toString()
            val matches = (text != null && t?.contains(text) == true) ||
                (exactText != null && t == exactText) ||
                (description != null && d == description)
            if (node.isVisibleToUser && matches) return node
            for (i in 0 until node.childCount) walk(node.getChild(i))?.let { return it }
            return null
        }
        if (Build.VERSION.SDK_INT >= 33) test.uiAutomation.clearCache()
        return walk(test.uiAutomation.rootInActiveWindow)
            ?: test.uiAutomation.windows.firstNotNullOfOrNull { walk(it.root) }
    }

    private fun actionNode(node: AccessibilityNodeInfo, action: Int): AccessibilityNodeInfo =
        generateSequence(node) { it.parent }.firstOrNull { cur -> cur.actionList.any { it.id == action } }
            ?: error("No ancestor supporting action=$action for text=${node.text} desc=${node.contentDescription}")

    private fun rectOf(node: AccessibilityNodeInfo): Rect = Rect().also { node.getBoundsInScreen(it) }

    private fun editableNodeOf(node: AccessibilityNodeInfo): AccessibilityNodeInfo {
        fun findEditable(cur: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
            cur ?: return null
            if (cur.isEditable || cur.actionList.any { it.id == AccessibilityNodeInfo.ACTION_SET_TEXT }) return cur
            for (i in 0 until cur.childCount) findEditable(cur.getChild(i))?.let { return it }
            return null
        }
        return findEditable(node) ?: actionNode(node, AccessibilityNodeInfo.ACTION_SET_TEXT)
    }

    private fun setText(node: AccessibilityNodeInfo, value: String) {
        val editable = editableNodeOf(node)
        editable.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
        val args = Bundle().apply { putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, value) }
        assertTrue(
            "ACTION_SET_TEXT failed on ${editable.className} desc=${editable.contentDescription}",
            editable.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args),
        )
        SystemClock.sleep(100)
    }

    private fun overlay(content: @Composable () -> Unit, block: () -> Unit) {
        val activity = test.startActivitySync(
            Intent(test.targetContext, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        ) as MainActivity
        val root = activity.findViewById<FrameLayout>(android.R.id.content)
        val hidden = mutableListOf<View>()
        lateinit var panel: ComposeView
        try {
            main {
                for (i in 0 until root.childCount) {
                    root.getChildAt(i).let {
                        hidden += it
                        it.visibility = View.INVISIBLE
                    }
                }
                panel = ComposeView(activity).apply { setContent { KiteTheme { content() } } }
                root.addView(panel, FrameLayout.LayoutParams(-1, -1))
            }
            SystemClock.sleep(150)
            block()
        } finally {
            main {
                panel.disposeComposition()
                root.removeView(panel)
                hidden.forEach { it.visibility = View.VISIBLE }
                activity.finish()
            }
        }
    }

    @Test
    fun sessionDrawerRowsEnforceTwoLinesFixed64dpNoBannedBadgesAndLongPressMenu() {
        val ctx = test.targetContext
        val now = System.currentTimeMillis()
        val hostA = HostRecord("h1", "wen-mini.local", 22u, "dev", null, null, 47989u)
        val hostB = HostRecord("h2", "wen-h255.local", 22u, "dev", null, null, 47989u)
        val rich = SessionInfo(
            id = "s-rich",
            provider = "codex",
            title = "Refactor navigation chrome",
            preview = "Cleaned up overflow menu and gutter",
            cwd = "/home/dev/Kite-wt",
            archived = false,
            updatedMs = now - 10_000L,
            agentId = "agent-1",
            status = "done",
            recorded = true,
            subagents = listOf(SubagentInfo("sub1", "s-rich", "Verifier", "Check", "working", now)),
            subagentsError = false,
            delegatedChild = false,
            gitWorkspace = GitWorkspaceInfo("Kite", "/home/dev/Kite", "feat/ui-spec", linked = true, writeLocked = true),
            delegationPolicy = "auto",
            inheritedFromParent = true,
            role = "worker",
            label = "android",
            handoffOrigin = SessionHandoffOriginInfo("h2", "wen-h255", "s-origin", "antigravity", "Spec", now - 60_000L),
            workflowSummary = null,
        )
        val blocked = rich.copy(
            id = "s-blocked",
            provider = "antigravity",
            title = "Review approval card",
            preview = "Needs confirmation to edit build file",
            status = "blocked",
            updatedMs = now - 180_000L,
        )
        val offline = rich.copy(
            id = "s-offline",
            provider = "claude",
            title = "Offline investigation",
            preview = "Last known transcript",
            status = "idle",
            updatedMs = now - 300_000L,
        )

        overlay({
            val activity = LocalActivity.current as MainActivity
            val vm = remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
            val state = vm.engine.state.collectAsState().value
            val snapshot = state?.copy(
                hosts = listOf(hostA, hostB),
                selectedHost = hostA.id,
                selectedSession = rich.id,
                hostConnections = listOf(
                    HostConnectionInfo(hostA.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(rich, blocked), null, emptyList(), SessionSortOrder.NEWEST),
                    HostConnectionInfo(hostB.id, ConnectionStatus.DISCONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(offline), null, emptyList(), SessionSortOrder.NEWEST),
                ),
                workspaceSessionSort = SessionSortOrder.NEWEST,
                workspaceSessionOrder = listOf(
                    WorkspaceSessionKey(hostA.id, rich.id),
                    WorkspaceSessionKey(hostA.id, blocked.id),
                    WorkspaceSessionKey(hostB.id, offline.id),
                ),
            )
            Box(Modifier.fillMaxSize().background(KiteColors.Surface).safeDrawingPadding()) {
                SessionDrawer(
                    vm = vm,
                    state = snapshot,
                    close = {},
                    open = { _, _ -> },
                    create = {},
                    manageHosts = {},
                    openUsage = {},
                    openControlRoom = {},
                    handoffSession = { _, _ -> },
                )
            }
        }) {
            waitFor("All sessions render") {
                find(text = rich.title) != null &&
                    find(text = blocked.title) != null &&
                    find(text = offline.title) != null
            }

            // §2.2: ZERO banned metadata rendered as visible text.
            for (banned in listOf(
                hostA.host,
                hostB.host,
                "Kite@feat/ui-spec",
                ctx.getString(R.string.worktree_linked_badge),
                ctx.getString(R.string.worktree_write_locked_badge),
                ctx.getString(R.string.permission_policy_inherited_turbo),
                "交接自",
                ctx.getString(R.string.agent_done),
                ctx.getString(R.string.session_saved),
                ctx.getString(R.string.usage_overview_open),
            )) {
                assertNull("Banned drawer text must not appear: $banned", find(text = banned))
            }

            // §2.2: No persistent per-row ⋯ action button.
            assertNull("Persistent row overflow button must be removed", find(description = ctx.getString(R.string.session_actions)))

            // §1.4: Warning and offline show labels; normal completed row shows no status text.
            assertNotNull(find(text = ctx.getString(R.string.session_status_approval)))
            assertNotNull(find(text = ctx.getString(R.string.session_status_offline)))

            // §2.1: Fixed 64dp height on every row.
            val density = ctx.resources.displayMetrics.density
            for (title in listOf(rich.title, blocked.title, offline.title)) {
                val rowNode = actionNode(requireNotNull(find(text = title)), AccessibilityNodeInfo.ACTION_CLICK)
                val rect = Rect().also { rowNode.getBoundsInScreen(it) }
                assertEquals("Row '$title' must be fixed 64dp", 64f, rect.height() / density, 1.5f)
            }

            // §2.4: Filter chips + single list options button + footer has Hosts & Control Room only.
            assertNotNull(find(exactText = ctx.getString(R.string.session_filter_all)))
            assertNotNull(find(text = ctx.getString(R.string.session_filter_pending)))
            assertNotNull(find(description = ctx.getString(R.string.session_list_options)))
            assertNotNull(find(exactText = ctx.getString(R.string.hosts_title)))
            assertNotNull(find(exactText = ctx.getString(R.string.control_room_title)))

            // §2.3: Long-press opens row action menu in fixed order: 交接到… | 归档, 删除…
            val richRow = actionNode(requireNotNull(find(text = rich.title)), AccessibilityNodeInfo.ACTION_LONG_CLICK)
            assertTrue(richRow.performAction(AccessibilityNodeInfo.ACTION_LONG_CLICK))
            waitFor("Long-press menu opens") {
                find(exactText = ctx.getString(R.string.handoff_session_menu_action)) != null &&
                    find(exactText = ctx.getString(R.string.archive_session_short)) != null &&
                    find(exactText = ctx.getString(R.string.delete_session_menu_action)) != null
            }
            val handoffRect = Rect().also { requireNotNull(find(exactText = ctx.getString(R.string.handoff_session_menu_action))).getBoundsInScreen(it) }
            val archiveRect = Rect().also { requireNotNull(find(exactText = ctx.getString(R.string.archive_session_short))).getBoundsInScreen(it) }
            val deleteRect = Rect().also { requireNotNull(find(exactText = ctx.getString(R.string.delete_session_menu_action))).getBoundsInScreen(it) }
            assertTrue("Row menu order must be Handoff < Archive < Delete", handoffRect.top < archiveRect.top && archiveRect.top < deleteRect.top)
        }
    }

    @Test
    fun chatTopBarMoreMenuSessionInfoAndCompactFindBarEnforceSpec() {
        val ctx = test.targetContext
        val infoData = SessionInfoSheetData(
            title = "Unify Android UI",
            provider = "codex",
            hostName = "wen-mini",
            hostConnection = ConnectionStatus.CONNECTED,
            status = SessionStatus.Running,
            gitWorkspace = GitWorkspaceInfo("Kite", "/home/dev/Kite", "feat/spec", linked = true, writeLocked = true),
            cwd = "/home/dev/Kite-wt",
            delegationPolicy = "auto",
            inheritedFromParent = true,
            handoffOrigin = SessionHandoffOriginInfo("h1", "wen-h255", "orig-1", "antigravity", "Audit", 100L),
            diagnosticsText = "host=wen-mini\nsession=s-1",
        )
        var barWidth by mutableStateOf(360.dp)
        lateinit var findController: ChatFindController

        overlay({
            val scope = rememberCoroutineScope()
            findController = remember {
                ChatFindController(scope, InMemoryBookmarkStore(), onJump = {}, debounceMs = 0L)
                    .also { it.resetForContext("ctx/1") }
            }
            Column(Modifier.fillMaxSize().background(KiteColors.Background).safeDrawingPadding()) {
                Box(Modifier.width(barWidth).background(KiteColors.Surface)) {
                    ChatTopBar(
                        title = infoData.title,
                        provider = infoData.provider,
                        status = infoData.status,
                        syncing = false,
                        inbox = inboxBadge(pendingActionCount = 2),
                        swarm = SwarmEntry(ready = true, activeCount = 2, hasAlert = false),
                        taskCount = 1,
                        openPanel = null,
                        desktopConnected = true,
                        desktopVisible = false,
                        stopTakeover = false,
                        hasSession = true,
                        sessionArchived = false,
                        sessionBusy = false,
                        connected = true,
                        canPause = true,
                        agentPaused = false,
                        hasTerminal = true,
                        sessionInfo = infoData,
                        onDrawer = {},
                        togglePanel = {},
                        onInbox = {},
                        onDesktop = {},
                        onMenuAction = {},
                        onOpenHostSettings = {},
                        drawerUnreadCount = 5,
                    )
                }
                Box(Modifier.width(360.dp)) {
                    ChatFindBar(
                        controller = findController,
                        hasOlder = true,
                        loading = false,
                        onContinue = {},
                    )
                }
            }
        }) {
            // 360dp phone with Tasks + Swarm + Inbox -> Inbox overflows into More (budget 3).
            waitFor("Top bar mounted at 360dp") { find(text = infoData.title) != null }
            assertNull("Control room must not appear in ChatTopBar", find(description = ctx.getString(R.string.control_room_title)))
            assertNull("Phone must not show inline desktop button", find(description = ctx.getString(R.string.desktop_title)))
            assertNotNull(
                "Drawer icon must carry aggregate unread badge for other sessions (§3.2)",
                find(description = ctx.getString(R.string.navigation_menu_unread_description, 5)),
            )
            assertNotNull("Drawer aggregate unread badge text must render", find(exactText = "5"))

            // Open More menu and verify overflow inbox label + pending-only badge, <= 8 core items, Delete is last, and ZERO §3.4 forbidden items.
            val moreBtn = actionNode(requireNotNull(find(description = ctx.getString(R.string.more_actions))), AccessibilityNodeInfo.ACTION_CLICK)
            assertTrue(moreBtn.performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("More menu opens") {
                find(text = ctx.getString(R.string.inbox_title)) != null &&
                    find(exactText = ctx.getString(R.string.chat_find_in_session)) != null &&
                    find(exactText = ctx.getString(R.string.delete_session_menu_action)) != null
            }
            val inboxOverflowNode = requireNotNull(find(description = ctx.getString(R.string.inbox_badge_description, 2))) {
                "Overflow inbox item must keep pending-only verbose contentDescription"
            }
            val expectedItems = listOf(
                ctx.getString(R.string.chat_find_in_session),
                ctx.getString(R.string.chat_turns_and_bookmarks_menu),
                ctx.getString(R.string.desktop_title),
                ctx.getString(R.string.handoff_session_menu_action),
                ctx.getString(R.string.pause_agent_short),
                ctx.getString(R.string.terminal_output),
                ctx.getString(R.string.archive_session_short),
                ctx.getString(R.string.delete_session_menu_action),
            )
            val tops = expectedItems.map { label ->
                val node = requireNotNull(find(exactText = label)) { "Missing expected More item: $label" }
                Rect().also { node.getBoundsInScreen(it) }.top
            }
            assertTrue("Overflow inbox item must appear above group 1", Rect().also { inboxOverflowNode.getBoundsInScreen(it) }.top < tops.first())
            assertTrue("More menu items must stay in strict spec order", tops.zipWithNext().all { (a, b) -> a < b })
            for (forbidden in listOf(
                ctx.getString(R.string.new_session),
                ctx.getString(R.string.open_desktop),
                ctx.getString(R.string.mode_split),
                ctx.getString(R.string.desktop_disconnect),
                ctx.getString(R.string.control_room_title),
                ctx.getString(R.string.host_settings),
                ctx.getString(R.string.connection_diagnostics),
                ctx.getString(R.string.chat_perf_toggle),
            )) {
                assertNull("Forbidden §3.4 item appeared in More menu: $forbidden", find(exactText = forbidden))
            }
            // Dismiss More menu via Back
            test.uiAutomation.performGlobalAction(android.accessibilityservice.AccessibilityService.GLOBAL_ACTION_BACK)
            waitFor("More menu closed") { find(exactText = ctx.getString(R.string.delete_session_menu_action)) == null }

            // Title tap opens Session Info sheet with demoted metadata (§3.5).
            val titleBtn = actionNode(requireNotNull(find(text = infoData.title)), AccessibilityNodeInfo.ACTION_CLICK)
            assertTrue(titleBtn.performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Session Info opens with demoted metadata") {
                find(exactText = ctx.getString(R.string.session_info_title)) != null &&
                    find(text = "Kite@feat/spec · linked · 写锁") != null
            }
            assertNotNull(find(text = "wen-mini"))
            assertNotNull(find(text = ctx.getString(R.string.permission_policy_inherited_turbo)))
            assertNotNull(find(text = "wen-h255/Antigravity"))
            assertNotNull(find(exactText = ctx.getString(R.string.copy_diagnostics)))
            assertNotNull(find(exactText = ctx.getString(R.string.host_settings_menu)))
            assertNull("Session Info must not contain destructive actions", find(exactText = ctx.getString(R.string.delete_session_menu_action)))
            val closeSheet = actionNode(requireNotNull(find(description = ctx.getString(R.string.dismiss))), AccessibilityNodeInfo.ACTION_CLICK)
            assertTrue(closeSheet.performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Session Info closed") { find(exactText = ctx.getString(R.string.session_info_title)) == null }

            // §5.4: Find bar stays <= 2 rows at 360dp width even with hasOlder=true and active query.
            main {
                findController.openFind()
                findController.setQuery("test", includeTools = false)
            }
            waitFor("Compact find bar opens") {
                find(text = ctx.getString(R.string.chat_find_include_tools)) != null &&
                    find(text = ctx.getString(R.string.chat_find_loaded_only_action)) != null
            }
            val toolsRect = Rect().also { requireNotNull(find(text = ctx.getString(R.string.chat_find_include_tools))).getBoundsInScreen(it) }
            val olderRect = Rect().also { requireNotNull(find(text = ctx.getString(R.string.chat_find_loaded_only_action))).getBoundsInScreen(it) }
            val fieldRect = Rect().also { requireNotNull(find(description = ctx.getString(R.string.chat_find_in_session))).getBoundsInScreen(it) }
            // Row 2 shares the same vertical band (Include tools & Load older sit side by side, NOT stacked into a 3rd row).
            assertTrue("Tools toggle and Load-older action must share Row 2 (tools=$toolsRect older=$olderRect)",
                kotlin.math.abs(toolsRect.centerY() - olderRect.centerY()) < toolsRect.height())
            val density = ctx.resources.displayMetrics.density
            val totalHeightDp = (maxOf(toolsRect.bottom, olderRect.bottom) - fieldRect.top) / density
            assertTrue("2-row find bar height must stay compact (was ${totalHeightDp}dp)", totalHeightDp <= 96f)
        }
    }

    @Test
    fun chatTurnSheetMarksCurrentTurnSelectedAndKeepsBookmarkIconOnly() {
        val ctx = test.targetContext
        val timeline = ChatTimelineState().apply {
            prepareContext("turns/ctx")
            val items = (1..12).flatMap { i ->
                listOf(
                    ItemInfo("u$i", ItemRole.USER, listOf(BlockInfo.Text("Question turn $i")), false, null),
                    ItemInfo("a$i", ItemRole.ASSISTANT, listOf(BlockInfo.Text("Answer turn $i")), false, null),
                )
            }
            apply(ConversationDeltaInfo("turns/ctx", 1uL, true, listOf(ConversationEditInfo(0uL, 0uL, items))))
        }
        lateinit var controller: ChatFindController

        overlay({
            val scope = rememberCoroutineScope()
            controller = remember {
                ChatFindController(scope, InMemoryBookmarkStore(), onJump = {}, debounceMs = 0L).also {
                    it.resetForContext("turns/ctx")
                }
            }
            LaunchedEffect(Unit) {
                controller.refresh(timeline.snapshotSince(null))
                controller.toggleBookmark("message:u4")
                controller.openTurns()
            }
            Box(Modifier.fillMaxSize().background(KiteColors.Background)) {
                ChatTurnSheet(
                    controller = controller,
                    onJump = {},
                    currentTurnKey = "message:u5",
                )
            }
        }) {
            waitFor("Turns sheet opens with current turn visible") {
                find(exactText = ctx.getString(R.string.chat_turns_and_bookmarks_title)) != null &&
                    find(text = "Question turn 5") != null &&
                    find(text = "Question turn 4") != null
            }
            val currentRow = actionNode(requireNotNull(find(text = "Question turn 5")), AccessibilityNodeInfo.ACTION_CLICK)
            val bookmarkedRow = actionNode(requireNotNull(find(text = "Question turn 4")), AccessibilityNodeInfo.ACTION_CLICK)
            // Compose maps SemanticsProperties.Selected on selectable non-Tab items to isChecked in Android AccessibilityNodeInfo.
            assertTrue("Current turn must carry selected semantics", currentRow.isSelected || currentRow.isChecked)
            assertEquals(ctx.getString(R.string.chat_turn_current), currentRow.stateDescription?.toString())
            assertFalse("Bookmarked non-current turn must NOT carry selected semantics", bookmarkedRow.isSelected || bookmarkedRow.isChecked)
        }
    }

    @Test
    fun sessionDrawerShowsRunningFilterAndDotForRespondingSelectedIdleSession() {
        val ctx = test.targetContext
        val now = System.currentTimeMillis()
        val hostA = HostRecord("h1", "wen-mini", 22u, "dev", null, null, 47989u)
        val hostB = HostRecord("h2", "wen-h255", 22u, "dev", null, null, 47989u)
        val idleSelected = SessionInfo(
            id = "s-shared",
            provider = "codex",
            title = "Active responding session",
            preview = "Streaming final summary",
            cwd = "/home/dev/Kite",
            archived = false,
            updatedMs = now - 5_000L,
            agentId = "a-1",
            status = "idle",
            recorded = true,
            subagents = emptyList(),
            subagentsError = false,
            delegatedChild = false,
            gitWorkspace = null,
            delegationPolicy = null,
            inheritedFromParent = false,
            role = null,
            label = null,
            handoffOrigin = null,
            workflowSummary = null,
        )
        val sameIdOtherHost = idleSelected.copy(title = "Other host idle session")

        overlay({
            val activity = LocalActivity.current as MainActivity
            val vm = remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
            val state = vm.engine.state.collectAsState().value
            val snapshot = state?.copy(
                hosts = listOf(hostA, hostB),
                selectedHost = hostA.id,
                selectedSession = idleSelected.id,
                connection = ConnectionStatus.CONNECTED,
                responsePhase = ResponsePhase.RESPONDING,
                question = null,
                approval = null,
                agentPause = AgentPauseStatus.RUNNING,
                hostConnections = listOf(
                    HostConnectionInfo(hostA.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(idleSelected), null, emptyList(), SessionSortOrder.NEWEST),
                    HostConnectionInfo(hostB.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(sameIdOtherHost), null, emptyList(), SessionSortOrder.NEWEST),
                ),
                workspaceSessionSort = SessionSortOrder.NEWEST,
                workspaceSessionOrder = listOf(
                    WorkspaceSessionKey(hostA.id, idleSelected.id),
                    WorkspaceSessionKey(hostB.id, sameIdOtherHost.id),
                ),
            )
            Box(Modifier.fillMaxSize().background(KiteColors.Surface).safeDrawingPadding()) {
                SessionDrawer(
                    vm = vm,
                    state = snapshot,
                    close = {},
                    open = { _, _ -> },
                    create = {},
                    manageHosts = {},
                    openUsage = {},
                    openControlRoom = {},
                )
            }
        }) {
            val runningCountLabel = ctx.getString(R.string.session_filter_count, ctx.getString(R.string.session_filter_running), 1)
            waitFor("Responding selected idle session increments running count and shows running dot") {
                find(exactText = runningCountLabel) != null &&
                    find(description = ctx.getString(R.string.session_running)) != null
            }
            val filterNode = actionNode(requireNotNull(find(exactText = runningCountLabel)), AccessibilityNodeInfo.ACTION_CLICK)
            assertTrue(filterNode.performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Running filter keeps selected responding session and excludes same-ID idle session on other host") {
                find(text = idleSelected.title) != null && find(text = sameIdOtherHost.title) == null
            }
        }
    }

    @Test
    fun newSessionAndHandoffSheetsUseNativeRadioListsAndSearchListPickers() {
        val ctx = test.targetContext
        val hostA = HostRecord("h1", "wen-mini", 22u, "dev", null, null, 47989u)
        val hostB = HostRecord("h2", "wen-h255", 22u, "dev", null, null, 47989u)
        val codex = ProviderInfo("codex", true, true, true, true, true, true, true, true)
        val antigravity = ProviderInfo("antigravity", true, true, true, false, false, false, false, true)
        val worktrees = WorktreeInventoryInfo(
            hostId = "h1",
            roots = listOf("/home/dev"),
            repos = listOf(
                WorktreeRepoInfo(
                    repoRoot = "/home/dev/Kite",
                    repoName = "Kite",
                    worktrees = listOf(
                        WorktreeInfo("/home/dev/Kite", "main", "1111111", linked = false, dirty = false, activeSessionIds = emptyList(), writeLockedBy = null),
                        WorktreeInfo("/home/dev/Kite-ui-audit", "feat/ui-audit", "2222222", linked = true, dirty = false, activeSessionIds = emptyList(), writeLockedBy = null),
                    ),
                ),
            ),
        )
        var selectedHost by mutableStateOf("h1")
        var selectedProvider by mutableStateOf("codex")
        var selectedProject by mutableStateOf("")

        overlay({
            val activity = LocalActivity.current as MainActivity
            val vm = remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
            val state = vm.engine.state.collectAsState().value
            val snapshot = state?.copy(
                hosts = listOf(hostA, hostB),
                hostConnections = listOf(
                    HostConnectionInfo(hostA.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, emptyList(), null, listOf(codex, antigravity), SessionSortOrder.NEWEST),
                    HostConnectionInfo(hostB.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, emptyList(), null, listOf(codex, antigravity), SessionSortOrder.NEWEST),
                ),
            )
            NewSessionDialog(
                vm = vm,
                state = snapshot,
                selectedHost = selectedHost,
                onSelectHost = { selectedHost = it },
                provider = selectedProvider,
                onSelectProvider = { selectedProvider = it },
                project = selectedProject,
                onProjectChange = { selectedProject = it },
                onConfirm = {},
                onDismiss = {},
                previewWorktrees = worktrees,
            )
        }) {
            // Host & Harness render directly as native radio lists inside ONE single ModalBottomSheet.
            waitFor("New session sheet opens with inline host and harness radio rows") {
                find(exactText = ctx.getString(R.string.new_session)) != null &&
                    find(text = "wen-mini") != null &&
                    find(text = "wen-h255") != null &&
                    find(text = "Codex") != null &&
                    find(text = "Antigravity") != null
            }
            val newSessionWindowId = requireNotNull(find(exactText = ctx.getString(R.string.new_session))).windowId
            assertTrue(actionNode(requireNotNull(find(text = "wen-h255")), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            assertTrue(actionNode(requireNotNull(find(text = "Antigravity")), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Radio selections apply directly") { selectedHost == "h2" && selectedProvider == "antigravity" }

            // Worktree picker opens as an INTERNAL sub-view inside the SAME ModalBottomSheet window (§6 single modal layer).
            assertTrue(
                actionNode(requireNotNull(find(text = ctx.getString(R.string.worktree_picker_action))), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK),
            )
            waitFor("Worktree picker sub-view opens in the same modal window") {
                find(exactText = ctx.getString(R.string.worktree_picker_title)) != null &&
                    find(text = "Kite @ feat/ui-audit") != null
            }
            assertEquals(
                "Worktree picker must stay inside the same single ModalBottomSheet window (§6)",
                newSessionWindowId,
                requireNotNull(find(exactText = ctx.getString(R.string.worktree_picker_title))).windowId,
            )
            val searchNode = requireNotNull(find(description = ctx.getString(R.string.worktree_picker_search)))
            assertFalse("Worktree search field must not autofocus on open", searchNode.isFocused)

            // Worktree remove confirmation ALSO renders inside the SAME ModalBottomSheet window (zero stacked AlertDialog).
            val removeBtn = actionNode(requireNotNull(find(description = ctx.getString(R.string.worktree_remove))), AccessibilityNodeInfo.ACTION_CLICK)
            assertTrue(removeBtn.performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Worktree remove confirmation renders inline inside the same sheet") {
                find(exactText = ctx.getString(R.string.worktree_remove_confirm_title)) != null
            }
            assertEquals(
                "Worktree remove confirmation must NOT stack a second modal window (§6)",
                newSessionWindowId,
                requireNotNull(find(exactText = ctx.getString(R.string.worktree_remove_confirm_title))).windowId,
            )
            // System Back pops confirmation back to WorktreePicker without closing the sheet.
            test.uiAutomation.performGlobalAction(android.accessibilityservice.AccessibilityService.GLOBAL_ACTION_BACK)
            waitFor("Back pops removal confirmation back to Worktree picker") {
                find(exactText = ctx.getString(R.string.worktree_picker_title)) != null &&
                    find(exactText = ctx.getString(R.string.worktree_remove_confirm_title)) == null
            }

            // Selecting a worktree returns to Main inside the same modal window and preserves draft state.
            assertTrue(
                actionNode(requireNotNull(find(text = "Kite @ feat/ui-audit")), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK),
            )
            waitFor("Selecting worktree returns to Main with project path and preserved draft") {
                find(exactText = ctx.getString(R.string.new_session)) != null &&
                    find(exactText = ctx.getString(R.string.worktree_picker_title)) == null &&
                    selectedProject == "/home/dev/Kite-ui-audit"
            }
            assertEquals("antigravity", selectedProvider)
        }

        // Session Handoff sheet renders target hosts & providers as native radio lists and inline immediate-send confirmation (§6).
        val sourceSession = SessionInfo(
            id = "s-src",
            provider = "codex",
            title = "Audit Android UI",
            preview = "Ready to hand off",
            cwd = "/home/dev/Kite",
            archived = false,
            updatedMs = System.currentTimeMillis(),
            agentId = "a-src",
            status = "done",
            recorded = true,
            subagents = emptyList(),
            subagentsError = false,
            delegatedChild = false,
            gitWorkspace = GitWorkspaceInfo("Kite", "/home/dev/Kite", "feat/ui-audit", linked = true, writeLocked = false),
            delegationPolicy = null,
            inheritedFromParent = false,
            role = null,
            label = null,
            handoffOrigin = null,
            workflowSummary = null,
        )
        val previewBrief = SessionHandoffBriefInfo(
            sourceHostId = "h1",
            sourceHostLabel = "wen-mini",
            sourceSessionId = "s-src",
            sourceProvider = "codex",
            title = "Audit Android UI",
            cwd = "/home/dev/Kite",
            gitWorkspace = sourceSession.gitWorkspace,
            gitStatusSummary = "M android/NewSessionDialog.kt",
            gitDiffStat = "2 files changed",
            recentSummary = "Migrated NewSessionDialog and SessionHandoffDialog to native ModalBottomSheets.",
            suggestedPrompt = "Continue Android §5.6 verification on target host.",
            capturedMs = System.currentTimeMillis(),
        )
        overlay({
            val activity = LocalActivity.current as MainActivity
            val vm = remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
            val state = vm.engine.state.collectAsState().value
            val snapshot = state?.copy(
                hosts = listOf(hostA, hostB),
                hostConnections = listOf(
                    HostConnectionInfo(hostA.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(sourceSession), null, listOf(codex, antigravity), SessionSortOrder.NEWEST),
                    HostConnectionInfo(hostB.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, emptyList(), null, listOf(codex, antigravity), SessionSortOrder.NEWEST),
                ),
            )
            SessionHandoffDialog(
                vm = vm,
                state = snapshot,
                source = SessionHandoffTarget("h1", sourceSession),
                onCompleted = {},
                onDismiss = {},
                previewBrief = previewBrief,
                previewWorktrees = worktrees,
            )
        }) {
            waitFor("Handoff sheet opens with inline radio lists and draft-first actions") {
                find(exactText = ctx.getString(R.string.handoff_session_title)) != null &&
                    find(text = "wen-mini") != null &&
                    find(text = "wen-h255") != null &&
                    find(text = "Antigravity") != null &&
                    find(exactText = ctx.getString(R.string.handoff_session_draft_action)) != null &&
                    find(exactText = ctx.getString(R.string.handoff_session_send_action)) != null
            }
            val handoffWindowId = requireNotNull(find(exactText = ctx.getString(R.string.handoff_session_title))).windowId
            assertTrue(
                actionNode(requireNotNull(find(exactText = ctx.getString(R.string.handoff_session_send_action))), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK),
            )
            waitFor("Immediate-send confirmation renders inline inside the same modal sheet") {
                find(exactText = ctx.getString(R.string.handoff_session_send_confirm_title)) != null
            }
            assertEquals(
                "Immediate-send confirmation must NOT stack a second modal window (§6)",
                handoffWindowId,
                requireNotNull(find(exactText = ctx.getString(R.string.handoff_session_send_confirm_title))).windowId,
            )
            assertTrue(
                actionNode(requireNotNull(find(exactText = ctx.getString(R.string.cancel))), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK),
            )
            waitFor("Cancelling confirmation returns to Handoff main view inside the same sheet") {
                find(exactText = ctx.getString(R.string.handoff_session_title)) != null &&
                    find(exactText = ctx.getString(R.string.handoff_session_send_confirm_title)) == null
            }
        }
    }

    @Test
    fun sessionFormSubViewsPreserveQueryAndScrollAcrossReturns() {
        val ctx = test.targetContext
        val density = ctx.resources.displayMetrics.density
        val hosts = (1..7).map { i ->
            HostRecord("h$i", "host-alpha-%02d".format(i), 22u, "dev", null, null, 47989u)
        }
        val codex = ProviderInfo("codex", true, true, true, true, true, true, true, true)
        val claude = ProviderInfo("claude", true, true, true, true, true, true, true, true)
        val antigravity = ProviderInfo("antigravity", true, true, true, false, false, false, false, true)
        val providers = listOf(codex, claude, antigravity)
        val worktreeItems = buildList {
            for (i in 0 until 6) {
                add(
                    WorktreeInfo(
                        path = "/home/dev/Kite-other-%02d".format(i),
                        branch = "feat/other-%02d".format(i),
                        headSha = "10000%02d".format(i),
                        linked = true,
                        dirty = false,
                        activeSessionIds = emptyList(),
                        writeLockedBy = null,
                    ),
                )
            }
            for (i in 0 until 24) {
                add(
                    WorktreeInfo(
                        path = "/home/dev/Kite-match-%02d".format(i),
                        branch = "feat/match-%02d".format(i),
                        headSha = "20000%02d".format(i),
                        linked = true,
                        dirty = false,
                        activeSessionIds = emptyList(),
                        writeLockedBy = null,
                    ),
                )
            }
        }
        val worktrees = WorktreeInventoryInfo(
            hostId = "h1",
            roots = listOf("/home/dev"),
            repos = listOf(
                WorktreeRepoInfo(
                    repoRoot = "/home/dev/Kite",
                    repoName = "Kite",
                    worktrees = worktreeItems,
                ),
            ),
        )
        val searchDesc = ctx.getString(R.string.worktree_picker_search)
        val worktreeActionLabel = ctx.getString(R.string.worktree_picker_action)
        val removeDesc = ctx.getString(R.string.worktree_remove)

        fun assertWorktreePickerPreservesQueryAndScrollAcrossRemoveReturn(sheetWindowId: Int) {
            waitFor("Worktree picker opens with unfiltered items") {
                find(exactText = ctx.getString(R.string.worktree_picker_title)) != null &&
                    find(text = "Kite @ feat/other-00") != null
            }
            assertEquals(
                "Worktree picker must stay in the same modal window",
                sheetWindowId,
                requireNotNull(find(exactText = ctx.getString(R.string.worktree_picker_title))).windowId,
            )

            // Type query "match-" so only the 24 matching linked worktrees remain.
            setText(requireNotNull(find(description = searchDesc)), "match-")
            waitFor("Search query filters worktree list to matching branches") {
                find(text = "Kite @ feat/other-00") == null &&
                    find(text = "Kite @ feat/match-00") != null
            }

            // Scroll the filtered WorktreePicker list forward until feat/match-00 scrolls off top.
            val listScroller = actionNode(
                requireNotNull(find(text = "Kite @ feat/match-00")),
                AccessibilityNodeInfo.ACTION_SCROLL_FORWARD,
            )
            assertTrue(listScroller.performAction(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD))
            waitFor("Filtered WorktreePicker list scrolls past feat/match-00") {
                find(text = "Kite @ feat/match-00") == null
            }
            val visibleMatches = (5..23).mapNotNull { idx ->
                val label = "Kite @ feat/match-%02d".format(idx)
                find(text = label)?.let { label to rectOf(it).top }
            }
            assertTrue("Expected scrolled-to matching worktrees to be visible", visibleMatches.isNotEmpty())
            val (scrolledLabel, scrolledTopBefore) = visibleMatches[visibleMatches.size / 2]

            // Open inline removal confirmation, then press Back to return to WorktreePicker.
            val removeBtn = actionNode(requireNotNull(find(description = removeDesc)), AccessibilityNodeInfo.ACTION_CLICK)
            assertTrue(removeBtn.performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Remove confirmation opens inline inside same window") {
                find(exactText = ctx.getString(R.string.worktree_remove_confirm_title)) != null
            }
            assertEquals(
                "Remove confirmation must stay in the same modal window",
                sheetWindowId,
                requireNotNull(find(exactText = ctx.getString(R.string.worktree_remove_confirm_title))).windowId,
            )
            test.uiAutomation.performGlobalAction(android.accessibilityservice.AccessibilityService.GLOBAL_ACTION_BACK)
            waitFor("Back returns from ConfirmRemoveWorktree to WorktreePicker") {
                find(exactText = ctx.getString(R.string.worktree_picker_title)) != null &&
                    find(exactText = ctx.getString(R.string.worktree_remove_confirm_title)) == null
            }

            // Both search query AND LazyColumn scroll position must be preserved.
            val restoredSearch = editableNodeOf(requireNotNull(find(description = searchDesc)))
            assertEquals("WorktreePicker search query must be preserved after returning from removal confirmation", "match-", restoredSearch.text?.toString())
            assertNull("Non-matching worktrees must stay filtered out after return", find(text = "Kite @ feat/other-00"))
            assertNull("WorktreePicker scroll must NOT reset back to feat/match-00", find(text = "Kite @ feat/match-00"))
            val restoredItem = requireNotNull(find(text = scrolledLabel)) {
                "Previously visible item '$scrolledLabel' must remain visible at preserved scroll position"
            }
            val scrolledTopAfter = rectOf(restoredItem).top
            assertTrue(
                "WorktreePicker scroll offset drifted (before=$scrolledTopBefore after=$scrolledTopAfter)",
                kotlin.math.abs(scrolledTopAfter - scrolledTopBefore) <= (12 * density).toInt(),
            )
        }

        // 1. NewSessionDialog: verify WorktreePicker -> ConfirmRemoveWorktree -> WorktreePicker AND WorktreePicker -> Main.
        var selectedHost by mutableStateOf("h1")
        var selectedProvider by mutableStateOf("codex")
        var selectedProject by mutableStateOf("/home/dev/Kite")

        overlay({
            val activity = LocalActivity.current as MainActivity
            val vm = remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
            val state = vm.engine.state.collectAsState().value
            val snapshot = state?.copy(
                hosts = hosts,
                hostConnections = hosts.map { host ->
                    HostConnectionInfo(host.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, emptyList(), null, providers, SessionSortOrder.NEWEST)
                },
            )
            NewSessionDialog(
                vm = vm,
                state = snapshot,
                selectedHost = selectedHost,
                onSelectHost = { selectedHost = it },
                provider = selectedProvider,
                onSelectProvider = { selectedProvider = it },
                project = selectedProject,
                onProjectChange = { selectedProject = it },
                onConfirm = {},
                onDismiss = {},
                previewWorktrees = worktrees,
            )
        }) {
            waitFor("NewSessionDialog opens with top host visible") {
                find(exactText = ctx.getString(R.string.new_session)) != null &&
                    find(text = "host-alpha-01") != null
            }
            val sheetWindowId = requireNotNull(find(exactText = ctx.getString(R.string.new_session))).windowId
            val host1TopInitial = rectOf(requireNotNull(find(text = "host-alpha-01"))).top

            // Scroll Main form down so host-alpha-01 scrolls off and bottom draft field + worktree card are visible.
            val mainScroller = actionNode(
                requireNotNull(find(text = "host-alpha-01")),
                AccessibilityNodeInfo.ACTION_SCROLL_FORWARD,
            )
            assertTrue(mainScroller.performAction(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD))
            waitFor("NewSessionDialog main form scrolls to reveal worktree card and session draft") {
                val host1Node = find(text = "host-alpha-01")
                val hostScrolled = host1Node == null || rectOf(host1Node).top < host1TopInitial - (100 * density).toInt()
                hostScrolled &&
                    find(text = worktreeActionLabel) != null &&
                    find(exactText = "/home/dev/Kite") != null
            }
            val worktreeTopBefore = rectOf(requireNotNull(find(text = worktreeActionLabel))).top
            val draftTopBefore = rectOf(requireNotNull(find(exactText = "/home/dev/Kite"))).top

            // Open WorktreePicker -> ConfirmRemoveWorktree -> Back -> verify WorktreePicker query & scroll.
            assertTrue(
                actionNode(requireNotNull(find(text = worktreeActionLabel)), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK),
            )
            assertWorktreePickerPreservesQueryAndScrollAcrossRemoveReturn(sheetWindowId)

            // Back from WorktreePicker -> Main must preserve main form scroll position and draft text.
            test.uiAutomation.performGlobalAction(android.accessibilityservice.AccessibilityService.GLOBAL_ACTION_BACK)
            waitFor("Back returns from WorktreePicker to NewSessionDialog Main") {
                find(exactText = ctx.getString(R.string.new_session)) != null &&
                    find(exactText = ctx.getString(R.string.worktree_picker_title)) == null
            }
            val host1After = find(text = "host-alpha-01")
            assertTrue(
                "NewSessionDialog main scroll must NOT reset to top (host1After=$host1After)",
                host1After == null || rectOf(host1After).top < host1TopInitial - (100 * density).toInt(),
            )
            val worktreeTopAfter = rectOf(requireNotNull(find(text = worktreeActionLabel))).top
            val draftTopAfter = rectOf(requireNotNull(find(exactText = "/home/dev/Kite"))).top
            assertTrue(
                "NewSessionDialog main scroll offset drifted on return (worktree before=$worktreeTopBefore after=$worktreeTopAfter)",
                kotlin.math.abs(worktreeTopAfter - worktreeTopBefore) <= (12 * density).toInt(),
            )
            assertTrue(
                "NewSessionDialog draft field position drifted on return (draft before=$draftTopBefore after=$draftTopAfter)",
                kotlin.math.abs(draftTopAfter - draftTopBefore) <= (12 * density).toInt(),
            )
            assertEquals("/home/dev/Kite", selectedProject)
        }

        // 2. SessionHandoffDialog: verify WorktreePicker -> ConfirmRemoveWorktree -> WorktreePicker, WorktreePicker -> Main, and ConfirmImmediateSend -> Main.
        val handoffHosts = hosts.take(4)
        val sourceSession = SessionInfo(
            id = "s-src-hoist",
            provider = "codex",
            title = "Hoist sub-view state",
            preview = "Preserve scroll and search",
            cwd = "",
            archived = false,
            updatedMs = System.currentTimeMillis(),
            agentId = "a-src",
            status = "done",
            recorded = true,
            subagents = emptyList(),
            subagentsError = false,
            delegatedChild = false,
            gitWorkspace = GitWorkspaceInfo("Kite", "/home/dev/Kite", "feat/ui-audit", linked = true, writeLocked = false),
            delegationPolicy = null,
            inheritedFromParent = false,
            role = null,
            label = null,
            handoffOrigin = null,
            workflowSummary = null,
        )
        val handoffPrompt = "Continue Android §5.6 verification on target host."
        val previewBrief = SessionHandoffBriefInfo(
            sourceHostId = "h1",
            sourceHostLabel = "host-alpha-01",
            sourceSessionId = "s-src-hoist",
            sourceProvider = "codex",
            title = "Hoist sub-view state",
            cwd = "",
            gitWorkspace = sourceSession.gitWorkspace,
            gitStatusSummary = "M android/NewSessionDialog.kt\nM android/SessionHandoffDialog.kt",
            gitDiffStat = "2 files changed, 80 insertions(+)",
            recentSummary = "Hoisted scroll and search state across sub-views.",
            suggestedPrompt = handoffPrompt,
            capturedMs = System.currentTimeMillis(),
        )
        val sourceLabel = ctx.getString(R.string.handoff_session_source_label)

        overlay({
            val activity = LocalActivity.current as MainActivity
            val vm = remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
            val state = vm.engine.state.collectAsState().value
            val snapshot = state?.copy(
                hosts = handoffHosts,
                hostConnections = handoffHosts.mapIndexed { idx, host ->
                    HostConnectionInfo(
                        host.id,
                        ConnectionStatus.CONNECTED,
                        TerminalBackendKind.HERDR_CORE,
                        null,
                        if (idx == 0) listOf(sourceSession) else emptyList(),
                        null,
                        providers,
                        SessionSortOrder.NEWEST,
                    )
                },
            )
            SessionHandoffDialog(
                vm = vm,
                state = snapshot,
                source = SessionHandoffTarget("h1", sourceSession),
                onCompleted = {},
                onDismiss = {},
                previewBrief = previewBrief,
                previewWorktrees = worktrees,
            )
        }) {
            waitFor("SessionHandoffDialog opens with source card visible") {
                find(exactText = ctx.getString(R.string.handoff_session_title)) != null &&
                    find(exactText = sourceLabel) != null
            }
            val handoffWindowId = requireNotNull(find(exactText = ctx.getString(R.string.handoff_session_title))).windowId
            val sourceTopInitial = rectOf(requireNotNull(find(exactText = sourceLabel))).top

            // Scroll Handoff Main form down until worktree card and prompt draft are both visible.
            for (step in 1..4) {
                if (find(text = worktreeActionLabel) != null && find(text = handoffPrompt) != null) break
                val anchor = find(text = worktreeActionLabel)
                    ?: find(text = "Antigravity")
                    ?: find(text = "Codex")
                    ?: find(text = "host-alpha-04")
                    ?: find(exactText = sourceLabel)
                val scroller = actionNode(requireNotNull(anchor), AccessibilityNodeInfo.ACTION_SCROLL_FORWARD)
                if (!scroller.performAction(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD)) break
                SystemClock.sleep(250)
            }
            waitFor("SessionHandoffDialog main form scrolls past source card to reveal worktree card and prompt") {
                val sourceNode = find(exactText = sourceLabel)
                val sourceScrolled = sourceNode == null || rectOf(sourceNode).top < sourceTopInitial - (100 * density).toInt()
                sourceScrolled &&
                    find(text = worktreeActionLabel) != null &&
                    find(text = handoffPrompt) != null
            }
            val handoffWorktreeTopBefore = rectOf(requireNotNull(find(text = worktreeActionLabel))).top
            val handoffPromptTopBefore = rectOf(requireNotNull(find(text = handoffPrompt))).top

            // Open WorktreePicker -> ConfirmRemoveWorktree -> Back -> verify WorktreePicker query & scroll.
            assertTrue(
                actionNode(requireNotNull(find(text = worktreeActionLabel)), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK),
            )
            assertWorktreePickerPreservesQueryAndScrollAcrossRemoveReturn(handoffWindowId)

            // Return WorktreePicker -> Main and assert Handoff main scroll + prompt draft preserved.
            test.uiAutomation.performGlobalAction(android.accessibilityservice.AccessibilityService.GLOBAL_ACTION_BACK)
            waitFor("Back returns from WorktreePicker to SessionHandoffDialog Main") {
                find(exactText = ctx.getString(R.string.handoff_session_title)) != null &&
                    find(exactText = ctx.getString(R.string.worktree_picker_title)) == null
            }
            val sourceAfterWorktree = find(exactText = sourceLabel)
            assertTrue(
                "Handoff main scroll must NOT reset after WorktreePicker return",
                sourceAfterWorktree == null || rectOf(sourceAfterWorktree).top < sourceTopInitial - (100 * density).toInt(),
            )
            val handoffPromptTopAfterWorktree = rectOf(requireNotNull(find(text = handoffPrompt))).top
            assertTrue(
                "Handoff prompt position drifted after WorktreePicker return (before=$handoffPromptTopBefore after=$handoffPromptTopAfterWorktree)",
                kotlin.math.abs(handoffPromptTopAfterWorktree - handoffPromptTopBefore) <= (12 * density).toInt(),
            )

            // Open ConfirmImmediateSend -> Cancel -> assert Handoff main scroll + prompt draft preserved.
            assertTrue(
                actionNode(requireNotNull(find(exactText = ctx.getString(R.string.handoff_session_send_action))), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK),
            )
            waitFor("Immediate-send confirmation opens inline inside Handoff sheet") {
                find(exactText = ctx.getString(R.string.handoff_session_send_confirm_title)) != null
            }
            assertTrue(
                actionNode(requireNotNull(find(exactText = ctx.getString(R.string.cancel))), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK),
            )
            waitFor("Cancel returns from ConfirmImmediateSend to Handoff Main") {
                find(exactText = ctx.getString(R.string.handoff_session_title)) != null &&
                    find(exactText = ctx.getString(R.string.handoff_session_send_confirm_title)) == null
            }
            val sourceAfterConfirm = find(exactText = sourceLabel)
            assertTrue(
                "Handoff main scroll must NOT reset after ConfirmImmediateSend return",
                sourceAfterConfirm == null || rectOf(sourceAfterConfirm).top < sourceTopInitial - (100 * density).toInt(),
            )
            val handoffWorktreeTopAfterConfirm = rectOf(requireNotNull(find(text = worktreeActionLabel))).top
            val handoffPromptTopAfterConfirm = rectOf(requireNotNull(find(text = handoffPrompt))).top
            assertTrue(
                "Handoff worktree card drifted after ConfirmImmediateSend return (before=$handoffWorktreeTopBefore after=$handoffWorktreeTopAfterConfirm)",
                kotlin.math.abs(handoffWorktreeTopAfterConfirm - handoffWorktreeTopBefore) <= (12 * density).toInt(),
            )
            assertTrue(
                "Handoff prompt drifted after ConfirmImmediateSend return (before=$handoffPromptTopBefore after=$handoffPromptTopAfterConfirm)",
                kotlin.math.abs(handoffPromptTopAfterConfirm - handoffPromptTopBefore) <= (12 * density).toInt(),
            )
        }
    }

    @Test
    fun sessionDrawerHostCueUnreadBadgesAndPendingOnlyInboxEnforceSpec() {
        val ctx = test.targetContext
        val density = ctx.resources.displayMetrics.density
        val now = System.currentTimeMillis()

        fun makeSession(
            id: String,
            provider: String,
            title: String,
            preview: String,
            status: String,
            updatedMs: Long,
            archived: Boolean = false,
        ) = SessionInfo(
            id = id,
            provider = provider,
            title = title,
            preview = preview,
            cwd = "/home/dev/Kite",
            archived = archived,
            updatedMs = updatedMs,
            agentId = "a-$id",
            status = status,
            recorded = true,
            subagents = emptyList(),
            subagentsError = false,
            delegatedChild = false,
            gitWorkspace = null,
            delegationPolicy = null,
            inheritedFromParent = false,
            role = null,
            label = null,
            handoffOrigin = null,
            workflowSummary = null,
        )

        // Part A: Gate OFF when hostsWithSessions < 2 (second host only has an archived session).
        val singleHostA = HostRecord("h1", "wen-mini.local", 22u, "dev", null, null, 47989u)
        val archivedOnlyHostB = HostRecord("h2", "wen-h255.local", 22u, "dev", null, null, 47989u)
        val soloActive = makeSession("s-solo", "codex", "Solo machine thread", "Single host workspace", "done", now - 120_000L)
        val archivedOther = makeSession("s-arch", "claude", "Archived elsewhere", "Old", "done", now - 240_000L, archived = true)
        overlay({
            val activity = LocalActivity.current as MainActivity
            val vm = remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
            val state = vm.engine.state.collectAsState().value
            val snapshot = state?.copy(
                hosts = listOf(singleHostA, archivedOnlyHostB),
                selectedHost = singleHostA.id,
                selectedSession = soloActive.id,
                hostConnections = listOf(
                    HostConnectionInfo(singleHostA.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(soloActive), null, emptyList(), SessionSortOrder.NEWEST),
                    HostConnectionInfo(archivedOnlyHostB.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(archivedOther), null, emptyList(), SessionSortOrder.NEWEST),
                ),
                workspaceSessionSort = SessionSortOrder.NEWEST,
                workspaceSessionOrder = listOf(
                    WorkspaceSessionKey(singleHostA.id, soloActive.id),
                    WorkspaceSessionKey(archivedOnlyHostB.id, archivedOther.id),
                ),
            )
            Box(Modifier.fillMaxSize().background(KiteColors.Surface).safeDrawingPadding()) {
                SessionDrawer(
                    vm = vm,
                    state = snapshot,
                    close = {},
                    open = { _, _ -> },
                    create = {},
                    manageHosts = {},
                    openUsage = {},
                    previewNotices = emptyList(),
                )
            }
        }) {
            waitFor("Single-host drawer renders") { find(text = soloActive.title) != null }
            assertNull("Host label must NOT appear when hostsWithSessions < 2", find(text = "wen-mini"))
            assertNull("Archived-only second host must NOT trigger host label", find(text = "wen-h255"))
        }

        // Part B: Multi-host gate ON, alias-first / domain strip / IP omitted / width cap / right-edge alignment /
        // filter invariance / avatar top-right 1, 12, 99+ badges growing leftward / selected excluded / failed red dot + blue badge.
        val hostAlias = HostRecord("h1", "100.78.81.1", 22u, "dev", null, null, 47989u)
        val hostDomain = HostRecord("h2", "wen-h255.local", 22u, "dev", null, null, 47989u)
        val hostLong = HostRecord("h3", "very-long-workstation-alpha-h255.local", 22u, "dev", null, null, 47989u)
        val hostIpOnly = HostRecord("h4", "192.168.1.99", 22u, "dev", null, null, 47989u)
        val hostOffline = HostRecord("h5", "wen-offline.ts.net", 22u, "dev", null, null, 47989u)

        val sSelected = makeSession("s-sel", "codex", "Active selected thread", "Streaming response", "working", now - 5_000L)
        val sArchivedH1 = makeSession("s-arch-h1", "codex", "Archived Studio thread", "Historical session", "done", now - 900_000L, archived = true)
        val sOne = makeSession("s-one", "antigravity", "Single unread reply", "Checked layout margins", "done", now - 150_000L)
        val sFailed12 = makeSession("s-fail", "claude", "Build failed with replies", "Gradle exited with error", "failed", now - 240_000L)
        val sHuge99 = makeSession("s-huge", "codex", "Long host and 99+ badge", "Lots of turn outcomes", "blocked", now - 360_000L)
        val sIpOffline = makeSession("s-ip", "claude", "IP-only offline host", "No alias configured", "idle", now - 480_000L)
        val sNamedOffline = makeSession("s-off", "antigravity", "Named offline host", "Connection dropped", "idle", now - 600_000L)

        val notices = buildList {
            repeat(3) { i ->
                add(AgentNoticeInfo("sel/$i", hostAlias.id, sSelected.id, "Selected notice $i", AgentNoticeKind.COMPLETED, now - i * 1000L, read = false, alerted = true))
            }
            add(AgentNoticeInfo("one/0", hostDomain.id, sOne.id, "One unread", AgentNoticeKind.COMPLETED, now - 5_000L, read = false, alerted = true))
            repeat(12) { i ->
                add(AgentNoticeInfo("fail/$i", hostDomain.id, sFailed12.id, "Fail notice $i", AgentNoticeKind.FAILED, now - 10_000L - i * 1000L, read = false, alerted = true))
            }
            repeat(120) { i ->
                add(AgentNoticeInfo("huge/$i", hostLong.id, sHuge99.id, "Huge notice $i", AgentNoticeKind.COMPLETED, now - 20_000L - i * 1000L, read = false, alerted = true))
            }
        }
        val controlRoom = ControlRoomSummaryInfo(
            connectedHosts = 3u,
            totalHosts = 5u,
            workingSessions = 1u,
            blockedSessions = 1u,
            pendingActionCount = 1u,
            unreadCount = 136u,
            recommendedHostId = hostAlias.id,
            hosts = listOf(
                ControlRoomHostSummaryInfo(
                    hostId = hostAlias.id,
                    hostLabel = "Studio Mini",
                    address = hostAlias.host,
                    connection = ConnectionStatus.CONNECTED,
                    terminalBackend = TerminalBackendKind.HERDR_CORE,
                    activeSessions = 1u,
                    workingSessions = 1u,
                    blockedSessions = 0u,
                    pendingActionCount = 0u,
                    unreadCount = 3u,
                    placementScore = 90u,
                    telemetry = null,
                    accountUsageStatus = HostAccountUsageStatus.UNAVAILABLE,
                    providersUsage = emptyList(),
                    usageUpdatedMs = now,
                ),
            ),
        )

        overlay({
            val activity = LocalActivity.current as MainActivity
            val vm = remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
            val state = vm.engine.state.collectAsState().value
            val snapshot = state?.copy(
                hosts = listOf(hostAlias, hostDomain, hostLong, hostIpOnly, hostOffline),
                selectedHost = hostAlias.id,
                selectedSession = sSelected.id,
                controlRoom = controlRoom,
                hostConnections = listOf(
                    HostConnectionInfo(hostAlias.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(sSelected, sArchivedH1), null, emptyList(), SessionSortOrder.NEWEST),
                    HostConnectionInfo(hostDomain.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(sOne, sFailed12), null, emptyList(), SessionSortOrder.NEWEST),
                    HostConnectionInfo(hostLong.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(sHuge99), null, emptyList(), SessionSortOrder.NEWEST),
                    HostConnectionInfo(hostIpOnly.id, ConnectionStatus.DISCONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(sIpOffline), null, emptyList(), SessionSortOrder.NEWEST),
                    HostConnectionInfo(hostOffline.id, ConnectionStatus.DISCONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(sNamedOffline), null, emptyList(), SessionSortOrder.NEWEST),
                ),
                workspaceSessionSort = SessionSortOrder.NEWEST,
                workspaceSessionOrder = listOf(
                    WorkspaceSessionKey(hostAlias.id, sSelected.id),
                    WorkspaceSessionKey(hostDomain.id, sOne.id),
                    WorkspaceSessionKey(hostDomain.id, sFailed12.id),
                    WorkspaceSessionKey(hostLong.id, sHuge99.id),
                    WorkspaceSessionKey(hostIpOnly.id, sIpOffline.id),
                    WorkspaceSessionKey(hostOffline.id, sNamedOffline.id),
                    WorkspaceSessionKey(hostAlias.id, sArchivedH1.id),
                ),
            )
            Box(Modifier.fillMaxSize().background(KiteColors.Surface).safeDrawingPadding()) {
                SessionDrawer(
                    vm = vm,
                    state = snapshot,
                    close = {},
                    open = { _, _ -> },
                    create = {},
                    manageHosts = {},
                    openUsage = {},
                    previewNotices = notices,
                )
            }
        }) {
            waitFor("Multi-host drawer with host labels and unread badges renders") {
                find(text = sSelected.title) != null &&
                    find(text = sNamedOffline.title) != null &&
                    find(exactText = "Studio Mini") != null &&
                    find(exactText = "wen-h255") != null &&
                    find(exactText = "wen-offline") != null
            }

            // Host formatting rules: alias-first, domain stripped, IP omitted.
            assertNull("Raw IP address for aliased host must not appear", find(text = "100.78.81.1"))
            assertNull("Domain suffix must be stripped", find(text = "wen-h255.local"))
            assertNull("IP-only host must omit executing-machine label", find(text = "192.168.1.99"))
            assertNotNull("Offline row keeps offline label alongside host cue", find(text = ctx.getString(R.string.session_status_offline)))

            // Long hostname width cap <= min(96, 0.3 * textCol) (67.8dp on 310dp drawer).
            val longHostNode = requireNotNull(find(text = "very-long-workstation"))
            val longHostRect = rectOf(longHostNode)
            val maxAllowedPx = ((sessionRowHostMaxWidthDp(310f - SESSION_DRAWER_NON_TEXT_WIDTH_DP) + 1.5f) * density).toInt()
            assertTrue("Long host label exceeded width cap (width=${longHostRect.width()}px max=${maxAllowedPx}px)", longHostRect.width() <= maxAllowedPx)

            // Right-edge alignment: L2 host label aligns with L1 relative time (<= 0.5dp).
            val timeNode = requireNotNull(find(exactText = ctx.getString(R.string.time_minutes_ago, 2)))
            val hostNode = requireNotNull(find(exactText = "wen-h255"))
            val rightDeltaPx = kotlin.math.abs(rectOf(hostNode).right - rectOf(timeNode).right)
            assertTrue(
                "Host label right edge must align with L1 relative time within 0.5dp (delta=${rightDeltaPx}px)",
                rightDeltaPx <= kotlin.math.ceil(0.5f * density).toInt(),
            )

            // Unread count badges: selected session excluded; 1, 12, 99+ rendered & grow strictly leftward.
            assertNull("Selected session must NEVER show unread badge", find(description = ctx.getString(R.string.session_unread_badge_description, 3)))
            val badge1 = requireNotNull(find(description = ctx.getString(R.string.session_unread_badge_description, 1)))
            val badge12 = requireNotNull(find(description = ctx.getString(R.string.session_unread_badge_description, 12)))
            val badge99 = requireNotNull(find(description = ctx.getString(R.string.session_unread_badge_description, 120)))
            assertNotNull(find(exactText = "1"))
            assertNotNull(find(exactText = "12"))
            assertNotNull(find(exactText = "99+"))

            val rect1 = rectOf(badge1)
            val rect12 = rectOf(badge12)
            val rect99 = rectOf(badge99)
            val row1Rect = rectOf(actionNode(requireNotNull(find(text = sOne.title)), AccessibilityNodeInfo.ACTION_CLICK))
            val row12Rect = rectOf(actionNode(requireNotNull(find(text = sFailed12.title)), AccessibilityNodeInfo.ACTION_CLICK))
            val row99Rect = rectOf(actionNode(requireNotNull(find(text = sHuge99.title)), AccessibilityNodeInfo.ACTION_CLICK))
            val ringPx = (2f * density).toInt()

            // Assert exact absolute inner blue-pill coordinates relative to the 32dp avatar (top = avatar.top - 4dp, right = avatar.right + 4dp, height = 16dp).
            for ((label, pillRect, rowRect) in listOf(
                Triple("1", rect1, row1Rect),
                Triple("12", rect12, row12Rect),
                Triple("99+", rect99, row99Rect),
            )) {
                val avatarLeft = rowRect.left + (12f * density)
                val avatarRight = avatarLeft + (32f * density)
                val avatarTop = rowRect.top + (rowRect.height() - 32f * density) / 2f
                val expectedPillRight = kotlin.math.round(avatarRight + 4f * density).toInt()
                val expectedPillTop = kotlin.math.round(avatarTop - 4f * density).toInt()
                val expectedPillHeight = kotlin.math.round(16f * density).toInt()
                assertTrue(
                    "Badge '$label' inner blue pill right must be avatar.right + 4dp (actual=${pillRect.right} expected=$expectedPillRight)",
                    kotlin.math.abs(pillRect.right - expectedPillRight) <= 2,
                )
                assertTrue(
                    "Badge '$label' inner blue pill top must be avatar.top - 4dp (actual=${pillRect.top} expected=$expectedPillTop)",
                    kotlin.math.abs(pillRect.top - expectedPillTop) <= 2,
                )
                assertTrue(
                    "Badge '$label' inner blue pill height must be 16dp (actual=${pillRect.height()} expected=$expectedPillHeight)",
                    kotlin.math.abs(pillRect.height() - expectedPillHeight) <= 2,
                )
                assertTrue(
                    "Badge '$label' outer 2dp ring must stay inside row bounds (pill=$pillRect row=$rowRect)",
                    pillRect.left - ringPx >= rowRect.left && pillRect.top - ringPx >= rowRect.top,
                )
            }
            assertTrue("1 and 12 badges must share right anchor (r1=${rect1.right} r12=${rect12.right})", kotlin.math.abs(rect12.right - rect1.right) <= 2)
            assertTrue("12 and 99+ badges must share right anchor (r12=${rect12.right} r99=${rect99.right})", kotlin.math.abs(rect99.right - rect12.right) <= 2)
            assertTrue("12 badge must grow leftward vs 1 badge (l1=${rect1.left} l12=${rect12.left})", rect12.left < rect1.left)
            assertTrue("99+ badge must grow leftward vs 12 badge (l12=${rect12.left} l99=${rect99.left})", rect99.left < rect12.left)

            // Gap from outer 2dp ring to title >= 6dp and fixed 64dp row height.
            val title99Rect = rectOf(requireNotNull(find(text = sHuge99.title)))
            assertTrue(
                "99+ badge must keep >=6dp gap to title even including 2dp ring (gap=${(title99Rect.left - (rect99.right + ringPx)) / density}dp)",
                title99Rect.left - (rect99.right + ringPx) >= (6f * density).toInt() - 2,
            )
            assertEquals("Row with 99+ badge and host label stays fixed 64dp", 64f, row99Rect.height() / density, 1.5f)

            // Failed session displays both bottom-right red error dot and top-right blue unread badge without overlap.
            val failDotRect = rectOf(requireNotNull(find(description = ctx.getString(R.string.session_status_failed))))
            assertTrue("Top-right unread badge (incl. 2dp ring) must not touch bottom-right error dot (badge=$rect12 dot=$failDotRect)", rect12.bottom + ringPx <= failDotRect.top + 1)

            // Gate invariance across filter: switching to Running (only 1 host matches!) still keeps host label visible.
            val runningChip = actionNode(
                requireNotNull(find(exactText = ctx.getString(R.string.session_filter_count, ctx.getString(R.string.session_filter_running), 1))),
                AccessibilityNodeInfo.ACTION_CLICK,
            )
            assertTrue(runningChip.performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Running filter narrows to 1 host while keeping executing-machine label visible") {
                find(text = sSelected.title) != null &&
                    find(text = sOne.title) == null &&
                    find(exactText = "Studio Mini") != null
            }

            // Gate invariance across search: reset filter to All, search a single-host match, verify host label stays visible.
            assertTrue(
                actionNode(requireNotNull(find(exactText = ctx.getString(R.string.session_filter_all))), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK),
            )
            waitFor("All filter restores full list") { find(text = sOne.title) != null }
            val searchField = requireNotNull(find(description = ctx.getString(R.string.search_sessions)))
            setText(searchField, "Single unread")
            waitFor("Search narrows to 1 host while keeping executing-machine label visible") {
                find(text = sOne.title) != null &&
                    find(text = sSelected.title) == null &&
                    find(exactText = "wen-h255") != null
            }
            setText(requireNotNull(find(description = ctx.getString(R.string.search_sessions))), "")
            waitFor("Clearing search restores all sessions") { find(text = sSelected.title) != null }

            // Gate invariance across group-by-project.
            assertTrue(
                actionNode(requireNotNull(find(description = ctx.getString(R.string.session_list_options))), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK),
            )
            waitFor("List options opens") { find(exactText = ctx.getString(R.string.group_by_project)) != null }
            assertTrue(
                actionNode(requireNotNull(find(exactText = ctx.getString(R.string.group_by_project))), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK),
            )
            waitFor("Grouped view keeps executing-machine labels visible") {
                find(exactText = ctx.getString(R.string.project_group_other)) != null &&
                    find(exactText = "Studio Mini") != null &&
                    find(exactText = "wen-h255") != null
            }

            // Gate invariance across archived view (even when only 1 host has an archived session).
            assertTrue(
                actionNode(requireNotNull(find(description = ctx.getString(R.string.session_list_options))), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK),
            )
            waitFor("List options opens for archived toggle") { find(exactText = ctx.getString(R.string.session_show_archived)) != null }
            assertTrue(
                actionNode(requireNotNull(find(exactText = ctx.getString(R.string.session_show_archived))), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK),
            )
            waitFor("Archived view keeps executing-machine label visible for single archived host") {
                find(text = sArchivedH1.title) != null &&
                    find(exactText = "Studio Mini") != null
            }
        }

        // Part C: Pending-only Inbox has no '未读' filter, strips domain suffixes on host cards, and shows 待处理 above 通知记录 newest-first.
        val pendingAction = InboxPendingActionInfo(
            hostId = hostDomain.id,
            hostLabel = "wen-h255.local",
            sessionId = sHuge99.id,
            sessionTitle = sHuge99.title,
            provider = "codex",
            kind = InboxPendingActionKind.APPROVAL,
            summary = "Approve build.gradle edit",
            updatedMs = now - 30_000L,
        )
        val inboxHistory = listOf(
            AgentNoticeInfo("hist-old", hostAlias.id, sSelected.id, "Older completed turn", AgentNoticeKind.COMPLETED, now - 300_000L, read = true, alerted = true, hostLabel = "Studio Mini"),
            AgentNoticeInfo("hist-new", hostDomain.id, sOne.id, "Newer completed turn", AgentNoticeKind.COMPLETED, now - 60_000L, read = false, alerted = true, hostLabel = "wenshiqideMac-mini.local"),
        )
        overlay({
            val activity = LocalActivity.current as MainActivity
            val vm = remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
            val state = vm.engine.state.collectAsState().value
            val snapshot = state?.copy(
                hosts = listOf(hostAlias, hostDomain),
                pendingActions = listOf(pendingAction),
                pendingActionCount = 1u,
                unreadCount = 1u,
            )
            AgentNotificationCenter(
                vm = vm,
                state = snapshot,
                inbox = inboxHistory,
                onOpen = {},
                onClose = {},
                onOpenTarget = { _, _ -> },
            )
        }) {
            waitFor("Pending-only Inbox sheet renders Pending above History") {
                find(exactText = ctx.getString(R.string.inbox_pending_actions_header)) != null &&
                    find(exactText = ctx.getString(R.string.inbox_events_header)) != null &&
                    find(text = "Newer completed turn") != null &&
                    find(text = "Older completed turn") != null
            }
            assertNull("Inbox must NOT have an '未读' filter", find(exactText = "未读"))
            assertNull("Inbox cards must strip .local domain suffix", find(text = ".local"))
            assertNotNull("Inbox cards render domain-stripped host name", find(text = "wenshiqideMac-mini"))
            assertNotNull("Inbox keeps '全部已读' bulk clear", find(exactText = ctx.getString(R.string.inbox_mark_all_read)))
            val pendingTop = rectOf(requireNotNull(find(exactText = ctx.getString(R.string.inbox_pending_actions_header)))).top
            val historyTop = rectOf(requireNotNull(find(exactText = ctx.getString(R.string.inbox_events_header)))).top
            val newerTop = rectOf(requireNotNull(find(text = "Newer completed turn"))).top
            val olderTop = rectOf(requireNotNull(find(text = "Older completed turn"))).top
            assertTrue("Pending section must appear above History section", pendingTop < historyTop)
            assertTrue("History notices must be sorted newest first", newerTop < olderTop)
        }
    }

    @Test
    fun streamingAssistantBubbleNeverOverflowsAndRevealsProgressively() {
        val ctx = test.targetContext
        val density = ctx.resources.displayMetrics.density
        var blocksState by mutableStateOf<List<BlockInfo>>(listOf(BlockInfo.Text("好")))
        var streamingState by mutableStateOf(true)
        var reduceMotionState by mutableStateOf(false)
        var messageId by mutableStateOf("stream-msg-1")
        var containerRect = android.graphics.RectF()
        var bubbleRect = android.graphics.RectF()
        var rootView: View? = null

        fun findMarkdownTextViews(view: View?): List<MarkdownTextView> {
            view ?: return emptyList()
            val out = mutableListOf<MarkdownTextView>()
            if (view is MarkdownTextView && view.isShown) out.add(view)
            if (view is ViewGroup) {
                for (i in 0 until view.childCount) out.addAll(findMarkdownTextViews(view.getChildAt(i)))
            }
            return out
        }

        fun checkBubbleContainmentOnMain(
            stageLabel: String,
            targetView: MarkdownTextView? = null,
            checkLayoutBounds: Boolean = true,
        ): String? {
            val tv = targetView ?: findMarkdownTextViews(rootView).firstOrNull()
                ?: return "$stageLabel: MarkdownTextView not mounted"
            val loc = IntArray(2)
            tv.getLocationInWindow(loc)
            val tvLeft = loc[0].toFloat()
            val tvTop = loc[1].toFloat()
            val tvRight = tvLeft + tv.width
            val tvBottom = tvTop + tv.height
            val tol = 2f
            if (bubbleRect.width() <= 0f || bubbleRect.height() <= 0f) {
                return "$stageLabel: bubble rect empty ($bubbleRect)"
            }
            if (tvLeft < bubbleRect.left - tol || tvRight > bubbleRect.right + tol) {
                return "$stageLabel: horizontal overflow tv=[$tvLeft..$tvRight] bubble=[${bubbleRect.left}..${bubbleRect.right}]"
            }
            if (tvTop < bubbleRect.top - tol || tvBottom > bubbleRect.bottom + tol) {
                return "$stageLabel: vertical overflow tv=[$tvTop..$tvBottom] bubble=[${bubbleRect.top}..${bubbleRect.bottom}]"
            }
            if (bubbleRect.right > containerRect.right + tol || bubbleRect.bottom > containerRect.bottom + tol) {
                return "$stageLabel: bubble exceeded viewport (bubble=$bubbleRect container=$containerRect)"
            }
            if (tv.scrollX != 0) {
                return "$stageLabel: MarkdownTextView scrolled horizontally (scrollX=${tv.scrollX})"
            }
            val rendered = tv.text?.toString().orEmpty()
            if (rendered.isNotEmpty() && Character.isHighSurrogate(rendered.last())) {
                return "$stageLabel: dangling high surrogate at end of visible streaming text"
            }
            val layout = tv.layout
            if (checkLayoutBounds && layout != null) {
                val contentW = (tv.width - tv.compoundPaddingLeft - tv.compoundPaddingRight).toFloat()
                val contentH = (tv.height - tv.compoundPaddingTop - tv.compoundPaddingBottom).toFloat()
                val maxExpectedContentW = (360f - 24f - 30f) * density + 3f
                if (contentW > maxExpectedContentW) {
                    return "$stageLabel: MarkdownTextView content width $contentW exceeded bubble inner budget $maxExpectedContentW"
                }
                if (layout.height > contentH + 3f) {
                    return "$stageLabel: vertical text overflow layout.height=${layout.height} > contentH=$contentH"
                }
                for (line in 0 until layout.lineCount) {
                    val lineRight = layout.getLineRight(line)
                    if (lineRight > contentW + 3f) {
                        return "$stageLabel: line $line width $lineRight exceeded MarkdownTextView content width $contentW"
                    }
                }
            }
            return null
        }

        fun assertNoBubbleOverflow(stageLabel: String) {
            var error: String? = null
            main { error = checkBubbleContainmentOnMain(stageLabel, checkLayoutBounds = true) }
            assertNull(error, error)
        }

        var observeDraws = false
        var currentStage = "stage-1-short"
        var windowDrawFrames = 0
        var markdownDrawFrames = 0
        val drawViolations = mutableListOf<String>()
        val stage2DrawnLengths = mutableSetOf<Int>()
        var stage2PrevGraphemes = -1
        var stage2SingleGraphemeStepCount = 0
        var stage2bPrevGraphemes = -1
        var stage2bSingleGraphemeStepCount = 0
        var stage2cPrevGraphemes = -1
        var stage2cSingleGraphemeStepCount = 0
        var stage3PrevGraphemes = -1
        var stage3SingleGraphemeStepCount = 0
        var stage4PrevTableCellGraphemes = -1
        var stage4TableCellSingleStepCount = 0

        fun collectRenderedTableRows(): List<MarkdownTableRow> =
            findMarkdownTextViews(rootView).flatMap { view ->
                val spanned = view.text as? android.text.Spanned ?: return@flatMap emptyList()
                spanned.getSpans(0, spanned.length, MarkdownTableRow::class.java).toList()
            }

        overlay({
            val view = androidx.compose.ui.platform.LocalView.current
            rootView = view
            CompositionLocalProvider(
                LocalStreamingReduceMotionOverride provides reduceMotionState,
                LocalChatBubbleBoundsReporter provides { id, b ->
                    if (id == messageId) {
                        bubbleRect = android.graphics.RectF(b.left, b.top, b.right, b.bottom)
                    }
                },
                LocalMarkdownDrawObserver provides { tv ->
                    if (observeDraws) {
                        markdownDrawFrames++
                        val allViews = findMarkdownTextViews(rootView)
                        val totalVisibleGlyphs = allViews.sumOf { view ->
                            val raw = view.text?.toString().orEmpty().filterNot { it.isWhitespace() || it == '\u00a0' }
                            countGraphemesBetween(raw, 0)
                        }
                        when (currentStage) {
                            "stage-2-progress" -> {
                                val rendered = tv.text?.toString().orEmpty()
                                if (rendered.isNotEmpty()) stage2DrawnLengths.add(rendered.length)
                                if (stage2PrevGraphemes >= 0) {
                                    val delta = totalVisibleGlyphs - stage2PrevGraphemes
                                    if (delta !in 0..1 && drawViolations.size < 10) {
                                        drawViolations.add("markdownOnDraw[stage-2-progress]#$markdownDrawFrames: §5.7 S1 violation deltaGraphemes=$delta (prev=$stage2PrevGraphemes now=$totalVisibleGlyphs)")
                                    }
                                    if (delta == 1) stage2SingleGraphemeStepCount++
                                }
                                stage2PrevGraphemes = totalVisibleGlyphs
                            }
                            "stage-2b-multiblock" -> {
                                // Multi-block strict message-wide {0, 1} invariant across BOTH sibling Text blocks (§5.7 §8).
                                if (stage2bPrevGraphemes >= 0) {
                                    val delta = totalVisibleGlyphs - stage2bPrevGraphemes
                                    if (delta !in 0..1 && drawViolations.size < 10) {
                                        drawViolations.add("markdownOnDraw[stage-2b-multiblock]#$markdownDrawFrames: multi-block S1 violation deltaGraphemes=$delta (prev=$stage2bPrevGraphemes now=$totalVisibleGlyphs)")
                                    }
                                    if (delta == 1) stage2bSingleGraphemeStepCount++
                                }
                                stage2bPrevGraphemes = totalVisibleGlyphs
                            }
                            "stage-2c-open-line-syntax" -> {
                                // B-1 live Android rendered-text check: ------xyz, ***xyz, ___xyz, Title\n---x
                                // must NEVER jump by > 1 rendered visible grapheme on any painted frame!
                                if (stage2cPrevGraphemes >= 0) {
                                    val delta = totalVisibleGlyphs - stage2cPrevGraphemes
                                    if (delta !in 0..1 && drawViolations.size < 10) {
                                        drawViolations.add("markdownOnDraw[stage-2c-open-line-syntax]#$markdownDrawFrames: B-1 open-line jump deltaGraphemes=$delta (prev=$stage2cPrevGraphemes now=$totalVisibleGlyphs)")
                                    }
                                    if (delta == 1) stage2cSingleGraphemeStepCount++
                                }
                                stage2cPrevGraphemes = totalVisibleGlyphs
                            }
                            "stage-3-url" -> {
                                if (stage3PrevGraphemes >= 0) {
                                    val delta = totalVisibleGlyphs - stage3PrevGraphemes
                                    if (delta !in 0..1 && drawViolations.size < 10) {
                                        drawViolations.add("markdownOnDraw[stage-3-url]#$markdownDrawFrames: stage-3 S1 violation deltaGraphemes=$delta (prev=$stage3PrevGraphemes now=$totalVisibleGlyphs)")
                                    }
                                    if (delta == 1) stage3SingleGraphemeStepCount++
                                }
                                stage3PrevGraphemes = totalVisibleGlyphs
                            }
                            "stage-4-code-and-table" -> {
                                // Once GFM header row parses into MarkdownTableRow, every streamed body cell character
                                // must advance strictly by {0, 1} grapheme per painted frame (§5.7 §8).
                                val rows = collectRenderedTableRows()
                                if (rows.isNotEmpty()) {
                                    val cellText = rows.joinToString("") { r -> r.cells.joinToString("") { it.text().toString().filterNot(Char::isWhitespace) } }
                                    val cellG = countGraphemesBetween(cellText, 0)
                                    if (stage4PrevTableCellGraphemes >= 0) {
                                        val delta = cellG - stage4PrevTableCellGraphemes
                                        if (delta !in 0..1 && drawViolations.size < 10) {
                                            drawViolations.add("markdownOnDraw[stage-4-code-and-table]#$markdownDrawFrames: table cell S1 violation delta=$delta (prev=$stage4PrevTableCellGraphemes now=$cellG cells='$cellText')")
                                        }
                                        if (delta == 1) stage4TableCellSingleStepCount++
                                    }
                                    stage4PrevTableCellGraphemes = cellG
                                }
                            }
                        }
                        checkBubbleContainmentOnMain(
                            stageLabel = "markdownOnDraw[$currentStage]#$markdownDrawFrames",
                            targetView = tv,
                            checkLayoutBounds = true,
                        )?.let { if (drawViolations.size < 10) drawViolations.add(it) }
                    }
                },
            ) {
                Box(Modifier.fillMaxSize().background(KiteColors.Background)) {
                    Box(
                        Modifier
                            .width(360.dp)
                            .fillMaxHeight()
                            .safeDrawingPadding()
                            .padding(horizontal = 12.dp, vertical = 10.dp)
                            .onGloballyPositioned { coords ->
                                val b = coords.boundsInWindow()
                                containerRect = android.graphics.RectF(b.left, b.top, b.right, b.bottom)
                            },
                    ) {
                        ChatEntryContent(
                            entry = ChatEntry.Message(
                                ItemInfo(
                                    id = messageId,
                                    role = ItemRole.ASSISTANT,
                                    blocks = blocksState,
                                    intermediate = false,
                                    origin = null,
                                ),
                            ),
                            streaming = streamingState,
                            attachment = { _, _ -> },
                        )
                    }
                }
            }
        }) {
            // Stage 1: short single-char streaming opening -> verify bubbleRect is the actual compact Surface (not full-width Row).
            waitFor("Short streaming chunk mounts") {
                var mounted = false
                main { mounted = findMarkdownTextViews(rootView).firstOrNull()?.text?.isNotEmpty() == true && bubbleRect.width() > 0f }
                mounted
            }
            assertTrue(
                "Measured bubbleRect must reflect the compact Surface bubble, not full-width Row (width=${bubbleRect.width() / density}dp)",
                bubbleRect.width() < 150f * density,
            )
            assertNoBubbleOverflow("stage-1-short")

            // Attach ViewTreeObserver.OnDrawListener AND enable LocalMarkdownDrawObserver so we inspect
            // EVERY actual drawn frame:
            // - LocalMarkdownDrawObserver fires inside MarkdownTextView.onDraw(canvas) right after Compose's
            //   dispatchDraw() -> measureAndLayout(), verifying exact painted View + Layout + Surface bounds.
            // - ViewTreeObserver.OnDrawListener fires on every window traversal draw pass, verifying
            //   View-inside-Surface containment & zero horizontal scroll/surrogate errors.
            var drawObserver: ViewTreeObserver.OnDrawListener? = null
            main {
                observeDraws = true
                val host = requireNotNull(rootView)
                drawObserver = ViewTreeObserver.OnDrawListener {
                    windowDrawFrames++
                    // ViewTreeObserver.OnDrawListener runs before AndroidComposeView.dispatchDraw()
                    // executes measureAndLayout(); skip transient unlaid-out frames when swapping
                    // between table/non-table subtrees or messageId (every actual painted frame is
                    // still strictly checked by LocalMarkdownDrawObserver inside MarkdownTextView.onDraw).
                    val laidOut = findMarkdownTextViews(rootView).firstOrNull { it.width > 0 && it.height > 0 }
                        ?: return@OnDrawListener
                    checkBubbleContainmentOnMain(
                        stageLabel = "windowOnDraw[$currentStage]#$windowDrawFrames",
                        targetView = laidOut,
                        checkLayoutBounds = false,
                    )?.let { if (drawViolations.size < 10) drawViolations.add(it) }
                }.also { host.viewTreeObserver.addOnDrawListener(it) }
            }

            try {
                // Stage 2: multi-line CJK + emoji burst -> advances strictly 1 grapheme/frame (§5.7 S1) without overflowing.
                // Under §5.7 B-2 lookahead, the trailing non-LF cluster ('。') stays held back until more text arrives.
                val stage2 = "好的，检查气泡边界 👨‍👩‍👧‍👦👍🏽，每帧严格单字推进零溢出。"
                main {
                    currentStage = "stage-2-progress"
                    blocksState = listOf(BlockInfo.Text(stage2))
                }
                waitFor("Stage 2 strict single-grapheme streaming reveal catches up", timeoutMs = 15_000L) {
                    var currentLen = 0
                    main { currentLen = findMarkdownTextViews(rootView).firstOrNull()?.text?.length ?: 0 }
                    currentLen >= stage2.length - 1
                }
                main {
                    assertTrue(
                        "Expected strict single-grapheme progressive reveal across multiple drawn frames (lengths=$stage2DrawnLengths steps=$stage2SingleGraphemeStepCount)",
                        stage2DrawnLengths.size >= 5 && stage2SingleGraphemeStepCount >= 5,
                    )
                }
                assertNoBubbleOverflow("stage-2-complete")

                // Stage 2b: multi-block active streaming (appending a 2nd Text block + extending block 0 simultaneously)
                // verifies message-wide {0, 1} painted grapheme delta across sibling blocks sharing 1 coordinator (§5.7 §8).
                val stage2bBlock0 = "${stage2}首段追加四字。"
                val stage2bBlock1 = "第二段协同逐字流式推进校验。"
                main {
                    currentStage = "stage-2b-multiblock"
                    blocksState = listOf(BlockInfo.Text(stage2bBlock0), BlockInfo.Text(stage2bBlock1))
                }
                waitFor("Stage 2b multi-block sequential single-grapheme reveal catches up", timeoutMs = 15_000L) {
                    var done = false
                    main {
                        val texts = findMarkdownTextViews(rootView).map { it.text?.toString().orEmpty() }
                        done = texts.any { it.contains("首段追加四字。") } &&
                            texts.any { it.contains("第二段协同逐字流式推进校验") }
                    }
                    done
                }
                main {
                    assertTrue(
                        "Multi-block streaming must advance strictly 1 grapheme/frame across sibling blocks (steps=$stage2bSingleGraphemeStepCount)",
                        stage2bSingleGraphemeStepCount >= 5,
                    )
                }
                assertNoBubbleOverflow("stage-2b-multiblock-complete")

                // Stage 2c (B-1): open-line Markdown syntax candidates (`------xyz`, `***xyz`, `___xyz`, `Title\n---x`)
                // rendered live in MarkdownTextView must advance strictly by {0, 1} rendered grapheme per painted frame!
                val stage2c = "$stage2bBlock1\n\n------xyz\n\n***xyz\n\n___xyz\n\nTitle\n---x\n"
                main {
                    currentStage = "stage-2c-open-line-syntax"
                    blocksState = listOf(BlockInfo.Text(stage2bBlock0), BlockInfo.Text(stage2c))
                }
                waitFor("Stage 2c open-line Markdown syntax catches up without visible jump (B-1)", timeoutMs = 15_000L) {
                    var done = false
                    main {
                        done = findMarkdownTextViews(rootView).any {
                            val t = it.text?.toString().orEmpty()
                            t.contains("------xyz") && t.contains("***xyz") && t.contains("___xyz") && t.contains("---x")
                        }
                    }
                    done
                }
                main {
                    assertTrue(
                        "Stage 2c B-1 open-line candidates must progress strictly 1 grapheme/frame (steps=$stage2cSingleGraphemeStepCount)",
                        stage2cSingleGraphemeStepCount >= 20,
                    )
                }
                assertNoBubbleOverflow("stage-2c-open-line-complete")

                // Stage 3: long unbroken URL token must wrap strictly inside the 336dp bubble (with strict {0, 1} delta).
                val stage3 = "$stage2c\nhttps://kite.example.com/streaming/long/unbroken/0123456789abcdef/overflow-check。"
                main {
                    currentStage = "stage-3-url"
                    blocksState = listOf(BlockInfo.Text(stage2bBlock0), BlockInfo.Text(stage3))
                }
                waitFor("Long URL catches up", timeoutMs = 15_000L) {
                    var done = false
                    main { done = findMarkdownTextViews(rootView).any { it.text?.toString()?.contains("overflow-check") == true } }
                    done
                }
                main {
                    assertTrue("Stage 3 URL must advance progressively by 1 grapheme/frame (steps=$stage3SingleGraphemeStepCount)", stage3SingleGraphemeStepCount >= 5)
                }
                assertNoBubbleOverflow("stage-3-url-complete")

                // Stage 4: fenced code block + active streaming GFM table completion (§5.7 S5 & §8):
                // verify ALL rendered table cells ("项", "状态", "边界", "零溢出") actually complete while streaming=true,
                // never settling on just the "\u00a0" header placeholder!
                SystemClock.sleep(100) // Ensure prior catch-up loop has settled before next chunk arrives!
                val stage4 = "$stage3\n\n```bash\ncargo ndk -t x86_64 build --flag=0123456789abcdef\n```\n\n| 项 | 状态 |\n| --- | ---: |\n| 边界 | 零溢出 |"
                main {
                    currentStage = "stage-4-code-and-table"
                    blocksState = listOf(BlockInfo.Text(stage2bBlock0), BlockInfo.Text(stage4))
                }
                waitFor("Streaming code block + ALL GFM table cells complete while streaming=true", timeoutMs = 15_000L) {
                    var done = false
                    main {
                        val views = findMarkdownTextViews(rootView)
                        val rows = collectRenderedTableRows()
                        val cells = rows.flatMap { row -> row.cells.map { it.text().toString().trim() } }
                        done = views.any { it.text?.toString()?.contains("0123456789abcdef") == true } &&
                            rows.size >= 2 &&
                            cells.contains("项") &&
                            cells.contains("状态") &&
                            cells.contains("边界") &&
                            cells.contains("零溢出")
                    }
                    done
                }
                main {
                    assertTrue(
                        "Streaming table body cells must reveal progressively by 1 grapheme/frame (steps=$stage4TableCellSingleStepCount)",
                        stage4TableCellSingleStepCount >= 4,
                    )
                }
                assertNoBubbleOverflow("stage-4-code-and-table-complete")

                // Stage 5: finalization flushes any tail immediately with full authoritative text intact.
                val stage5 = "$stage4\n\n已完成全部验证与定稿。"
                main {
                    currentStage = "stage-5-finalized"
                    blocksState = listOf(BlockInfo.Text(stage2bBlock0), BlockInfo.Text(stage5))
                    streamingState = false
                }
                waitFor("Finalized text + table flushes immediately without lost characters") {
                    var done = false
                    main { done = findMarkdownTextViews(rootView).any { it.text?.toString()?.contains("已完成全部验证与定稿。") == true } }
                    done
                }
                assertNoBubbleOverflow("stage-5-finalized")

                // Stage 6: reduced-motion mode reveals entire burst immediately with zero pacing delay.
                val burstText = "减少动态效果开启时，这段超过五十个字的突发流式消息应当在单帧内直接完整展示在气泡内部且零溢出。"
                main {
                    currentStage = "stage-6-reduced-motion"
                    reduceMotionState = true
                    messageId = "stream-msg-reduced-motion"
                    streamingState = true
                    blocksState = listOf(BlockInfo.Text(burstText))
                }
                waitFor("Reduced-motion burst renders complete text immediately") {
                    var rendered = ""
                    main { rendered = findMarkdownTextViews(rootView).firstOrNull()?.text?.toString().orEmpty() }
                    rendered == burstText
                }
                assertNoBubbleOverflow("stage-6-reduced-motion")

                main {
                    assertTrue(
                        "MarkdownTextView.onDraw must inspect multiple actual painted streaming frames (markdownDrawFrames=$markdownDrawFrames)",
                        markdownDrawFrames >= 5,
                    )
                    assertTrue(
                        "OnDrawListener must inspect multiple window draw frames (windowDrawFrames=$windowDrawFrames)",
                        windowDrawFrames >= 5,
                    )
                    assertTrue(
                        "MarkdownTextView + layout must stay inside assistant Surface with strict 0/1 grapheme steps on EVERY drawn frame, violations=$drawViolations",
                        drawViolations.isEmpty(),
                    )
                }
            } finally {
                main {
                    observeDraws = false
                    drawObserver?.let { obs -> rootView?.viewTreeObserver?.removeOnDrawListener(obs) }
                    drawObserver = null
                }
            }
        }
    }

    @OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
    @Test
    fun chatViewportDetachedZeroDriftAndSmoothFollowEnforceSpec() {
        val ctx = test.targetContext
        val density = ctx.resources.displayMetrics.density
        val timeline = ChatTimelineState()
        val convCtx = "test-host/viewport-spec"
        timeline.prepareContext(convCtx)
        val initialItems = (1..40).map { i ->
            ItemInfo(
                id = "m-$i",
                role = if (i % 2 == 0) ItemRole.ASSISTANT else ItemRole.USER,
                blocks = listOf(BlockInfo.Text("初始消息 $i：用于验证脱离态 0 物理像素锚点稳定与底部 64ms 平滑跟随。")),
                intermediate = false,
                origin = null,
            )
        }
        var rev = 1uL
        timeline.apply(ConversationDeltaInfo(convCtx, rev, true, listOf(ConversationEditInfo(0uL, 0uL, initialItems))))

        var following by mutableStateOf(true)
        var reduceMotion by mutableStateOf(false)
        var viewportHeightDp by mutableStateOf(460.dp)
        var explicitReturnToken by mutableLongStateOf(0L)
        var detachedAnchors: List<ChatAnchor> = emptyList()
        lateinit var listState: androidx.compose.foundation.lazy.LazyListState
        var rootView: View? = null

        overlay({
            rootView = androidx.compose.ui.platform.LocalView.current
            listState = rememberLazyListState(cacheWindow = ChatHistoryCacheWindow)
            CompositionLocalProvider(LocalStreamingReduceMotionOverride provides reduceMotion) {
                ChatTailFollow(
                    state = listState,
                    context = convCtx,
                    explicitReturnToken = explicitReturnToken,
                    enabled = { following },
                )
                Box(Modifier.fillMaxSize().background(KiteColors.Background).safeDrawingPadding()) {
                    ChatViewport(
                        state = listState,
                        context = convCtx,
                        following = { following },
                        modifier = Modifier.fillMaxWidth().height(viewportHeightDp),
                        itemKeyAt = { idx -> timeline.rows.getOrNull(idx)?.key },
                        anchorEpoch = timeline.version,
                        anchorCorrection = {
                            if (following || detachedAnchors.isEmpty()) null
                            else {
                                val info = listState.layoutInfo
                                val surviving = resolveSurvivingAnchor(
                                    anchors = detachedAnchors,
                                    rowIndexOf = timeline::rowIndexOf,
                                    leadingRows = 0,
                                    beforePaddingPx = info.beforeContentPadding,
                                ) ?: return@ChatViewport null
                                val (anchor, _) = surviving
                                anchorCorrectionNeeded(
                                    anchor = anchor,
                                    rowIndex = timeline.rowIndexOf(anchor.key),
                                    leadingRows = 0,
                                    beforePaddingPx = info.beforeContentPadding,
                                    visibleItems = info.visibleItemsInfo.map { VisibleChatItem(it.index, it.key, it.offset, it.size) },
                                    viewportStartOffset = info.viewportStartOffset,
                                    userMoved = false,
                                )
                            }
                        },
                    ) {
                        LazyColumn(
                            modifier = Modifier.fillMaxSize(),
                            state = listState,
                            contentPadding = PaddingValues(horizontal = 12.dp, vertical = 10.dp),
                            verticalArrangement = Arrangement.spacedBy(CHAT_ROW_SPACING_DP.dp),
                        ) {
                            items(timeline.rows, key = { it.key }) { entry ->
                                val msgId = (entry as? ChatEntry.Message)?.message?.id
                                val isStreamingTail = msgId != null && msgId == activeStreamingAssistantMessageId(timeline.rows, ResponsePhase.RESPONDING)
                                ChatEntryContent(entry = entry, streaming = isStreamingTail) { _, _ -> }
                            }
                            item(key = "conversation-tail") { Spacer(Modifier.height(CHAT_TAIL_SPACER_DP.dp)) }
                        }
                    }
                }
            }
        }) {
            // 1. Initial open aligns cleanly to bottom.
            waitFor("Initial open settles at bottom") {
                var ok = false
                main {
                    val last = listState.layoutInfo.visibleItemsInfo.lastOrNull()
                    ok = last?.key == "conversation-tail" && !listState.canScrollForward
                }
                ok
            }

            // 2. Detach into history (scrolling across row 14 -> row 15 so predecessor row 14 is measured,
            //    matching real user scrolling) and pin anchor -> assert 0 physical px drift on EVERY drawn frame
            //    across streaming growth, 100 newly appended bubbles, tool update, reflow, 10 head prepends,
            //    primary-row deletion, and resize (F4).
            main {
                following = false
                listState.requestScrollToItem(14, 0)
            }
            waitFor("Predecessor row 14 measured") {
                var ok = false
                main { ok = listState.layoutInfo.visibleItemsInfo.any { it.index == 14 && it.size > 0 } }
                ok
            }
            main {
                listState.requestScrollToItem(15, 24)
            }
            waitFor("Detached scroll positioned at row 15") {
                var ok = false
                main { ok = listState.firstVisibleItemIndex == 15 && listState.firstVisibleItemScrollOffset == 24 }
                ok
            }
            lateinit var expectedAnchors: List<ChatAnchor>
            var activeTrackedAnchor: ChatAnchor? = null
            val driftViolations = mutableListOf<String>()
            var detachedDraws = 0
            var observer: ViewTreeObserver.OnDrawListener? = null
            main {
                expectedAnchors = captureVisibleAnchors(listState.layoutInfo, timeline::rowIndexOf)
                assertTrue("Need >= 2 visible anchors to test surviving-neighbor fallback", expectedAnchors.size >= 2)
                activeTrackedAnchor = expectedAnchors.first()
                detachedAnchors = expectedAnchors
                observer = ViewTreeObserver.OnDrawListener {
                    detachedDraws++
                    val tracked = activeTrackedAnchor ?: return@OnDrawListener
                    val info = listState.layoutInfo
                    val item = info.visibleItemsInfo.firstOrNull { it.key == tracked.key }
                    if (item == null) {
                        if (driftViolations.size < 10) driftViolations.add("draw#$detachedDraws: anchor ${tracked.key} disappeared")
                    } else {
                        val actualY = itemTopPx(item.offset, info.viewportStartOffset)
                        if (actualY != tracked.yPx && driftViolations.size < 10) {
                            driftViolations.add("draw#$detachedDraws: anchor drift key=${tracked.key} actualY=$actualY expectedY=${tracked.yPx}")
                        }
                    }
                }.also { requireNotNull(rootView).viewTreeObserver.addOnDrawListener(it) }
            }
            try {
                // Append 100 new bubbles below viewport (including live streaming tail updates + tool group update).
                val toolItem = ItemInfo(
                    id = "tool-1",
                    role = ItemRole.TOOL,
                    blocks = listOf(BlockInfo.Tool(ToolInfo("read", "读取配置", "read_file", "{}", "ok", complete = false, failed = false, computer = false, argumentsFileId = null, outputFileId = null))),
                    intermediate = false,
                    origin = null,
                )
                val batch100 = listOf(toolItem) + (41..140).map { i ->
                    ItemInfo(
                        id = "m-$i",
                        role = if (i % 2 == 0) ItemRole.ASSISTANT else ItemRole.USER,
                        blocks = listOf(BlockInfo.Text("下方新增气泡 $i：脱离态无感知加堆验证。")),
                        intermediate = false,
                        origin = null,
                    )
                }
                main {
                    rev += 1uL
                    timeline.apply(ConversationDeltaInfo(convCtx, rev, false, listOf(ConversationEditInfo(40uL, 0uL, batch100))))
                }
                SystemClock.sleep(80)
                // Tool card completes & updates below viewport while detached.
                val updatedTool = ItemInfo(
                    id = "tool-1",
                    role = ItemRole.TOOL,
                    blocks = listOf(BlockInfo.Tool(ToolInfo("read", "已完成配置读取与校验", "read_file", "{}", "done", complete = true, failed = false, computer = false, argumentsFileId = null, outputFileId = null))),
                    intermediate = false,
                    origin = null,
                )
                main {
                    rev += 1uL
                    timeline.apply(ConversationDeltaInfo(convCtx, rev, false, listOf(ConversationEditInfo(40uL, 1uL, listOf(updatedTool)))))
                }
                SystemClock.sleep(50)
                // Mutate trailing streaming bubble repeatedly below viewport.
                var tailText = "下方新增气泡 140：脱离态无感知加堆验证。"
                repeat(5) { step ->
                    tailText += "\n流式追加第 $step 段内容，验证视口上方绝对静止。"
                    val updatedTail = ItemInfo("m-140", ItemRole.ASSISTANT, listOf(BlockInfo.Text(tailText)), false, null)
                    main {
                        rev += 1uL
                        timeline.apply(ConversationDeltaInfo(convCtx, rev, false, listOf(ConversationEditInfo(140uL, 1uL, listOf(updatedTail)))))
                    }
                    SystemClock.sleep(30)
                }
                // 10 consecutive head prepends above viewport (with anchor correction!).
                repeat(10) { p ->
                    val older = ItemInfo("older-$p", ItemRole.USER, listOf(BlockInfo.Text("历史头插第 $p 条消息，高度多行。\n第二行内容确保产生真实高度位移。")), false, null)
                    main {
                        rev += 1uL
                        timeline.apply(ConversationDeltaInfo(convCtx, rev, false, listOf(ConversationEditInfo(0uL, 0uL, listOf(older)))))
                    }
                    SystemClock.sleep(35)
                }
                // Grow off-screen predecessor row (same-key content reflow making its cached height stale!)
                // and THEN delete primary anchored row -> surviving neighbor (yPx > beforePaddingPx -> negative scrollOffset!)
                // must STILL remain pinned at its exact signed yPx on EVERY drawn frame (0 px drift!).
                main {
                    val primaryIdx = requireNotNull(timeline.rowIndexOf(expectedAnchors[0].key))
                    val predIdx = primaryIdx - 1
                    val predMsg = (timeline.rows[predIdx] as ChatEntry.Message).message
                    val grownPred = predMsg.copy(
                        blocks = listOf(
                            BlockInfo.Text(
                                "前置消息高度增长测试：第一行\n第二行内容拉高高度\n第三行继续拉高高度\n第四行确保缓存高度已过期\n第五行额外高度校验。",
                            ),
                        ),
                    )
                    rev += 1uL
                    timeline.apply(ConversationDeltaInfo(convCtx, rev, false, listOf(ConversationEditInfo(predIdx.toULong(), 1uL, listOf(grownPred)))))
                }
                SystemClock.sleep(40)
                main {
                    val primaryIdx = requireNotNull(timeline.rowIndexOf(expectedAnchors[0].key))
                    activeTrackedAnchor = expectedAnchors[1]
                    rev += 1uL
                    timeline.apply(ConversationDeltaInfo(convCtx, rev, false, listOf(ConversationEditInfo(primaryIdx.toULong(), 1uL, emptyList()))))
                }
                SystemClock.sleep(80)
                // Viewport height resize (keyboard open/close) while detached.
                main { viewportHeightDp = 320.dp }
                SystemClock.sleep(80)
                main { viewportHeightDp = 460.dp }
                SystemClock.sleep(80)
                // Toggle Reduced Motion ON while detached -> anchor stays untouched (F8).
                main { reduceMotion = true }
                SystemClock.sleep(60)
                main { reduceMotion = false }
                SystemClock.sleep(60)

                main {
                    assertTrue("Expected OnDrawListener to observe detached draws (detachedDraws=$detachedDraws)", detachedDraws >= 5)
                    assertTrue("F4 zero-drift violated during detached mutations/deletion: $driftViolations", driftViolations.isEmpty())
                }

                // 2b. Unmeasured-predecessor deletion (Items 1 & 8): keep OnDrawListener ATTACHED!
                //     Jump directly to row 65 (whose predecessor row 64 was never displayed/measured!),
                //     delete primary anchor row 65, and assert EVERY drawn frame (including frame 1!)
                //     renders surviving neighbor at EXACT expected yPx (0 px drift via synchronous OnPreDrawListener).
                main {
                    activeTrackedAnchor = null
                    detachedAnchors = emptyList()
                    listState.requestScrollToItem(65, 20)
                }
                waitFor("Detached scroll positioned at unmeasured region row 65") {
                    var ok = false
                    main { ok = listState.firstVisibleItemIndex == 65 && listState.firstVisibleItemScrollOffset == 20 }
                    ok
                }
                var drawsBeforeRow65Delete = 0
                lateinit var unmeasuredSurvivingNeighbor: ChatAnchor
                main {
                    val anchors65 = captureVisibleAnchors(listState.layoutInfo, timeline::rowIndexOf)
                    assertTrue("Need >= 2 visible anchors at row 65", anchors65.size >= 2)
                    unmeasuredSurvivingNeighbor = anchors65[1]
                    detachedAnchors = anchors65
                    drawsBeforeRow65Delete = detachedDraws
                    activeTrackedAnchor = unmeasuredSurvivingNeighbor
                    val primaryIdx = requireNotNull(timeline.rowIndexOf(anchors65[0].key))
                    rev += 1uL
                    timeline.apply(ConversationDeltaInfo(convCtx, rev, false, listOf(ConversationEditInfo(primaryIdx.toULong(), 1uL, emptyList()))))
                }
                waitFor("Unmeasured-predecessor surviving neighbor paints with exact 0 px drift on every frame (Items 1 & 8)") {
                    var settled = false
                    main {
                        val info = listState.layoutInfo
                        val item = info.visibleItemsInfo.firstOrNull { it.key == unmeasuredSurvivingNeighbor.key }
                        settled = detachedDraws > drawsBeforeRow65Delete &&
                            item != null &&
                            itemTopPx(item.offset, info.viewportStartOffset) == unmeasuredSurvivingNeighbor.yPx
                    }
                    settled
                }
                SystemClock.sleep(60)
                main {
                    assertTrue(
                        "F4 zero-drift violated during unmeasured-predecessor row-65 deletion (0-frame requirement): $driftViolations",
                        driftViolations.isEmpty(),
                    )
                }
            } finally {
                main {
                    observer?.let { requireNotNull(rootView).viewTreeObserver.removeOnDrawListener(it) }
                    observer = null
                }
            }

            // 3. Explicit return (`回到最新`) jumps cleanly to bottom and resumes smooth attached 64ms follow (F5/F7).
            main {
                detachedAnchors = emptyList()
                following = true
                explicitReturnToken += 1L
            }
            waitFor("Explicit return reaches bottom") {
                var ok = false
                main {
                    val last = listState.layoutInfo.visibleItemsInfo.lastOrNull()
                    ok = last?.key == "conversation-tail" && !listState.canScrollForward
                }
                ok
            }

            // Append 6 multi-line bubbles while Attached -> assert smooth 64 ms exponential recurrence
            // across multiple drawn frames (strictly non-increasing, decelerating steps, fitted tau ≈ 64 ms, zero overshoot).
            val smoothBatch = (141..146).map { i ->
                ItemInfo(
                    id = "m-$i",
                    role = ItemRole.ASSISTANT,
                    blocks = listOf(BlockInfo.Text("底部平滑跟随消息 $i：\n第一行内容\n第二行内容\n第三行内容。")),
                    intermediate = false,
                    origin = null,
                )
            }
            data class FollowSample(val timeNanos: Long, val overflowPx: Int)
            val followSamples = mutableListOf<FollowSample>()
            var followOvershoot = false
            var followObs: ViewTreeObserver.OnDrawListener? = null
            var expectedTotalAfterAppend = Int.MAX_VALUE
            main {
                rev += 1uL
                timeline.apply(ConversationDeltaInfo(convCtx, rev, false, listOf(ConversationEditInfo(timeline.messages.size.toULong(), 0uL, smoothBatch))))
                expectedTotalAfterAppend = timeline.rows.size + 1 // rows + conversation-tail
                followObs = ViewTreeObserver.OnDrawListener {
                    val layout = listState.layoutInfo
                    if (layout.totalItemsCount < expectedTotalAfterAppend) return@OnDrawListener
                    val last = layout.visibleItemsInfo.lastOrNull()
                    val overflow = last?.let { it.offset + it.size + layout.afterContentPadding - layout.viewportEndOffset }
                    if (last?.key == "conversation-tail" && overflow != null) {
                        followSamples.add(FollowSample(System.nanoTime(), overflow))
                        if (overflow < -2) followOvershoot = true
                    }
                }.also { requireNotNull(rootView).viewTreeObserver.addOnDrawListener(it) }
            }
            try {
                waitFor("Smooth 64ms attached follow settles at bottom", timeoutMs = 8_000L) {
                    var ok = false
                    main {
                        val last = listState.layoutInfo.visibleItemsInfo.lastOrNull()
                        val overflow = last?.let { it.offset + it.size + listState.layoutInfo.afterContentPadding - listState.layoutInfo.viewportEndOffset } ?: Int.MAX_VALUE
                        ok = last?.key == "conversation-tail" && overflow <= 1
                    }
                    ok
                }
                main {
                    val followOffsets = followSamples.map { it.overflowPx }
                    assertFalse("Smooth attached follow must never overshoot past tail (offsets=$followOffsets)", followOvershoot)
                    // Deduplicate consecutive equal offsets keeping first timestamp of each decay step.
                    val distinctSteps = mutableListOf<FollowSample>()
                    for (sample in followSamples) {
                        if (distinctSteps.isEmpty() || distinctSteps.last().overflowPx != sample.overflowPx) {
                            distinctSteps.add(sample)
                        }
                    }
                    val positiveSteps = distinctSteps.filter { it.overflowPx > 1 }
                    assertTrue("Smooth 64ms follow must advance progressively across multiple frames, not teleport (offsets=$followOffsets)", positiveSteps.size >= 3)
                    for (i in 1 until followOffsets.size) {
                        assertTrue("Smooth 64ms decay must be monotonically non-increasing (offsets=$followOffsets)", followOffsets[i] <= followOffsets[i - 1] + 1)
                    }
                    // §5.8 F5 exponential recurrence verification inside the pure exponential regime (e <= 96 dp):
                    // verify per-step exponential decay ratio, decelerating step size, and frame-rate-independent
                    // fitted time constant tau = totalDtMs / ln(eStart / eEnd) centered on 64 ms!
                    val maxExpPx = (CHAT_FOLLOW_MAX_ERROR_DP * density).toInt()
                    val expSteps = distinctSteps.filter { it.overflowPx in 8..maxExpPx }
                    assertTrue("Expected >= 4 samples in pure exponential decay regime (expSteps=$expSteps all=$followOffsets)", expSteps.size >= 4)
                    val firstStepPx = expSteps[0].overflowPx - expSteps[1].overflowPx
                    val lastStepPx = expSteps[expSteps.size - 2].overflowPx - expSteps[expSteps.size - 1].overflowPx
                    assertTrue(
                        "Exponential decay must decelerate (firstStepPx=$firstStepPx > lastStepPx=$lastStepPx, expSteps=$expSteps)",
                        firstStepPx > lastStepPx,
                    )
                    for (i in 1 until expSteps.size) {
                        val ratio = expSteps[i].overflowPx.toDouble() / expSteps[i - 1].overflowPx.toDouble()
                        assertTrue(
                            "Consecutive exponential decay ratio must stay in (0.25, 0.94) (ratio=$ratio step=$i expSteps=$expSteps)",
                            ratio in 0.25..0.94,
                        )
                    }
                    val totalDtMs = (expSteps.last().timeNanos - expSteps.first().timeNanos) / 1_000_000.0
                    val lnDecay = kotlin.math.ln(expSteps.first().overflowPx.toDouble() / expSteps.last().overflowPx.toDouble())
                    assertTrue("Expected positive elapsed time and decay (dt=$totalDtMs ln=$lnDecay)", totalDtMs > 0.0 && lnDecay > 0.0)
                    val estimatedTauMs = totalDtMs / lnDecay
                    assertTrue(
                        "Fitted exponential time constant tau must reflect §5.8 64 ms recurrence (estimatedTauMs=${"%.1f".format(estimatedTauMs)}, expSteps=$expSteps)",
                        estimatedTauMs in 25.0..130.0,
                    )
                }
            } finally {
                main {
                    followObs?.let { requireNotNull(rootView).viewTreeObserver.removeOnDrawListener(it) }
                    followObs = null
                }
            }
        }
    }
}
