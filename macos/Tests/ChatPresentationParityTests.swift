import AppKit
import SwiftUI
import XCTest
@testable import Kite

final class ChatPresentationParityTests: XCTestCase {
    func testExpandedTableUsesParsedColumnsAndCopiesEveryRow() throws {
        let markdown = """
        | Work | Result | Time | Evidence |
        | :--- | :---: | ---: | :--- |
        | `x \u{1F469}\u{200D}\u{1F4BB}` | **passed** | 72ms | [trace](kite-attachment:0) |
        | release \\| validation | complete | 88ms | |
        """
        let table = try parsedTable(markdown)
        XCTAssertTrue(table.needsViewer)
        XCTAssertEqual(table.copyText, "Work\tResult\tTime\tEvidence\nx 👩‍💻\tpassed\t72ms\ttrace\nrelease | validation\tcomplete\t88ms\t")
        let firstRow = try XCTUnwrap(table.bodyRows.first)
        XCTAssertEqual(table.cells(in: firstRow)[3]?.runs.first?.link, URL(string: "kite-attachment:0"))
        XCTAssertEqual(table.columns[2].alignment, .right)
        XCTAssertFalse(try parsedTable("| Work | Status |\n| --- | --- |\n| Build | Pass |").needsViewer)
        XCTAssertTrue(try parsedTable("| Work |\n| --- |\n" + (0..<11).map { "| Row \($0) |" }.joined(separator: "\n")).needsViewer)
        XCTAssertFalse(ChatMarkdownTableData.pinsFirstColumn(widths: [160, 176, 160], viewport: 320))
        XCTAssertTrue(ChatMarkdownTableData.pinsFirstColumn(widths: [96, 176, 160], viewport: 320))
        XCTAssertFalse(ChatMarkdownTableData.pinsFirstColumn(widths: [96, 100], viewport: 320))
    }

    @MainActor
    func testTableViewerScrollsBothAxesAndRendersPreviewAndFullView() async throws {
        let columns = "| Check | Status | Source | Build output | File | Notes | Follow-up | Evidence |"
        let divider = "| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |"
        let rows = (0..<36).map { index in
            "| Run \(index) | Verified | Build diagnostics | Each row wraps to show relevant output | workspace-kite-\(index).json | Native layout record | Recheck before tagging | Fixture artifact \(index) |"
        }
        let markdown = ([columns, divider] + rows).joined(separator: "\n")
        let model = ClientModel()
        let preview = VStack(alignment: .leading, spacing: 14) {
            MessageRow(model: model, message: item("prompt", role: .user, source: "请列出验证结果。"))
            MessageRow(model: model, message: item("response", role: .assistant, source: """
                ## 本地验证

                表格保留每项检查的完整输出与证据。

                \(markdown)
                """))
        }
        .padding(16)
        .frame(width: 440, height: 300, alignment: .top)
        .background(Color(nsColor: .textBackgroundColor))
        let (previewHost, previewWindow) = fixture(preview, size: CGSize(width: 440, height: 300))
        defer { previewWindow.contentView = nil }
        previewHost.layoutSubtreeIfNeeded()
        try savePNG(previewHost, as: "chat-rich-table-preview")

        let table = try parsedTable(markdown)
        let (viewer, viewerWindow) = fixture(WorkspaceDetailPage(title: chatExtra("table_title"), onBack: {}) {
            ChatMarkdownTableViewer(table: table)
        }, size: CGSize(width: 780, height: 540))
        defer { viewerWindow.contentView = nil }
        func mainScroll() -> NSScrollView? {
            descendants(of: viewer, matching: NSScrollView.self).first { scroll in
                guard let size = scroll.documentView?.bounds.size else { return false }
                return size.width > scroll.contentView.bounds.width + 1 && size.height > scroll.contentView.bounds.height + 1
            }
        }
        try await waitForLayout(viewer) { mainScroll() != nil }
        let scroll = try XCTUnwrap(mainScroll())
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertTrue(ChatMarkdownTableData.pinsFirstColumn(widths: table.viewerWidths, viewport: scroll.contentView.bounds.width))
        try savePNG(viewer, as: "chat-rich-table-viewer")
        let x = min(138, document.bounds.width - scroll.contentView.bounds.width)
        scroll.contentView.scroll(to: CGPoint(x: x, y: 76))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitForLayout(viewer) { scroll.documentVisibleRect.minX > 0 && scroll.documentVisibleRect.minY > 0 }
        XCTAssertEqual(scroll.documentVisibleRect.minX, x, accuracy: 2)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 76, accuracy: 2)
        try await Task.sleep(for: .milliseconds(40))
        viewer.layoutSubtreeIfNeeded()
        try savePNG(viewer, as: "chat-rich-table-scrolled")
    }

    @MainActor
    func testToolActionAndFailureSurfaceKeepLiteralOutput() throws {
        let output = "[error] **literal**\r\n" + String(repeating: "👩‍💻", count: 1140) + "\n"
        let failed = ToolInfo(
            kind: .screenshot, intent: "Capture display 2", target: nil, detail: nil,
            phase: .failed, waitsFor: nil, hidden: false, name: "kite__desktop_screenshot",
            arguments: "{\"display\":2}\r\n", output: output, complete: true, failed: true, computer: true
        )
        let running = ToolInfo(
            kind: .mcp, intent: nil, target: "github · list issues", detail: nil,
            phase: .running, waitsFor: nil, hidden: false, name: "mcp__github__list_issues",
            arguments: "\t", output: "", complete: false, failed: false, computer: false
        )
        var completed = running
        completed.complete = true
        completed.phase = .completed
        completed.output = "Published"

        let failedCall = ChatToolCall(id: "capture", tool: failed)
        let completedCall = ChatToolCall(id: "publish", tool: completed)
        var group = ChatWorkGroup(anchor: "capture", calls: [failedCall, completedCall])
        let failedPres = ChatWorkGroupPresentation(group: group)
        XCTAssertEqual(failedPres.state, .failed(1))
        XCTAssertEqual(failedPres.primaryTitle, "Capture display 2")
        XCTAssertEqual(failedPres.statusLabel, "失败 1")

        group.calls.insert(ChatToolCall(id: "list", tool: running), at: 0)
        let runningPres = ChatWorkGroupPresentation(group: group)
        XCTAssertEqual(runningPres.state, .running)
        XCTAssertEqual(runningPres.primaryTitle, "正在调用 github · list issues")
        XCTAssertEqual(runningPres.statusLabel, "运行中")

        XCTAssertEqual(failed.chatTemplateTitle, "截取屏幕")
        XCTAssertEqual(failed.chatCallTitle, "Capture display 2")
        XCTAssertEqual(failed.chatExpandedSecondaryLine, "截取屏幕")

        let shell = ToolInfo(
            kind: .test, intent: nil, target: "kite-app", detail: nil,
            phase: .running, waitsFor: nil, hidden: false, name: "exec_command",
            arguments: "cargo test --secret", output: "", complete: false, failed: false, computer: false
        )
        XCTAssertEqual(shell.chatCallTitle, "运行测试 kite-app")
        XCTAssertEqual(shell.chatLiveTitle, "正在运行测试 kite-app")

        let other = ToolInfo(
            kind: .other, intent: nil, target: nil, detail: nil,
            phase: .completed, waitsFor: nil, hidden: false, name: "Run echo private",
            arguments: "private", output: "", complete: true, failed: false, computer: false
        )
        XCTAssertEqual(other.chatCallTitle, "执行操作")
        XCTAssertEqual(chatToolLiteralChunks(output).joined(), output)

        let detail = WorkspaceDetailPage(title: failedCall.tool.chatCallTitle, onBack: {}) {
            ChatToolDetails { failedCall.tool }
        }
        let (host, window) = fixture(detail, size: CGSize(width: 408, height: 452))
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        try savePNG(host, as: "chat-tool-failure-details")
    }

    func testCanonicalToolCopyAll28ActivityKindsAndParity() {
        let cases: [(ActivityKind, String, String, String, String, String)] = [
            // (kind, target, expectedWithTarget, expectedNoTarget, expectedLiveWithTarget, expectedCounted3)
            (.read, "core.rs", "读取 core.rs", "读取文件", "正在读取 core.rs", "读取 3 个文件"),
            (.edit, "foo.rs", "修改 foo.rs", "修改文件", "正在修改 foo.rs", "修改 3 个文件"),
            (.create, "bar.rs", "创建 bar.rs", "创建文件", "正在创建 bar.rs", "创建 3 个文件"),
            (.deleteClean, "build、.cache", "清理 build、.cache", "清理文件", "正在清理 build、.cache", "清理 3 项"),
            (.search, "unread", "搜索 “unread”", "搜索代码", "正在搜索 “unread”", "搜索 3 次"),
            (.list, "macos/", "查看 macos/ 目录", "查看目录", "正在查看 macos/ 目录", "查看 3 个目录"),
            (.test, "kite-app", "运行测试 kite-app", "运行测试", "正在运行测试 kite-app", "运行测试 3 次"),
            (.build, "Kite", "构建 Kite", "构建项目", "正在构建 Kite", "构建 3 次"),
            (.run, "kite-node acp", "运行 kite-node acp", "运行命令", "正在运行 kite-node acp", "运行 3 个命令"),
            (.sendInput, "kite-node", "向「kite-node」输入", "向命令输入", "正在向「kite-node」输入", "输入命令 3 次"),
            (.logs, "kite-node.log", "查看 kite-node.log 日志", "查看日志", "正在查看 kite-node.log 日志", "查看 3 份日志"),
            (.gitInspect, "status", "查看 Git status", "查看改动", "正在查看 Git status", "查看 Git 3 次"),
            (.gitWrite, "commit", "执行 Git commit", "更新仓库", "正在执行 Git commit", "执行 Git 操作 3 次"),
            (.install, "deps", "安装 deps", "安装依赖", "正在安装 deps", "安装 3 次"),
            (.process, "kite-node", "检查进程 kite-node", "检查进程", "正在检查进程 kite-node", "检查进程 3 次"),
            (.request, "api.example.com", "请求 api.example.com", "发起网络请求", "正在请求 api.example.com", "发起 3 个请求"),
            (.webSearch, "SwiftUI", "搜索网页 “SwiftUI”", "搜索网页", "正在搜索网页 “SwiftUI”", "搜索网页 3 次"),
            (.webRead, "docs.rs/tokio", "读取网页 docs.rs/tokio", "读取网页", "正在读取网页 docs.rs/tokio", "读取 3 个网页"),
            (.browser, "github.com", "浏览 github.com", "操作浏览器", "正在浏览 github.com", "浏览 3 次"),
            (.desktop, "Xcode", "操作桌面 Xcode", "操作桌面", "正在操作桌面 Xcode", "操作桌面 3 次"),
            (.screenshot, "display 1", "截取屏幕", "截取屏幕", "正在截取屏幕", "截取屏幕 3 次"),
            (.image, "preview.png", "查看图片 preview.png", "查看图片", "正在查看图片 preview.png", "查看 3 张图片"),
            (.plan, "修复未读计数", "更新计划：修复未读计数", "更新计划", "正在更新计划：修复未读计数", "更新计划 3 次"),
            (.subagentSpawn, "macos-dev", "委派子任务「macos-dev」", "委派子任务", "正在委派子任务「macos-dev」", "委派 3 个子任务"),
            (.subagentWait, "macos-dev", "等待子任务「macos-dev」", "等待子任务", "正在等待子任务「macos-dev」", "等待子任务 3 次"),
            (.waitCommand, "运行测试 kite-app", "等待「运行测试 kite-app」完成", "等待命令输出", "正在等待「运行测试 kite-app」完成", "等待命令输出 3 次"),
            (.mcp, "linear · create issue", "linear · create issue", "调用扩展工具", "正在调用 linear · create issue", "调用扩展工具 3 次"),
            (.script, "ignored", "运行代码片段", "运行代码片段", "正在运行代码片段", "运行 3 段代码"),
            (.other, "custom op", "custom op", "执行操作", "正在执行 custom op", "执行 3 项操作"),
            (.switchMode, "plan", "切换到 plan", "切换模式", "正在切换到 plan", "切换模式 3 次")
        ]
        XCTAssertEqual(cases.count, 30, "Must cover all 30 ActivityKind variants")
        for (kind, target, withTarget, noTarget, liveWithTarget, counted3) in cases {
            let actWithTarget = ToolActivityInfo(
                kind: kind, intent: nil, target: target, detail: nil,
                phase: .running, waitsFor: nil, hidden: false
            )
            let actNoTarget = ToolActivityInfo(
                kind: kind, intent: nil, target: nil, detail: nil,
                phase: .running, waitsFor: nil, hidden: false
            )
            XCTAssertEqual(actWithTarget.chatTemplateTitle, withTarget, "with-target mismatch for \(kind)")
            XCTAssertEqual(actWithTarget.chatCallTitle, withTarget, "callTitle mismatch for \(kind)")
            XCTAssertEqual(actNoTarget.chatTemplateTitle, noTarget, "no-target mismatch for \(kind)")
            XCTAssertEqual(actWithTarget.chatLiveTitle, liveWithTarget, "liveTitle mismatch for \(kind)")
            XCTAssertEqual(kind.countedSummary(3), counted3, "countedSummary mismatch for \(kind)")

            // Model intent overrides template and has NO "正在" prefix in live title.
            let withIntent = ToolActivityInfo(
                kind: kind, intent: "核对跨平台文案", target: target, detail: .directory(path: "macos/"),
                phase: .running, waitsFor: nil, hidden: false
            )
            XCTAssertEqual(withIntent.chatCallTitle, "核对跨平台文案")
            XCTAssertEqual(withIntent.chatLiveTitle, "核对跨平台文案")
            XCTAssertEqual(withIntent.chatExpandedSecondaryLine, "\(withTarget) · 位于 macos/")
        }

        // B-13 structured formatting parity (#107):
        // 1. target_total / extra_target (4 forms)
        let filesMore = ToolActivityInfo(
            kind: .read, intent: nil, target: "a.rs", extraTarget: "b.rs", targetTotal: 4,
            detail: nil, phase: .completed, waitsFor: nil, hidden: false
        )
        XCTAssertEqual(filesMore.chatCallTitle, "读取 a.rs 等 4 个文件")
        let filesNoTarget = ToolActivityInfo(
            kind: .read, intent: nil, target: nil, extraTarget: nil, targetTotal: 3,
            detail: nil, phase: .completed, waitsFor: nil, hidden: false
        )
        XCTAssertEqual(filesNoTarget.chatCallTitle, "读取 3 个文件")
        let itemsPair = ToolActivityInfo(
            kind: .deleteClean, intent: nil, target: "build/", extraTarget: ".cache", targetTotal: 2,
            detail: nil, phase: .completed, waitsFor: nil, hidden: false
        )
        XCTAssertEqual(itemsPair.chatCallTitle, "清理 build/、.cache")
        let itemsMore = ToolActivityInfo(
            kind: .deleteClean, intent: nil, target: "build/", extraTarget: ".cache", targetTotal: 5,
            detail: nil, phase: .completed, waitsFor: nil, hidden: false
        )
        XCTAssertEqual(itemsMore.chatCallTitle, "清理 build/、.cache 等 5 项")
        let itemsSingleMore = ToolActivityInfo(
            kind: .deleteClean, intent: nil, target: "build/", extraTarget: nil, targetTotal: 5,
            detail: nil, phase: .completed, waitsFor: nil, hidden: false
        )
        XCTAssertEqual(itemsSingleMore.chatCallTitle, "清理 build/ 等 5 项")

        // 2. ToolDetailInfo variants (DiffStat, Directory, Filter)
        XCTAssertEqual(ToolDetailInfo.diffStat(added: 12, removed: 4).formattedDisplay, "+12 −4")
        XCTAssertEqual(ToolDetailInfo.diffStat(added: 5, removed: 0).formattedDisplay, "+5")
        XCTAssertEqual(ToolDetailInfo.diffStat(added: 0, removed: 3).formattedDisplay, "−3")
        XCTAssertNil(ToolDetailInfo.diffStat(added: 0, removed: 0).formattedDisplay)
        XCTAssertEqual(ToolDetailInfo.directory(path: "macos/").formattedDisplay, "位于 macos/")
        XCTAssertEqual(ToolDetailInfo.filter(pattern: "ERR").formattedDisplay, "筛选 ERR")

        // 3. origin_kind for WaitCommand and SendInput
        let waitWithOrigin = ToolActivityInfo(
            kind: .waitCommand, intent: nil, target: "kite-app", detail: nil,
            phase: .running, waitsFor: "c1", originKind: .test, hidden: false
        )
        XCTAssertEqual(waitWithOrigin.chatCallTitle, "等待「运行测试 kite-app」完成")
        XCTAssertEqual(waitWithOrigin.chatLiveTitle, "正在等待「运行测试 kite-app」完成")
        let sendWithOrigin = ToolActivityInfo(
            kind: .sendInput, intent: nil, target: "kite-app", detail: nil,
            phase: .completed, waitsFor: nil, originKind: .test, hidden: false
        )
        XCTAssertEqual(sendWithOrigin.chatCallTitle, "向「运行测试 kite-app」输入")
        XCTAssertEqual(sendWithOrigin.chatLiveTitle, "正在向「运行测试 kite-app」输入")

        // 4. step_total >= 2 + expanded line 2 order: template · detail · 共 N 步
        let multiStep = ToolActivityInfo(
            kind: .edit, intent: "整理构建脚本", target: "build.sh",
            detail: .diffStat(added: 3, removed: 1), phase: .completed,
            waitsFor: nil, stepTotal: 4, hidden: false
        )
        XCTAssertEqual(multiStep.chatExpandedSecondaryLine, "修改 build.sh · +3 −1 · 共 4 步")
        XCTAssertEqual(multiStep.chatSingleLineActivity, "整理构建脚本 · +3 −1 · 共 4 步")

        // 5. Canonical B-18 30-variant significance order (30..1, matching Rust oracle & #125).
        let canonicalOrder: [ActivityKind] = [
            .deleteClean, .gitWrite, .test, .build, .install,
            .create, .edit, .subagentSpawn, .logs, .request,
            .browser, .desktop, .screenshot, .process, .webSearch,
            .webRead, .search, .read, .image, .list,
            .gitInspect, .plan, .mcp, .run, .sendInput,
            .script, .other, .subagentWait, .waitCommand, .switchMode
        ]
        XCTAssertEqual(canonicalOrder.count, 30)
        for (idx, kind) in canonicalOrder.enumerated() {
            XCTAssertEqual(kind.significanceRank, 30 - idx, "Unexpected significance rank for \(kind)")
        }
        func completedCall(_ id: String, _ kind: ActivityKind, target: String? = nil) -> ChatToolCall {
            ChatToolCall(id: id, tool: ToolInfo(
                kind: kind, intent: nil, target: target, detail: nil,
                phase: .completed, waitsFor: nil, originKind: nil, hidden: false,
                name: "tool", arguments: "", output: "", complete: true, failed: false, computer: false
            ))
        }
        // B-18 parity fixture (a): Create a + Edit b -> "创建 a · 修改 b".
        XCTAssertEqual(
            ChatWorkGroupPresentation(group: ChatWorkGroup(anchor: "b18a", calls: [
                completedCall("e", .edit, target: "b"),
                completedCall("c", .create, target: "a")
            ])).primaryTitle,
            "创建 a · 修改 b"
        )
        // B-18 parity fixture (b): Run x + SendInput + SubagentSpawn s + Browser p + WebRead w ->
        //   "委派子任务「s」 · 浏览 p · 读取网页 w 等 5 项".
        XCTAssertEqual(
            ChatWorkGroupPresentation(group: ChatWorkGroup(anchor: "b18b", calls: [
                completedCall("r", .run, target: "x"),
                completedCall("si", .sendInput),
                completedCall("sp", .subagentSpawn, target: "s"),
                completedCall("br", .browser, target: "p"),
                completedCall("wr", .webRead, target: "w")
            ])).primaryTitle,
            "委派子任务「s」 · 浏览 p · 读取网页 w 等 5 项"
        )
        // B-18 parity fixture (c): Desktop + WebSearch + Read + Mcp ->
        //   "操作桌面 · 搜索网页 “q” · 读取 f 等 4 项".
        XCTAssertEqual(
            ChatWorkGroupPresentation(group: ChatWorkGroup(anchor: "b18c", calls: [
                completedCall("m", .mcp, target: "svc · op"),
                completedCall("rd", .read, target: "f"),
                completedCall("ws", .webSearch, target: "q"),
                completedCall("dk", .desktop)
            ])).primaryTitle,
            "操作桌面 · 搜索网页 “q” · 读取 f 等 4 项"
        )
    }

    func testToolGroupPresentationFoldingHiddenStatesAndBottomIndicator() {
        func makeTool(
            _ kind: ActivityKind,
            intent: String? = nil,
            target: String? = nil,
            detail: ToolDetailInfo? = nil,
            phase: ToolPhase = .completed,
            waitsFor: String? = nil,
            originKind: ActivityKind? = nil,
            hidden: Bool = false
        ) -> ToolInfo {
            ToolInfo(
                kind: kind, intent: intent, target: target, detail: detail,
                phase: phase, waitsFor: waitsFor, originKind: originKind, hidden: hidden,
                name: "tool", arguments: "", output: "",
                complete: phase == .completed || phase == .failed,
                failed: phase == .failed, computer: false
            )
        }

        // 1. Hidden calls (e.g. kite_session_title) are excluded from groups & counts.
        let hiddenOnly = ChatWorkGroup(anchor: "t0", calls: [
            ChatToolCall(id: "t0", tool: makeTool(.other, hidden: true))
        ])
        XCTAssertFalse(hiddenOnly.hasVisibleCalls)
        XCTAssertTrue(ChatWorkGroupPresentation(group: hiddenOnly).displayRows.isEmpty)

        // 2. Wait/poll calls fold into their origin row, keeping origin spinner running until wait completes.
        let foldedRunningGroup = ChatWorkGroup(anchor: "c1", calls: [
            ChatToolCall(id: "c1", tool: makeTool(.test, target: "kite-app", phase: .completed)),
            ChatToolCall(id: "c2", tool: makeTool(.waitCommand, target: "kite-app", phase: .running, waitsFor: "c1", originKind: .test)),
            ChatToolCall(id: "c3", tool: makeTool(.other, hidden: true))
        ])
        let foldedRunning = ChatWorkGroupPresentation(group: foldedRunningGroup)
        XCTAssertEqual(foldedRunning.callCount, 1, "Folded wait and hidden call must not be counted")
        XCTAssertEqual(foldedRunning.displayRows.count, 1)
        XCTAssertEqual(foldedRunning.displayRows[0].effectivePhase, .running)
        XCTAssertEqual(foldedRunning.state, .running)
        XCTAssertEqual(foldedRunning.primaryTitle, "正在运行测试 kite-app")
        XCTAssertEqual(foldedRunning.statusLabel, "运行中")

        // 3. Running group uses turnIntent fallback when NO call in group has an intent.
        let turnIntentPres = ChatWorkGroupPresentation(group: foldedRunningGroup, turnIntent: "修复未读计数")
        XCTAssertEqual(turnIntentPres.primaryTitle, "修复未读计数")

        // 4. Completed aggregate respects significance order (max 3 segments + 等 N 项,
        //    where N = total distinct activity kinds / summary segments after hidden filtering & wait folding, #52).
        //    Parity fixture: 4 kinds / 6 visible calls (+ 1 hidden + 1 folded wait) -> "… 等 4 项".
        let fourKindsSixCalls = ChatWorkGroup(anchor: "m1", calls: [
            ChatToolCall(id: "r1", tool: makeTool(.read, target: "a.rs")),
            ChatToolCall(id: "r2", tool: makeTool(.read, target: "b.rs")),
            ChatToolCall(id: "s1", tool: makeTool(.search, target: "unread", detail: .directory(path: "macos/"))),
            ChatToolCall(id: "s2", tool: makeTool(.search, target: "title", detail: .directory(path: "macos/"))),
            ChatToolCall(id: "e1", tool: makeTool(.edit, target: "a.rs")),
            ChatToolCall(id: "t1", tool: makeTool(.test, target: "kite-app")),
            ChatToolCall(id: "tw1", tool: makeTool(.waitCommand, target: "kite-app", waitsFor: "t1", originKind: .test)),
            ChatToolCall(id: "h1", tool: makeTool(.other, hidden: true))
        ])
        let multiPres = ChatWorkGroupPresentation(group: fourKindsSixCalls)
        XCTAssertEqual(multiPres.state, .completed)
        XCTAssertNil(multiPres.statusLabel)
        XCTAssertEqual(multiPres.callCount, 6)
        // Significance: Test > Edit > Search > Read (4 kinds / 6 calls -> top 3 + 等 4 项).
        XCTAssertEqual(multiPres.primaryTitle, "运行测试 kite-app · 修改 a.rs · 搜索 2 次 等 4 项")
        XCTAssertNil(multiPres.secondarySummary)

        // 5 kinds example: Test > Edit > Logs > Search > Read -> "… 等 5 项".
        let fiveKindsGroup = ChatWorkGroup(anchor: "m5", calls: [
            ChatToolCall(id: "t1", tool: makeTool(.test, target: "kite-app")),
            ChatToolCall(id: "e1", tool: makeTool(.edit, target: "a.rs")),
            ChatToolCall(id: "r1", tool: makeTool(.read, target: "a.rs")),
            ChatToolCall(id: "r2", tool: makeTool(.read, target: "b.rs")),
            ChatToolCall(id: "s1", tool: makeTool(.search, target: "q")),
            ChatToolCall(id: "l1", tool: makeTool(.logs, target: "app.log"))
        ])
        let fivePres = ChatWorkGroupPresentation(group: fiveKindsGroup)
        XCTAssertEqual(fivePres.primaryTitle, "运行测试 kite-app · 修改 a.rs · 查看 app.log 日志 等 5 项")

        // 5. Exactly 1 call with intent leads completed headline, aggregate becomes muted suffix.
        let oneIntentGroup = ChatWorkGroup(anchor: "i1", calls: [
            ChatToolCall(id: "i1", tool: makeTool(.read, target: "a.rs")),
            ChatToolCall(id: "i2", tool: makeTool(.search, intent: "核对跨平台文案", target: "title", detail: .directory(path: "macos/")))
        ])
        let oneIntentPres = ChatWorkGroupPresentation(group: oneIntentGroup)
        XCTAssertEqual(oneIntentPres.primaryTitle, "核对跨平台文案")
        XCTAssertEqual(oneIntentPres.secondarySummary, "搜索 “title” · 读取 a.rs")

        // 6. Interrupted calls render "已中断" (NEVER "等待结果").
        let interruptedGroup = ChatWorkGroup(anchor: "int1", calls: [
            ChatToolCall(id: "int1", tool: makeTool(.logs, target: "kite-node.log", detail: .filter(pattern: "ERR"), phase: .interrupted))
        ])
        let interruptedPres = ChatWorkGroupPresentation(group: interruptedGroup)
        XCTAssertEqual(interruptedPres.state, .interrupted)
        XCTAssertEqual(interruptedPres.primaryTitle, "查看 kite-node.log 日志")
        XCTAssertEqual(interruptedPres.statusLabel, "已中断")

        // 7. Bottom response indicator shows activeTool live title -> turnIntent -> fallback (never "正在使用工具…").
        let activeTest = ToolActivityInfo(
            kind: .test, intent: nil, target: "kite-app", detail: nil,
            phase: .running, waitsFor: nil, hidden: false
        )
        XCTAssertEqual(
            ChatPane.responsePhaseLabel(phase: .tool, activeTool: activeTest, turnIntent: "运行回归", delegatedChild: false),
            "正在运行测试 kite-app"
        )
        XCTAssertEqual(
            ChatPane.responsePhaseLabel(phase: .tool, activeTool: nil, turnIntent: "运行回归", delegatedChild: false),
            "运行回归"
        )
        let fallbackToolPhase = ChatPane.responsePhaseLabel(phase: .tool, activeTool: nil, turnIntent: nil, delegatedChild: false)
        XCTAssertFalse(fallbackToolPhase.contains("使用工具"))
        XCTAssertEqual(fallbackToolPhase, "正在处理…")

        // 8. Swarm member single-line activity includes formatted detail (B-13: 位于 macos/).
        let swarmAct = ToolActivityInfo(
            kind: .search, intent: nil, target: "unread", detail: .directory(path: "macos/"),
            phase: .running, waitsFor: nil, hidden: false
        )
        XCTAssertEqual(swarmAct.chatSingleLineActivity, "搜索 “unread” · 位于 macos/")
    }

    func testGrepGateNoForbiddenToolStringsInMacOSResources() throws {
        let resourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Kite/Resources", isDirectory: true)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: resourcesDir, includingPropertiesForKeys: nil))
        let forbidden = [
            "JavaScript",
            "tool_group_pending",
            "等待结果",
            "等待执行结果",
            "tool_action_generic",
            "使用工具",
            "正在使用工具…"
        ]
        var checkedFiles = 0
        for case let url as URL in enumerator where url.pathExtension == "strings" {
            checkedFiles += 1
            let contents = try String(contentsOf: url, encoding: .utf8)
            for token in forbidden {
                XCTAssertFalse(
                    contents.contains(token),
                    "Forbidden token '\(token)' found in \(url.lastPathComponent)"
                )
            }
        }
        XCTAssertGreaterThanOrEqual(checkedFiles, 2)
    }

    @MainActor
    func testEmbedSnapshotRendersRecursivelyAndLiveShowsSourceLabel() async throws {
        let model = ClientModel()
        let origin = ItemOriginInfo(conversation: "host-a/sess-1", item: "msg-1")
        let nestedSnap = BlockInfo.embed(reference: .snapshot(
            origin: origin,
            capturedMs: 1_000,
            blocks: [.text(text: "嵌套快照正文")]
        ))
        let outerSnap = BlockInfo.embed(reference: .snapshot(
            origin: origin,
            capturedMs: 2_000,
            blocks: [.text(text: "外层引用摘要"), nestedSnap]
        ))
        let liveRef = BlockInfo.embed(reference: .live(conversation: "host-a/sess-2", item: "item-9"))
        XCTAssertEqual(
            ChatEmbedReferenceView.liveLabel(conversation: "host-a/sess-2", item: "item-9"),
            "引用：host-a/sess-2"
        )
        XCTAssertEqual(
            ChatEmbedReferenceView.liveLabel(conversation: "", item: ""),
            tr("chat_reference_live_generic")
        )

        let msg = ItemInfo(
            id: "embed-msg",
            role: .assistant,
            blocks: [.text(text: "引用说明："), outerSnap, liveRef],
            intermediate: false,
            origin: nil
        )
        let estimated = ChatRowHeightEstimator.estimateEntryHeight(.message(msg), contentWidth: 420)
        XCTAssertGreaterThan(estimated, ChatRowHeightEstimator.embedPlaceholderHeight * 2)

        let (host, window) = fixture(
            MessageRow(model: model, message: msg).padding(12).frame(width: 420, alignment: .leading),
            size: CGSize(width: 420, height: 240)
        )
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        // Verify rendered non-empty pixel output for nested embed snapshots + live reference!
        let embedBitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: embedBitmap)
        XCTAssertGreaterThan(host.fittingSize.height, 60, "Nested embed snapshot + live reference must render visible content height")

        // Duplicate ItemInfo.id entries (M4) disambiguate cleanly in ChatPane without crashing or dropping either row.
        let dup1 = ItemInfo(id: "dup-id", role: .assistant, blocks: [.text(text: "First duplicate reply")], intermediate: false, origin: nil)
        let dup2 = ItemInfo(id: "dup-id", role: .assistant, blocks: [.text(text: "Second duplicate reply")], intermediate: false, origin: nil)
        let base = try KiteCore(secretStore: ChatParitySecrets(), observer: ChatParityObserver())
        var dupSnap = try base.snapshot()
        dupSnap.initialized = true
        dupSnap.connection = .connected
        dupSnap.conversationAvailable = true
        dupSnap.selectedHost = "h1"
        dupSnap.selectedSession = "sDup"
        dupSnap.conversationContext = "h1/sDup"
        dupSnap.conversationRevision = 1
        dupSnap.revision = 1
        let dupCore = ConversationSyncRetryFixture(snapshot: dupSnap, itemsByContext: ["h1/sDup": [dup1, dup2]])
        let dupModel = ClientModel(core: dupCore)
        dupModel.accept(dupSnap)
        for _ in 0..<25 {
            if dupModel.chatEntries.count == 2 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(dupModel.chatEntries.count, 2)
        let (dupHost, dupWin) = fixture(ChatPane(model: dupModel), size: CGSize(width: 440, height: 320))
        dupWin.isReleasedWhenClosed = false
        dupWin.orderBack(nil)
        defer { dupWin.contentView = nil }
        try await waitForLayout(dupHost) {
            dupHost.layoutSubtreeIfNeeded()
            return self.descendants(of: dupHost, matching: NSScrollView.self).first?.documentView?.bounds.height ?? 0 > 80
        }
    }

    @MainActor
    func testClientModelAppliedStateSyncABACoalescedAndInjectedErrorRetries() async throws {
        let base = try KiteCore(secretStore: ChatParitySecrets(), observer: ChatParityObserver())
        var initial = try base.snapshot()
        initial.initialized = true
        initial.connection = .connected
        initial.conversationAvailable = true
        initial.selectedHost = "h1"
        initial.selectedSession = "sA"
        initial.conversationContext = "h1/sA"
        initial.conversationRevision = 1
        initial.revision = 1

        let itemsA = [
            item("a-1", role: .user, source: "Question A"),
            item("a-2", role: .assistant, source: "Answer A")
        ]
        let itemsB = [
            item("b-1", role: .user, source: "Question B"),
            item("b-2", role: .assistant, source: "Answer B")
        ]
        let syncCore = ConversationSyncRetryFixture(
            snapshot: initial,
            itemsByContext: ["h1/sA": itemsA, "h1/sB": itemsB]
        )
        let model = ClientModel(core: syncCore)

        // Verify exponential backoff bounds (100ms -> 2s).
        XCTAssertEqual(ClientModel.conversationSyncRetryDelayMs(attempt: 0), 100)
        XCTAssertEqual(ClientModel.conversationSyncRetryDelayMs(attempt: 1), 200)
        XCTAssertEqual(ClientModel.conversationSyncRetryDelayMs(attempt: 2), 400)
        XCTAssertEqual(ClientModel.conversationSyncRetryDelayMs(attempt: 5), 2_000)
        XCTAssertEqual(ClientModel.conversationSyncRetryDelayMs(attempt: 9), 2_000)

        // 1. Load A cleanly.
        model.accept(initial)
        for _ in 0..<25 {
            if model.chatEntries.map(\.id) == [.message("a-1"), .message("a-2")] { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(model.chatEntries.map(\.id), [.message("a-1"), .message("a-2")])

        // 2. Scripted A -> B (with injected mismatch/error on B) -> A coalesced, then injected error on A:
        //    applied state diverges from snapshot; retry recovers within 2 retries and never leaves blank session!
        syncCore.injectContextMismatchOnce(for: "h1/sB")
        var snapB = initial
        snapB.selectedSession = "sB"
        snapB.conversationContext = "h1/sB"
        snapB.conversationRevision = 1
        snapB.revision = 2
        syncCore.setSnapshot(snapB)
        model.accept(snapB)
        // On context switch with failed delta, mirror reset immediately (does not show stale A rows).
        XCTAssertTrue(model.chatEntries.isEmpty)

        // Immediately switch back to A (A -> B -> A) AND inject 1 transient conversationSince error on A.
        syncCore.injectInvalidEditOnce(for: "h1/sA")
        var snapA2 = snapB
        snapA2.selectedSession = "sA"
        snapA2.conversationContext = "h1/sA"
        snapA2.conversationRevision = 1
        snapA2.revision = 3
        syncCore.setSnapshot(snapA2)
        model.accept(snapA2)
        XCTAssertTrue(model.chatEntries.isEmpty, "Injected error left applied mirror empty on first attempt")

        // Bounded retry (100ms) automatically converges transcript to Core's mirror for A!
        for _ in 0..<25 {
            if model.chatEntries.map(\.id) == [.message("a-1"), .message("a-2")] { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(
            model.chatEntries.map(\.id),
            [.message("a-1"), .message("a-2")],
            "Applied-state sync retry must recover A after A->B->A + injected error"
        )
        XCTAssertEqual(model.messageRevision, 1)

        // 3. Interior gap divider renders "部分消息未加载 · 重试" when history.interiorGapFailed == true and triggers retryHistory().
        var gapSnap = snapA2
        gapSnap.revision = 4
        gapSnap.history.hasInteriorGap = true
        gapSnap.history.interiorGapFailed = true
        gapSnap.history.interiorGapIndex = 1
        syncCore.setSnapshot(gapSnap)
        model.accept(gapSnap)
        XCTAssertTrue(model.chatPaneState.interiorGapFailed)
        XCTAssertEqual(model.chatPaneState.interiorGapIndex, 1)

        let gapRowIDs = ChatPane.computeRowIDs(pane: model.chatPaneState, entries: model.chatEntries)
        XCTAssertEqual(
            gapRowIDs,
            [.entry(.message("a-1"), occurrence: 0), .interiorGap, .entry(.message("a-2"), occurrence: 0)],
            "Interior gap divider must be inserted at history.interiorGapIndex between a-1 and a-2"
        )
        XCTAssertEqual(tr("history_interior_gap_retry"), "部分消息未加载 · 重试")

        let chatPane = ChatPane(model: model)
        let (paneHost, paneWindow) = fixture(chatPane, size: CGSize(width: 440, height: 360))
        paneWindow.isReleasedWhenClosed = false
        paneWindow.orderBack(nil)
        defer { paneWindow.contentView = nil }
        try await waitForLayout(paneHost) {
            paneHost.layoutSubtreeIfNeeded()
            return self.descendants(of: paneHost, matching: NSScrollView.self).first?.documentView?.bounds.height ?? 0 > 100
        }
        chatPane.retryInteriorGapHistory()
        for _ in 0..<20 {
            if syncCore.retryHistoryCalls > 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(syncCore.retryHistoryCalls, 1)
    }

    @MainActor
    func testGeneratedImageAndSelectedTextRenderAsWorkspacePages() async throws {
        let gradient = try XCTUnwrap(CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [NSColor(srgbRed: 0.08, green: 0.18, blue: 0.32, alpha: 1).cgColor,
                     NSColor(srgbRed: 0.19, green: 0.67, blue: 0.63, alpha: 1).cgColor] as CFArray,
            locations: [0, 1]
        ))
        let context = try XCTUnwrap(CGContext(data: nil, width: 960, height: 540, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.drawLinearGradient(gradient, start: CGPoint(x: 480, y: 540), end: CGPoint(x: 480, y: 0), options: [])
        context.setFillColor(NSColor(srgbRed: 0.85, green: 0.96, blue: 0.91, alpha: 1).cgColor)
        context.fillEllipse(in: CGRect(x: 623, y: 295, width: 113, height: 113))
        context.beginPath()
        context.addLines(between: [.zero, CGPoint(x: 0, y: 158), CGPoint(x: 261, y: 298), CGPoint(x: 438, y: 172),
                                   CGPoint(x: 675, y: 238), CGPoint(x: 960, y: 147), CGPoint(x: 960, y: 0)])
        context.closePath()
        context.setFillColor(NSColor(srgbRed: 0.08, green: 0.23, blue: 0.31, alpha: 1).cgColor)
        context.fillPath()
        let image = try XCTUnwrap(context.makeImage())
        let bytes = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let core = ChatAttachmentCoreFixture(generated: bytes)
        let base = try KiteCore(secretStore: ChatParitySecrets(), observer: ChatParityObserver())
        var snapshot = try base.snapshot()
        snapshot.selectedHost = "fixture-host"
        snapshot.conversationContext = "fixture-conversation"
        let model = ClientModel(core: core)
        model.accept(snapshot)
        let file = AttachmentInfo(id: String(repeating: "a", count: 64), name: "夜色预览.png", mime: "image/png",
                                  size: UInt64(bytes.count), generatedImage: true)
        let page = ChatAttachmentPreview.page(model: model, file: file, target: model.destination)
        XCTAssertEqual(page.title, file.name)
        let width = try XCTUnwrap(page.preferredWidth)
        let (imageHost, imageWindow) = fixture(WorkspaceDetailPage(title: page.title, onBack: {}) {
            page.content
        }, size: CGSize(width: width, height: 520))
        defer { imageWindow.contentView = nil }
        try await waitForLayout(imageHost) { !self.descendants(of: imageHost, matching: NSScrollView.self).isEmpty }
        XCTAssertTrue(imageWindow.sheets.isEmpty)
        try savePNG(imageHost, as: "chat-image-reading-page")

        let sample = """
        本地检查报告

        检查内容包含代码复制、图像查看和表格滚动。
        可以通过鼠标选择任意一段，或直接复制全文。

        run --mode fixture --format json
        """
        let (textHost, textWindow) = fixture(WorkspaceDetailPage(title: tr("chat_select_text"), onBack: {}) {
            ChatTextSelectionView(text: sample)
        }, size: CGSize(width: 468, height: 440))
        defer { textWindow.contentView = nil }
        try await waitForLayout(textHost) {
            self.descendants(of: textHost, matching: NSTextView.self).contains { $0.string == sample }
        }
        XCTAssertTrue(textWindow.sheets.isEmpty)
        try savePNG(textHost, as: "chat-text-reading-page")
    }

    @MainActor
    func testDesktopChatLoadsOriginalImagesBeforeOpeningAndReusesThem() async throws {
        let core = ChatAttachmentCoreFixture()
        let base = try KiteCore(secretStore: ChatParitySecrets(), observer: ChatParityObserver())
        var snapshot = try base.snapshot()
        snapshot.selectedHost = "fixture-host"
        snapshot.conversationContext = "fixture-conversation"
        let model = ClientModel(core: core)
        model.accept(snapshot)
        let image = AttachmentInfo(id: String(repeating: "a", count: 64), name: "generated.png", mime: "image/png", size: 1,
                                   generatedImage: true)
        let upload = AttachmentInfo(id: String(repeating: "b", count: 32), name: "uploaded.png", mime: "image/png", size: 1,
                                    generatedImage: false)
        let video = AttachmentInfo(id: String(repeating: "c", count: 32), name: "clip.mp4", mime: "video/mp4", size: 1,
                                   generatedImage: false)
        let content = ChatAttachmentContent(model: model, files: [image, upload, video], context: snapshot.conversationContext)
        let (host, window) = fixture(content, size: CGSize(width: 400, height: 360))
        defer { window.contentView = nil }
        try await waitForLayout(host) { core.generatedCalls > 0 && core.attachmentCalls > 0 }
        XCTAssertEqual(core.thumbnailCalls, 0)

        // Opening either image reuses the bytes downloaded by the desktop grid.
        let generated = try await model.loadChatAttachment(context: snapshot.conversationContext, file: image)
        let uploaded = try await model.loadChatAttachment(context: snapshot.conversationContext, file: upload)
        XCTAssertEqual(generated, Data([1]))
        XCTAssertEqual(uploaded, Data([2]))
        XCTAssertEqual(core.generatedCalls, 1)
        XCTAssertEqual(core.attachmentCalls, 1)
        do {
            _ = try await model.loadChatAttachment(context: "old-conversation", file: image)
            XCTFail("An attachment from a different conversation should be canceled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    @MainActor
    func testLoadChatAttachmentCachesCoalescesAndRetriesAfterFailure() async throws {
        let core = ChatAttachmentCoreFixture(delayNanoseconds: 40_000_000, failAttachmentOnce: true)
        let base = try KiteCore(secretStore: ChatParitySecrets(), observer: ChatParityObserver())
        var snapshot = try base.snapshot()
        snapshot.selectedHost = "fixture-host"
        snapshot.conversationContext = "fixture-conversation"
        let model = ClientModel(core: core)
        model.accept(snapshot)
        let id = String(repeating: "b", count: 32)

        // First attempt fails and must not poison the cache.
        do {
            _ = try await model.loadChatAttachment(context: snapshot.conversationContext, id: id)
            XCTFail("Expected transient attachment failure")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
        XCTAssertEqual(core.attachmentCalls, 1)

        // Concurrent retries coalesce into a single core request.
        async let first = model.loadChatAttachment(context: snapshot.conversationContext, id: id)
        async let second = model.loadChatAttachment(context: snapshot.conversationContext, id: id)
        let (a, b) = try await (first, second)
        XCTAssertEqual(a, Data([2]))
        XCTAssertEqual(b, Data([2]))
        XCTAssertEqual(core.attachmentCalls, 2)

        // Subsequent reads hit the in-memory cache without another core request.
        let cached = try await model.loadChatAttachment(context: snapshot.conversationContext, id: id)
        XCTAssertEqual(cached, Data([2]))
        XCTAssertEqual(core.attachmentCalls, 2)
    }

    private func parsedTable(_ source: String) throws -> ChatMarkdownTableData {
        let document = ChatMarkdownDocument(source: source, allowsAttachmentLinks: true)
        let block = try XCTUnwrap(document.blocks.first { if case .table = $0.kind { true } else { false } })
        guard case .table(let columns) = block.kind else { throw CocoaError(.fileReadCorruptFile) }
        return ChatMarkdownTableData(columns: columns, rows: block.children)
    }

    private func item(_ id: String, role: ItemRole, source: String) -> ItemInfo {
        ItemInfo(id: id, role: role, blocks: [.text(text: source)], intermediate: false, origin: nil)
    }

    @MainActor
    private func fixture<Content: View>(_ content: Content, size: CGSize) -> (NSView, NSWindow) {
        let hosting = NSHostingView(rootView: content.background(Color(nsColor: .windowBackgroundColor)).preferredColorScheme(.dark))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = hosting
        return (hosting, window)
    }

    @MainActor
    private func descendants<T: NSView>(of view: NSView, matching: T.Type) -> [T] {
        let matchingView = (view as? T).map { [$0] } ?? []
        return matchingView + view.subviews.flatMap { descendants(of: $0, matching: matching) }
    }

    @MainActor
    private func accessibilityElement(_ id: String, in source: Any) -> AnyObject? {
        var visited: Set<ObjectIdentifier> = []
        func walk(_ node: Any) -> AnyObject? {
            let obj = node as AnyObject
            guard visited.insert(ObjectIdentifier(obj)).inserted else { return nil }
            if let proto = node as? NSAccessibilityProtocol {
                if proto.accessibilityIdentifier() == id { return obj }
                for child in proto.accessibilityChildren() ?? [] {
                    if let found = walk(child) { return found }
                }
            }
            if let elem = node as? NSAccessibilityElement {
                if elem.accessibilityIdentifier() == id { return elem }
                for child in elem.accessibilityChildren() ?? [] {
                    if let found = walk(child) { return found }
                }
            }
            if let view = node as? NSView {
                for sub in view.subviews {
                    if let found = walk(sub) { return found }
                }
            }
            return nil
        }
        return walk(source)
    }

    @MainActor
    private func collectAccessibilityStrings(in root: Any) -> [String] {
        var out: [String] = []
        var visited: Set<ObjectIdentifier> = []
        func walk(_ node: Any) {
            let obj = node as AnyObject
            guard visited.insert(ObjectIdentifier(obj)).inserted else { return }
            if let field = node as? NSTextField, !field.stringValue.isEmpty {
                out.append(field.stringValue)
            }
            if let textView = node as? NSTextView, !textView.string.isEmpty {
                out.append(textView.string)
            }
            if let proto = node as? NSAccessibilityProtocol {
                if let v = proto.accessibilityValue() as? String, !v.isEmpty { out.append(v) }
                if let t = proto.accessibilityTitle(), !t.isEmpty { out.append(t) }
                if let l = proto.accessibilityLabel(), !l.isEmpty { out.append(l) }
                for child in proto.accessibilityChildren() ?? [] { walk(child) }
            }
            if let elem = node as? NSAccessibilityElement {
                if let v = elem.accessibilityValue() as? String, !v.isEmpty { out.append(v) }
                if let t = elem.accessibilityTitle(), !t.isEmpty { out.append(t) }
                if let l = elem.accessibilityLabel(), !l.isEmpty { out.append(l) }
                for child in elem.accessibilityChildren() ?? [] { walk(child) }
            }
            if let view = node as? NSView {
                for sub in view.subviews { walk(sub) }
            }
        }
        walk(root)
        return out
    }

    @MainActor
    private func savePNG(_ view: NSView, as name: String) throws {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/presentation", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("\(name).png"), options: .atomic)
    }
}

private final class ChatAttachmentCoreFixture: KiteCore, @unchecked Sendable {
    private let lock = NSLock()
    private let generated: Data
    private let delayNanoseconds: UInt64
    private var failAttachmentOnce: Bool
    private var attachmentCallCount = 0
    private var generatedCallCount = 0
    private var thumbnailCallCount = 0

    init(generated: Data = Data([1]), delayNanoseconds: UInt64 = 0, failAttachmentOnce: Bool = false) {
        self.generated = generated
        self.delayNanoseconds = delayNanoseconds
        self.failAttachmentOnce = failAttachmentOnce
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("The attachment fixture uses a handle-less Core") }

    var attachmentCalls: Int { lock.withLock { attachmentCallCount } }
    var generatedCalls: Int { lock.withLock { generatedCallCount } }
    var thumbnailCalls: Int { lock.withLock { thumbnailCallCount } }

    override func chatThumbnail(context: String, id: String) async throws -> Data {
        XCTAssertEqual(context, "fixture-conversation")
        lock.withLock { thumbnailCallCount += 1 }
        return Data([3])
    }

    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        ConversationDeltaInfo(context: context, revision: revision, reset: false, edits: [])
    }
    override func notifications() -> [AgentNoticeInfo] { [] }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}

    override func chatImage(context: String, id: String) async throws -> Data {
        XCTAssertEqual(context, "fixture-conversation")
        XCTAssertEqual(id, String(repeating: "a", count: 64))
        lock.withLock { generatedCallCount += 1 }
        return generated
    }

    override func chatAttachment(context: String, id: String) async throws -> Data {
        XCTAssertEqual(context, "fixture-conversation")
        XCTAssertEqual(id, String(repeating: "b", count: 32))
        let shouldFail = lock.withLock { () -> Bool in
            attachmentCallCount += 1
            if failAttachmentOnce {
                failAttachmentOnce = false
                return true
            }
            return false
        }
        if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
        if shouldFail {
            throw NSError(domain: "KiteTest", code: 1)
        }
        return Data([2])
    }
}

private final class ChatParitySecrets: SecretStore {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws { throw SecretStoreError.Failure(details: "The fixture creates no identity") }
}

private final class ConversationSyncRetryFixture: KiteCore, @unchecked Sendable {
    private let lock = NSLock()
    private var currentSnapshot: CoreSnapshot
    private let itemsByContext: [String: [ItemInfo]]
    private var mismatchContexts: Set<String> = []
    private var invalidEditContexts: Set<String> = []
    private var retryCalls = 0

    init(snapshot: CoreSnapshot, itemsByContext: [String: [ItemInfo]]) {
        self.currentSnapshot = snapshot
        self.itemsByContext = itemsByContext
        super.init(noHandle: .init())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("Handle-less fixture") }

    var retryHistoryCalls: Int { lock.withLock { retryCalls } }
    func setSnapshot(_ snap: CoreSnapshot) { lock.withLock { currentSnapshot = snap } }
    func injectContextMismatchOnce(for context: String) { lock.withLock { _ = mismatchContexts.insert(context) } }
    func injectInvalidEditOnce(for context: String) { lock.withLock { _ = invalidEditContexts.insert(context) } }

    override func snapshot() throws -> CoreSnapshot { lock.withLock { currentSnapshot } }
    override func notifications() -> [AgentNoticeInfo] { [] }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}

    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        lock.withLock {
            let resolvedContext = context.isEmpty ? currentSnapshot.conversationContext : context
            if mismatchContexts.remove(resolvedContext) != nil {
                return ConversationDeltaInfo(context: "stale-other-context", revision: 99, reset: true, edits: [])
            }
            if invalidEditContexts.remove(resolvedContext) != nil {
                return ConversationDeltaInfo(
                    context: resolvedContext,
                    revision: 1,
                    reset: false,
                    edits: [ConversationEditInfo(at: 999, remove: 5, items: [])]
                )
            }
            let items = itemsByContext[resolvedContext] ?? []
            return ConversationDeltaInfo(
                context: resolvedContext,
                revision: currentSnapshot.conversationRevision,
                reset: true,
                edits: items.isEmpty ? [] : [ConversationEditInfo(at: 0, remove: 0, items: items)]
            )
        }
    }

    override func retryHistory() async throws {
        lock.withLock { retryCalls += 1 }
    }
}

private final class ChatParityObserver: CoreObserver {
    func stateChanged(snapshot: CoreSnapshot) {}
}
