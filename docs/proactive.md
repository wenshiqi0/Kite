# Kite 主动任务调度

在运行 Outline Auto-Dream 的 Linux 中心主机上使用 `kite-setup proactive`。默认关闭。可以单独启用全局待办和每日提醒，再为需要自动执行的项目指定范围。中心主机的 CLI 管理计划和审批，实际工作会话可以在 Kite 中打开。

## 全局待办与每日提醒

在中心主机创建私有文件 `~/.config/kite/proactive.json`（权限 `0600`）。下面的配置只记录和提醒，没有允许自动执行的仓库。

```json
{
  "local_peer": "t10",
  "activity_peers": ["h255", "mini"],
  "idle_minutes": 30,
  "daily": {
    "start_date": "2026-12-30",
    "extra_peers": ["wen-mac-mini"],
    "utc_offset_minutes": 480,
    "reminder_hour": 9,
    "inbox_session": "0123456789abcdef0123456789abcdef"
  },
  "projects": {}
}
```

1. 在 Auto-Dream 的 `~/.config/kite/auto-dream.json` 中可设 `"peers": ["acp:h255", "acp:mini"]`。每日汇总通过 `kite acp list` 和 `kite acp read --recent-turns 16 --no-tools` 只读查询远端，仅覆盖 ACP 可见的公开轮次。`daily.extra_peers` 可补充只参与待办总结的 ACP 主机。主会话和子任务结果相互核对，以较新的实际结果为准。运行中的进展、归档会话及子任务报告只供跟踪，无权发起自动执行。保留 `include_local: true` 时本机沿用原生会话采集。
2. 先运行 `kite-setup outline auto-dream run --dry-run` 和 `kite-setup proactive tick --dry-run` 预览。运行 `kite-setup proactive install` 启用每两分钟检查一次的定时器。原有 Auto-Dream 定时器继续整理知识。待办使用独立的自然日窗口和日期记录，知识整理的水位不影响待办。
3. 在 Outline 的 `global` 集合查看 **全局待办 · Kite Auto-Dream**。也可用 `knowledge.read` 读取 `auto-dream-global-todos`。按会话记录找出中断的请求、没兑现的后续、依赖、待确认的决策和还未验证的修复。每项应说明还差什么和如何验收下一步，并用当日会话的具体原文作证。没有工单号也能记录。原文有 GitHub 链接时保留链接，只有仓库和编号时保留原标识。只给出版本目标、整批清单或泛泛建议的内容直接跳过。不会查询 GitHub 或从旧清单反推任务。按需决定、能推进、等依赖和等复验区分。避免把已通过的旧失败或其他会话正在处理的事项重复派发。每轮先把上次全部未结事项与当天会话逐项核对，再补充新问题。没有新进展时保留原编号、状态、期限和下一步。支持按功能分组（`tracking.list` + `tracking.group`）聚合跨仓条目，并记录单调历史已验（`verified_history`，不被后续账号/环境失败抹除）、阶段分层（`stage`：`baseline_shipped` / `lane_verified` / `current_head` / `awaiting_decision` / `backlog`）、活跃负责人（`active_owner`）、关键用户裁决（`decisions`）以及部分里程碑（`milestones`，只提一次且不关闭尚余缺口的功能）。仅有明确验收、取消证据或手动确认才移出待办，完成与取消在“本轮已处理”各简述一行，下轮不再带入。普通待办不产生执行授权。
4. 每次同步总表时，`kite-setup proactive` 同时原子写出本地只读投影 `~/.cache/kite/todo-context.json`（权限 `0600`，可用 `KITE_TODO_CONTEXT_PATH` 覆盖），在 Outline 不可达时仍优先刷新本地投影供受管会话按需注入只读功能上下文与轮次增量刷新。
5. 在后续会话说明进展，或用 `kite-setup proactive close 3` 确认第 3 项普通待办完成。自动任务的批准和拒绝仍按下文操作。仅在页面 **手动备注** 标题下补充备注。同步会保留该区，遇到受管区人工改动时保留本地结果并报告冲突。检查并还原受管区后可用 `kite-setup proactive sync` 立即重试。网络故障时定时器会在 15 分钟后重试，无须重新跑模型。
6. 上例从新加坡时间 12 月 30 日开始统计会话。次日 08 时起汇总前一个自然日，09 时起有未结事项时提醒一次，空列表静默。即使当天没有新会话，也继续提醒未完成的工作。多项待办在同一条提醒中展示，超出六项时轮换展示，文档保留全部未结项。`start_date` 限定首个统计日。将 `inbox_session` 换成中心主机上保留的真实顶层会话 ID。需要包含此功能的中心主机 Node，客户端沿用已有的 Inbox 提醒，点击打开该会话。目标须在主机的通知日志中有过记录，归档后仍可提醒。删除目标会话前请换绑。手机离线推送仍需独立配置。省略 `inbox_session` 则通过可用的桌面通知服务发送，省略 `reminder_hour` 只更新文档。

需要临时整理今天的进度时，可用 `kite-setup proactive today --preview` 只读分析当日截至当前的会话，或用 `kite-setup proactive today` 分析并同步。人工复核后可用 `today --reviewed` 从标准输入读取同格式的 JSON 变更数组，仍按当天会话逐项核对原文与可选工单。手动汇总和定时任务共用每天一次的提醒额度，保留次日的全天复盘，也不启动项目任务。

用 `kite-setup proactive status` 查看 `board`、文档地址和任务状态。只跟踪时，`execution_enabled` 为 `false`，定时检查不创建工作树或执行会话。`board.summarized_date` 为最近一次处理的统计日。私有文件与通知日志分别按日期去重。普通待办最多保留 128 项未结。私有状态另保留最近 256 项处理结果用于防止旧记录重放。汇总报告用 `previous`、`carried`、`closed` 和 `added` 分别列出上次未结、继续跟进、本轮移出和新增的数量。会话来源、工单或引用不匹配的单项会被忽略。无效日期或批次超限时，该批不写入，运行报告标为 `invalid_todos`。知识归并与执行候选各自独立校验。

### 接回已明确交办的旧清单

`start_date` 只限制自动采集的会话日期。用户明确要求继续跟踪的既有工作，即使来自更早的会话，也应先核对原交办记录、收尾标准和排除项，再主动纳入。清单过粗时，拆分后核对每一项都已进入未结队列。移除汇总行不代表其子项完成。

`kite-setup proactive carry --reviewed <私有清单文件> < 已核对的条目.json` 只添加待办。文件应为私有 UTF-8 正文。输入为 JSON 数组，每条带 `tracking`（`session` 为以 `session:` 开头的来源键、`list` 为清单、`group` 为分组、`acceptance` 为收尾标准）、`project`、`ticket`（可空）、`title`、`next`、`status` 和 `quote`。引文必须在原文中出现，有工单时须包含对应完整引用。重导不会覆盖后续进展。原清单、分组和收尾标准随待办保留，后续以新会话核对进展。这个命令不会派工、改变汇总日期或触发额外提醒。

## 选择执行范围

两档都使用本机 Antigravity 的独立 ACP v2 会话，在新的 Git linked worktree 中实现、提交和验证。原仓库可以继续使用。

| 项目档位 | 验证通过后 | 收尾前的要求 |
| --- | --- | --- |
| `review`（默认） | 留下工作树、分支、提交和会话，进入 `awaiting_approval` | 人工批准该任务的完整提交 SHA |
| `auto` | 进入 `ready` | 下次空闲检查通过后，自动执行项目配置的 `finish` |

两档都会检查提交、工作树和 owner 轮次。收尾仅限项目预先授权的范围，仍须遵守仓库评审和部署规则。审批控制调度器是否发送第二轮指令。**工作树只隔离 Git 改动，`isolated_auto` 使用 provider 的自动工具权限，并不隔离凭据、网络或其他文件。** 准备轮禁止外部写入的约束由执行提示词传达。需要硬性限制时，应在受限账户或隔离主机内运行，只提供该账户可使用的权限。

## 允许自动执行的配置

需要 GNU timeout、已配置的 Auto-Dream、同一 Outline 的读取权限、本机 Kite Node、ACP v2 网关、本机 loopback peer 和允许自动工具权限的 Antigravity。仓库与新工作树路径均需在工作区白名单中。`kite worktrees list --repo` 可以检查仓库是否可见。使用与调度器同一版本的 `kite-setup` 运行 Auto-Dream。

以下示例将 Kite 的跟进范围限制在调度器测试，收尾只在本地导出补丁。需要同时跟踪全局待办时，在上面的配置中替换 `projects` 即可。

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
