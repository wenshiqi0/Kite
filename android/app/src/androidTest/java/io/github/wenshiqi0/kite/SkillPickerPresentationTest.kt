package io.github.wenshiqi0.kite

import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.KeyEvent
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
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.platform.ComposeView
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.ui.text.TextRange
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
import io.github.wenshiqi0.kite.ui.ComposerSkillSlashState
import io.github.wenshiqi0.kite.ui.SkillSlashMenu
import io.github.wenshiqi0.kite.ui.SkillSlashMenuScrim
import io.github.wenshiqi0.kite.ui.filterSkills
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import io.github.wenshiqi0.kite.ui.theme.KiteTheme
import org.junit.Assert.*
import org.junit.Test
import java.io.File

/** Only synthetic skill metadata; never submits a provider turn. */
class SkillPickerPresentationTest {
    private val test get() = InstrumentationRegistry.getInstrumentation()
    private fun main(block: () -> Unit) { test.runOnMainSync(block) }
    private fun find(text: String? = null, description: String? = null, editable: Boolean = false): AccessibilityNodeInfo? {
        fun walk(node: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
            node ?: return null
            if (text != null && node.text?.toString()?.contains(text) == true || description != null && node.contentDescription?.toString() == description || editable && node.isEditable) return node
            for (i in 0 until node.childCount) walk(node.getChild(i))?.let { return it }
            return null
        }
        if (Build.VERSION.SDK_INT >= 33) test.uiAutomation.clearCache()
        return walk(test.uiAutomation.rootInActiveWindow)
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
    private fun setText(node: AccessibilityNodeInfo, value: String) {
        val args = Bundle().apply { putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, value) }
        assertTrue(node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args))
        SystemClock.sleep(100)
    }
    private fun overlay(content: @Composable () -> Unit, check: () -> Unit) {
        val activity = test.startActivitySync(Intent(test.targetContext, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        val root = activity.findViewById<FrameLayout>(android.R.id.content)
        val original = mutableListOf<View>()
        lateinit var panel: ComposeView
        try {
            main {
                for (i in 0 until root.childCount) root.getChildAt(i).let { original.add(it); it.visibility = View.INVISIBLE }
                panel = ComposeView(activity).apply { setContent { KiteTheme { content() } } }
                root.addView(panel, FrameLayout.LayoutParams(-1, -1))
            }
            // Continuously animated indicators and cursor blink keep the Compose frame clock busy;
            // each check awaits its rendered accessibility node directly.
            SystemClock.sleep(150)
            check()
        } finally {
            main { panel.disposeComposition(); root.removeView(panel); original.forEach { it.visibility = View.VISIBLE }; activity.finish() }
        }
    }

    @Composable
    private fun SlashComposerHarness(
        draft: SkillDraftInfo,
        fieldValue: TextFieldValue,
        menu: ComposerSkillSlashState,
        skillsEnabled: Boolean = true,
        onFieldChange: (TextFieldValue) -> Unit,
        onSelectSkill: (ChatSkillInfo, Boolean) -> Unit,
    ) {
        val focusRequester = remember { FocusRequester() }
        var focusToken by remember { mutableIntStateOf(0) }
        LaunchedEffect(focusToken) {
            if (focusToken > 0) {
                kotlinx.coroutines.yield()
                runCatching { focusRequester.requestFocus() }
            }
        }
        val trigger = menu.activeSlashTrigger(fieldValue, canUseSkills = true)
        val open = menu.isOpen(fieldValue, canUseSkills = true)
        val query = trigger?.query.orEmpty()
        val matches = remember(draft.available, query) { filterSkills(draft.available, query) }
        val selectedPaths = remember(draft.selected) { draft.selected.map { it.path }.toSet() }
        fun pick(skill: ChatSkillInfo) {
            if (!skillsEnabled) return
            val picked = menu.pick(
                skill = skill,
                fieldValue = fieldValue,
                canUseSkills = true,
                skillsEnabled = skillsEnabled,
                selectedPaths = selectedPaths,
                onDraftChange = onFieldChange,
                onSelectSkill = onSelectSkill,
            )
            if (picked) focusToken++
        }
        Column(Modifier.fillMaxSize().background(KiteColors.Background).statusBarsPadding().navigationBarsPadding().imePadding()) {
            TextButton(onClick = {
                menu.openManual(fieldValue)
                focusToken++
            }) {
                Text("打开 Skills")
            }
            Box(Modifier.weight(1f).fillMaxWidth()) {
                if (open) {
                    SkillSlashMenuScrim(onDismiss = { menu.dismiss(fieldValue) })
                    SkillSlashMenu(
                        draft = draft,
                        query = query,
                        highlightedIndex = menu.highlightedIndex(matches),
                        highlightScrollToken = menu.highlightScrollToken,
                        enabled = skillsEnabled,
                        onPick = ::pick,
                        onRefresh = {},
                        onDismiss = { menu.dismiss(fieldValue) },
                        modifier = Modifier.align(Alignment.BottomCenter),
                    )
                }
            }
            Box(Modifier.fillMaxWidth().background(KiteColors.Surface).padding(12.dp)) {
                ChatDraftField(
                    value = fieldValue,
                    onValueChange = { next ->
                        onFieldChange(next)
                        menu.syncDraft(next)
                    },
                    modifier = Modifier.fillMaxWidth(),
                    selectedSkills = draft.selected,
                    skillsEnabled = skillsEnabled,
                    onRemoveSkill = { skill -> onSelectSkill(skill, false) },
                    onPreviewKey = { event ->
                        menu.handlePreviewKey(
                            event = event,
                            fieldValue = fieldValue,
                            canUseSkills = true,
                            matches = matches,
                            selectedSkills = draft.selected,
                            skillsEnabled = skillsEnabled,
                            onPick = ::pick,
                            onRemoveSkill = { skill -> onSelectSkill(skill, false) },
                        )
                    },
                    focusRequester = focusRequester,
                )
            }
        }
    }

    @Test fun slashOpensInlineMenuFiltersAutoCollapsesAndShowsSkillInsideInputBox() {
        val report = ChatSkillInfo(
            "app-test:report", "Use this skill whenever a progress report is requested", "/owned/report/SKILL.md",
            "项目进展报告", "汇总本周进展",
        )
        val review = ChatSkillInfo("review", "检查代码中的问题", "/owned/review/SKILL.md", null, null)
        var draft by mutableStateOf(SkillDraftInfo(listOf(report, review), emptyList(), true, false, ""))
        var fieldValue by mutableStateOf(TextFieldValue(""))
        val menu = ComposerSkillSlashState()
        overlay({
            SlashComposerHarness(
                draft = draft,
                fieldValue = fieldValue,
                menu = menu,
                onFieldChange = { fieldValue = it },
                onSelectSkill = { skill, selected ->
                    draft = draft.copy(
                        selected = if (selected) {
                            if (draft.selected.any { it.path == skill.path }) draft.selected else draft.selected + skill
                        } else {
                            draft.selected.filterNot { it.path == skill.path }
                        },
                    )
                },
            )
        }) {
            waitFor("Editable input box") { find(editable = true) != null }
            val input = requireNotNull(find(editable = true))
            setText(input, "/")
            waitFor("Slash menu opens with friendly metadata") { find(text = "汇总本周进展") != null }
            assertNotNull(find(text = "项目进展报告"))
            assertNotNull(find(text = "检查代码中的问题"))
            assertNull(find(text = "app-test:report"))
            assertNull(find(text = "Use this skill whenever"))

            // Capture screenshot of the slash menu above the input box.
            val menuCapture = requireNotNull(test.uiAutomation.takeScreenshot())
            File(test.targetContext.getExternalFilesDir(null), "skills-slash-menu.png").outputStream().use {
                menuCapture.compress(Bitmap.CompressFormat.PNG, 100, it)
            }
            menuCapture.recycle()

            // Filter by typing after '/'
            setText(requireNotNull(find(editable = true)), "/报告")
            waitFor("Slash query filters out non-matching skills") { find(text = "检查代码中的问题") == null }
            assertNotNull(find(text = "汇总本周进展"))

            // Tapping the skill selects it, auto-collapses the menu, strips '/报告', and displays the chip inside the input box.
            click(requireNotNull(find(text = "项目进展报告")))
            waitFor("Menu auto-collapses after pick") { find(text = "汇总本周进展") == null }
            waitFor("Selected skill chip inside input box") { find(description = "取消选择 项目进展报告") != null }
            assertEquals("", fieldValue.text)

            // Verify keyboard arrow-down + Enter picks the second skill and preserves preceding draft text.
            val editor = requireNotNull(find(editable = true))
            click(editor)
            setText(requireNotNull(find(editable = true)), "请协助 /")
            waitFor("Slash menu opens after whitespace") { find(text = "检查代码中的问题") != null }
            test.sendKeyDownUpSync(KeyEvent.KEYCODE_DPAD_DOWN)
            SystemClock.sleep(100)
            test.sendKeyDownUpSync(KeyEvent.KEYCODE_ENTER)
            waitFor("Keyboard Enter selects second skill and collapses menu") {
                find(text = "检查代码中的问题") == null && find(description = "取消选择 review") != null
            }
            assertEquals("请协助 ", fieldValue.text)

            // Verify selected skill chip sits inside the input box container bounds (above the text line).
            val chipBounds = Rect().also { requireNotNull(find(description = "取消选择 项目进展报告")).getBoundsInScreen(it) }
            val chipTextBounds = Rect().also { requireNotNull(find(text = "项目进展报告")).getBoundsInScreen(it) }
            val inputBounds = Rect().also { requireNotNull(find(editable = true)).getBoundsInScreen(it) }
            assertTrue(
                "Skill chip sits above text line inside composer (chip=$chipBounds text=$chipTextBounds input=$inputBounds)",
                chipTextBounds.bottom <= inputBounds.top && chipBounds.centerY() < inputBounds.centerY(),
            )

            val selectedCapture = requireNotNull(test.uiAutomation.takeScreenshot())
            File(test.targetContext.getExternalFilesDir(null), "skills-in-input-box.png").outputStream().use {
                selectedCapture.compress(Bitmap.CompressFormat.PNG, 100, it)
            }
            selectedCapture.recycle()

            // Tapping the chip removes only that skill.
            click(requireNotNull(find(description = "取消选择 项目进展报告")))
            waitFor("Removed first chip") { find(description = "取消选择 项目进展报告") == null }
            assertNotNull(find(description = "取消选择 review"))

            // Escape closes menu without deleting the typed '/' text, and Left/Right cursor moves keep it closed (B-1).
            setText(requireNotNull(find(editable = true)), "/rep")
            waitFor("Menu re-opens on new slash") { find(text = "汇总本周进展") != null }
            test.sendKeyDownUpSync(KeyEvent.KEYCODE_ESCAPE)
            waitFor("Escape dismisses menu while keeping draft") { find(text = "汇总本周进展") == null }
            assertEquals("/rep", fieldValue.text)
            test.sendKeyDownUpSync(KeyEvent.KEYCODE_DPAD_LEFT)
            SystemClock.sleep(80)
            test.sendKeyDownUpSync(KeyEvent.KEYCODE_DPAD_RIGHT)
            SystemClock.sleep(120)
            assertNull("Cursor left/right must not reopen dismissed slash fragment", find(text = "汇总本周进展"))
        }
    }

    @Test fun auxiliaryOpenFocusesEditorSupportsArrowSelectionAndBusyGuardsDraft() {
        val report = ChatSkillInfo(
            "report", "Write weekly progress report", "/owned/report/SKILL.md",
            "项目进展报告", "汇总本周进展",
        )
        val review = ChatSkillInfo("review", "检查代码中的问题", "/owned/review/SKILL.md", null, null)
        var draft by mutableStateOf(SkillDraftInfo(listOf(report, review), emptyList(), true, false, ""))
        var fieldValue by mutableStateOf(TextFieldValue(""))
        var skillsEnabled by mutableStateOf(true)
        val menu = ComposerSkillSlashState()
        overlay({
            SlashComposerHarness(
                draft = draft,
                fieldValue = fieldValue,
                menu = menu,
                skillsEnabled = skillsEnabled,
                onFieldChange = { fieldValue = it },
                onSelectSkill = { skill, selected ->
                    draft = draft.copy(
                        selected = if (selected) {
                            if (draft.selected.any { it.path == skill.path }) draft.selected else draft.selected + skill
                        } else {
                            draft.selected.filterNot { it.path == skill.path }
                        },
                    )
                },
            )
        }) {
            // B-4: Open from unfocused state via auxiliary button -> editor gains focus so arrow+Enter works immediately.
            waitFor("Auxiliary open button") { find(text = "打开 Skills") != null }
            click(requireNotNull(find(text = "打开 Skills")))
            waitFor("Menu opens and editor is focused") {
                find(text = "检查代码中的问题") != null && find(editable = true)?.isFocused == true
            }
            test.sendKeyDownUpSync(KeyEvent.KEYCODE_DPAD_DOWN)
            SystemClock.sleep(100)
            test.sendKeyDownUpSync(KeyEvent.KEYCODE_ENTER)
            waitFor("Keyboard selection picks review and keeps focus") {
                find(text = "检查代码中的问题") == null &&
                    find(description = "取消选择 review") != null &&
                    find(editable = true)?.isFocused == true
            }

            // B-4 (click path): Open from auxiliary button, tap a skill row, verify menu collapses and editor stays focused for continued typing.
            click(requireNotNull(find(text = "打开 Skills")))
            waitFor("Menu opens for tap selection") { find(text = "汇总本周进展") != null }
            click(requireNotNull(find(text = "项目进展报告")))
            waitFor("Tap selection adds skill, collapses menu, and keeps editor focused") {
                find(text = "汇总本周进展") == null &&
                    find(description = "取消选择 项目进展报告") != null &&
                    find(editable = true)?.isFocused == true
            }

            // B-2: Auxiliary open -> '/rep' -> '/rep ' (space) closes menu cleanly.
            click(requireNotNull(find(text = "打开 Skills")))
            waitFor("Menu opens before slash transition") { find(text = "检查代码中的问题") != null }
            setText(requireNotNull(find(editable = true)), "/rep")
            waitFor("Slash query filters inside transitioned menu") { find(text = "检查代码中的问题") == null && find(text = "汇总本周进展") != null }
            setText(requireNotNull(find(editable = true)), "/rep ")
            waitFor("Invalidating slash trigger closes menu") { find(text = "汇总本周进展") == null }

            // B-3: While busy (skillsEnabled=false), Enter/Tab must not strip '/rep' or close menu.
            main { skillsEnabled = false }
            setText(requireNotNull(find(editable = true)), "/rep")
            waitFor("Slash menu opens while busy") { find(text = "汇总本周进展") != null }
            test.sendKeyDownUpSync(KeyEvent.KEYCODE_TAB)
            SystemClock.sleep(120)
            assertEquals("/rep", fieldValue.text)
            assertNotNull("Menu remains open when selection cannot proceed while busy", find(text = "汇总本周进展"))
            var disabledRow = find(text = "项目进展报告")
            while (disabledRow != null && !disabledRow.isClickable) disabledRow = disabledRow.parent
            val rowNode = requireNotNull(disabledRow) { "Expected disabled skill row node" }
            assertFalse("Skill row must be disabled while busy", rowNode.isEnabled)
            assertFalse(
                "Skill row must not expose click action while busy",
                rowNode.actionList.any { it.id == AccessibilityNodeInfo.ACTION_CLICK },
            )
            rowNode.performAction(AccessibilityNodeInfo.ACTION_CLICK)
            SystemClock.sleep(100)
            assertEquals("/rep", fieldValue.text)
            assertNotNull("Menu stays intact while busy", find(text = "汇总本周进展"))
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
            Box(Modifier.fillMaxSize().background(KiteColors.Background).statusBarsPadding().navigationBarsPadding(), contentAlignment = Alignment.BottomCenter) {
                SkillSlashMenu(
                    draft = SkillDraftInfo(skills, emptyList(), true, false, ""),
                    query = "",
                    highlightedIndex = 0,
                    highlightScrollToken = 0,
                    enabled = true,
                    onPick = {},
                    onRefresh = {},
                    onDismiss = {},
                )
            }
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
            SkillDraftInfo(emptyList(), emptyList(), true, false, "") to "当前会话没有可用的 Skill",
            SkillDraftInfo(emptyList(), emptyList(), false, true, "") to "正在加载 Skills",
            SkillDraftInfo(emptyList(), emptyList(), false, false, "owned failure") to "Skills 加载失败",
        )
        cases.forEach { (draft, label) ->
            overlay({
                Box(Modifier.fillMaxSize().background(KiteColors.Background).statusBarsPadding().navigationBarsPadding(), contentAlignment = Alignment.BottomCenter) {
                    SkillSlashMenu(
                        draft = draft,
                        query = "",
                        highlightedIndex = -1,
                        highlightScrollToken = 0,
                        enabled = true,
                        onPick = {},
                        onRefresh = {},
                        onDismiss = {},
                    )
                }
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
