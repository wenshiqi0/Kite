package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.ActivityKind
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.ToolActivityInfo
import io.github.wenshiqi0.kite.core.ToolInfo
import io.github.wenshiqi0.kite.core.ToolPhase
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.util.Locale
import javax.xml.parsers.DocumentBuilderFactory

/**
 * Unit tests for semantic tool activity presentation (docs/spec/client-interaction.md §5.2,
 * board #32 canonical zh-Hans copy, and banned-string grep gate).
 */
class ToolActivityPresentationTest {
    private fun locateAppResFile(relativePath: String): File =
        listOf(
            File(relativePath),
            File("app", relativePath),
            File("android/app", relativePath),
        ).firstOrNull { it.isFile }
            ?: error("Cannot locate $relativePath from cwd=${File(".").absolutePath}")

    /** Loads the real `res/values/strings.xml` and resolves Android `R.string.*` IDs by reflection. */
    private val strings: ToolStringResolver by lazy {
        val xmlFile = locateAppResFile("src/main/res/values/strings.xml")
        val doc = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(xmlFile)
        val nodes = doc.getElementsByTagName("string")
        val byName = HashMap<String, String>(nodes.length * 2)
        for (i in 0 until nodes.length) {
            val node = nodes.item(i)
            val name = node.attributes?.getNamedItem("name")?.nodeValue ?: continue
            byName[name] = node.textContent
        }
        val byId = HashMap<Int, String>(byName.size * 2)
        for (field in R.string::class.java.fields) {
            if (field.type != Int::class.javaPrimitiveType) continue
            val value = byName[field.name] ?: continue
            byId[field.getInt(null)] = value
        }
        ToolStringResolver { resId, args ->
            val template = byId[resId] ?: error("Missing string resource for id=$resId")
            if (args.isEmpty()) template else String.format(Locale.ROOT, template, *args)
        }
    }

    private fun toolItem(
        id: String,
        kind: ActivityKind,
        intent: String? = null,
        target: String? = null,
        detail: String? = null,
        phase: ToolPhase = ToolPhase.COMPLETED,
        waitsFor: String? = null,
        hidden: Boolean = false,
        name: String = "exec_command",
        complete: Boolean = phase != ToolPhase.RUNNING,
        failed: Boolean = phase == ToolPhase.FAILED,
        computer: Boolean = false,
    ): ItemInfo = ItemInfo(
        id = id,
        role = ItemRole.TOOL,
        blocks = listOf(
            BlockInfo.Tool(
                ToolInfo(
                    kind = kind,
                    intent = intent,
                    target = target,
                    detail = detail,
                    phase = phase,
                    waitsFor = waitsFor,
                    hidden = hidden,
                    name = name,
                    arguments = "{}",
                    output = "",
                    complete = complete,
                    failed = failed,
                    computer = computer,
                ),
            ),
        ),
        intermediate = false,
        origin = null,
    )

    @Test
    fun all28ActivityKindsMatchCanonicalZhHansTemplatesVerbatim() {
        assertEquals("Significance order must cover all 28 ActivityKinds", ActivityKind.entries.size, TOOL_KIND_SIGNIFICANCE.size)
        assertEquals(ActivityKind.entries.toSet(), TOOL_KIND_SIGNIFICANCE.toSet())

        data class ExpectedKindCopy(
            val kind: ActivityKind,
            val target: String,
            val withTarget: String,
            val noTarget: String,
            val counted3: String,
        )

        val cases = listOf(
            ExpectedKindCopy(ActivityKind.READ, "foo.rs", "读取 foo.rs", "读取文件", "读取 3 个文件"),
            ExpectedKindCopy(ActivityKind.EDIT, "bar.kt", "修改 bar.kt", "修改文件", "修改 3 个文件"),
            ExpectedKindCopy(ActivityKind.CREATE, "new.kt", "创建 new.kt", "创建文件", "创建 3 个文件"),
            ExpectedKindCopy(ActivityKind.DELETE_CLEAN, "build .cache", "清理 build .cache", "清理文件", "清理 3 项"),
            ExpectedKindCopy(ActivityKind.SEARCH, "unread", "搜索 “unread”", "搜索代码", "搜索 3 次"),
            ExpectedKindCopy(ActivityKind.LIST, "android/", "查看 android/ 目录", "查看目录", "查看 3 个目录"),
            ExpectedKindCopy(ActivityKind.TEST, "kite-app", "运行测试 kite-app", "运行测试", "运行测试 3 次"),
            ExpectedKindCopy(ActivityKind.BUILD, "kite-ffi", "构建 kite-ffi", "构建项目", "构建 3 次"),
            ExpectedKindCopy(ActivityKind.RUN, "cargo fmt", "运行 cargo fmt", "运行命令", "运行 3 个命令"),
            ExpectedKindCopy(ActivityKind.LOGS, "kite-node.log", "查看 kite-node.log 日志", "查看日志", "查看 3 份日志"),
            ExpectedKindCopy(ActivityKind.GIT_INSPECT, "status", "查看 Git status", "查看改动", "查看 Git 3 次"),
            ExpectedKindCopy(ActivityKind.GIT_WRITE, "commit", "执行 Git commit", "更新仓库", "执行 Git 操作 3 次"),
            ExpectedKindCopy(ActivityKind.INSTALL, "ripgrep", "安装 ripgrep", "安装依赖", "安装 3 次"),
            ExpectedKindCopy(ActivityKind.PROCESS, "kite-node", "检查进程 kite-node", "检查进程", "检查进程 3 次"),
            ExpectedKindCopy(ActivityKind.REQUEST, "api.example.com", "请求 api.example.com", "发起网络请求", "发起 3 个请求"),
            ExpectedKindCopy(ActivityKind.WEB_SEARCH, "uniffi kotlin", "搜索网页 “uniffi kotlin”", "搜索网页", "搜索网页 3 次"),
            ExpectedKindCopy(ActivityKind.WEB_READ, "docs.rs", "读取网页 docs.rs", "读取网页", "读取 3 个网页"),
            ExpectedKindCopy(ActivityKind.BROWSER, "localhost:3000", "浏览 localhost:3000", "操作浏览器", "浏览 3 次"),
            ExpectedKindCopy(ActivityKind.DESKTOP, "点击保存", "操作桌面 点击保存", "操作桌面", "操作桌面 3 次"),
            ExpectedKindCopy(ActivityKind.SCREENSHOT, "ignored", "截取屏幕", "截取屏幕", "截取屏幕 3 次"),
            ExpectedKindCopy(ActivityKind.IMAGE, "shot.png", "查看图片 shot.png", "查看图片", "查看 3 张图片"),
            ExpectedKindCopy(ActivityKind.PLAN, "实现 Android 端修改", "更新计划：实现 Android 端修改", "更新计划", "更新计划 3 次"),
            ExpectedKindCopy(ActivityKind.SUBAGENT_SPAWN, "verifier", "委派子任务「verifier」", "委派子任务", "委派 3 个子任务"),
            ExpectedKindCopy(ActivityKind.SUBAGENT_WAIT, "verifier", "等待子任务「verifier」", "等待子任务", "等待子任务 3 次"),
            ExpectedKindCopy(ActivityKind.WAIT_COMMAND, "cargo test", "等待「cargo test」完成", "等待命令输出", "等待命令输出 3 次"),
            ExpectedKindCopy(ActivityKind.MCP, "github · create_issue", "github · create_issue", "调用扩展工具", "调用扩展工具 3 次"),
            ExpectedKindCopy(ActivityKind.SCRIPT, "ignored", "运行代码片段", "运行代码片段", "运行 3 段代码"),
            ExpectedKindCopy(ActivityKind.OTHER, "deploy.sh", "deploy.sh", "执行操作", "执行 3 项操作"),
        )
        assertEquals(ActivityKind.entries.size, cases.size)

        for (c in cases) {
            val withTarget = SemanticToolActivity(c.kind, null, c.target, null, ToolPhase.COMPLETED, null, false)
            val noTarget = SemanticToolActivity(c.kind, null, null, null, ToolPhase.COMPLETED, null, false)
            assertEquals("With-target template mismatch for ${c.kind}", c.withTarget, formatToolTemplate(withTarget, strings))
            assertEquals("No-target template mismatch for ${c.kind}", c.noTarget, formatToolTemplate(noTarget, strings))
            assertEquals("Counted template mismatch for ${c.kind}", c.counted3, strings.get(toolKindCountedRes(c.kind), 3))
        }
    }

    @Test
    fun specFixturesCoverCodexClaudeAgyAcpMcpWaitFoldingHiddenAndLiveTitles() {
        // Codex exec: rg unread macos
        val rgCall = SemanticToolActivity(ActivityKind.SEARCH, null, "unread", "macos", ToolPhase.COMPLETED, null, false)
        assertEquals("搜索 “unread”", formatToolCallTitle(rgCall, strings))
        assertEquals("macos", formatToolSecondaryLine(rgCall, strings))
        assertEquals("搜索 “unread” · macos", formatToolSingleLine(rgCall, strings))

        // Codex exec: rm -rf build .cache & tail ... kite-node.log | grep ERR
        val rmCall = SemanticToolActivity(ActivityKind.DELETE_CLEAN, null, "build .cache", null, ToolPhase.COMPLETED, null, false)
        assertEquals("清理 build .cache", formatToolCallTitle(rmCall, strings))
        assertNull(formatToolSecondaryLine(rmCall, strings))

        val logsCall = SemanticToolActivity(ActivityKind.LOGS, null, "kite-node.log", "过滤 ERR", ToolPhase.COMPLETED, null, false)
        assertEquals("查看 kite-node.log 日志", formatToolCallTitle(logsCall, strings))
        assertEquals("过滤 ERR", formatToolSecondaryLine(logsCall, strings))

        // Claude Read / Edit / Grep
        assertEquals("读取 foo.rs", formatToolCallTitle(SemanticToolActivity(ActivityKind.READ, null, "foo.rs", null, ToolPhase.COMPLETED, null, false), strings))
        assertEquals("修改 bar.kt", formatToolCallTitle(SemanticToolActivity(ActivityKind.EDIT, null, "bar.kt", null, ToolPhase.COMPLETED, null, false), strings))
        assertEquals("搜索 “pattern”", formatToolCallTitle(SemanticToolActivity(ActivityKind.SEARCH, null, "pattern", null, ToolPhase.COMPLETED, null, false), strings))

        // AGY intent + template + detail (intent shown as-is for live title, no "正在" prefix)
        val agyRead = SemanticToolActivity(
            kind = ActivityKind.READ,
            intent = "检查未读同步逻辑",
            target = "CoreController.kt",
            detail = "第 120–160 行",
            phase = ToolPhase.RUNNING,
            waitsFor = null,
            hidden = false,
        )
        assertEquals("检查未读同步逻辑", formatToolCallTitle(agyRead, strings))
        assertEquals("读取 CoreController.kt · 第 120–160 行", formatToolSecondaryLine(agyRead, strings))
        assertEquals("检查未读同步逻辑 · 第 120–160 行", formatToolSingleLine(agyRead, strings))
        assertEquals("检查未读同步逻辑", formatToolLiveTitle(agyRead, strings))

        // ACP edit
        assertEquals("修改 README.md", formatToolCallTitle(SemanticToolActivity(ActivityKind.EDIT, null, "README.md", null, ToolPhase.COMPLETED, null, false), strings))

        // MCP & OTHER live titles
        val mcpWithTarget = SemanticToolActivity(ActivityKind.MCP, null, "github · create_issue", null, ToolPhase.RUNNING, null, false)
        assertEquals("github · create_issue", formatToolCallTitle(mcpWithTarget, strings))
        assertEquals("正在调用 github · create_issue", formatToolLiveTitle(mcpWithTarget, strings))
        val mcpNoTarget = SemanticToolActivity(ActivityKind.MCP, null, null, null, ToolPhase.RUNNING, null, false)
        assertEquals("正在调用扩展工具", formatToolLiveTitle(mcpNoTarget, strings))

        val otherWithTarget = SemanticToolActivity(ActivityKind.OTHER, null, "deploy.sh", null, ToolPhase.RUNNING, null, false)
        assertEquals("deploy.sh", formatToolCallTitle(otherWithTarget, strings))
        assertEquals("正在执行 deploy.sh", formatToolLiveTitle(otherWithTarget, strings))

        val normalLive = SemanticToolActivity(ActivityKind.TEST, null, "kite-app", null, ToolPhase.RUNNING, null, false)
        assertEquals("正在运行测试 kite-app", formatToolLiveTitle(normalLive, strings))

        // Codex write_stdin folding into origin cargo test -p kite-app
        val originTest = toolItem("c-test", ActivityKind.TEST, target = "kite-app", phase = ToolPhase.RUNNING)
        val waitRunning = toolItem("c-wait", ActivityKind.WAIT_COMMAND, target = "cargo test", phase = ToolPhase.RUNNING, waitsFor = "c-test")
        val foldedRunning = buildToolGroupPresentation(listOf(originTest, waitRunning), turnIntent = null, strings = strings)
        assertEquals(1, foldedRunning.callCount)
        assertEquals(1, foldedRunning.expandedRows.size)
        assertEquals(ToolGroupState.RUNNING, foldedRunning.state)
        assertEquals("正在运行测试 kite-app", foldedRunning.primaryText)
        assertEquals("运行中", foldedRunning.statusText)
        assertEquals(ToolPhase.RUNNING, (foldedRunning.expandedRows.single() as ToolGroupExpandedRow.Call).effectivePhase)

        // When wait finishes COMPLETED, folded origin transitions to COMPLETED with callCount == 1!
        val waitDone = toolItem("c-wait", ActivityKind.WAIT_COMMAND, target = "cargo test", phase = ToolPhase.COMPLETED, waitsFor = "c-test")
        val foldedDone = buildToolGroupPresentation(listOf(originTest, waitDone), turnIntent = null, strings = strings)
        assertEquals(1, foldedDone.callCount)
        assertEquals(ToolGroupState.COMPLETED, foldedDone.state)
        assertEquals("运行测试 kite-app", foldedDone.primaryText)
        assertNull(foldedDone.statusText)
        assertEquals(ToolPhase.COMPLETED, (foldedDone.expandedRows.single() as ToolGroupExpandedRow.Call).effectivePhase)

        // Codex background command returns session ID (origin COMPLETED) and write_stdin poll is INTERRUPTED or FAILED (#51).
        val bgOriginDone = toolItem("c-bg", ActivityKind.TEST, target = "kite-app", phase = ToolPhase.COMPLETED)
        val waitInterrupted = toolItem("c-bg-wait", ActivityKind.WAIT_COMMAND, target = "cargo test", phase = ToolPhase.INTERRUPTED, waitsFor = "c-bg")
        val foldedInterrupted = buildToolGroupPresentation(listOf(bgOriginDone, waitInterrupted), turnIntent = null, strings = strings)
        assertEquals(1, foldedInterrupted.callCount)
        assertEquals(ToolGroupState.INTERRUPTED, foldedInterrupted.state)
        assertEquals("已中断", foldedInterrupted.statusText)
        assertEquals(ToolPhase.INTERRUPTED, (foldedInterrupted.expandedRows.single() as ToolGroupExpandedRow.Call).effectivePhase)

        val waitFailed = toolItem("c-bg-wait-fail", ActivityKind.WAIT_COMMAND, target = "cargo test", phase = ToolPhase.FAILED, waitsFor = "c-bg")
        val foldedFailed = buildToolGroupPresentation(listOf(bgOriginDone, waitFailed), turnIntent = null, strings = strings)
        assertEquals(1, foldedFailed.callCount)
        assertEquals(ToolGroupState.FAILED, foldedFailed.state)
        assertEquals("失败 1", foldedFailed.statusText)
        assertEquals(ToolPhase.FAILED, (foldedFailed.expandedRows.single() as ToolGroupExpandedRow.Call).effectivePhase)

        // Hidden kite_session_title is completely omitted from group count, expanded rows, and ResponseFeedback.
        val hiddenTitle = toolItem("c-hidden", ActivityKind.OTHER, target = "kite_session_title", phase = ToolPhase.COMPLETED, hidden = true, name = "kite_session_title")
        val hiddenOnly = buildToolGroupPresentation(listOf(hiddenTitle), turnIntent = null, strings = strings)
        assertTrue(hiddenOnly.isEmpty)
        assertEquals(0, hiddenOnly.callCount)
        assertTrue(hiddenOnly.expandedRows.isEmpty())

        val hiddenPlusVisible = buildToolGroupPresentation(listOf(hiddenTitle, toolItem("c-read", ActivityKind.READ, target = "App.kt", phase = ToolPhase.COMPLETED)), null, strings)
        assertEquals(1, hiddenPlusVisible.callCount)
        assertEquals("读取 App.kt", hiddenPlusVisible.primaryText)
    }

    @Test
    fun collapsedGroupStatesRespectToolPhaseOnlyTurnIntentAndSignificanceCap() {
        // 1. Running uses ToolPhase.RUNNING even if legacy `complete = true` disagrees, and falls back to turnIntent when no call has intent.
        val runningNoIntent = toolItem("c1", ActivityKind.READ, target = "A.kt", phase = ToolPhase.RUNNING, complete = true, failed = false)
        val withTurnIntent = buildToolGroupPresentation(listOf(runningNoIntent), turnIntent = "排查消息重复问题", strings = strings)
        assertEquals(ToolGroupState.RUNNING, withTurnIntent.state)
        assertEquals("排查消息重复问题", withTurnIntent.primaryText)
        assertEquals("运行中", withTurnIntent.statusText)

        // When any call has its own intent, active call's live title is used instead of turnIntent.
        val runningWithIntent = toolItem("c1", ActivityKind.READ, intent = "查看同步循环", target = "A.kt", phase = ToolPhase.RUNNING)
        val ownIntent = buildToolGroupPresentation(listOf(runningWithIntent), turnIntent = "排查消息重复问题", strings = strings)
        assertEquals("查看同步循环", ownIntent.primaryText)

        // 2. Failed shows last failed substantive call + "失败 N" (ToolPhase.FAILED wins even if legacy failed=false).
        val okRead = toolItem("c1", ActivityKind.READ, target = "A.kt", phase = ToolPhase.COMPLETED)
        val fail1 = toolItem("c2", ActivityKind.BUILD, target = "app", phase = ToolPhase.FAILED, failed = false)
        val fail2 = toolItem("c3", ActivityKind.TEST, target = "unit", phase = ToolPhase.FAILED, failed = false)
        val failedGroup = buildToolGroupPresentation(listOf(okRead, fail1, fail2), turnIntent = null, strings = strings)
        assertEquals(ToolGroupState.FAILED, failedGroup.state)
        assertEquals("运行测试 unit", failedGroup.primaryText)
        assertEquals("失败 2", failedGroup.statusText)

        // 3. Interrupted shows completed headline + "已中断".
        val interrupted = toolItem("c1", ActivityKind.TEST, target = "kite-ffi", phase = ToolPhase.INTERRUPTED)
        val interruptedGroup = buildToolGroupPresentation(listOf(interrupted), turnIntent = null, strings = strings)
        assertEquals(ToolGroupState.INTERRUPTED, interruptedGroup.state)
        assertEquals("运行测试 kite-ffi", interruptedGroup.primaryText)
        assertEquals("已中断", interruptedGroup.statusText)

        // 4. Completed multi-call sorts by significance, caps at 3 segments + "等 N 项" where N = total distinct kinds (#52).
        val fourKindsSixCalls = listOf(
            toolItem("r1", ActivityKind.READ, target = "a.kt"),
            toolItem("r2", ActivityKind.READ, target = "b.kt"),
            toolItem("e1", ActivityKind.EDIT, target = "c.kt"),
            toolItem("e2", ActivityKind.EDIT, target = "d.kt"),
            toolItem("s1", ActivityKind.SEARCH, target = "foo"),
            toolItem("t1", ActivityKind.TEST, target = "kite-app"),
        )
        val fourKindsGroup = buildToolGroupPresentation(fourKindsSixCalls, turnIntent = null, strings = strings)
        assertEquals(ToolGroupState.COMPLETED, fourKindsGroup.state)
        assertNull(fourKindsGroup.statusText)
        assertEquals(6, fourKindsGroup.callCount)
        // Significance order: TEST > EDIT (x2) > SEARCH > READ (x2) -> 4 kinds / 6 calls -> "… 等 4 项"
        assertEquals("运行测试 kite-app · 修改 2 个文件 · 搜索 “foo” 等 4 项", fourKindsGroup.primaryText)

        val fiveKindsSixCalls = listOf(
            toolItem("r1", ActivityKind.READ, target = "a.kt"),
            toolItem("r2", ActivityKind.READ, target = "b.kt"),
            toolItem("s1", ActivityKind.SEARCH, target = "foo"),
            toolItem("e1", ActivityKind.EDIT, target = "c.kt"),
            toolItem("t1", ActivityKind.TEST, target = "kite-app"),
            toolItem("g1", ActivityKind.GIT_INSPECT, target = "diff"),
        )
        val fiveKindsGroup = buildToolGroupPresentation(fiveKindsSixCalls, turnIntent = null, strings = strings)
        assertEquals(ToolGroupState.COMPLETED, fiveKindsGroup.state)
        assertNull(fiveKindsGroup.statusText)
        assertEquals("运行测试 kite-app · 修改 c.kt · 搜索 “foo” 等 5 项", fiveKindsGroup.primaryText)

        // 5. Completed multi-call with single intent uses intent as primary + aggregate templates as mutedSuffix.
        val singleIntentMulti = listOf(
            toolItem("r1", ActivityKind.READ, intent = "核对权限配置", target = "a.kt"),
            toolItem("e1", ActivityKind.EDIT, target = "b.kt"),
        )
        val singleIntentGroup = buildToolGroupPresentation(singleIntentMulti, turnIntent = null, strings = strings)
        assertEquals("核对权限配置", singleIntentGroup.primaryText)
        assertEquals("修改 b.kt · 读取 a.kt", singleIntentGroup.mutedSuffix)

        // 6. ResponseFeedback live label priority: visible activeTool > turnIntent > "正在处理…" (never "正在使用工具…").
        val activeTool = ToolActivityInfo(ActivityKind.TEST, null, "kite-app", null, ToolPhase.RUNNING, null, false)
        assertEquals("正在运行测试 kite-app", formatResponseToolFeedbackLabel(activeTool, "备份意图", strings))
        val hiddenActiveTool = activeTool.copy(hidden = true)
        assertEquals("备份意图", formatResponseToolFeedbackLabel(hiddenActiveTool, "备份意图", strings))
        assertEquals("正在处理…", formatResponseToolFeedbackLabel(null, null, strings))

        // 7. Duplicate item IDs in a tool group receive unique disambiguated keys.
        val dupCalls = listOf(
            toolItem("dup", ActivityKind.READ, target = "a.kt"),
            toolItem("dup", ActivityKind.READ, target = "b.kt"),
            toolItem("dup#2", ActivityKind.READ, target = "c.kt"),
            toolItem("dup", ActivityKind.READ, target = "d.kt"),
        )
        val dupGroup = buildToolGroupPresentation(dupCalls, null, strings)
        val keys = dupGroup.expandedRows.map { it.key }
        assertEquals("All expanded tool row keys must be unique", keys.size, keys.toSet().size)
        assertEquals("dup", keys[0])
    }

    @Test
    fun grepGateForbidsLegacyToolStringsInAllStringResources() {
        val banned = listOf(
            "JavaScript",
            "tool_group_pending",
            "等待结果",
            "等待执行结果",
            "tool_action_generic",
            "使用工具",
            "正在使用工具…",
        )
        val xmlFiles = listOf(
            locateAppResFile("src/main/res/values/strings.xml"),
            locateAppResFile("src/preview/res/values/strings.xml"),
        )
        for (file in xmlFiles) {
            val content = file.readText()
            for (token in banned) {
                assertFalse(
                    "Banned legacy tool string '$token' found in ${file.path}",
                    content.contains(token),
                )
            }
        }
    }
}
