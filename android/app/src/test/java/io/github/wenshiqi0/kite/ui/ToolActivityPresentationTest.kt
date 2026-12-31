package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.ActivityKind
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.core.ToolActivityInfo
import io.github.wenshiqi0.kite.core.ToolDetailInfo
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
        extraTarget: String? = null,
        targetTotal: UInt = 0u,
        detail: ToolDetailInfo? = null,
        phase: ToolPhase = ToolPhase.COMPLETED,
        waitsFor: String? = null,
        originKind: ActivityKind? = null,
        stepTotal: UInt = 0u,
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
                    extraTarget = extraTarget,
                    targetTotal = targetTotal,
                    detail = detail,
                    phase = phase,
                    waitsFor = waitsFor,
                    originKind = originKind,
                    stepTotal = stepTotal,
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
    fun all30ActivityKindsMatchCanonicalZhHansTemplatesVerbatim() {
        assertEquals("Significance order must cover all 30 ActivityKinds", ActivityKind.entries.size, TOOL_KIND_SIGNIFICANCE.size)
        assertEquals(ActivityKind.entries.toSet(), TOOL_KIND_SIGNIFICANCE.toSet())
        assertEquals(
            listOf(
                ActivityKind.DELETE_CLEAN,
                ActivityKind.GIT_WRITE,
                ActivityKind.TEST,
                ActivityKind.BUILD,
                ActivityKind.INSTALL,
                ActivityKind.CREATE,
                ActivityKind.EDIT,
                ActivityKind.SUBAGENT_SPAWN,
                ActivityKind.LOGS,
                ActivityKind.REQUEST,
                ActivityKind.BROWSER,
                ActivityKind.DESKTOP,
                ActivityKind.SCREENSHOT,
                ActivityKind.PROCESS,
                ActivityKind.WEB_SEARCH,
                ActivityKind.WEB_READ,
                ActivityKind.SEARCH,
                ActivityKind.READ,
                ActivityKind.IMAGE,
                ActivityKind.LIST,
                ActivityKind.GIT_INSPECT,
                ActivityKind.PLAN,
                ActivityKind.MCP,
                ActivityKind.RUN,
                ActivityKind.SEND_INPUT,
                ActivityKind.SCRIPT,
                ActivityKind.OTHER,
                ActivityKind.SUBAGENT_WAIT,
                ActivityKind.WAIT_COMMAND,
                ActivityKind.SWITCH_MODE,
            ),
            TOOL_KIND_SIGNIFICANCE,
        )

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
            ExpectedKindCopy(ActivityKind.SEND_INPUT, "cargo test", "向「cargo test」输入", "向命令输入", "输入命令 3 次"),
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
            ExpectedKindCopy(ActivityKind.SWITCH_MODE, "plan", "切换到 plan", "切换模式", "切换模式 3 次"),
        )
        assertEquals(ActivityKind.entries.size, cases.size)

        for (c in cases) {
            val withTarget = SemanticToolActivity(c.kind, null, c.target, phase = ToolPhase.COMPLETED)
            val noTarget = SemanticToolActivity(c.kind, null, null, phase = ToolPhase.COMPLETED)
            assertEquals("With-target template mismatch for ${c.kind}", c.withTarget, formatToolTemplate(withTarget, strings))
            assertEquals("No-target template mismatch for ${c.kind}", c.noTarget, formatToolTemplate(noTarget, strings))
            assertEquals("Counted template mismatch for ${c.kind}", c.counted3, strings.get(toolKindCountedRes(c.kind), 3))
        }
    }

    @Test
    fun structuredB13ParityCoversMultiTargetsDetailsStepsOriginKindsSendInputAndSwitchMode() {
        // 1. target_total 4 forms (#107)
        val multiFiles = SemanticToolActivity(ActivityKind.READ, null, "a.kt", targetTotal = 4u, phase = ToolPhase.COMPLETED)
        assertEquals("读取 a.kt 等 4 个文件", formatToolTemplate(multiFiles, strings))

        val pairOther = SemanticToolActivity(ActivityKind.DELETE_CLEAN, null, "build/", extraTarget = ".cache/", targetTotal = 2u, phase = ToolPhase.COMPLETED)
        assertEquals("清理 build/、.cache/", formatToolTemplate(pairOther, strings))

        val pairMoreOther = SemanticToolActivity(ActivityKind.DELETE_CLEAN, null, "build/", extraTarget = ".cache/", targetTotal = 5u, phase = ToolPhase.COMPLETED)
        assertEquals("清理 build/、.cache/ 等 5 项", formatToolTemplate(pairMoreOther, strings))

        val noTargetCounted = SemanticToolActivity(ActivityKind.READ, null, null, targetTotal = 3u, phase = ToolPhase.COMPLETED)
        assertEquals("读取 3 个文件", formatToolTemplate(noTargetCounted, strings))

        // 2. ToolDetailInfo variants (DiffStat with Unicode minus −, Directory, Filter)
        assertEquals("+5 −2", formatToolDetail(ToolDetailInfo.DiffStat(5u, 2u), strings))
        assertEquals("+5", formatToolDetail(ToolDetailInfo.DiffStat(5u, 0u), strings))
        assertEquals("−2", formatToolDetail(ToolDetailInfo.DiffStat(0u, 2u), strings))
        assertNull(formatToolDetail(ToolDetailInfo.DiffStat(0u, 0u), strings))
        assertEquals("位于 macos/", formatToolDetail(ToolDetailInfo.Directory("macos/"), strings))
        assertEquals("筛选 ERR", formatToolDetail(ToolDetailInfo.Filter("ERR"), strings))

        // 3. Expanded line 2 order: template · detail · 共 N 步 (#107)
        val agyMultiStep = SemanticToolActivity(
            kind = ActivityKind.EDIT,
            intent = "修复未读同步",
            target = "CoreController.kt",
            targetTotal = 3u,
            detail = ToolDetailInfo.DiffStat(12u, 4u),
            phase = ToolPhase.COMPLETED,
            stepTotal = 4u,
        )
        assertEquals("修复未读同步", formatToolCallTitle(agyMultiStep, strings))
        assertEquals("修改 CoreController.kt 等 3 个文件 · +12 −4 · 共 4 步", formatToolSecondaryLine(agyMultiStep, strings))
        assertEquals("修复未读同步 · +12 −4 · 共 4 步", formatToolSingleLine(agyMultiStep, strings))

        // 4. WaitCommand & SendInput with originKind + raw target (even without origin row in view)
        val waitOrigin = SemanticToolActivity(
            kind = ActivityKind.WAIT_COMMAND,
            intent = null,
            target = "kite-app",
            originKind = ActivityKind.TEST,
            phase = ToolPhase.RUNNING,
        )
        assertEquals("等待「运行测试 kite-app」完成", formatToolCallTitle(waitOrigin, strings))
        assertEquals("正在等待「运行测试 kite-app」完成", formatToolLiveTitle(waitOrigin, strings))

        val sendInputOrigin = SemanticToolActivity(
            kind = ActivityKind.SEND_INPUT,
            intent = null,
            target = "kite-app",
            originKind = ActivityKind.TEST,
            phase = ToolPhase.RUNNING,
        )
        assertEquals("向「运行测试 kite-app」输入", formatToolCallTitle(sendInputOrigin, strings))
        assertEquals("正在向「运行测试 kite-app」输入", formatToolLiveTitle(sendInputOrigin, strings))

        val sendInputNoOrigin = SemanticToolActivity(ActivityKind.SEND_INPUT, null, null, phase = ToolPhase.RUNNING)
        assertEquals("向命令输入", formatToolCallTitle(sendInputNoOrigin, strings))
        assertEquals("正在向命令输入", formatToolLiveTitle(sendInputNoOrigin, strings))

        // 5. SwitchMode live title & no-target
        val switchPlan = SemanticToolActivity(ActivityKind.SWITCH_MODE, null, "plan", phase = ToolPhase.RUNNING)
        assertEquals("切换到 plan", formatToolCallTitle(switchPlan, strings))
        assertEquals("正在切换到 plan", formatToolLiveTitle(switchPlan, strings))
        val switchBare = SemanticToolActivity(ActivityKind.SWITCH_MODE, null, null, phase = ToolPhase.RUNNING)
        assertEquals("切换模式", formatToolCallTitle(switchBare, strings))
        assertEquals("正在切换模式", formatToolLiveTitle(switchBare, strings))
    }

    @Test
    fun specFixturesCoverCodexClaudeAgyAcpMcpWaitFoldingHiddenAndLiveTitles() {
        // Codex exec: rg unread macos
        val rgCall = SemanticToolActivity(
            ActivityKind.SEARCH,
            null,
            "unread",
            detail = ToolDetailInfo.Directory("macos/"),
            phase = ToolPhase.COMPLETED,
        )
        assertEquals("搜索 “unread”", formatToolCallTitle(rgCall, strings))
        assertEquals("位于 macos/", formatToolSecondaryLine(rgCall, strings))
        assertEquals("搜索 “unread” · 位于 macos/", formatToolSingleLine(rgCall, strings))

        // Codex exec: rm -rf build .cache & tail ... kite-node.log | grep ERR
        val rmCall = SemanticToolActivity(ActivityKind.DELETE_CLEAN, null, "build .cache", phase = ToolPhase.COMPLETED)
        assertEquals("清理 build .cache", formatToolCallTitle(rmCall, strings))
        assertNull(formatToolSecondaryLine(rmCall, strings))

        val logsCall = SemanticToolActivity(
            ActivityKind.LOGS,
            null,
            "kite-node.log",
            detail = ToolDetailInfo.Filter("ERR"),
            phase = ToolPhase.COMPLETED,
        )
        assertEquals("查看 kite-node.log 日志", formatToolCallTitle(logsCall, strings))
        assertEquals("筛选 ERR", formatToolSecondaryLine(logsCall, strings))

        // Claude Read / Edit / Grep
        assertEquals("读取 foo.rs", formatToolCallTitle(SemanticToolActivity(ActivityKind.READ, null, "foo.rs", phase = ToolPhase.COMPLETED), strings))
        assertEquals("修改 bar.kt", formatToolCallTitle(SemanticToolActivity(ActivityKind.EDIT, null, "bar.kt", phase = ToolPhase.COMPLETED), strings))
        assertEquals("搜索 “pattern”", formatToolCallTitle(SemanticToolActivity(ActivityKind.SEARCH, null, "pattern", phase = ToolPhase.COMPLETED), strings))

        // AGY intent + template + detail (intent shown as-is for live title, no "正在" prefix)
        val agyRead = SemanticToolActivity(
            kind = ActivityKind.READ,
            intent = "检查未读同步逻辑",
            target = "CoreController.kt",
            detail = ToolDetailInfo.Directory("android/"),
            phase = ToolPhase.RUNNING,
            waitsFor = null,
            hidden = false,
        )
        assertEquals("检查未读同步逻辑", formatToolCallTitle(agyRead, strings))
        assertEquals("读取 CoreController.kt · 位于 android/", formatToolSecondaryLine(agyRead, strings))
        assertEquals("检查未读同步逻辑 · 位于 android/", formatToolSingleLine(agyRead, strings))
        assertEquals("检查未读同步逻辑", formatToolLiveTitle(agyRead, strings))

        // ACP edit
        assertEquals("修改 README.md", formatToolCallTitle(SemanticToolActivity(ActivityKind.EDIT, null, "README.md", phase = ToolPhase.COMPLETED), strings))

        // MCP & OTHER live titles
        val mcpWithTarget = SemanticToolActivity(ActivityKind.MCP, null, "github · create_issue", phase = ToolPhase.RUNNING)
        assertEquals("github · create_issue", formatToolCallTitle(mcpWithTarget, strings))
        assertEquals("正在调用 github · create_issue", formatToolLiveTitle(mcpWithTarget, strings))
        val mcpNoTarget = SemanticToolActivity(ActivityKind.MCP, null, null, phase = ToolPhase.RUNNING)
        assertEquals("正在调用扩展工具", formatToolLiveTitle(mcpNoTarget, strings))

        val otherWithTarget = SemanticToolActivity(ActivityKind.OTHER, null, "deploy.sh", phase = ToolPhase.RUNNING)
        assertEquals("deploy.sh", formatToolCallTitle(otherWithTarget, strings))
        assertEquals("正在执行 deploy.sh", formatToolLiveTitle(otherWithTarget, strings))

        val normalLive = SemanticToolActivity(ActivityKind.TEST, null, "kite-app", phase = ToolPhase.RUNNING)
        assertEquals("正在运行测试 kite-app", formatToolLiveTitle(normalLive, strings))

        // Codex write_stdin folding into origin cargo test -p kite-app
        val originTest = toolItem("c-test", ActivityKind.TEST, target = "kite-app", phase = ToolPhase.RUNNING)
        val waitRunning = toolItem("c-wait", ActivityKind.WAIT_COMMAND, target = "kite-app", originKind = ActivityKind.TEST, phase = ToolPhase.RUNNING, waitsFor = "c-test")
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

        // 4b. B-18 / #125 canonical cross-client parity fixtures (a), (b), (c).
        val parityA = buildToolGroupPresentation(
            listOf(
                toolItem("c-create", ActivityKind.CREATE, target = "a"),
                toolItem("c-edit", ActivityKind.EDIT, target = "b"),
            ),
            turnIntent = null,
            strings = strings,
        )
        assertEquals("创建 a · 修改 b", parityA.primaryText)

        val parityB = buildToolGroupPresentation(
            listOf(
                toolItem("c-run", ActivityKind.RUN, target = "x"),
                toolItem("c-send", ActivityKind.SEND_INPUT),
                toolItem("c-spawn", ActivityKind.SUBAGENT_SPAWN, target = "s"),
                toolItem("c-browser", ActivityKind.BROWSER, target = "p"),
                toolItem("c-webread", ActivityKind.WEB_READ, target = "w"),
            ),
            turnIntent = null,
            strings = strings,
        )
        assertEquals("委派子任务「s」 · 浏览 p · 读取网页 w 等 5 项", parityB.primaryText)

        val parityC = buildToolGroupPresentation(
            listOf(
                toolItem("c-desktop", ActivityKind.DESKTOP),
                toolItem("c-websearch", ActivityKind.WEB_SEARCH, target = "q"),
                toolItem("c-read", ActivityKind.READ, target = "f"),
                toolItem("c-mcp", ActivityKind.MCP, target = "srv"),
            ),
            turnIntent = null,
            strings = strings,
        )
        assertEquals("操作桌面 · 搜索网页 “q” · 读取 f 等 4 项", parityC.primaryText)

        // 5. Completed multi-call with single intent uses intent as primary + aggregate templates as mutedSuffix.
        val singleIntentMulti = listOf(
            toolItem("r1", ActivityKind.READ, intent = "核对权限配置", target = "a.kt"),
            toolItem("e1", ActivityKind.EDIT, target = "b.kt"),
        )
        val singleIntentGroup = buildToolGroupPresentation(singleIntentMulti, turnIntent = null, strings = strings)
        assertEquals("核对权限配置", singleIntentGroup.primaryText)
        assertEquals("修改 b.kt · 读取 a.kt", singleIntentGroup.mutedSuffix)

        // 6. ResponseFeedback live label priority: visible activeTool > turnIntent > "正在处理…" (never "正在使用工具…").
        val activeTool = ToolActivityInfo(ActivityKind.TEST, null, "kite-app", null, 0u, null, ToolPhase.RUNNING, null, null, 0u, false)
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
