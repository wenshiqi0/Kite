namespace Kite;

internal static partial class SelfTest
{
    internal static IReadOnlyList<InboxNotice> BuildAcceptanceNotices(long nowMs)
    {
        var list = new List<InboxNotice>
        {
            // Selected session notice: verifies open/selected session NEVER renders an unread badge.
            new(
                Id: "h-prod/n-active",
                HostId: "h-prod",
                HostLabel: "wen-h255",
                SessionId: "s-active",
                Title: "客户端 UI 与交互规范重构",
                Kind: "Completed",
                CreatedMs: nowMs - 60_000,
                Read: false,
                Alerted: false,
                Command: "",
                Cwd: "/work/kite-wt",
                Question: ""),
            // 1 unread on s-approval -> renders "1" badge
            new(
                Id: "h-prod/n-approval-1",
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
            // Newest of 12 unread on s-question -> renders "12" badge and middle-truncated .local host cue
            new(
                Id: "h-mac/n-question-1",
                HostId: "h-mac",
                HostLabel: "wenshiqideMac-mini.local",
                SessionId: "s-question",
                Title: "设计 Android 原生表单 Sheet",
                Kind: "Question",
                CreatedMs: nowMs - 480_000,
                Read: false,
                Alerted: true,
                Command: "",
                Cwd: "/work/kite",
                Question: "是否保留仓库搜索框自动聚焦？"),
            // Newest of 105 unread on s-failed -> renders "99+" blue badge alongside red error dot
            new(
                Id: "h-prod/n-failed-1",
                HostId: "h-prod",
                HostLabel: "wen-h255",
                SessionId: "s-failed",
                Title: "Windows MinGW 交叉编译排查",
                Kind: "Failed",
                CreatedMs: nowMs - 600_000,
                Read: false,
                Alerted: true,
                Command: "windows/scripts/build-linux.sh",
                Cwd: "/work/kite",
                Question: ""),
            // Already-read history notice on s-running (verifies 0 unread badge + domain-stripped host in Inbox)
            new(
                Id: "h-mac/n-running-read",
                HostId: "h-mac",
                HostLabel: "wenshiqideMac-mini.local",
                SessionId: "s-running",
                Title: "macOS 灵动岛快捷键回归测试",
                Kind: "Completed",
                CreatedMs: nowMs - 750_000,
                Read: true,
                Alerted: false,
                Command: "",
                Cwd: "/work/kite",
                Question: ""),
            // 3 unread notices on offline host h-offline / s-done -> renders dimmed icon + opaque "3" badge + "离线 · preview" + "gpu-box"
            new(
                Id: "h-offline/n-done-1",
                HostId: "h-offline",
                HostLabel: "gpu-box.ts.net",
                SessionId: "s-done",
                Title: "重构聊天记录分页游标校验",
                Kind: "Completed",
                CreatedMs: nowMs - 900_000,
                Read: false,
                Alerted: false,
                Command: "",
                Cwd: "/work/kite",
                Question: ""),
            new(
                Id: "h-offline/n-done-2",
                HostId: "h-offline",
                HostLabel: "gpu-box.ts.net",
                SessionId: "s-done",
                Title: "重构聊天记录分页游标校验",
                Kind: "Completed",
                CreatedMs: nowMs - 960_000,
                Read: false,
                Alerted: false,
                Command: "",
                Cwd: "/work/kite",
                Question: ""),
            new(
                Id: "h-offline/n-done-3",
                HostId: "h-offline",
                HostLabel: "gpu-box.ts.net",
                SessionId: "s-done",
                Title: "重构聊天记录分页游标校验",
                Kind: "Completed",
                CreatedMs: nowMs - 1_020_000,
                Read: false,
                Alerted: false,
                Command: "",
                Cwd: "/work/kite",
                Question: ""),
        };

        // Add 11 more unread notices for s-question (total 12)
        for (int i = 2; i <= 12; i++)
        {
            list.Add(new(
                Id: $"h-mac/n-question-{i}",
                HostId: "h-mac",
                HostLabel: "wenshiqideMac-mini.local",
                SessionId: "s-question",
                Title: "设计 Android 原生表单 Sheet",
                Kind: "Completed",
                CreatedMs: nowMs - 1_000_000 - i * 10_000L,
                Read: false,
                Alerted: false,
                Command: "",
                Cwd: "/work/kite",
                Question: ""));
        }

        // Add 104 more unread notices for s-failed (total 105 -> "99+")
        for (int i = 2; i <= 105; i++)
        {
            list.Add(new(
                Id: $"h-prod/n-failed-{i}",
                HostId: "h-prod",
                HostLabel: "wen-h255",
                SessionId: "s-failed",
                Title: "Windows MinGW 交叉编译排查",
                Kind: "Failed",
                CreatedMs: nowMs - 2_000_000 - i * 10_000L,
                Read: false,
                Alerted: false,
                Command: "",
                Cwd: "/work/kite",
                Question: ""));
        }

        return list;
    }

    internal static IReadOnlyList<InboxNotice> BuildSingleHostAcceptanceNotices(long nowMs) =>
        BuildAcceptanceNotices(nowMs).Where(n => n.HostId == "h-prod").ToArray();

    /// <summary>Single-host acceptance snapshot (2nd host owns ONLY an archived session -&gt; hostsWithSessions == 1 -&gt; host cue hidden).</summary>
    internal static string BuildSingleHostAcceptanceSnapshotJson(long nowMs)
    {
        long t2m = nowMs - 120_000;
        long t5m = nowMs - 300_000;
        long t1h = nowMs - 3_600_000;
        long t3h = nowMs - 10_800_000;

        return $$"""
        {
          "initialized": true,
          "revision": 43,
          "notification_revision": 4,
          "device_id": "win-acceptance-device",
          "device_key": {
            "fingerprint": "SHA256:acceptance-fixture",
            "public_key_openssh": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAcceptanceFixtureOnly kite-win"
          },
          "host_key_fingerprint": "SHA256:wen-h255-acceptance",
          "selected_host": "h-prod",
          "selected_agent": "agent-active",
          "selected_session": "s-active",
          "connection": "Connected",
          "terminal_backend": "HerdrCore",
          "response_phase": "Idle",
          "agent_pause": "Running",
          "agent_output": "kite-agent ready on wen-h255\n",
          "approval": null,
          "question": null,
          "pending_host_key": null,
          "failure": null,
          "notification_problem": null,
          "conversation_context": "h-prod/s-active",
          "conversation_revision": 12,
          "workspace_session_sort": "Newest",
          "history": { "loading": false, "failed": false, "has_older": true, "details": "" },
          "desktop": { "status": "Idle", "takeover": false, "pin": "", "width": 0, "height": 0, "source_width": 0, "source_height": 0 },
          "control_room": {
            "connected_hosts": 2,
            "total_hosts": 2,
            "working_sessions": 0,
            "blocked_sessions": 1,
            "pending_action_count": 1,
            "unread_count": 107,
            "recommended_host_id": "h-prod",
            "hosts": [
              { "host_id": "h-prod", "host_label": "wen-h255", "address": "wen-h255", "connection": "Connected", "terminal_backend": "HerdrCore" },
              { "host_id": "h-mac", "host_label": "wen-mini", "address": "wen-mini", "connection": "Connected", "terminal_backend": "HerdrCore" }
            ]
          },
          "pending_action_count": 1,
          "unread_total": 107,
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
            { "id": "h-prod", "host": "wen-h255", "port": 22, "username": "wenshiqi", "terminal_path": null, "stream_host": null, "sunshine_port": 47990 },
            { "id": "h-mac", "host": "wen-mini", "port": 22, "username": "wenshiqi", "terminal_path": null, "stream_host": null, "sunshine_port": 47990 }
          ],
          "providers": [
            { "id": "codex", "name": "Codex", "terminal": true, "skills": true, "attachments": true },
            { "id": "antigravity", "name": "Antigravity", "terminal": false, "skills": true, "attachments": true },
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
              { "model": "gpt-5.4", "name": "GPT-5.4", "efforts": ["low", "medium", "high"], "default_effort": "medium" }
            ],
            "settings": [],
            "uploads": [],
            "skills": { "loaded": true, "loading": false, "details": "", "available": [], "selected": [] },
            "usage": { "status": "Ready", "plan": "pro", "buckets": [] }
          },
          "workspace_session_order": [
            { "host_id": "h-prod", "session_id": "s-active" },
            { "host_id": "h-prod", "session_id": "s-approval" },
            { "host_id": "h-prod", "session_id": "s-failed" },
            { "host_id": "h-mac", "session_id": "s-archived-only" }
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
              "unread_count": 1,
              "subagents": []
            },
            {
              "id": "s-approval",
              "provider": "antigravity",
              "title": "发布前数据库迁移审批",
              "preview": "等待确认执行 prisma migrate deploy",
              "cwd": "/work/kite",
              "archived": false,
              "updated_ms": {{t5m}},
              "status": "blocked",
              "unread_count": 1
            },
            {
              "id": "s-failed",
              "provider": "pi",
              "title": "Windows MinGW 交叉编译排查",
              "preview": "链接阶段缺少 libstdc++ 静态库",
              "cwd": "/work/kite",
              "archived": false,
              "updated_ms": {{t1h}},
              "status": "failed",
              "unread_count": 105
            }
          ],
          "host_connections": [
            {
              "host_id": "h-prod",
              "connection": "Connected",
              "terminal_backend": "HerdrCore",
              "providers": [{ "id": "codex" }, { "id": "antigravity" }, { "id": "pi" }],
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
                  "unread_count": 1,
                  "subagents": []
                },
                {
                  "id": "s-approval",
                  "provider": "antigravity",
                  "title": "发布前数据库迁移审批",
                  "preview": "等待确认执行 prisma migrate deploy",
                  "cwd": "/work/kite",
                  "archived": false,
                  "updated_ms": {{t5m}},
                  "status": "blocked",
                  "unread_count": 1
                },
                {
                  "id": "s-failed",
                  "provider": "pi",
                  "title": "Windows MinGW 交叉编译排查",
                  "preview": "链接阶段缺少 libstdc++ 静态库",
                  "cwd": "/work/kite",
                  "archived": false,
                  "updated_ms": {{t1h}},
                  "status": "failed",
                  "unread_count": 105
                }
              ]
            },
            {
              "host_id": "h-mac",
              "connection": "Connected",
              "terminal_backend": "HerdrCore",
              "providers": [{ "id": "claude" }],
              "sessions": [
                {
                  "id": "s-archived-only",
                  "provider": "claude",
                  "title": "已归档历史会话",
                  "preview": "仅归档会话不应激活多主机提示。",
                  "cwd": "/work/kite",
                  "archived": true,
                  "updated_ms": {{t3h}},
                  "status": "done",
                  "unread_count": 0
                }
              ]
            }
          ]
        }
        """;
    }

    internal static string BuildAcceptanceSnapshotJson(long nowMs)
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
          "device_key": {
            "fingerprint": "SHA256:acceptance-fixture",
            "public_key_openssh": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAcceptanceFixtureOnly kite-win"
          },
          "host_key_fingerprint": "SHA256:wen-h255-acceptance",
          "selected_host": "h-prod",
          "selected_agent": "agent-active",
          "selected_session": "s-active",
          "connection": "Connected",
          "terminal_backend": "HerdrCore",
          "response_phase": "Idle",
          "agent_pause": "Running",
          "agent_output": "kite-agent ready on wen-h255\n",
          "approval": null,
          "question": null,
          "pending_host_key": null,
          "failure": null,
          "notification_problem": null,
          "conversation_context": "h-prod/s-active",
          "conversation_revision": 12,
          "workspace_session_sort": "Newest",
          "history": { "loading": false, "failed": false, "has_older": true, "details": "" },
          "desktop": { "status": "Idle", "takeover": false, "pin": "", "width": 0, "height": 0, "source_width": 0, "source_height": 0 },
          "control_room": {
            "connected_hosts": 2,
            "total_hosts": 3,
            "working_sessions": 1,
            "blocked_sessions": 1,
            "pending_action_count": 1,
            "unread_count": 122,
            "recommended_host_id": "h-prod",
            "hosts": [
              { "host_id": "h-prod", "host_label": "wen-h255", "address": "wen-h255", "connection": "Connected", "terminal_backend": "HerdrCore" },
              { "host_id": "h-mac", "host_label": "wenshiqideMac-mini.local", "address": "wenshiqideMac-mini.local", "connection": "Connected", "terminal_backend": "HerdrCore" },
              { "host_id": "h-offline", "host_label": "gpu-box.ts.net", "address": "gpu-box.ts.net", "connection": "Disconnected", "terminal_backend": "HerdrCore" }
            ]
          },
          "pending_action_count": 1,
          "unread_total": 122,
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
            { "id": "h-prod", "host": "wen-h255", "port": 22, "username": "wenshiqi", "terminal_path": null, "stream_host": null, "sunshine_port": 47990 },
            { "id": "h-mac", "host": "wenshiqideMac-mini.local", "port": 22, "username": "wenshiqi", "terminal_path": null, "stream_host": null, "sunshine_port": 47990 },
            { "id": "h-offline", "host": "gpu-box.ts.net", "port": 22, "username": "wenshiqi", "terminal_path": null, "stream_host": null, "sunshine_port": 47990 }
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
            "skills": { "loaded": true, "loading": false, "details": "", "available": [], "selected": [] },
            "usage": { "status": "Ready", "plan": "pro", "buckets": [] }
          },
          "workspace_session_order": [
            { "host_id": "h-prod", "session_id": "s-active" },
            { "host_id": "h-prod", "session_id": "s-approval" },
            { "host_id": "h-mac", "session_id": "s-question" },
            { "host_id": "h-mac", "session_id": "s-running" },
            { "host_id": "h-prod", "session_id": "s-failed" },
            { "host_id": "h-offline", "session_id": "s-done" }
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
              "unread_count": 1,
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
              "status": "blocked",
              "unread_count": 1
            },
            {
              "id": "s-failed",
              "provider": "pi",
              "title": "Windows MinGW 交叉编译排查",
              "preview": "链接阶段缺少 libstdc++ 静态库",
              "cwd": "/work/kite",
              "archived": false,
              "updated_ms": {{t1h}},
              "status": "failed",
              "unread_count": 105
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
                  "unread_count": 1,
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
                  "status": "blocked",
                  "unread_count": 1
                },
                {
                  "id": "s-failed",
                  "provider": "pi",
                  "title": "Windows MinGW 交叉编译排查",
                  "preview": "链接阶段缺少 libstdc++ 静态库",
                  "cwd": "/work/kite",
                  "archived": false,
                  "updated_ms": {{t1h}},
                  "status": "failed",
                  "unread_count": 105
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
                  "status": "question",
                  "unread_count": 12
                },
                {
                  "id": "s-running",
                  "provider": "codex",
                  "title": "macOS 灵动岛快捷键回归测试",
                  "preview": "正在运行 xcodebuild test 套件...",
                  "cwd": "/work/kite",
                  "archived": false,
                  "updated_ms": {{t18m}},
                  "status": "working",
                  "unread_count": 0
                }
              ]
            },
            {
              "host_id": "h-offline",
              "connection": "Disconnected",
              "terminal_backend": "HerdrCore",
              "providers": [
                { "id": "claude" }
              ],
              "sessions": [
                {
                  "id": "s-done",
                  "provider": "claude",
                  "title": "重构聊天记录分页游标校验",
                  "preview": "全部 45 个单元测试已通过。",
                  "cwd": "/work/kite",
                  "archived": false,
                  "updated_ms": {{t3h}},
                  "status": "done",
                  "unread_count": 3
                }
              ]
            }
          ]
        }
        """;
    }

    internal static string BuildAcceptanceConversationDeltaJson() => """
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
                          "kind": "Test",
                          "intent": "运行 Windows 逻辑测试套件",
                          "target": "Kite.LogicTests",
                          "extra_target": null,
                          "target_total": 1,
                          "detail": { "Directory": { "path": "windows/" } },
                          "phase": "Completed",
                          "waits_for": null,
                          "origin_kind": null,
                          "step_total": 0,
                          "hidden": false,
                          "name": "dotnet_test",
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
}
