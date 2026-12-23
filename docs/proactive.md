# Kite 主动任务调度

在运行 Outline Auto-Dream 的 Linux 主机上使用 `kite-setup proactive`。默认关闭。先配置一个可信项目，检查计划，再启用执行定时器。计划和审批由中心主机的 CLI 管理，实际工作会话可以在 Kite 中打开。

## 选择执行范围

两档都使用本机 Antigravity 的独立 ACP v2 会话，在新的 Git linked worktree 中实现、提交和验证。原仓库可以继续使用。

| 项目档位 | 验证通过后 | 收尾前的要求 |
| --- | --- | --- |
| `review`（默认） | 留下工作树、分支、提交和会话，进入 `awaiting_approval` | 人工批准该任务的完整提交 SHA |
| `auto` | 进入 `ready` | 下次空闲检查通过后，自动执行项目配置的 `finish` |

两档都会检查提交、工作树和 owner 轮次。收尾仅限项目预先授权的范围，仍须遵守仓库评审和部署规则。审批控制调度器是否发送第二轮指令。**工作树只隔离 Git 改动，`isolated_auto` 使用 provider 的自动工具权限，并不隔离凭据、网络或其他文件。** 准备轮禁止外部写入的约束由执行提示词传达。需要硬性限制时，应在受限账户或隔离主机内运行，只提供该账户可使用的权限。

## 最小配置

需要 GNU timeout、已配置的 Auto-Dream、同一 Outline 的读取权限、本机 Kite Node、ACP v2 网关、本机 loopback peer 和允许自动工具权限的 Antigravity。仓库与新工作树路径均需在工作区白名单中。`kite worktrees list --repo` 可以检查仓库是否可见。使用与调度器同一版本的 `kite-setup` 运行 Auto-Dream。

在中心主机创建 `~/.config/kite/proactive.json`，设为 `0600`。示例将 Kite 的跟进范围限制在调度器测试，收尾只在本地导出补丁。

```json
{
  "local_peer": "t10",
  "activity_peers": ["h255", "mini"],
  "idle_minutes": 30,
  "projects": {
    "kite": {
      "repo_root": "/srv/workspace/Kite",
      "base_ref": "origin/main",
      "mode": "review",
      "scope": "只修复 kite-proactive 的回归并补测试。",
      "check": "cargo test -p kite-proactive",
      "finish": "在工作树内用 git format-patch --stdout origin/main..HEAD 将已验证提交导出到 git rev-parse --git-path review.patch 指定的本地文件。禁止推送。",
      "finish_check": "test -s \"$(git rev-parse --git-path review.patch)\""
    }
  }
}
```

- `local_peer` 使用中心主机自身的 ACP 别名，必须能连到创建工作树的 Node。`activity_peers` 填其他要观测的 ACP 别名，默认空。执行只在中心主机上进行。替换为当地的绝对仓库路径和已存在的基线引用，调度器不会自动 fetch。
- 项目键匹配 Auto-Dream 的 `project_hint` 和 Outline 项目名。默认选择该项目已核实的 `project_state`。可在项目内指定 `"goal_ids": ["milestone-id"]`，只从这些已核实的知识条目选目标。草稿、已废弃、已被取代的条目与索引页不参与。
- `scope` 限定可以做什么。`check` 是提交后必须通过的项目检查。`finish` 是授权收尾目标，例如推送工作分支并创建 PR。`finish_check` 是可选的收尾验收命令，建议为自动档配置能验证最终效果的检查。不要把凭据放进配置。命令须为可在工作树根目录前台执行的单行 shell 表达式。
- `idle_minutes` 为 1 到 1440。每次准备或收尾前，调度器分页查询本机和各观测主机的 ACP 会话。结合 Auto-Dream 最近采到含用户输入的会话更新时间、未归档顶层聊天的状态和更新时间估算是否空闲，排除派生会话和调度器自身。工作中、等待回答或批准、未达到空闲时间、状态不明或主机不可达都会推迟新工作。此信号不覆盖人在其他应用中的活动。人回来时暂停新派发，保留运行中的任务并继续观察。

## 查看和批准

```sh
kite-setup outline auto-dream run --dry-run
kite-setup proactive status
kite-setup proactive tick --dry-run
kite-setup proactive install
```

第一次预览只生成 Auto-Dream 提示，不调用模型或修改计划。等待原有 Auto-Dream 定时器下一次成功归并即可。也可执行 `kite-setup outline auto-dream run`，仍受原冷却时间约束。新目标或变化的目标也能触发归并。模型在同一轮摘要末尾给出候选，部署器在索引同步成功后校验来源并排期。运行报告的 `schedule.tasks` 列出本轮新增的 ID、档位和最早启动时间（UTC），完整任务只在私有计划中展示。

`install` 启用独立的 `kite-proactive.timer`，每两分钟检查一次。它使用安装时的可执行文件路径。需要手动推进一次时用 `kite-setup proactive tick`。加 `--dry-run` 只看队列和空闲判断，不创建工作树、派发或审批。使用自定义 Auto-Dream 状态目录时在各命令末尾加同一个 `--state-dir /absolute/path`。

```sh
kite-setup proactive status
git -C "$WORKTREE" diff "$BASE_SHA" "$REVISION"
kite acp read --peer "$PEER" --session "$SESSION_ID" --turn "$TURN_ID"
kite-setup proactive approve "$ID" "$REVISION"
```

上述变量取自 `status` 的对应任务字段。检查 `task`、`verify`、`project.finish`、实际差异和测试输出。批准只令该提交进入 `ready`，下次空闲才能收尾。不接受时用 `kite-setup proactive reject "$ID"`，工作树和历史保留。运行中的轮次需在 Kite 中接管或显式中断。修改项目配置不会给已排期工作扩大权限，`configuration_matches=false` 的任务暂停派发。

## 核验与恢复

- 一轮最多新增 3 项，最多 12 项未结，保留最近的任务及未结任务，合计上限 128。相同来源与版本去重，优先收尾，其余按最早启动时间、同批建议顺序处理。每次只推进一个会话。没有到期任务时不查询活动或启动模型。
- 调度器在准备和收尾前重新读取 Outline 目标，版本变化或撤回会使任务进入 `superseded`。执行时使用 `--expected-revision`。准备轮必须有新的干净提交，ACP 工具记录必须包含成功执行的 `(<check>) && git rev-parse HEAD` 和对应 SHA。收尾轮需要成功终态、相同 SHA 和成功工具记录。配置了 `finish_check` 时，同样核对命令和 SHA。未配置时无法独立证明外部系统的最终状态。
- `waiting_question` 和 `waiting_approval` 是执行会话自身的交互，需在 Kite 内处理，调度器不会代答。`blocked` 需要查看对应 owner、工作树和 `detail`。响应丢失时只读回同一会话，只有完整输入匹配才继续观察。创建回执丢失时可用 `kite acp list --peer "$PEER" --label "kite/proactive-$ID"` 查询。确认没有活动轮次后可拒绝该项。调度器不自动重发、删除工作树或清除历史。
- 运行报告中 `schedule.outcome` 为 `invalid_plan` 时，表示候选格式或来源不合格，记忆归并仍可成功。记录文件默认为 `~/.local/state/kite/auto-dream/schedule.json`，由文件锁保护并原子写入。
- `kite-setup proactive uninstall` 只停止后续自动检查并移除专用定时器。移走 `proactive.json` 同时关闭后续提案和派发。两者都不会中断已提交给 owner 的轮次。

设计见 [RFC 0043](../rfcs/0043-proactive-schedule.md)。离线验收可运行 `cargo test -p kite-proactive -p kite-setup`，CLI 测试使用临时 Git 仓库以及 Outline、模型、Kite 和 systemd 替身。
