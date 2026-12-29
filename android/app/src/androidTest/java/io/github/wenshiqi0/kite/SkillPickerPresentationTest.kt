package io.github.wenshiqi0.kite

import android.accessibilityservice.AccessibilityServiceInfo
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.InputDevice
import android.view.MotionEvent
import android.view.View
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.FrameLayout
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.dp
import androidx.test.platform.app.InstrumentationRegistry
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ChatSkillInfo
import io.github.wenshiqi0.kite.core.ConversationDeltaInfo
import io.github.wenshiqi0.kite.core.ConversationEditInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.SkillDraftInfo
import io.github.wenshiqi0.kite.ui.ChatDraftField
import io.github.wenshiqi0.kite.ui.ChatEntry
import io.github.wenshiqi0.kite.ui.ChatEntryContent
import io.github.wenshiqi0.kite.ui.ChatTimelineState
import io.github.wenshiqi0.kite.ui.SkillPickerAction
import io.github.wenshiqi0.kite.ui.SkillPickerSheet
import io.github.wenshiqi0.kite.ui.SkillPickerSheetUiState
import io.github.wenshiqi0.kite.ui.reduceSkillPickerSheet
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import io.github.wenshiqi0.kite.ui.theme.KiteTheme
import org.junit.Assert.*
import org.junit.Test
import java.io.File

/** Only synthetic skill metadata; verifies §5.6 mobile Search + List sheet and plain-text '/'. */
class SkillPickerPresentationTest {
    private val test get() = InstrumentationRegistry.getInstrumentation()
    private fun main(block: () -> Unit) { test.runOnMainSync(block) }
    private fun find(text: String? = null, description: String? = null, editable: Boolean = false): AccessibilityNodeInfo? {
        fun walk(node: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
            node ?: return null
            val textMatch = text == null || node.text?.toString()?.contains(text) == true
            val descMatch = description == null || node.contentDescription?.toString() == description
            val editMatch = !editable || node.isEditable
            val hasFilter = text != null || description != null || editable
            if (hasFilter && textMatch && descMatch && editMatch) return node
            for (i in 0 until node.childCount) walk(node.getChild(i))?.let { return it }
            return null
        }
        if (Build.VERSION.SDK_INT >= 33) test.uiAutomation.clearCache()
        return test.uiAutomation.windows.asReversed().firstNotNullOfOrNull { walk(it.root) }
            ?: walk(test.uiAutomation.rootInActiveWindow)
    }
    private fun waitFor(label: String, condition: () -> Boolean) {
        val end = SystemClock.uptimeMillis() + 5000
        while (!condition() && SystemClock.uptimeMillis() < end) SystemClock.sleep(50)
        assertTrue(label, condition())
    }
    private fun click(node: AccessibilityNodeInfo) {
        var target: AccessibilityNodeInfo? = node
        while (target != null && !target.isClickable) target = target.parent
        assertTrue(requireNotNull(target).performAction(AccessibilityNodeInfo.ACTION_CLICK))
        SystemClock.sleep(100)
    }
    private fun isTextEditable(node: AccessibilityNodeInfo): Boolean =
        node.isEditable || node.actionList.any { it.id == AccessibilityNodeInfo.ACTION_SET_TEXT }
    private fun findEditable(node: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
        node ?: return null
        if (isTextEditable(node)) return node
        for (i in 0 until node.childCount) findEditable(node.getChild(i))?.let { return it }
        return null
    }
    private fun findEditableInWindow(windowId: Int): AccessibilityNodeInfo? {
        if (Build.VERSION.SDK_INT >= 33) test.uiAutomation.clearCache()
        val window = test.uiAutomation.windows.firstOrNull { it.id == windowId } ?: return null
        return findEditable(window.root)
    }
    private fun tapBoundsCenter(node: AccessibilityNodeInfo) {
        val rect = Rect().also { node.getBoundsInScreen(it) }
        val x = rect.exactCenterX()
        val y = rect.exactCenterY()
        val downTime = SystemClock.uptimeMillis()
        val down = MotionEvent.obtain(downTime, downTime, MotionEvent.ACTION_DOWN, x, y, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        val up = MotionEvent.obtain(downTime, downTime + 40, MotionEvent.ACTION_UP, x, y, 0).apply {
            source = InputDevice.SOURCE_TOUCHSCREEN
        }
        try {
            assertTrue("Touch DOWN failed at ($x,$y)", test.uiAutomation.injectInputEvent(down, true))
            assertTrue("Touch UP failed at ($x,$y)", test.uiAutomation.injectInputEvent(up, true))
        } finally {
            down.recycle()
            up.recycle()
        }
        SystemClock.sleep(150)
    }
    private fun setText(node: AccessibilityNodeInfo, value: String) {
        val editable = findEditable(node) ?: run {
            var target: AccessibilityNodeInfo? = node
            while (target != null && !isTextEditable(target)) target = target.parent
            target ?: node
        }
        editable.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
        val args = Bundle().apply { putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, value) }
        assertTrue("ACTION_SET_TEXT failed on ${editable.className} desc=${editable.contentDescription}", editable.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args))
        SystemClock.sleep(100)
    }
    private fun overlay(content: @Composable () -> Unit, check: () -> Unit) {
        val service = test.uiAutomation.serviceInfo
        val originalFlags = service.flags
        service.flags = service.flags or AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS
        test.uiAutomation.serviceInfo = service
        val activity = test.startActivitySync(Intent(test.targetContext, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        val root = activity.findViewById<FrameLayout>(android.R.id.content)
        val hidden = mutableListOf<View>()
        lateinit var panel: ComposeView
        try {
            main {
                for (i in 0 until root.childCount) root.getChildAt(i).let { hidden.add(it); it.visibility = View.INVISIBLE }
                panel = ComposeView(activity).apply { setContent { KiteTheme { content() } } }
                root.addView(panel, FrameLayout.LayoutParams(-1, -1))
            }
            SystemClock.sleep(150)
            check()
        } finally {
            main { panel.disposeComposition(); root.removeView(panel); hidden.forEach { it.visibility = View.VISIBLE }; activity.finish() }
            service.flags = originalFlags
            test.uiAutomation.serviceInfo = service
        }
    }

    @Test fun typingSlashNeverOpensSheetAndExplicitButtonOpensSearchListSheet() {
        val report = ChatSkillInfo(
            "app-test:report", "Use this skill whenever a progress report is requested", "/owned/report/SKILL.md",
            "项目进展报告", "汇总本周进展",
        )
        val review = ChatSkillInfo("review", "检查代码中的问题", "/owned/review/SKILL.md", null, null)
        var draft by mutableStateOf(SkillDraftInfo(listOf(report, review), emptyList(), true, false, ""))
        var fieldValue by mutableStateOf(TextFieldValue(""))
        var sheetState by mutableStateOf(SkillPickerSheetUiState())

        overlay({
            Column(
                Modifier.fillMaxSize().background(KiteColors.Background)
                    .statusBarsPadding().navigationBarsPadding().imePadding(),
            ) {
                TextButton(onClick = {
                    sheetState = reduceSkillPickerSheet(sheetState, SkillPickerAction.Open(imeWasVisible = false))
                }) {
                    Text("Skill…")
                }
                Box(Modifier.weight(1f).fillMaxWidth())
                Box(Modifier.fillMaxWidth().background(KiteColors.Surface).padding(12.dp)) {
                    ChatDraftField(
                        value = fieldValue,
                        onValueChange = { fieldValue = it },
                        modifier = Modifier.fillMaxWidth(),
                        selectedSkills = draft.selected,
                        skillsEnabled = true,
                        onRemoveSkill = { skill ->
                            draft = draft.copy(selected = draft.selected.filterNot { it.path == skill.path })
                        },
                    )
                }
            }
            SkillPickerSheet(
                draft = draft,
                state = sheetState,
                enabled = true,
                onQueryChange = { q -> sheetState = reduceSkillPickerSheet(sheetState, SkillPickerAction.QueryChanged(q)) },
                onClearQuery = { sheetState = reduceSkillPickerSheet(sheetState, SkillPickerAction.ClearQuery) },
                onSearchFocusChange = { f -> sheetState = reduceSkillPickerSheet(sheetState, SkillPickerAction.SearchFocusChanged(f)) },
                onToggleSkill = { skill, selected ->
                    draft = draft.copy(
                        selected = if (selected) {
                            if (draft.selected.any { it.path == skill.path }) draft.selected else draft.selected + skill
                        } else {
                            draft.selected.filterNot { it.path == skill.path }
                        },
                    )
                    sheetState = reduceSkillPickerSheet(sheetState, SkillPickerAction.Selected(skill))
                },
                onRefresh = {},
                onDismiss = { sheetState = reduceSkillPickerSheet(sheetState, SkillPickerAction.Dismiss) },
            )
        }) {
            // §5.6: Typing "/", "/abc", and "a/b" stays plain text and never opens UI.
            waitFor("Composer input ready") { find(editable = true) != null }
            for (plain in listOf("/", "/abc", "a/b")) {
                setText(requireNotNull(find(editable = true)), plain)
                SystemClock.sleep(150)
                assertEquals(plain, fieldValue.text)
                assertNull("Slash input '$plain' must never open Skill UI", find(text = "汇总本周进展"))
            }

            // Explicit button opens native Search + List sheet with unfocused search field.
            click(requireNotNull(find(text = "Skill…")))
            waitFor("Skill sheet opens with friendly metadata") {
                find(text = "汇总本周进展") != null && find(text = "检查代码中的问题") != null
            }
            assertNull(find(text = "app-test:report"))
            assertNull(find(text = "Use this skill whenever"))
            val searchDesc = test.targetContext.getString(R.string.skills_search)
            val searchNode = requireNotNull(find(description = searchDesc))
            val sheetWindowId = searchNode.windowId
            assertFalse("Search field must NOT be autofocused on sheet open", searchNode.isFocused)

            // Focusing search expands sheet and filters cleanly (with list visible above IME).
            val titleTopBeforeFocus = Rect().also {
                requireNotNull(find(text = test.targetContext.getString(R.string.skills_sheet_title))).getBoundsInScreen(it)
            }.top
            tapBoundsCenter(searchNode)
            waitFor("Search field editable in sheet window") {
                (find(description = searchDesc)?.let(::findEditable) ?: findEditableInWindow(sheetWindowId)) != null
            }
            SystemClock.sleep(200)
            val editableSearch = requireNotNull(
                find(description = searchDesc)?.let(::findEditable) ?: findEditableInWindow(sheetWindowId),
            )
            setText(editableSearch, "报告")
            waitFor("Search filters skill list and expands sheet") {
                find(text = "汇总本周进展") != null && find(text = "检查代码中的问题") == null
            }
            val titleTopAfterFocus = Rect().also {
                requireNotNull(find(text = test.targetContext.getString(R.string.skills_sheet_title))).getBoundsInScreen(it)
            }.top
            val filteredItemBounds = Rect().also { requireNotNull(find(text = "汇总本周进展")).getBoundsInScreen(it) }
            assertTrue(
                "Focusing search should expand or keep sheet expanded (before=$titleTopBeforeFocus after=$titleTopAfterFocus)",
                titleTopAfterFocus <= titleTopBeforeFocus,
            )
            assertTrue("Filtered list row must stay visible in upper viewport above IME", filteredItemBounds.top > titleTopAfterFocus)

            // Tapping skill toggles selection, closes sheet, preserves draft verbatim, and renders chip inside composer.
            click(requireNotNull(find(text = "项目进展报告")))
            waitFor("Sheet closes and chip appears in composer") {
                find(text = "汇总本周进展") == null && find(description = "取消选择 项目进展报告") != null
            }
            assertEquals("Draft text must never be mutated by sheet pick", "a/b", fieldValue.text)

            // Reopening sheet pins selected skill in the top "已选" section.
            click(requireNotNull(find(text = "Skill…")))
            waitFor("Selected section pinned at top") {
                find(text = test.targetContext.getString(R.string.skills_selected_section)) != null
            }
            val selectedHeaderBounds = Rect().also {
                requireNotNull(find(text = test.targetContext.getString(R.string.skills_selected_section))).getBoundsInScreen(it)
            }
            val reportBounds = Rect().also { requireNotNull(find(text = "项目进展报告")).getBoundsInScreen(it) }
            val reviewBounds = Rect().also { requireNotNull(find(text = "review")).getBoundsInScreen(it) }
            assertTrue("Selected skill appears under '已选' above remaining skills",
                selectedHeaderBounds.bottom <= reportBounds.top && reportBounds.bottom <= reviewBounds.top)

            // Tapping selected skill removes it and closes sheet.
            click(requireNotNull(find(text = "项目进展报告")))
            waitFor("Skill unselected and chip removed") {
                find(text = "汇总本周进展") == null && find(description = "取消选择 项目进展报告") == null
            }
        }
    }

    @Test fun pluginSkillsUseFriendlyNamesAndShortSummaries() {
        val skills = listOf(
            Triple("adobe-batch-edit-photos", "Batch edit photos", "Apply a consistent look across a set of photos."),
            Triple("adobe-create-mockups", "Create mockups", "Takes a logo or a design asset and produces a suite of mockups."),
            Triple("adobe-create-social-variations", "Create social variations", "Resize and export images into platform-ready social media sets."),
        ).map { (name, title, summary) ->
            ChatSkillInfo(
                "app-69312da8e4dc81919370cb86fd172b6c:$name",
                "Use this skill whenever the user asks for $name", "/owned/$name/SKILL.md", title, summary,
            )
        }
        overlay({
            SkillPickerSheet(
                draft = SkillDraftInfo(skills, emptyList(), true, false, ""),
                state = SkillPickerSheetUiState(open = true),
                enabled = true,
                onQueryChange = {},
                onClearQuery = {},
                onSearchFocusChange = {},
                onToggleSkill = { _, _ -> },
                onRefresh = {},
                onDismiss = {},
            )
        }) {
            waitFor("All plugin skills are visible") { find(text = "Create social variations") != null }
            skills.forEach { skill ->
                assertNotNull(find(text = skill.displayName))
                assertNotNull(find(text = skill.shortDescription))
            }
            assertNull(find(text = "app-69312"))
            assertNull(find(text = "Use this skill whenever"))
            val image = requireNotNull(test.uiAutomation.takeScreenshot())
            File(test.targetContext.getExternalFilesDir(null), "skills-friendly-names.png").outputStream().use {
                image.compress(Bitmap.CompressFormat.PNG, 100, it)
            }
            image.recycle()
        }
    }

    @Test fun emptyLoadingAndFailureAreDistinct() {
        val cases = listOf(
            SkillDraftInfo(emptyList(), emptyList(), true, false, "") to test.targetContext.getString(R.string.skills_empty_short),
            SkillDraftInfo(emptyList(), emptyList(), false, true, "") to test.targetContext.getString(R.string.skills_loading),
            SkillDraftInfo(emptyList(), emptyList(), false, false, "owned failure") to test.targetContext.getString(R.string.skills_load_error),
        )
        cases.forEach { (draft, label) ->
            overlay({
                SkillPickerSheet(
                    draft = draft,
                    state = SkillPickerSheetUiState(open = true),
                    enabled = true,
                    onQueryChange = {},
                    onClearQuery = {},
                    onSearchFocusChange = {},
                    onToggleSkill = { _, _ -> },
                    onRefresh = {},
                    onDismiss = {},
                )
            }) {
                waitFor(label) { find(text = label) != null }
            }
        }
    }

    @Test fun sentSkillSelectionsAreVisibleAsTagsAboveTheMessage() {
        val names = listOf("mcap-add-endpoint", "mcap-lark-ssot")
        val body = "同步文档后跑一遍回归。预算 \$100。"
        val message = ItemInfo(
            "selected-skills", ItemRole.USER,
            listOf(BlockInfo.SkillSelection(names), BlockInfo.Text(body)), false, null,
        )
        var narrow by mutableStateOf(false)
        overlay({
            Column(
                Modifier.fillMaxSize().background(KiteColors.Surface).statusBarsPadding(),
            ) {
                Column(
                    (if (narrow) Modifier.width(240.dp) else Modifier.fillMaxSize()).padding(12.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    ChatEntryContent(ChatEntry.Message(message)) { _, _ -> }
                    names.forEach { name ->
                        val context = ItemInfo(
                            name, ItemRole.USER,
                            listOf(BlockInfo.SkillContext(name, "/skills/$name/SKILL.md", "检查回归。")), false, null,
                        )
                        ChatEntryContent(ChatEntry.Message(context)) { _, _ -> }
                    }
                }
            }
        }) {
            waitFor("User's text") { find(text = body) != null }
            fun bounds(text: String) = find(text = text)?.let { node -> Rect().also(node::getBoundsInScreen) }
            val bodyBounds = requireNotNull(bounds(body))
            names.forEach { name ->
                assertTrue("Skill tag is above the message", requireNotNull(bounds(name)).bottom <= bodyBounds.top)
                assertNull(find(text = "\$$name"))
            }
            val screenshot = requireNotNull(test.uiAutomation.takeScreenshot())
            File(test.targetContext.getExternalFilesDir(null), "sent-skill-tags.png").outputStream().use {
                screenshot.compress(Bitmap.CompressFormat.PNG, 100, it)
            }
            screenshot.recycle()
            main { narrow = true }
            waitFor("Skill tags wrap on a narrow screen") {
                val first = bounds(names[0]) ?: return@waitFor false
                val second = bounds(names[1]) ?: return@waitFor false
                val text = bounds(body) ?: return@waitFor false
                first.bottom <= second.top && second.bottom <= text.top
            }
        }
    }

    @Test fun historyUpdateReplacesTheRawSwarmHeaderWithATagOnTheSameRow() {
        val timeline = ChatTimelineState()
        val body = "看看 Codex 会话初始化为什么变慢了，检查一下有没有优化的可能。"
        val cached = ItemInfo("turn:user", ItemRole.USER, listOf(BlockInfo.Text("\$swarm\n\n$body")), false, null)
        val restored = cached.copy(blocks = listOf(BlockInfo.SkillSelection(listOf("swarm")), BlockInfo.Text(body)))
        timeline.prepareContext("host/thread")
        timeline.apply(ConversationDeltaInfo(timeline.context, 1uL, true, listOf(ConversationEditInfo(0uL, 0uL, listOf(cached)))))
        overlay({
            Column(Modifier.fillMaxSize().background(KiteColors.Background).statusBarsPadding().padding(12.dp)) {
                ChatEntryContent(timeline.rows.single()) { _, _ -> }
            }
        }) {
            waitFor("Cached header") { find(text = "\$swarm") != null }
            main {
                timeline.apply(ConversationDeltaInfo(timeline.context, 2uL, false, listOf(ConversationEditInfo(0uL, 1uL, listOf(restored)))))
            }
            waitFor("Restored tag and body") {
                find(text = "\$swarm") == null && find(text = "swarm") != null && find(text = body) != null
            }
            fun bounds(text: String) = Rect().also { requireNotNull(find(text = text)).getBoundsInScreen(it) }
            assertTrue(bounds("swarm").bottom <= bounds(body).top)
            val capture = requireNotNull(test.uiAutomation.takeScreenshot())
            File(test.targetContext.getExternalFilesDir(null), "restored-swarm-tag.png").outputStream().use {
                capture.compress(Bitmap.CompressFormat.PNG, 100, it)
            }
            capture.recycle()
        }
    }

    @Test fun transcriptSkillCardsFoldIndependentlyAndKeepTheUsersOwnTextVisible() {
        val message = ItemInfo("mixed-skills", ItemRole.USER, listOf(
            BlockInfo.Text("\$report：请检查测试。"),
            BlockInfo.SkillContext("report", "/owned/report/SKILL.md", "# 项目报告\n\n只处理当前项目的报告。"),
            BlockInfo.SkillContext("review", "/owned/review/SKILL.md", "# 代码检查\n\n检查回归风险。"),
            BlockInfo.Text("保留这条补充要求。"),
        ), false, null)
        overlay({ ChatEntryContent(ChatEntry.Message(message)) { _, _ -> } }) {
            waitFor("Skill context label") { find(text = "Skill 指令") != null }
            assertNotNull(find(text = "\$report：请检查测试。"))
            assertNotNull(find(text = "保留这条补充要求。"))
            assertNull(find(text = "只处理当前项目的报告。"))
            assertNull(find(text = "/owned/report/SKILL.md"))
            assertNull(find(text = "检查回归风险。"))
            click(requireNotNull(find(description = "展开 report 的 Skill 指令")))
            waitFor("Expanded Markdown body") { find(text = "只处理当前项目的报告。") != null }
            assertNotNull(find(text = "来源：/owned/report/SKILL.md"))
            assertNull(find(text = "检查回归风险。"))
            val screenshot = requireNotNull(test.uiAutomation.takeScreenshot())
            File(test.targetContext.getExternalFilesDir(null), "skill-context-expanded.png").outputStream().use {
                screenshot.compress(Bitmap.CompressFormat.PNG, 100, it)
            }
            screenshot.recycle()
            click(requireNotNull(find(description = "收起 report 的 Skill 指令")))
            waitFor("Collapsed body") { find(text = "只处理当前项目的报告。") == null }
            click(requireNotNull(find(description = "展开 review 的 Skill 指令")))
            waitFor("Second independent body") { find(text = "检查回归风险。") != null }
            assertNull(find(text = "只处理当前项目的报告。"))
            assertNotNull(find(text = "\$report：请检查测试。"))
            assertNotNull(find(text = "保留这条补充要求。"))
        }
    }
}
