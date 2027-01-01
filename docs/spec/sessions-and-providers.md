# 会话图谱、Provider 接入与交互规范

> 所属规范：[SPEC.md](../../SPEC.md) · 状态：生效 · 更新：2026-12-30
> 相关提案：[RFC 0006](../../rfcs/0006-rich-composer.md)、[RFC 0007](../../rfcs/0007-sessions-and-interactions.md)、[RFC 0008](../../rfcs/0008-native-markdown-and-video-layout.md)、[RFC 0009](../../rfcs/0009-async-questions-in-chat.md)、[RFC 0013](../../rfcs/0013-complete-transcript-and-dark-workspace.md)、[RFC 0020](../../rfcs/0020-session-owner-lifecycle.md)、[RFC 0021](../../rfcs/0021-dsh-provider.md)、[RFC 0023](../../rfcs/0023-harness-capability-parity.md)、[RFC 0025](../../rfcs/0025-ply-acp.md)、[RFC 0026](../../rfcs/0026-session-permissions.md)、[RFC 0027](../../rfcs/0027-conversation-items-and-threads.md)、[RFC 0032](../../rfcs/0032-antigravity-acp.md)、[RFC 0038](../../rfcs/0038-ssh-key-fallback-connectivity.md)、[RFC 0040](../../rfcs/0040-project-workspaces-and-display-slots.md)、[RFC 0041](../../rfcs/0041-runtime-identity-and-herdr-core.md)、[RFC 0042](../../rfcs/0042-pi-rpc.md)

## 1. 会话图谱与核心模型（RFC 0027）

- **领域概念**：`Conversation` 是持久会话记录；`LiveSession` 是单个会话的运行态对象；`Item` 由有序的类型化 `Block` 组成；`Thread` 是有序、可不连续的 Item 编组；`Reference` 区分活引用与快照；`Origin` 记录分叉来源；`Subscription` 是本机阅读状态。
- **会话键唯一性**：所有会话作用域的键必须从 `ConversationKey` 派生，不得另行拼接字符串。
- **状态替换原则**：切换会话必须整体替换 `LiveSession` 运行态对象，不得逐字段手动清零。
- **类型化内容与信封**：消息正文必须以类型化 `Block` 表达；provider 历史中的 Kite 自有结构只能经统一 envelope 模块编解码，信封无法无损表示的发送组合必须拒绝而非静默丢弃。
- **引用与分叉**：活引用仅存在于 Kite 目录叠加层；进入 provider 的引用必须是带来源标记的快照。分叉能力按 provider 真实公布呈现（Codex 按轮、Claude 整会话、ACP 快照拷贝），无能力时不显示入口。
- **本机订阅状态**：阅读状态、置顶、静音归本机 `Subscription`，不回写主机目录。`conversation_revision` 仅是进程内展示增量版本，不得持久化为阅读游标；阅读游标必须基于稳定的 provider Item ID、内容摘要及已验证通知位置。
- **原始历史只读保留**：任何情况下不得移动或改写 provider 的原始历史文件。
- **会话身份与终端运行时解耦（RFC 0041）**：`SessionRecord` 通过 `record.id` 和 provider 原生引用标识会话。原生 Codex 和 Claude ID 使用 `kite:codex` 和 `kite:claude`，持久化旧引用在读取时归一化并沿用已有历史缓存键。受管 Antigravity / Ply / DSH / Pi 使用 `kite:harness`。可选 `RuntimeAttachment` 标识当前终端或 owner。
- **项目级 Git Worktree 关联（RFC 0040）**：`Record` / `ConversationSession` 携带可选 `git_workspace { repo_name, repo_root, branch, linked, write_locked }`，由宿主机 `session-facts` 采集并在客户端 `SessionBook` 持久化缓存，用于跨重连与重启保持项目归组与分支状态。新建会话的 Worktree 选择器默认折叠，用户展开后才读取清单，切换执行主机时恢复折叠。
- **跨主机/跨 Provider 会话交接与多 Agent 阶段投影**：`Record` / `ConversationSession` 支持可选 `handoff: SessionHandoffOrigin { from_host_id?, from_machine?, from_session_id, from_provider, from_title?, handed_off_at_ms }`（跨目录 CAS 写回保留）与 Rust 实时计算的 `workflow_summary: WorkflowStageSummary { total, running, waiting_approval, waiting_question, completed, failed }`。交接分两步：`prepare_session_handoff(host_id, session_id)` 只读采集 `<= 64 KiB` 结构化交接摘要（含 `git_workspace`、有界 `git status` / `diff --stat` 与脱敏近期摘要，不启动模型）；`execute_session_handoff(request)` 校验目标主机在线与 provider 可用后创建持久化来源的新会话并切换选中，默认 `send_immediately = false` 仅返回 `initial_draft` 绝不发消息，仅在显式 `send_immediately = true` 时执行单次提交且断线绝不重放。

---

## 2. 多主机工作区、目录排序与连接恢复

### 2.1 多主机并行工作区

- 客户端允许同时连接多台主机。Rust `ClientCore` 按主机 ID 隔离工作区，各主机独立管理连接、重试、目录订阅、资源和通知。聊天历史的自动读取由当前选中的工作区与会话决定。本地存储与设备安全存储（`SecretStore`，含 `ssh-ed25519` 设备私钥与 `sunshine-identity` 串流凭据）共享并串行写入。
- 切换选中主机只改变当前工作区并关闭原桌面媒体串流，保留原主机的连接与会话选中状态。
- 显式断开或修改主机配置仅取消目标主机的任务；“断开全部”清除全部连接意图。
- 会话列表与操作命令必须显式携带 `host_id` 与 `session_id`，异步执行不得随界面当前选中项漂移目标。
- **会话自动命名**。空标题创建的记录及由模型发起的顶层独立会话（`delegation.spawnedBy`）保留 `automatic_title=true`。独立会话启动时传入的标题或标签仅用于临时显示，标题按以下生命周期推进，任何阶段都不改变最近活动时间，更新随目录订阅推送：
  1. **临时标题**：首条用户消息只填空缺的标题，之后的消息只更新预览。填入前清洗：去掉 `/skill` 令牌、`@` 提及、Markdown 语法、围栏与附件名，折叠空白，截断至 48 个字素。Rust 在保存预览时立即发布会话行，不等待目录回显。
  2. **语义标题**（取最先到达的有效来源）：① 受管模型在首轮调用 `kite_session_title`（工具从调用方绑定确定会话，不接受目标 ID；标注 `readOnlyHint: true`；各 harness 仅对可信来源、精确匹配已绑定 `kite_acp` 服务与工具名的调用自动**单次**放行，不得按显示标题、参数或其他服务的同名后缀放行，不得授予“始终允许”；在 kite-acp MCP 说明中列出；其调用在工具组中隐藏）；② provider 原生标题（ACP `session_info_update`、Claude 历史中的原生标题、Codex 线程名、Pi `setTitle`）；③ **主机兜底生成**：确认首轮**已完成**（收到成功的轮次完成记录或已有下一条用户输入，且会话绑定了 Agent）而 `automatic_title` 仍为 `true` 时，目标主机发起一次独立于 owner 对话循环、不写入会话历史与原生上下文的标题请求（输入为首条用户消息与回复摘录，不超过约 1k token），有界重试与冷却，失败不向用户报错。兜底只允许在**确实无法调用任何工具**的执行方式下进行：Claude（`--tools ""`）与 Pi（`--no-tools`）以该 provider 的最小可用模型执行；没有真正无工具模式的 harness（Codex、Antigravity、Ply、DSH）不得以只读沙箱、计划模式或拒绝审批代替，只在主机配置了无工具的 `KITE_TITLE_GENERATOR_COMMAND` 时使用该命令，否则依靠 ①② 并保留临时标题。候选标题一律**清洗并截断**至单行 48 个字素（折叠空白与换行、去掉控制字符、引号与前导 `#`），不得因超长而拒绝。主机在目录锁内核对会话引用、归档状态和自动命名标记，接受首个有效标题后关闭自动命名；已接受的标题同步回 Codex（`thread/name/set`）。
  3. **一次重命名机会**：临时标题过于宽泛（不超过 4 个字素，如“继续”“hi”）且仍处于自动命名时，可在后续轮次替换一次。
  4. **手动重命名**：`rename_session(host_id, session_id, title)`（主机 `catalog-rename`）按同一长度与单行规则清洗截断（不剥离 `@`、扩展名等临时标题专用的清洗项），空标题拒绝，写入后置 `automatic_title=false`，允许用于已归档会话；迟到的回执不得覆盖更新的目录版本。交接和创建有父会话的子任务时指定的名称同样视为手动标题。
  - 标题为空时，快照字段（含 `InboxPendingAction.session_title`）保持空串，由客户端显示“未命名会话”，不得以会话 ID 代替。macOS 与 Linux 主机安装都必须提供 `~/.local/bin/kite`（指向 `kite-node`），会话级 Kite MCP 在只有 `kite-node` 时也必须可注入。
- 会话排序按主机持久化，默认按创建时间从新到旧，同时支持从旧到新、最近活动和标题；时间相同时以会话 ID 稳定兜底，排序不改变当前选中会话。归档/取消归档通过主机原子动作 `catalog-archive --id <id> --archived <true|false>`（自后端协议第 9 版起）单次修改单条记录，客户端经 `archive_session(host_id, session_id, archived, preferred_next)` 传入按当前可见列表算出的可选候选，由 Core 在同一归档世代内本地乐观更新并优先切向有效 `preferred_next`（否则按跨主机排序顺序切向下一可用会话，末尾选前一条），远端失败时仅在世代未变（无用户新选择）时原子回滚归档标记并恢复原主机与原会话；操作非选中项不改变当前选中。
- **跨主机统一收件箱（Inbox）**：Rust `ClientCore` 在快照中统一投影跨全部已连接主机的实时待处理动作（`pending_actions`：`Approval` / `Question`，附带 `host_label`、`session_title`、`provider`、`summary`、`updated_ms`），以及 `pending_action_count`（仅待审批 + 待回答）与耐久通知未读计数。未读由 Rust 唯一计算：只对可列会话（已保存主机的已缓存目录中、未归档、非委派子会话）计数，按会话写入 `ConversationSession.unread_count`，`Snapshot.unread_total` 与总控台总数均为其和；不在可列集合内的通知一律确认为已读，归档 / 删除 / 释放会话时确认其通知，移除主机时删除其通知与游标，启动时对持久化通知做一次对账；同一通知 ID 的已读状态单调，推送校验与重新同步不得恢复为未读（各耐久 `AgentNotice` 同样动态填充 `host_label`）。带 `delegation.parent` 的子会话保留在父任务的关联视图中，其提问、审批、完成和失败事件均不进入用户收件箱或系统推送。子任务的提问和审批只交给直接父任务，由父任务判断是否继续上报，收到答复后逐级回传。顶层独立会话的待处理问题与审批直达用户收件箱，`delegation.spawnedBy` 不改变路由。用户在任意会话完成审批、回答问题、中断或主机断线时，对应实时待处理动作必须立即清除；提供 `mark_all_notifications_read`、`mark_session_notifications_read(host_id, session_id)`（不要求目标会话仍存在）、按通知 ID 确认以及 `set_viewing(host_id, session_id, visible)` 命令供各端复用；可见会话新到达的通知由 Core 自动确认。
- **终端后端（RFC 0041）**。Kite 使用 Herdr Core。显式选择无终端模式时，主机通告 `none`，支持独立 harness 和直连 Codex。恢复归档时使用会话 ID 与原生线程引用。主机读取目录时清除不支持的终端附着，仍有进程登记时阻止重复启动。客户端重连时从主机读取当前后端。客户端通过 Node 的 `terminal-api` 查询 Core 清单与进程、读屏、发送文本和按键。主机使用 Core 的 `terminal.list` 和 `events.subscribe`，通过 owner 核验 Provider 原生线程身份。详见[主机切换与回退](../herdr-core.md)。

### 2.2 自动重连与恢复边界

- 显式连接意图持久化全部目标。遇到临时网络/SSH 故障时，进入可取消的指数退避自动重连（`1 / 2 / 4 / 8 / 16 / 30` 秒）；无网络时等待，网络切换或前台恢复触发有界只读探测。
- 认证被拒（免密钥与公钥均失败的 `AuthRejected`）、未知主机指纹（`AwaitingTrust`）、主机指纹变化（`HostKeyChanged`）以及纯免密钥模式下的未授权对端（`UnauthorizedPeer`）均不得自动重连放行；默认双模模式下，非 Tailscale 地址（局域网 IP、`.local`、公网/映射端口等）正常走 SSH 密钥与严格主机指纹校验流程，不再直接报 `UnauthorizedPeer`。
- 重连恢复**只重新连接并观察原会话**，绝不自动创建新会话、恢复 owner，或重放用户消息、回答、审批与桌面输入。
- 断线立即退出桌面操作接管（`takeover = false`）并保留当前主机的桌面串流意图与已注册媒体句柄；若未收到显式 `stop_desktop`、切换主机、显式断开或不可重试认证/信任错误，SSH 自动重连成功后自动以**只看模式（`takeover = false`）**恢复桌面串流，绝不自动重新开启接管。重连成功时同步清除过期连接/历史失败状态与退避计时，并立即触发会话目录、待处理审批/问题与活跃对话历史同步，无需人工点击“重试同步”。
- 新建与继续会话共用连接流程。`session-open` 返回的线程与主机目录一致时，客户端立即连接该会话，保留其他会话的状态，后台轮询继续校正。尚未返回线程时，等待主机确认。模型目录、已加载线程和配置可并行读取，只有确认目标线程归属后才允许恢复订阅。
- Android 在新会话 ID、目标主机、提供方和草稿归属确认后允许提前输入。初始化期间不能提交，连接成功后由用户主动发送。切换或重试时按主机和会话隔离草稿。
- 新建会话尚未落盘 provider 历史文件时处于初始化等待状态，不得误报同步失败或以空记录覆盖已有缓存。Chat 视图不自动退回终端原文，终端诊断仅由用户显式打开。

### 2.3 会话目录、统一历史、Agent 清单与终端读取

- **统一历史读取**：全部已注册 provider（`codex`、`claude` 及 `dsh`、`ply`、`antigravity`、`pi` 等托管 harness）统一经单一宿主机动作 `kite-node backend history --provider <id> (--thread <id> | --file <path>)` 读取历史。文件定位、目录边界校验、跨平台原生纳秒指纹（`historyStamp`）和窗口/锚点/压缩投影全部收口在服务端（`@kite/providers/history-source` 与 `@kite/providers/history`），客户端不得拼接远端 shell 脚本或为单个 provider 保留旧版未投影/尾部读取回退。
- **目录条件读取与增量同步**：客户端经原生 `kite-node backend catalog-read --compressed --name <stamp>` 在连接和重连时建立目录快照（摘要一致时仅返回轻量头，复用本地目录），随后通过 `catalog-watch` 订阅新增、变更、删除与顺序更新；客户端校验增量基准版本，订阅断开后自动重连同步，不再保留旧节点 4 秒轮询回退。
- **工作区状态推送**：工作区状态统一复用目录的认证 SSH 订阅（`catalog-watch --terminal-path ...`）。主机首连或重连推送当前 Agent 清单、会话事实、通知游标与资源准入摘要，后续按变化独立推送各主题。客户端打开资源、终端或 Swarm 页时声明对应 interest，离开后撤销。主机在本地采集和去重，空闲状态不发送重复帧；不再保留无推送旧节点的轮询回退。
- **终端文本按需订阅**：打开终端页时校验当前主机和会话，订阅期间主机默认每 2 秒采样并只发送变化的屏幕内容，关闭页面或切换目标时客户端立即撤销订阅。聊天页仅在 Codex 或 Claude 的终端处于阻塞状态、需要识别审批选项时读取终端文本。读屏失败不得覆盖聊天 RPC 已提供的审批、问题和轮次状态。

---

## 3. 会话与 Owner 生命周期（RFC 0007 / 0020）

- **主机会话目录与统一传输**：使用原子修订号写入与单会话恢复租约锁（支持 `session-create-open` 合并创建与打开）；记录、运行进程与客户端连接三者生命周期独立。服务端内部经 `@kite/providers` `connectPaneRpc`（基于 `@kite/runtime` `unixSocketRpc` 与 Codex Unix WebSocket）统一进程内直连全部 5 个结构化聊天 provider 的本地 owner，跨主机客户端经原生 `kite-node backend proxy --pane` 桥接。
- **统一资源释放协议**：资源释放是托管 harness 的统一能力（`HarnessLifecycle`），客户端与自动归档复用同一结构化命令（`sessions-release-archived`）。
- **归档回收策略**：
  - 归档保留正在执行中的主任务，任务结束并确认上下文已落盘可恢复后，才回收前台终端进程、app-server / owner 及其本地工具子进程；当 Core 终端已消失（`pane_not_found`）、或归档空/失败子任务已无加载线程（`loaded.length == 0`）、或 Codex 会话附带受管原生 subagent 线程时，均按权威 owner/thread 状态核验后正常回收，不遗留孤儿进程；
  - 归档或删除主任务时，客户端联动取消并归档释放已连接主机上的全部后代派生子会话（`session-archive-release`），同时宿主机生命周期维护（`lifecycle-maintain`）自动对同机已归档/已删除父会话的派生子会话执行叶子优先级联停止，并清理失活 registry、断链 socket 及脱离目录的空闲孤儿 Codex owner；离线主机的子会话保持折叠收纳，绝不顶回主任务列表；
  - 归档且空闲、仅被归档记录共享的 owner 在核验非活跃、未暂停、无活跃别名且存在唯一非空可恢复上下文后立即回收；
  - 未归档会话**不因闲置超时回收**；
  - 释放保留原会话引用与 provider 原始历史，后续继续会话按原 provider thread/session ID 恢复唯一 owner。
- **显式删除会话**：活动和归档列表均可直接删除，命令绑定目标主机与会话 ID。删除授权立即终止该会话任务；主机在目录与 owner 锁内核验身份、排除被其他活跃会话共享的 owner，释放受管进程及其本地子进程并确认退出后，才移除 Kite 目录记录。私有删除标记防止过期写入或发现结果复活记录，且不保存对话正文；provider 原始历史保持原位。

### 3.1 轮次执行与超时

- 初始化、配置和提交确认使用有界请求超时。Codex `turn/start` 返回启动确认，`turn/completed` 报告原生执行结果。观察超时只结束本次观察。
- 覆盖整轮的原生 RPC 由适配器显式选择执行时限策略。采用固定运行上限时，记录该 provider 的产品依据。
- Owner 根据原生结果、原生连接断开或显式取消收尾。收到显式中断后，等待对应的原生回复或关闭原生连接，再接受下一轮。
- 受管 harness owner 在 `working`/`blocked` 状态异常终止（如 OOM、SIGKILL、磁盘满或 `state.json` 损坏）且确认原进程与 `owner.sock` 均已失效后，冷启动打开会话必须在 `owner.lock` 下原子幂等收尾：截断 `history.jsonl` 尾部残缺行、将尾部流式检查点折叠为 `response_item`、补写携带具体归因的 `task_aborted` 事件并清空 `queued.json`（严禁静默重放崩溃前排队输入或审批），保留 `native.json` 恢复原生上下文，并向客户端、ACP 与通知日志显式暴露前次异常中断。若原 owner 进程仍存活但 `owner.sock` 不可达，必须 fail-closed 拒绝启动第二个 owner。
- **崩溃归因与单次恢复上下文注入**：受管 owner 在 `turn/start` 时尽力记录当前 cgroup scope 诊断基线（`state.json` `turn_baseline`）；冷启动收尾按有界超时依次诊断 Linux cgroup/journald OOM（`code: "oom_killed"`，含内存上限与峰值）、状态目录 `statfs` 磁盘耗尽（`code: "disk_full"`）或通用异常中断，并将无提示词泄漏的结构化 `recovery_context` 持久化到 `state.json`。恢复后的首个 `turn/start` 在通过校验与会话配置后、派发到原生适配器前，向原生输入末尾追加一次性 `<kite-recovery-context>` 文本块并立即从内存与 `state.json` 清除（不写入 `history.jsonl`，不破坏 Antigravity Skill 改写或问题回复信封，排队续轮与后续轮次绝不重复注入）。
- **存活会话子进程 OOM 感知（配合 Linux `OOMPolicy=continue`）**：每轮结束前仅核对本会话 `budget_unit` 自身 `memory.events` `oom_kill` 增量（排除同 slice 兄弟会话误报）。若本轮正常完成但发生子进程 OOM，在 `task_complete` 前写入可展开的 `cgroup_oom` 诊断工具条目（不向正常完成的 `task_complete` 附加 `error`，保持完成态与通知去重），同时记录一次性 `child_oom` 恢复提示供下一轮提醒模型降低并发或内存占用；若本轮失败，则直接在 `task_complete.payload.error` 补充 `code: "oom_killed"` 归因。

---

## 4. Provider 目录与具体实现约束

新增或排查 harness/provider 接入细节时，按需阅读 [Agent Harness 内部接入规范](../development/harness-integration.md)。

### 4.1 统一目录与能力对齐（RFC 0021 / 0023）

- 主机探测并发布经过验证的可用 provider 目录，Rust 将其转换为能力快照驱动客户端选项；未验证可用的 provider 不在新建入口展示。
- **前向兼容与未知 Provider 隔离（严禁整包拒收）**：客户端与主机交换的 provider 目录、运行中 harness 清单（`harness-scan`）与会话目录（`catalog-read` / `sessions.json`）**必须**采用逐项校验与前向兼容策略：遇到符合规范标识语法（`^[a-z][a-z0-9_-]{0,63}$`）但当前版本尚未注册的未知 provider ID，或新增的可选 JSON 扩展字段时，**必须**按项跳过未知 provider 能力/运行中 owner，或以原 ID 只读/不透明记录保留会话目录，**不得**因单个未知 provider 整包拒绝整个发现响应或导致已注册 provider 的支持全部失效。仅对 JSON 损坏、数量/体积越界、重复 provider ID、非法标识语法，以及已注册 provider 的非法字段或句柄（如已注册 harness owner 未使用 `kite-harness-*` 句柄，或 `codex`/`claude` 混入 harness 清单）执行 fail-closed 拒绝。显式写/执行入口（新建会话、恢复会话、交接目标选择等）**必须**拒绝未注册 provider，不得误判为其他 provider 或在宿主机启动旧客户端无法控制的进程。
- 原生模型列表、思考强度、视觉/附件模态与权限配置必须从各自真实后端查询，并贯通同一客户端控件（harness 采用下拉选择器）；不得把适配器缺口伪装成 provider 原生不支持。
- **流式输出优先与统一实时事件合同（能走流式尽可能走流式）**：凡上游 provider/CLI 协议原生支持公开回复增量流式输出（如 Codex `app-server`、Antigravity / Ply / DSH 的 ACP `agent_message_chunk`、Pi RPC `text_delta` 等），Kite 适配器、受管 owner、Rust Core 与原生客户端**必须**默认全链路透传实时流式增量，**不得**人为缓冲为整轮结束后一次性返回，也**不得**仅依赖慢速历史轮询充当常规回复通道。所有托管 provider owner 推送流式回复时**必须**遵循一致的生命周期事件合同：`turn/started` →（每条公开助手消息开始）`item/started`（`type: "agentMessage"`）→ `item/agentMessage/delta` →（消息收束落盘时）`item/completed`（`type: "agentMessage"`）→ `turn/completed`，并保持实时 `itemId` 与持久化历史记录 ID 一致，确保本端发起、切回活跃会话、断线重连及跨端/子任务旁观场景均可实时流式渲染且不与持久化历史重复。私有推理流（如 Codex `analysis`、ACP `agent_thought_chunk`、Pi `thinking_*`）保持私有，不进入公开聊天流。仅当上游协议确实不提供增量流式能力（如仅支持有界终端尾部的终端型路径）时，才允许降级为块级完成事件或历史轮询，并须在对应 provider 规范中显式说明局限。
- **受管会话系统提示词与 Kite MCP 注入（[RFC 0035](../../rfcs/0035-provider-system-prompt-and-mcp.md)、[RFC 0039](../../rfcs/0039-shared-memory-v2.md)）**：Kite 在启动或恢复受管模型会话时，通过各 provider 原生非破坏通道统一追加全局系统提示词 `KITE_SYSTEM_PROMPT`（宿主机与桌面走 Kite、共享记忆写入纪律与负向排除、澄清优先使用结构化提问工具）并注入会话级 `kite` / `kite_acp` MCP 服务（按 §4.2 绑定当前调用方）；当本机已配置 Outline 共享知识库且可定位 `kite-setup` 时，同时条件注入 `knowledge` MCP，并在存在本地索引缓存（`~/.cache/kite/knowledge-index.json`）时零网络阻塞附加当前项目（自动沿 `.git` / linked worktree 解析主仓名）与 `global`（含 `auto-dream-global-todos`）的有界记忆索引摘要（硬限 20 条 / 3072 字节）；当存在本地只读待办投影（`~/.cache/kite/todo-context.json`）时，按会话/仓库/意图分级附加只读 `<kite-todo-context>`（`pointer` ≤ 420 B、`focused` ≤ 1800 B、`coordinator` ≤ 3200 B，`authority="read-only-data"`，不授予执行/合并/推送权限），并在修订变化、崩溃恢复、跨日或 TTL 过期时通过带外轮次输入补充紧凑的 `<kite-working-anchor>`（≤ 600 B）与 `<kite-todo-delta>`（≤ 1024 B），绝不写入 `history.jsonl` 或污染可见聊天历史；只读探针不预加载 MCP，不得覆写用户全局配置。
- **跨会话交接与大历史可读性**：`sessionHandoffBrief` 对超过 512 KiB 的历史文件采用流式跳过工具输出扫描，保留首轮用户请求锚点与近期公开轮次，并在命中功能待办时在 `suggested_prompt` 中附带只读 `<kite-todo-context>`；ACP 历史读取（`acp-history.ts`）对超过 4 MiB 的长会话先流式扫描前缀骨架再精读末尾 4 MiB，保留真实逐轮 ISO 时间戳与跨边界轮次输入，避免长会话回查只剩末尾 1–2 轮。
- 系统提示词要求通过 `kite acp` v2 / `kite_session_*` 派发当前任务的子步骤，由父会话汇总。发现无关问题时，主动提议另开顶层独立会话，用户同意后再创建。用户已明确要求独立会话时直接使用 `standalone: true`。
- Kite 在启动或恢复会话、生成系统提示词时，用 `statfs` 查询工作目录所在文件系统。仅当用户**可用空间不超过 20 GiB** 时，Kite 在提示词末尾、共享记忆索引之外追加一行固定的 `WARNING`，由模型决定如何处理。空间充足或读取失败时，提示词保持原样。Kite 不扫描目录、不轮询磁盘。
- 当前已注册 provider 分为两类（见 [packages/protocol/src/index.ts](../../packages/protocol/src/index.ts)）：
  - **结构化聊天 provider（`CHAT_PROVIDERS`）**：`codex`、`dsh`、`ply`、`antigravity`、`pi`
  - **终端型 provider**：`claude`（属于 `PROVIDERS`，未连接时明确显示待连接状态）

### 4.2 各 Provider 关键规则

所有适配器遵循[调用方身份与权限规则](network-acp-and-collaboration.md#任务分工与会话来源)。新建或恢复会话时，适配器只能传递属于当前会话的身份依据。不得把发起进程的旧标识交给新会话，也不得在模型提示中写死权限。

- Antigravity 等受管 harness 清理发起方的旧绑定，再设置自身的 `KITE_SESSION_ID` 并传给当前会话的 MCP 服务。如果它与 Codex 身份同时出现，三个入口都必须拒绝请求。
- Codex 启动 app-server 时尚未分配新线程 ID。只向它的 `kite_acp` MCP 注入私有套接字路径 `KITE_CODEX_MCP_SOCKET`。使用时核对直接父进程、私有套接字、唯一已加载线程和本机目录，再校验登记的进程 ID、启动时间与套接字一致。当 npm 启动器保留父进程时，资源管理仍使用启动器身份。套接字就绪时另行登记实际监听的直接子进程，调用时还必须确认它仍由启动器持有、启动时间未变且是 MCP 的直接父进程。任何一步失败都不得以匿名身份创建独立会话。

| Provider | 协议与机制 | 专项规则 |
| --- | --- | --- |
| **Codex** | 持久 `app-server v2`，同一终端的 Codex 前台进程与 Kite 客户端共享同一 owner 和 thread ID | 1. **速度档位**：模型目录公布 `serviceTiers` 加速档位时同时提供标准速度；按主机和会话持久化，随下一条消息提交，切换模型若不支持则回退标准速度。<br>2. **显式 Skill**：按 `cwd` 经 `skills/list` 查询，Rust 持有每条消息选择；各客户端统一支持输入框 `/` 唤起内联菜单（及辅助按钮）选入、选中即自动收起并在输入框内部展示可移除标签，发送成功清除、失败保留，不改全局 skill 配置。<br>3. **套餐额度**：独立于聊天只读查询，客户端销毁即取消；不保存账户凭据，不凭缺失字段猜测余额，不以重置时间推断发送权限。<br>4. **原生历史 DB**：无 JSONL 时由服务端统一历史解析层（`resolveHistorySource`）只读原生历史数据库，在私有目录维护投影；推理条目不进入正文。<br>5. **关联任务**：以平层“关联任务”列表展示真实后代（不画多级树）；通过只读 `thread/list` 获取元数据与事实，Rust 统一裁定状态；点击只读查看并复用主聊天条目渲染组件，不创建独立终端或改变原会话引用。 |
| **DSH** | 显式环境变量启用，经鉴权模型健康探测与原生协议连接（[RFC 0021](../../rfcs/0021-dsh-provider.md)） | 模型列表与健康探测结果取交集校验；内部规范化到统一聊天事件，不向 DSH 发送 Codex 私有 RPC。 |
| **Ply** | 独立 ACP v1 插件 `ply acp`（[RFC 0025](../../rfcs/0025-ply-acp.md)） | Ply 0.1.0 未声明 stdio 支持且关闭 HTTP 和 SSE 时使用空 `mcpServers`，避免因不支持外部 MCP 服务而启动失败。恢复仅保存原生 `sessionId`，私有快照留存 Ply；支持模型、思考强度、工具事件、权限与取消。 |
| **Antigravity** | 显式启用 `agy acp`（[RFC 0032](../../rfcs/0032-antigravity-acp.md)） | 以已鉴权的 `session/list` 为发现依据；持久保存原生 ID 冷启动恢复，归档释放前确认原生上下文可查询。<br>`session/prompt` 持续等待原生结果。显式中断发送 `session/cancel`，若 5 秒内没有该轮响应，则关闭原生连接并向进程组发送终止信号。继续会话沿用原生 `sessionId`。<br>权限面板提供独立 `tool_permission`（`default` / `turbo` 对应 `--dangerously-skip-permissions`），随下一条消息生效；切换时等旧进程退出并以同一原生 `sessionId` 恢复，不批准已挂起审批，不改全局配置。<br>对于 `agy acp` 将超大 MCP 输出落盘后在 `tool_call_update` 返回的内部 `resource_link`（`name === "mcp_tool_output"` 或 `.system_generated/steps/*/output.txt`），不投影为 `kite_attachment`、不复制到 `uploads/`，改为有界读取前 16 KiB 合法 UTF-8 字面文本并附加截断与原路径说明作为普通工具输出，保持纯工具条目正常折叠进工具组。 |
| **Pi** | 显式启用官方 `pi --mode rpc`（严格 LF 分帧 JSONL，[RFC 0042](../../rfcs/0042-pi-rpc.md)） | 仅由 `KITE_ENABLE_PI=1` 开启，直接驱动未修改的官方 `@earendil-works/pi-coding-agent`，复用主机 Pi 认证存储与订阅/API key；通过 RPC `get_available_models` 与 `get_state` 发现模型（`${provider}/${id}` 与按模型映射的思考强度），只读探针附加 `--no-session`。<br>每个活跃会话在私有临时目录注入 `--append-system-prompt` 与运行期 `--extension`（经 `pi.registerMcpServer` 挂载会话级 Kite MCP，并经 `pi.on("tool_call")` 读取 `policy.json` 实现 `tool_permission` 热切换：默认 `turbo`，切回 `default` 后对写/执行类工具经 `extension_ui_request` / `extension_ui_response` 触发审批），不修改用户 `~/.pi/agent/` 全局配置。<br>支持图片附件、Skills（`get_commands` 映射并在提交时改写为 `/skill:<name>`）、运行中 `steer` 及 `clear_queue` + `abort`（5 秒兜底关闭）。原生会话文件存于 `<stateDir>/pi-sessions`，经 `--session` + `native.json` 冷启动恢复且归档释放前校验 `restorable === true`，历史会话文件缺失时 fail-closed 报错并保留 Kite 历史。明确声明 `usage: false`、`pause: false`、`terminal: false`。 |
| **Claude** | Herdr Core 终端集成与 `--resume` 路径 | 历史读取与全部已注册 provider 对齐，经宿主机统一 `backend history` 投影分页与锚点增量同步；不宣称具备与 Codex 同等的受管模型/RPC 控制能力；未连接时明确展示待连接状态。 |

---

## 5. 会话权限设置与可读审批（RFC 0026）

- 会话权限设置放在模型浮层中，只展示后端真实公布或本机管理约束（如 Codex `configRequirements/read`）允许的参数，按主机与会话保存，随下一条消息生效。
- 从 Kite UI 直接发起顶层独立会话的轮次时，宿主机解除原 `strict` 限制，并尊重用户显式切回人工审批的选择。本轮执行和后续派发按实时权限核验。适用范围和目录更新见[网络 ACP 规范第 2.2 节](network-acp-and-collaboration.md#22-目录工作区和人工介入)。
- 排队消息各自保留提交时的权限设置，新策略不回溯污染前一轮，也不自动批准已挂起审批。受管 owner 以当时公布的权限补齐未编辑字段，显式设置优先。补齐后的权限仅用于该条消息执行，不作为用户编辑修改基础委派策略。独立会话启动偏好不写入队列文件。
- 权限应答查询**统一实时 agent 清单**（涵盖 Core 终端与独立 owner 托管的 DSH / Ply / Antigravity / Pi），校验主机、会话、请求与选项身份，不重发应答。
- 审批卡必须展示具体操作类型、完整命令、实际工作目录和结构化参数，明确区分“允许一次”与“拒绝”；“允许一次”不修改会话策略。

---

## 6. 聊天交互、展示与稳定性

### 6.1 富文本与特殊信封渲染（RFC 0008）

- 聊天条目以类型化 `Item/Block` 推送；所有发送者复用同一套内容块、Markdown（Android 使用 Markwon）、附件预览与错误展示组件；外层气泡保留左右布局与按发送者区分的背景/内边距。
- 附件二进制按需经附件通道下载并缓存。快照和增量正文使用附件描述。只有纯工具 Item 进入折叠工具组。
- **移动端**按需读取[图片与视频封面](../../rfcs/0044-attachment-thumbnails.md)，长边至多 512 px、每张至多 96 KiB。列表可复用已缓存的本地原件。封面读取不得触发原件下载或远程链接回源。封面与原件分开缓存，封面不可用时保留打开入口。点击查看、播放或保存时方可请求原件。
- **桌面端**展示内联图片时默认直接读取并缓存原图，打开大图时复用原件。桌面端不请求移动端缩略图。视频保留文件入口，打开时读取原视频。
- **工具详情按需加载**。客户端在读取主聊天最近页、增量与更早页面时统一启用精简投影。普通工具参数或文本输出单项超过 768 B（UTF-8）时，条目携带摘要与详情附件引用，保留工具名称、状态和已有附件描述。展开工具组只显示调用列表，打开单条工具后才请求该条详情。下载沿用附件通道并校验当前会话归属。参数与结果分布在不同页时，合并须保留双方已有的详情引用。
- 参与生成可见消息、问题与答复的结构化工具数据保留在历史投影中。仅当宿主机无法落盘详情附件时，单条回退到内联传输。
- **工具活动语义**（界面规则见[工具组](client-interaction.md#52-工具组语义化活动描述)）。主机只保留字段、不生成文案，Rust 是唯一推导点：
  - **主机保留**：精简投影不得丢弃语义字段。超过 768 B 的参数改为有界语义预览（≤ 1 KiB），保留路径类字段、`pattern` / `query` / `url`、`description` / `title` / `subagent_type` / `toolSummary`、等待类调用的会话与命令标识、shell 命令首行、`apply_patch` 文件头与增删行数、计划的进行中条目，以及代码模式脚本的前导注释和全脚本内每个 `tools.*` 调用（工具名 + 首个字符串参数）。ACP 工具保留原始工具 ID（`name`）与人类可读 `title` 分开，保留 `kind`、`locations`，并应用 `tool_call_update` 对它们的修订；Codex 保留 `commandActions` 与 `fileChange` 路径。实时 `item/started` / `item/updated` 携带真实工具名与同一有界参数，使 Core 能发布运行中的活动。
  - **Rust 推导**：按会话级投影（可跨条目关联）为每次调用产出 `kind`、`intent`、`target`、`extra_target`、`target_total`、`detail`、`origin_kind`、`phase`、`waits_for`、`hidden`。结构化字段只携带脱敏后的原始对象、计数与枚举（`detail` 为增删行数 / 目录 / 筛选词三选一），**不得**包含 Rust 拼接的本地化文字；可见文案由客户端组合，Rust 的格式化函数仅作测试基准与 CLI 输出。优先级：① 模型撰写的目的（`toolSummary`、shell `description`、`Task` / `Agent` `description`、cua_repl `title`、与工具 ID 不同的 ACP `title`、脚本前导自然语言注释，任意语言）作为 `intent`；② 始终推导动作 + 对象：shell 剥去 `cd … &&`、`env`、`K=V`、`sudo`、`timeout`、`bash -lc` 后按 `&&` / `;` / `|` 分段，取最重要的一段（按[类别重要性](client-interaction.md#52-工具组语义化活动描述)，如清理 > Git 写入 > 测试 > 构建 > 安装 > 创建 > 修改 > … > 运行），识别 `rm` / `git clean` / `cargo clean` 为清理，`*.log`、`/logs/`、`journalctl`、`log show`、`logcat`、`docker|kubectl logs` 为日志，其余按程序与子命令归类；文件工具取仓库相对路径（不在工作目录下时取文件名），多文件时给出首个对象与总数，补丁的 `detail` 为增删行数；代码模式脚本按其内部调用逐一归类，单一类别合并计数，混合时取最重要类别并注“等 N 步”；MCP 为“服务 · 工具”加首个名称 / 路径 / 查询参数；③ 等待类调用通过会话、命令或任务标识解析 `waits_for` 与 `origin_kind`（仅空输入的 `write_stdin` 算等待，非空输入是真实输入）；④ 会话命名工具及 ACP `think` 置 `hidden`。
  - **脱敏（硬性）**：`target` / `detail` / `intent` 不得包含环境变量赋值的值、`--token` / `--password` / `--secret` / `Authorization` 之后的参数、URL 用户信息与查询串，以及形如 `sk-…`、`ghp_…`、`AKIA…`、`Bearer …` 或超过 32 字符的 base64 / 十六进制串；不得包含 JSON、多行代码或输出。`intent` ≤ 60、`target` ≤ 48 个字素（路径中间省略）。
  - **状态**：`phase = Interrupted` 指调用未返回而所属轮次已结束（已收到轮次完成、其后已有新的用户条目或会话不在工作）。
- Codex 完整全局 `AGENTS.md` 注入信封在客户端折叠为单行“已加载全局指令”，原始对话不变。
- 完整 Skill 指令信封由 Rust 投影为只读 `SkillContext` 块，Android/macOS 默认折叠为“Skill 指令”卡片（展开显示来源路径和 Markdown），不使用用户消息样式或“你”署名。
- 主聊天与关联子任务详情必须复用同一个条目渲染组件，只读查看通过能力参数限制交互。

### 6.2 输入区、中断与异步问题（RFC 0009）

- Android 输入区不提供语音识别入口。空草稿且 agent 工作中显示中断按钮；草稿含文字、附件或 Skill 时可继续发送追加指令。中断经 Rust 校验当前会话取消活跃 turn（终端型使用已验证 Escape），保留会话和草稿，与进程暂停独立。
- 支持 `skills` 的会话：桌面端输入区支持 `/` 快捷唤起内联 Skill 菜单（及 `+` / `Skills` 辅助入口），支持 `↑`/`↓` 方向键与滚轮选择，选中后自动收起并清除 `/<query>` 触发词；移动端不以 `/` 唤起浮层（`/` 为普通文本），经 `+` 菜单打开原生搜索列表 Sheet，选中后自动收起；两端已选 Skill 直接展示在输入框内部且可移除，由 Rust `SkillDraft`（`refresh_skills` / `select_skill`）维护会话隔离的选择态，详见[多端共同规则](client-and-media.md#41-共同规则)。
- 阻塞问题通过原 RPC 应答；异步问题通过历史体 v2 独立传输控制记录，Rust 统一识别 Codex `request_user_input_async` 与 Antigravity `ask_question`（含单选、多选与自填），关联真实 call ID 决定待答状态并通过对应 provider 通道提交回答（Codex 保持终端消息封装，Antigravity 在发往 `agy acp` 前解包为可读问答并在 Kite 历史保留结构化回执）。
- 答题卡/弹层可随时关闭并保留草稿，不隐藏普通输入区；用户显式发送普通新消息时，Rust 先对仍待答的阻塞问题回复空 answers 跳过，再发送新消息；仅关闭界面不提交也不跳过。

### 6.3 完整会话与界面稳定性（RFC 0013）

多来源合并、异步问答占位和重连时的先后关系遵守 [Chat Panel 消息顺序与同步](chat-panel.md)。本节约定历史读取范围、频率和传输能力。

- 原生展示镜像、增量 Markdown、头插锚点、轮次和本地查找按[长对话共同规则](client-and-media.md#411-长对话职责与版本)验收。轮次书签和查找态独立于 `Subscription`，不改变本节的历史读取范围与节奏。
- 长会话由 Rust 管理消息、持久缓存和分页。打开时展示已缓存消息并只请求最近一页，追加时按游标取新内容。用户向前翻到顶部或点击加载时，每次只取一页更早的消息，保留阅读位置。切换会话取消未完成的翻页，迟到结果不得写进其他会话。状态快照不携带正文，原生按 `conversation_revision` 增量维护展示镜像并采用虚拟渲染。
- **历史刷新范围与节奏**。Rust 为当前选中主机的选中会话读取历史。打开会话和用户主动翻页时读取相应窗口。重连按断线前的历史版本做条件读取，版本未变只返回状态；自动补取和重连统一校验旧游标前的字节摘要，连续追加时只读增量，校验失败时读取最近一页并重置旧记录及分页范围。主机经工作区推送观察当前会话的历史版本，版本变化触发落盘确认或增量读取，同一自动读取任务的请求起始时间至少相隔 2 秒，不再保留旧节点 2 秒 / 10 秒定时轮询回退。
- **复用流式正文**。客户端可在工作区订阅中附带同一历史源的已确认游标。主机对游标之前的完整文件前缀分块计算摘要，确认、增量补取和提问索引更新采用相同的连续性校验。重置分页时同步重建控制记录。主机验证连续追加范围后，可以用记录 ID、顺序和正文摘要确认已推送的助手文本。客户端逐条匹配流式正文，确认后推进历史游标并更新持久缓存。遇到缺失、摘要不一致、工具或附件记录、历史源改写时，按统一历史接口补取。
- **控制记录复用**。自动历史请求统一携带已缓存控制记录的摘要。摘要一致时，主机标记控制记录未变化并省略正文。Rust 必须在同一历史来源下校验缓存摘要，再复用已解析的提问和轮次状态。控制记录变化时传回新的完整索引。
- 具备实时流式能力的受管 provider（涵盖 Codex 与受管 harness owner）统一经 Rust `RuntimeState` 接收增量并按有界帧间隔合并推送 `ConversationDelta`，按稳定 `itemId` 与持久化历史平滑对齐；流式增长期间不得重置阅读锚点或打断文本选择。
- 传输断开或重试时，Rust 取消同步并使待答/输入授权失效，但保留已保存会话的消息对象、版本与展示身份；同一会话全量同步复用未变行和工具分组标识。
- Android 连接状态使用固定高度单一提示条，错误详情移入诊断弹窗；视口几何与底部锚点在测量阶段统一处理，阅读历史时保持原有阅读锚点（不受连接提示、关联任务、输入区及键盘高度变化扰动）。
