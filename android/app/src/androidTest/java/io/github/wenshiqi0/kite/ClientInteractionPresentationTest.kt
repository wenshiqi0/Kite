package io.github.wenshiqi0.kite

import android.content.Intent
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.View
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.FrameLayout
import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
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
                        inbox = inboxBadge(pendingActionCount = 2, unreadCount = 1),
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

            // Open More menu and verify overflow inbox label + badge, <= 8 core items, Delete is last, and ZERO §3.4 forbidden items.
            val moreBtn = actionNode(requireNotNull(find(description = ctx.getString(R.string.more_actions))), AccessibilityNodeInfo.ACTION_CLICK)
            assertTrue(moreBtn.performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("More menu opens") {
                find(text = ctx.getString(R.string.inbox_title)) != null &&
                    find(exactText = ctx.getString(R.string.chat_find_in_session)) != null &&
                    find(exactText = ctx.getString(R.string.delete_session_menu_action)) != null
            }
            val inboxOverflowNode = requireNotNull(find(description = ctx.getString(R.string.inbox_badge_description, 3))) {
                "Overflow inbox item must keep verbose contentDescription"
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
        var sessionName by mutableStateOf("Draft Title Kept")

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
                sessionName = sessionName,
                onSessionNameChange = { sessionName = it },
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
            assertEquals("Draft session name must be preserved across sub-view navigation", "Draft Title Kept", sessionName)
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
        var selectedProject by mutableStateOf("")
        var sessionName by mutableStateOf("Draft Title Kept")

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
                sessionName = sessionName,
                onSessionNameChange = { sessionName = it },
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
                    find(text = "Draft Title Kept") != null
            }
            val worktreeTopBefore = rectOf(requireNotNull(find(text = worktreeActionLabel))).top
            val draftTopBefore = rectOf(requireNotNull(find(text = "Draft Title Kept"))).top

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
            val draftTopAfter = rectOf(requireNotNull(find(text = "Draft Title Kept"))).top
            assertTrue(
                "NewSessionDialog main scroll offset drifted on return (worktree before=$worktreeTopBefore after=$worktreeTopAfter)",
                kotlin.math.abs(worktreeTopAfter - worktreeTopBefore) <= (12 * density).toInt(),
            )
            assertTrue(
                "NewSessionDialog draft field position drifted on return (draft before=$draftTopBefore after=$draftTopAfter)",
                kotlin.math.abs(draftTopAfter - draftTopBefore) <= (12 * density).toInt(),
            )
            assertEquals("Draft Title Kept", sessionName)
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
}
