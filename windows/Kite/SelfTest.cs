using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace Kite;

internal static class SelfTest
{
    public static int RunUi(string output)
    {
        string directory = Path.Combine(Path.GetTempPath(), "kite-ui-test-" + Guid.NewGuid().ToString("N"));
        var app = new Application();
        Ui.Configure(app);
        RenderOptions.ProcessRenderMode = System.Windows.Interop.RenderMode.SoftwareOnly;
        app.DispatcherUnhandledException += (_, e) => { Console.Error.WriteLine(e.Exception); e.Handled = true; app.Shutdown(1); };
        var window = new MainWindow(directory, restoreConnections: false);
        window.ContentRendered += async (_, _) =>
        {
            try
            {
                for (int n = 0; n < 100 && !window.IsCoreInitialized; ++n) await Task.Delay(100);
                Check(window.IsCoreInitialized, "WPF window initialization failed");
                await Task.Delay(200);
                CaptureWindowWithOverlay(window, output);
                app.Shutdown(0);
            }
            catch (Exception error) { Console.Error.WriteLine(error); app.Shutdown(1); }
        };
        try { return app.Run(window); }
        finally { try { if (Directory.Exists(directory)) Directory.Delete(directory, true); } catch (IOException) { } }
    }

    /// <summary>
    /// Renders deterministic, isolated synthetic populated WPF workspace acceptance screenshots into
    /// <paramref name="outputDir"/> (chat+rail, turn hover preview, More menu, and Session Info popover).
    /// </summary>
    public static int RunUiAcceptance(string outputDir)
    {
        string directory = Path.Combine(Path.GetTempPath(), "kite-ui-acceptance-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(outputDir);
        var app = new Application();
        Ui.Configure(app);
        RenderOptions.ProcessRenderMode = System.Windows.Interop.RenderMode.SoftwareOnly;
        app.DispatcherUnhandledException += (_, e) => { Console.Error.WriteLine(e.Exception); e.Handled = true; app.Shutdown(1); };
        var window = new MainWindow(directory, restoreConnections: false, syntheticAcceptanceMode: true);
        window.ContentRendered += async (_, _) =>
        {
            try
            {
                await Task.Delay(120);
                long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                using var snapshotDoc = JsonDocument.Parse(BuildAcceptanceSnapshotJson(nowMs));
                using var deltaDoc = JsonDocument.Parse(BuildAcceptanceConversationDeltaJson());
                var notices = BuildAcceptanceNotices(nowMs);

                window.ApplySyntheticAcceptanceFixture(
                    snapshotDoc.RootElement,
                    deltaDoc.RootElement,
                    notices,
                    bookmarkedTurnIds: ["t3", "t6"],
                    draftText: "继续核对 400px 窄窗下轮次轨道的隐藏滞回与预览卡片动效");

                await Task.Delay(250);
                window.UpdateLayout();

                var railGeom = window.TurnRail.CurrentGeometry;
                Check(window.ActualWidth >= 680 && window.ActualHeight >= 520, $"Unexpected window bounds: {window.ActualWidth}x{window.ActualHeight}");
                Check(window.TurnRail.Visibility == Visibility.Visible && railGeom.RailVisible, "Turn rail must be visible in populated acceptance view");
                Check(railGeom.RailClearance >= TurnRailGeometry.RailGap - 0.1, $"Turn rail clearance violated: {railGeom.RailClearance}");

                // 1. Populated workspace: session list + chat bubbles + header + right-side turn rail
                string chatRailPath = Path.Combine(outputDir, "windows-ui-chat-rail.png");
                CaptureWindowWithOverlay(window, chatRailPath);

                // 2. Turn rail hover preview card anchored to bookmarked tick #6
                window.TurnRail.ShowAcceptanceHoverPreview("t6");
                await Task.Delay(150);
                Check(window.TurnRail.IsPreviewOpen, "Turn hover preview failed to open in acceptance capture");
                string turnHoverPath = Path.Combine(outputDir, "windows-ui-turn-hover.png");
                CaptureWindowWithOverlay(window, turnHoverPath);
                window.TurnRail.DismissPreviewImmediate();
                await Task.Delay(80);

                // 3. Populated chat with 3-group More menu open
                var moreMenu = window.OpenMainChatMoreMenuForAcceptance(out var moreAnchor);
                await Task.Delay(180);
                Check(moreMenu.IsOpen && moreMenu.Items.Count >= 6, $"More menu failed to open (open={moreMenu.IsOpen}, items={moreMenu.Items.Count})");
                string moreMenuPath = Path.Combine(outputDir, "windows-ui-more-menu.png");
                CaptureWindowWithOverlay(window, moreMenuPath, overlayVisual: moreMenu, anchor: moreAnchor, alignRight: true, verticalOffset: 4);
                moreMenu.IsOpen = false;
                await Task.Delay(80);

                // 4. Title-click Session Info popover
                window.OpenSessionInfoPopoverForAcceptance(out var titleAnchor, out var infoBorder);
                await Task.Delay(180);
                Check(infoBorder.ActualWidth >= 280 && infoBorder.ActualHeight >= 100, $"Session Info popover failed to measure ({infoBorder.ActualWidth}x{infoBorder.ActualHeight})");
                string sessionInfoPath = Path.Combine(outputDir, "windows-ui-session-info.png");
                CaptureWindowWithOverlay(window, sessionInfoPath, overlayVisual: infoBorder, anchor: titleAnchor, alignRight: false, verticalOffset: 6);
                window.CloseSessionInfoPopoverForAcceptance();

                foreach (string file in new[] { chatRailPath, turnHoverPath, moreMenuPath, sessionInfoPath })
                {
                    var fi = new FileInfo(file);
                    Check(fi.Exists && fi.Length > 1024, $"Acceptance capture missing or too small: {file}");
                }
                Console.WriteLine($"PASS: Windows UI acceptance captures written to {outputDir}");
                app.Shutdown(0);
            }
            catch (Exception error)
            {
                Console.Error.WriteLine(error);
                app.Shutdown(1);
            }
        };
        try { return app.Run(window); }
        finally { try { if (Directory.Exists(directory)) Directory.Delete(directory, true); } catch (IOException) { } }
    }

    private static void CaptureWindowWithOverlay(
        Window window,
        string outputPath,
        FrameworkElement? overlayVisual = null,
        FrameworkElement? anchor = null,
        bool alignRight = false,
        double verticalOffset = 6)
    {
        window.UpdateLayout();
        int width = Math.Max(1, (int)Math.Ceiling(window.ActualWidth));
        int height = Math.Max(1, (int)Math.Ceiling(window.ActualHeight));

        var rootBitmap = new RenderTargetBitmap(width, height, 96, 96, PixelFormats.Pbgra32);
        rootBitmap.Render(window);

        if (overlayVisual is not null)
        {
            overlayVisual.UpdateLayout();
            double ow = overlayVisual.ActualWidth > 0 ? overlayVisual.ActualWidth : overlayVisual.DesiredSize.Width;
            double oh = overlayVisual.ActualHeight > 0 ? overlayVisual.ActualHeight : overlayVisual.DesiredSize.Height;
            if (ow > 0 && oh > 0)
            {
                Point pos;
                bool usedAnchorFallback = true;
                if (PresentationSource.FromVisual(overlayVisual) is not null
                    && PresentationSource.FromVisual(window) is { CompositionTarget: not null } winSource)
                {
                    var screenDelta = overlayVisual.PointToScreen(new Point(0, 0)) - window.PointToScreen(new Point(0, 0));
                    var mapped = winSource.CompositionTarget.TransformFromDevice.Transform(new Point(screenDelta.X, screenDelta.Y));
                    if (mapped.X >= 0 && mapped.Y >= 0 && mapped.X + ow <= width + 4 && mapped.Y + oh <= height + 4)
                    {
                        pos = new Point(Math.Clamp(mapped.X, 8, Math.Max(8, width - ow - 8)), Math.Clamp(mapped.Y, 8, Math.Max(8, height - oh - 8)));
                        usedAnchorFallback = false;
                    }
                    else
                    {
                        pos = default;
                    }
                }
                else
                {
                    pos = default;
                }

                if (usedAnchorFallback)
                {
                    if (anchor is not null)
                    {
                        var anchorTopLeft = anchor.TranslatePoint(new Point(0, 0), window);
                        double x = alignRight ? (anchorTopLeft.X + anchor.ActualWidth - ow) : anchorTopLeft.X;
                        double y = anchorTopLeft.Y + anchor.ActualHeight + verticalOffset;
                        pos = new Point(Math.Clamp(x, 8, Math.Max(8, width - ow - 8)), Math.Clamp(y, 8, Math.Max(8, height - oh - 8)));
                    }
                    else
                    {
                        pos = new Point(16, 60);
                    }
                }

                var overlayDrawing = new DrawingVisual();
                using (var dc = overlayDrawing.RenderOpen())
                {
                    dc.DrawRectangle(
                        new VisualBrush(overlayVisual) { Stretch = Stretch.None, AlignmentX = AlignmentX.Left, AlignmentY = AlignmentY.Top },
                        null,
                        new Rect(0, 0, ow, oh));
                }
                var overlayBitmap = new RenderTargetBitmap(
                    Math.Max(1, (int)Math.Ceiling(ow)),
                    Math.Max(1, (int)Math.Ceiling(oh)),
                    96,
                    96,
                    PixelFormats.Pbgra32);
                overlayBitmap.Render(overlayDrawing);

                var composed = new DrawingVisual();
                using (var dc = composed.RenderOpen())
                {
                    dc.DrawImage(rootBitmap, new Rect(0, 0, width, height));
                    var shadowBrush = new SolidColorBrush(Color.FromArgb(90, 0, 0, 0));
                    shadowBrush.Freeze();
                    dc.DrawRoundedRectangle(shadowBrush, null, new Rect(pos.X + 2, pos.Y + 6, ow, oh), 10, 10);
                    dc.DrawImage(overlayBitmap, new Rect(pos.X, pos.Y, ow, oh));
                }
                var finalBitmap = new RenderTargetBitmap(width, height, 96, 96, PixelFormats.Pbgra32);
                finalBitmap.Render(composed);
                SavePng(finalBitmap, outputPath);
                return;
            }
        }

        SavePng(rootBitmap, outputPath);
    }

    private static void SavePng(BitmapSource bitmap, string outputPath)
    {
        var png = new PngBitmapEncoder();
        png.Frames.Add(BitmapFrame.Create(bitmap));
        using var file = File.Create(outputPath);
        png.Save(file);
    }

    private static IReadOnlyList<InboxNotice> BuildAcceptanceNotices(long nowMs) =>
    [
        new InboxNotice(
            Id: "h-prod/n1",
            HostId: "h-prod",
            HostLabel: "wen-h255",
            SessionId: "s-approval",
            Title: "发布前数据库迁移审批",
            Kind: "Attention",
            CreatedMs: nowMs - 300_000,
            Read: false,
            Alerted: true,
            Command: "prisma migrate deploy",
            Cwd: "/work/kite",
            Question: ""),
        new InboxNotice(
            Id: "h-mac/n2",
            HostId: "h-mac",
            HostLabel: "wen-mini",
            SessionId: "s-question",
            Title: "设计 Android 原生表单 Sheet",
            Kind: "Question",
            CreatedMs: nowMs - 840_000,
            Read: false,
            Alerted: true,
            Command: "",
            Cwd: "/work/kite",
            Question: "是否保留仓库搜索框自动聚焦？"),
    ];

    private static string BuildAcceptanceSnapshotJson(long nowMs)
    {
        long t2m = nowMs - 120_000;
        long t5m = nowMs - 300_000;
        long t14m = nowMs - 840_000;
        long t18m = nowMs - 1_080_000;
        long t1h = nowMs - 3_600_000;
        long t3h = nowMs - 10_800_000;

        return $$"""
        {
          "initialized": true,
          "revision": 42,
          "notification_revision": 3,
          "device_id": "win-acceptance-device",
          "selected_host": "h-prod",
          "selected_agent": "agent-active",
          "selected_session": "s-active",
          "connection": "Connected",
          "terminal_backend": "HerdrCore",
          "response_phase": "Idle",
          "agent_pause": "Running",
          "agent_output": "kite-agent ready on wen-h255\n",
          "conversation_context": "h-prod/s-active",
          "conversation_revision": 12,
          "workspace_session_sort": "Newest",
          "history": { "loading": false, "failed": false, "has_older": true, "details": "" },
          "desktop": { "status": "Idle", "takeover": false, "width": 0, "height": 0, "source_width": 0, "source_height": 0 },
          "pending_action_count": 1,
          "unread_count": 2,
          "pending_actions": [
            {
              "host_id": "h-prod",
              "host_label": "wen-h255",
              "session_id": "s-approval",
              "session_title": "发布前数据库迁移审批",
              "provider": "antigravity",
              "kind": "Approval",
              "summary": "prisma migrate deploy",
              "updated_ms": {{t5m}}
            }
          ],
          "hosts": [
            { "id": "h-prod", "host": "wen-h255", "port": 22, "username": "wenshiqi", "desktop_port": 47990 },
            { "id": "h-mac", "host": "wen-mini", "port": 22, "username": "wenshiqi", "desktop_port": 47990 }
          ],
          "providers": [
            { "id": "codex", "name": "Codex", "terminal": true, "skills": true, "attachments": true },
            { "id": "antigravity", "name": "Antigravity", "terminal": false, "skills": true, "attachments": true },
            { "id": "claude", "name": "Claude", "terminal": true, "skills": true, "attachments": true },
            { "id": "pi", "name": "Pi", "terminal": true, "skills": false, "attachments": true }
          ],
          "agents": [
            { "id": "agent-active", "agent": "codex", "can_pause": true }
          ],
          "composer": {
            "ready": true,
            "model": "gpt-5.4",
            "effort": "medium",
            "models": [
              { "model": "gpt-5.4", "name": "GPT-5.4", "efforts": ["low", "medium", "high"], "default_effort": "medium" },
              { "model": "claude-sonnet-4-6", "name": "Claude Sonnet 4.6", "efforts": ["low", "medium", "high"], "default_effort": "medium" }
            ],
            "settings": [
              {
                "id": "service_tier",
                "name": "速度",
                "current_value": "standard",
                "options": [
                  { "value": "standard", "name": "标准" },
                  { "value": "fast", "name": "快速" }
                ]
              }
            ],
            "uploads": [],
            "skills": { "loaded": true, "loading": false, "available": [], "selected": [] },
            "usage": { "status": "Ready", "plan": "pro", "buckets": [] }
          },
          "workspace_session_order": [
            { "host_id": "h-prod", "session_id": "s-active" },
            { "host_id": "h-prod", "session_id": "s-approval" },
            { "host_id": "h-mac", "session_id": "s-question" },
            { "host_id": "h-mac", "session_id": "s-running" },
            { "host_id": "h-prod", "session_id": "s-failed" },
            { "host_id": "h-mac", "session_id": "s-done" }
          ],
          "sessions": [
            {
              "id": "s-active",
              "provider": "codex",
              "title": "客户端 UI 与交互规范重构",
              "preview": "已完成右侧轮次轨道零遮挡几何验收，准备更新三端说明。",
              "cwd": "/work/kite-wt",
              "archived": false,
              "updated_ms": {{t2m}},
              "agent_id": "agent-active",
              "status": "done",
              "git_workspace": {
                "repo_name": "Kite",
                "repo_root": "/work/kite",
                "branch": "feat/client-ui-interaction-refinement",
                "linked": true,
                "write_locked": true
              },
              "delegation_policy": "auto",
              "inherited_from_parent": true,
              "handoff_origin": {
                "from_host_id": "h-mac",
                "from_machine": "wen-mini",
                "from_session_id": "s-done",
                "from_provider": "antigravity",
                "from_title": "统一视觉设计规范审查",
                "handed_off_at_ms": {{t3h}}
              },
              "subagents": [
                { "id": "sub-1", "name": "验证 Windows 轨道几何", "provider": "codex", "machine": "wen-h255", "status": "working" },
                { "id": "sub-2", "name": "核对三端文案一致性", "provider": "claude", "machine": "wen-mini", "status": "done" }
              ]
            },
            {
              "id": "s-approval",
              "provider": "antigravity",
              "title": "发布前数据库迁移审批",
              "preview": "等待确认执行 prisma migrate deploy",
              "cwd": "/work/kite",
              "archived": false,
              "updated_ms": {{t5m}},
              "status": "blocked"
            },
            {
              "id": "s-failed",
              "provider": "pi",
              "title": "Windows MinGW 交叉编译排查",
              "preview": "链接阶段缺少 libstdc++ 静态库",
              "cwd": "/work/kite",
              "archived": false,
              "updated_ms": {{t1h}},
              "status": "failed"
            }
          ],
          "host_connections": [
            {
              "host_id": "h-prod",
              "connection": "Connected",
              "terminal_backend": "HerdrCore",
              "providers": [
                { "id": "codex" }, { "id": "antigravity" }, { "id": "pi" }
              ],
              "sessions": [
                {
                  "id": "s-active",
                  "provider": "codex",
                  "title": "客户端 UI 与交互规范重构",
                  "preview": "已完成右侧轮次轨道零遮挡几何验收，准备更新三端说明。",
                  "cwd": "/work/kite-wt",
                  "archived": false,
                  "updated_ms": {{t2m}},
                  "agent_id": "agent-active",
                  "status": "done",
                  "git_workspace": {
                    "repo_name": "Kite",
                    "repo_root": "/work/kite",
                    "branch": "feat/client-ui-interaction-refinement",
                    "linked": true,
                    "write_locked": true
                  },
                  "delegation_policy": "auto",
                  "inherited_from_parent": true,
                  "handoff_origin": {
                    "from_host_id": "h-mac",
                    "from_machine": "wen-mini",
                    "from_session_id": "s-done",
                    "from_provider": "antigravity",
                    "from_title": "统一视觉设计规范审查",
                    "handed_off_at_ms": {{t3h}}
                  },
                  "subagents": [
                    { "id": "sub-1", "name": "验证 Windows 轨道几何", "provider": "codex", "machine": "wen-h255", "status": "working" },
                    { "id": "sub-2", "name": "核对三端文案一致性", "provider": "claude", "machine": "wen-mini", "status": "done" }
                  ]
                },
                {
                  "id": "s-approval",
                  "provider": "antigravity",
                  "title": "发布前数据库迁移审批",
                  "preview": "等待确认执行 prisma migrate deploy",
                  "cwd": "/work/kite",
                  "archived": false,
                  "updated_ms": {{t5m}},
                  "status": "blocked"
                },
                {
                  "id": "s-failed",
                  "provider": "pi",
                  "title": "Windows MinGW 交叉编译排查",
                  "preview": "链接阶段缺少 libstdc++ 静态库",
                  "cwd": "/work/kite",
                  "archived": false,
                  "updated_ms": {{t1h}},
                  "status": "failed"
                }
              ]
            },
            {
              "host_id": "h-mac",
              "connection": "Connected",
              "terminal_backend": "HerdrCore",
              "providers": [
                { "id": "claude" }, { "id": "codex" }
              ],
              "sessions": [
                {
                  "id": "s-question",
                  "provider": "claude",
                  "title": "设计 Android 原生表单 Sheet",
                  "preview": "是否保留仓库搜索框自动聚焦？",
                  "cwd": "/work/kite",
                  "archived": false,
                  "updated_ms": {{t14m}},
                  "status": "question"
                },
                {
                  "id": "s-running",
                  "provider": "codex",
                  "title": "macOS 灵动岛快捷键回归测试",
                  "preview": "正在运行 xcodebuild test 套件...",
                  "cwd": "/work/kite",
                  "archived": false,
                  "updated_ms": {{t18m}},
                  "status": "working"
                },
                {
                  "id": "s-done",
                  "provider": "claude",
                  "title": "重构聊天记录分页游标校验",
                  "preview": "全部 45 个单元测试已通过。",
                  "cwd": "/work/kite",
                  "archived": false,
                  "updated_ms": {{t3h}},
                  "status": "done"
                }
              ]
            }
          ]
        }
        """;
    }

    private static string BuildAcceptanceConversationDeltaJson() => """
        {
          "context": "h-prod/s-active",
          "revision": 12,
          "reset": true,
          "edits": [
            {
              "at": 0,
              "remove": 0,
              "items": [
                {
                  "id": "global-0",
                  "role": "User",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "# AGENTS.md instructions\n\n<INSTRUCTIONS>\nFollow Kite client interaction specification.\n</INSTRUCTIONS>" } }
                  ]
                },
                {
                  "id": "t1",
                  "role": "User",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "先梳理 Windows 侧边栏会话行的字段规范，去掉多余的元数据标签。" } }
                  ]
                },
                {
                  "id": "a1",
                  "role": "Assistant",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "已按 §2.1 与 §2.2 收敛为固定双行 52 DIP 无边框布局：左侧仅保留 28×28 Harness 图标与状态点，第一行展示纯净标题和相对时间，第二行按需展示异常状态与摘要。" } }
                  ]
                },
                {
                  "id": "t2",
                  "role": "User",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "顶栏右侧动作区与「更多」菜单如何控制密度？" } }
                  ]
                },
                {
                  "id": "a2",
                  "role": "Assistant",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "顶栏固定右起槽位：最右为「更多」，其左常驻「远程桌面」，待处理/未读与关联任务按条件显隐；点击标题打开 320px「会话信息」弹出卡承接分支、工作树、策略与交接来源。" } }
                  ]
                },
                {
                  "id": "t3",
                  "role": "User",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "请确保右侧轮次轨道在 400–1400 DIP 宽度内永远不遮挡消息气泡。" } }
                  ]
                },
                {
                  "id": "a3",
                  "role": "Assistant",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "已引入独立的 44 DIP 右侧预留通道（12px 间距 + 18px 轨道 + 14px 滚动条安全区），保持 rail.minX - content.maxX >= 12，并实现 420/400 宽度的显示滞回。" } }
                  ]
                },
                {
                  "id": "t4",
                  "role": "User",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "悬浮预览卡片的动效与延迟参数怎么处理？" } }
                  ]
                },
                {
                  "id": "a4",
                  "role": "Assistant",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "预览卡通过独立状态机驱动：悬停 120ms 打开、离开 200ms 延迟淡出、已展开时切换相邻刻度零延迟且仅做纵向定位平滑过渡，同时尊重系统 Reduced Motion 设置。" } }
                  ]
                },
                {
                  "id": "t5",
                  "role": "User",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "工具调用展开与远程附件加载需要完全解耦。" } }
                  ]
                },
                {
                  "id": "tool-5",
                  "role": "Tool",
                  "intermediate": false,
                  "blocks": [
                    {
                      "Tool": {
                        "tool": {
                          "name": "dotnet_test",
                          "label": "运行 Windows 逻辑测试套件",
                          "summary": "Kite.LogicTests PASS · 0 Warning(s)",
                          "arguments": "dotnet run --project windows/Tests/Kite.LogicTests.csproj -c Release",
                          "output": "PASS: all presentation, geometry, find and state-machine suites passed.",
                          "complete": true,
                          "failed": false
                        }
                      }
                    }
                  ]
                },
                {
                  "id": "a5",
                  "role": "Assistant",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "工具组外层可按运行/失败状态展开列表，但每条工具调用明细严格默认折叠，仅在用户手动展开时按需拉取 arguments_file_id / output_file_id，初始渲染零网络请求。" } }
                  ]
                },
                {
                  "id": "t6",
                  "role": "User",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "会话内查找与「加载更早并继续」在高并发流式更新下如何避免竞态？" } }
                  ]
                },
                {
                  "id": "a6",
                  "role": "Assistant",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "查找已迁出 WPF UI 线程并在不可变快照上防抖/合并执行；独立维护 userNavigationGeneration 与一次性头插跳转状态，既不被后续用户跳转覆盖，也不被并发尾部流式增量误取消。" } }
                  ]
                },
                {
                  "id": "t7",
                  "role": "User",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "确认一下消息气泡的最大宽度与输入区发送按钮样式。" } }
                  ]
                },
                {
                  "id": "a7",
                  "role": "Assistant",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "助手气泡上限 640 DIP、用户气泡上限 340 DIP 且左侧至少留 15% 空白；输入区右下角统一为 36×36 圆形主按钮，有输入时为橙色发送，运行且空草稿时原地切换为浅蓝方形中断。" } }
                  ]
                },
                {
                  "id": "t8",
                  "role": "User",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "很好，帮我把 Windows 实机验收截图模式和最新回归测试一并收口。" } }
                  ]
                },
                {
                  "id": "a8",
                  "role": "Assistant",
                  "intermediate": false,
                  "blocks": [
                    { "Text": { "text": "已完成四张典型状态实机截图（主对话+轮次轨道、刻度悬浮预览卡、三分组更多菜单、会话信息弹出卡），并补齐全部异步查找与状态机单元测试。所有改动零硬编码中文、零编译警告。" } }
                  ]
                }
              ]
            }
          ]
        }
        """;

    private static void Check(bool condition, string message) { if (!condition) throw new InvalidOperationException(message); }
    public static int Run()
    {
        string directory = Path.Combine(Path.GetTempPath(), "kite-windows-test-" + Guid.NewGuid().ToString("N"));
        try
        {
            Directory.CreateDirectory(directory);
            TestMirror(); TestViewport(); TestAttachmentPreview();
            var vault = new SecretVault(Path.Combine(directory, "secrets"));
            foreach (string secretName in new[] { "ssh-ed25519", "sunshine-identity" })
            {
                Check(vault.Read(secretName) is null, $"missing secret {secretName}");
                byte[] secret = Encoding.UTF8.GetBytes("owned test identity 中文"); vault.Write(secretName, secret);
                Check(vault.Read(secretName)!.SequenceEqual(secret), $"DPAPI round trip {secretName}");
                var secretPath = Path.Combine(directory, "secrets", secretName + ".dpapi");
                Check(!Encoding.UTF8.GetString(File.ReadAllBytes(secretPath)).Contains("owned test identity", StringComparison.Ordinal), "plaintext secret on disk");
                File.WriteAllBytes(secretPath, [1, 2, 3]);
                try { vault.Read(secretName); throw new InvalidOperationException("corruption silently accepted"); } catch (CryptographicException) { }
                Check(File.ReadAllBytes(secretPath).SequenceEqual(new byte[] { 1, 2, 3 }), "corrupt secret overwritten");
            }
            Directory.Delete(Path.Combine(directory, "secrets"), true);
            TestCore(directory).GetAwaiter().GetResult();
            var sshPath = Path.Combine(directory, "secrets", "ssh-ed25519.dpapi");
            File.WriteAllBytes(sshPath, [1, 2, 3]);
            using (var broken = new NativeClient(directory))
            {
                try { broken.Call(new { op = "initialize", data_directory = directory, device_name = "fixture" }).GetAwaiter().GetResult(); throw new InvalidOperationException("corrupt device identity regenerated"); }
                catch (InvalidOperationException e) when (e.Message.Contains("secret read failed", StringComparison.Ordinal)) { }
                Check(File.ReadAllBytes(sshPath).SequenceEqual(new byte[] { 1, 2, 3 }), "corrupt identity overwritten");
            }
            File.WriteAllText(Path.Combine(directory, "passed.txt"), "DPAPI, identity persistence, host management, snapshots, deltas, viewport, attachment preview passed");
            Console.WriteLine("PASS: Windows native client self-test"); return 0;
        }
        catch (Exception error) { Console.Error.WriteLine(error); return 1; }
        finally { try { Directory.Delete(directory, true); } catch (IOException) { } }
    }

    private static void TestAttachmentPreview()
    {
        var file = new ChatAttachmentFile("fixture", "chart.SVG", "application/octet-stream");
        Check(file.Kind == AttachmentPreviewKind.Svg, "generic SVG classification");
        var source = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 80 40'><rect width='80' height='40'/></svg>"u8.ToArray();
        var image = ChatAttachmentPreview.DecodeImage(source, file.Kind);
        Check(image.PixelWidth == 2048 && image.PixelHeight == 1024, "SVG renders at the original aspect ratio");
        Check(NativeClient.RenderAttachmentSvg("broken"u8.ToArray()) is null, "malformed SVG yields no preview");

        var video = new ChatAttachmentFile("fixture", "clip.WEBM", "application/octet-stream");
        Check(video.Kind == AttachmentPreviewKind.Video, "generic WebM classification");
        Check(video.PlaybackExtension([0x1a, 0x45, 0xdf, 0xa3, 0, 0, 0, 0, 0, 0, 0, 0]) == ".webm", "WebM player extension");
        Check(video.PlaybackExtension("#EXTM3U\nexternal-file"u8) is null, "playlist never enters media playback");
    }
    private static async Task TestCore(string directory)
    {
        string key, deviceId;
        using (var core = new NativeClient(directory))
        {
            await core.Call(new { op = "initialize", data_directory = directory, device_name = "isolated Windows fixture" });
            var snapshot = await core.Call(new { op = "snapshot", after_revision = (long?)null });
            key = snapshot.Field("device_key").Text("fingerprint"); Check(key.Length > 0, "identity missing");
            Check(snapshot.Field("device_key").Text("public_key_openssh").StartsWith("ssh-ed25519 ", StringComparison.Ordinal), "public key missing");
            deviceId = snapshot.Text("device_id"); Check(deviceId.Length > 0, "device_id missing");
            var unchanged = await core.Call(new { op = "snapshot", after_revision = snapshot.Number("revision") }); Check(unchanged.ValueKind == JsonValueKind.Null, "unchanged snapshot transmitted");
            var inbox = InboxSnapshotSummary.FromSnapshot(snapshot);
            Check(inbox.PendingActionCount == 0 && inbox.UnreadCount == 0 && inbox.PendingActions.Count == 0, "initial inbox empty");
            Check((await core.GetNotificationsAsync()).Count == 0, "initial notifications empty");
            await core.MarkAllNotificationsReadAsync();
            var controlRoom = await core.GetControlRoomAsync();
            Check(controlRoom.TotalHosts == 0 && controlRoom.ConnectedHosts == 0, "initial control room empty");
            var id = await core.Call(new { op = "save_host", host = new Host("", "fixture.invalid", 22, "fixture", null, null, 47990) });
            await core.Call(new { op = "save_host", host = new Host(id.Text(), "edited.invalid", 2222, "fixture", null, null, 47990) });
            var second = await core.Call(new { op = "save_host", host = new Host("", "other.invalid", 22, "fixture", null, null, 47990) });
            await core.Call(new { op = "select_host", host_id = second.Text() });
            snapshot = await core.Call(new { op = "snapshot", after_revision = (long?)null }); Check(snapshot.Array("hosts").Count() == 2, "hosts not persisted"); Check(snapshot.Text("selected_host") == second.Text(), "host selection");
            Check(snapshot.Array("hosts").Any(h => h.Text("host") == "edited.invalid" && h.Number("port") == 2222), "host edit");
        }
        using (var core = new NativeClient(directory))
        {
            await core.Call(new { op = "initialize", data_directory = directory, device_name = "fixture" });
            var snapshot = await core.Call(new { op = "snapshot", after_revision = (long?)null });
            Check(snapshot.Field("device_key").Text("fingerprint") == key, "device identity changed");
            Check(snapshot.Text("device_id") == deviceId, "device_id changed");
            Check(snapshot.Array("hosts").Count() == 2, "host persistence after restart");
            await core.Call(new { op = "remove_host", host_id = snapshot.Array("hosts").First().Text("id") });
            snapshot = await core.Call(new { op = "snapshot", after_revision = (long?)null }); Check(snapshot.Array("hosts").Count() == 1, "remove host");
        }
    }
    internal static void TestMirror()
    {
        var mirror = new ConversationMirror();
        using (var doc = JsonDocument.Parse("""{"context":"a","revision":3,"reset":true,"edits":[{"at":0,"remove":0,"items":[{"id":"one"},{"id":"two"}]}]}""")) mirror.Apply(doc.RootElement);
        using (var doc = JsonDocument.Parse("""{"context":"a","revision":4,"reset":false,"edits":[{"at":1,"remove":1,"items":[{"id":"edited"}]}]}""")) mirror.Apply(doc.RootElement);
        Check(mirror.Items.Count == 2 && mirror.Items[1].Text("id") == "edited", "conversation replacement");
        using (var doc = JsonDocument.Parse("""{"context":"a","revision":2,"reset":true,"edits":[]}""")) mirror.Apply(doc.RootElement);
        Check(mirror.Items.Count == 2, "stale delta accepted");
        using (var doc = JsonDocument.Parse("""{"context":"a","revision":5,"reset":false,"edits":[{"at":9,"remove":1,"items":[]}]}"""))
        {
            try { mirror.Apply(doc.RootElement); throw new InvalidOperationException("invalid edit accepted"); } catch (InvalidDataException) { }
        }
        Check(mirror.Revision == 4 && mirror.Items.Count == 2, "partial delta mutation");
        using (var doc = JsonDocument.Parse("""{"context":"b","revision":1,"reset":true,"edits":[]}""")) mirror.Apply(doc.RootElement);
        Check(mirror.Context == "b" && mirror.Items.Count == 0, "cross-host transcript leak");
    }
    internal static void TestViewport()
    {
        var viewport = Viewport.Fit(1000, 1000, 1920, 1080);
        Check(viewport.Point(500, 100, 1920, 1080) is null, "letterbox sends remote input");
        Check(viewport.Point(500, 500, 1920, 1080) == (960, 540), "desktop coordinate scale");
        Check(Viewport.Fit(0, 0, 0, 0).Point(0, 0, 0, 0) is null, "zero-size input");
    }
}
