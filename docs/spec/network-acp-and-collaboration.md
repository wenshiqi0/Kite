# 网络 ACP 与跨供应商协作规范

> 所属规范：[SPEC.md](../../SPEC.md) · 状态：第 1 节记录工作区、网络 ACP 与默认选机，第 2 节记录 RFC 0033 的异步控制与协作规则 · 更新：2026-12-27
> 相关提案：[RFC 0030](../../rfcs/0030-network-acp-and-shared-workspaces.md)、[RFC 0033](../../rfcs/0033-cross-provider-async-session-control.md)、[RFC 0034](../../rfcs/0034-resource-aware-session-placement.md)、[RFC 0037](../../rfcs/0037-tailscale-identity-and-keyless-connectivity.md)

## 1. 多主机会话工作区与网络 ACP

### 1.1 跨主机会话侧栏

- Rust Core 统一发布已保存主机的会话目录、能力、连接与选中状态，包含离线缓存，以及按工作区排序的 `(host_id, session_id)` 列表。
- 原生侧栏按统一顺序展示跨主机会话，提供搜索、新建和归档入口。会话项以 harness 图标标明 provider。工作区跨两台及以上主机时，会话项第 2 行右侧以小号文字提示执行主机；其他静态属性在悬停提示与“会话信息”中提供（见[客户端交互规范 §2.2](client-interaction.md#22-不得出现在列表行上的信息)）。主机管理从独立入口访问。
- 父会话下展示同机与跨主机关联任务（含多级后代平层投影）。带 `delegation.parent` 的派生子会话在活跃列表和已归档列表中均保持折叠（`delegated_child = true`），不因父会话归档、嵌套、删除或父主机离线而顶入顶层主任务列表，也不会被自动选为下一条会话；用户可通过父会话关联任务或搜索查看与接管，接管时打开子会话的真实执行主机。
- 只有 `delegation.parent` 存在时 `is_delegated_child()` 才返回 `true`。由已核实的本机 Kite 会话唤起的顶层独立会话仅用 `delegation.spawnedBy` 记录发起方，与两个字段均缺失的独立会话一样进入顶层主会话列表。用户可直接查看、审批或调整权限。
- 打开会话必须原子绑定目标主机与目标会话。新建会话必须展示执行主机与该主机探测可用的 provider。用户确认后，创建命令绑定所选主机。

### 1.2 网络 ACP 网关边界（WebSocket `/acp` v1）

- 网络入口采用 ACP v1 JSON-RPC over WebSocket `/acp`（对应官方网络传输 RFD 的 WebSocket profile，**不宣称**已实现完整 HTTP/2 + SSE profile）。
- **无平行模型循环**：Kite 网络 ACP 仅作为现有主机唯一 owner 的客户端代理，绝不在网络层新增独立模型循环。
- **支持范围**：
  - 协议操作：`initialize`、`session/list`、`session/new`、`session/resume`、`session/prompt`（`text` / `resource_link`）、`session/cancel`、进度推送与双向审批。
  - 服务端可用 provider 范围为已验证的 `CHAT_PROVIDERS`（`codex`、`ply`、`dsh`、`antigravity`、`pi`）；`claude` 暂不作为被调用端。
  - `loadSession = false`，不宣称 ACP 完整历史重放；正常历史读取仍走原主机连接。
  - `mcpServers` 必须为空，不允许调用方注入外部 MCP server。
- **认证与传输安全**：
  - **可插拔认证边界（`@kite/runtime/acp` 与 `@kite/auth`）**：`@kite/runtime/acp` 保持与具体认证厂商解耦，仅通过通用 `AcpServerAuthenticator` / `AcpClientAuthenticator` 接口执行绑定校验、握手鉴权与探针核验；具体认证模式、对端解析与节点发现由 `@kite/auth` 的可插拔 `AuthRegistry`（`MeshAuthProvider` 注册表）提供，内置 `token` 与默认启用的 `tailscale` 实现，并支持后续注册其他网络/身份提供方（如 Headscale、NetBird、OIDC/mTLS）。
  - **自动混合模式（`--auth auto`，未以 `--token-file` 强制纯 token 模式时的默认模式）**：同时启用 loopback + Bearer Token 监听，并自动尽力激活 `@kite/auth` 中已注册的可用 mesh 提供方（主机运行 `tailscaled` 时默认启用 Tailscale WireGuard 监听，默认端口 `49940`，可通过 `KITE_TAILSCALE_DISCOVER=0` 关闭自动启用）。
  - **纯 Mesh 身份模式（`--auth tailscale` 或未来已注册的 `<provider>`）**：网关仅绑定提供方的已认证网络接口（Tailscale 为本机 WireGuard 地址 `100.64.0.0/10` 或 `fd7a:115c:a1e0::/48`，严禁绑定 `0.0.0.0` / `::` 或局域网地址，默认端口 `49940`），不生成静态 `tokenFile`；入站请求经本机 `tailscaled` Unix Socket LocalAPI（`/localapi/v0/whois`）核验真实源节点身份，默认仅放行与本机同一 Tailnet 登录用户的非 Tagged 节点（可通过 `--allow-tailscale-login` / `--allow-tailscale-tag` 显式放行），并拒绝本机节点自连绕过本地用户隔离。调用端先通过本机 `tailscaled` `/localapi/v0/status` 确认目标属于当前 Tailnet 且满足授权策略，再经 WireGuard 隧道直连并核验 `x-kite-acp-auth: tailscale` 探针，免除静态 `tokenFile` 与临时 SSH 转发。
  - **纯 Loopback + Token 模式（`--auth token`）**：网关仅监听 loopback（`127.0.0.1` / `::1`）；跨机器经已信任 SSH 端口转发（`BatchMode=yes`、`StrictHostKeyChecking=yes`）；WebSocket upgrade 前校验 Bearer Token，且 Kite peer 客户端发送 Bearer Token 前先验证 nonce/HMAC endpoint proof（`x-kite-acp-challenge` / `x-kite-acp-proof`）。
  - 所有认证模式均保留 provider API 密钥与登录态在执行主机，均拒绝带浏览器 `Origin` 头的请求。
  - 工作目录必须为绝对路径且经 `realpath` 校验落在 `--workspace` 白名单内；Linux 网关必须在用户级 `systemd` 资源层级下运行，以维持 cgroup v2 agent 预算。
- **不重放与有界约束**：
  - 断线、超时或客户端关闭**不得终止远端 owner**，也不得自动重放用户输入、审批或构建；显式取消经 `session/cancel` 转发。
  - 单条消息上限 `2 MiB`、输出排队上限 `4 MiB`、单连接最大并发待处理请求与会话绑定数受硬上限约束，网络层不提供任意 shell RPC。
  - 当前 `kite acp task` 与 `kite acp mcp`（`kite_remote_task`）要求显式指定 `peer`、`cwd`、`provider`（可选 `sessionId`、`expectedRevision`、`allowCommands`），不做自动负载均衡。

### 1.3 基于资源的默认选机

- 客户端的候选范围是已保存、已连接且发现至少一个可用 provider 的主机。Rust Core 计算建议，原生界面打开每个新建会话窗口时读一次。用户可以改选，窗口内资源刷新与创建失败都不得自动改选主机。无可推荐主机时保留手动选择，所有创建仍受执行主机准入约束。
- 参与评分的主机必须有新鲜资源样本且 `can_start_agents=true`；在支持 Agent 内存预算的主机（`budget_supported=true`，Linux）上还必须已落实内核硬限额（`limit_enforced=true`），而在无 cgroup 硬限额的平台（`budget_supported=false`，macOS）上按主机内存占比、CPU、温度与 Agent 进程数参与评分。资源数据缺失、未知或严重内存压力、CPU 使用率不可用或达到 95% 时，主机退出默认候选。Node 核对本机样本年龄。客户端用单调时钟检查自观察到新样本以来的时间。新鲜期限均为 15 秒。
- 使用同一个 Rust 评分，分数越低越优先。正常内存压力加 0 分，预警加 3000 分。再加 `round(CPU 使用百分数 × 10)`、`round(1000 × max(主机内存紧张比例, Agent 预算占用比例))` 和至多 100 分的 Agent 进程数。主机比例为 `1 - 可用内存 / 总内存`。Agent 比例为 `(已用预算 + 启动预留) / 预算上限`，已用预算已含迁移预留。分数相同时按主机 ID 或 peer 名字稳定排序。
- `kite acp spawn` 与 `kite_session_spawn` 的对端解析与自动发现统一通过 `@kite/auth` 的 `AuthRegistry` 执行（默认启用内置 Tailscale 发现，同时支持可选私有 `peers.json` 覆盖）。明确指定 peer 时优先匹配私有 `peers.json`（含免密钥 provider 别名条目），未命中时回退至已注册提供方（默认本机 `tailscaled` 在线的同账号主机）的隐式解析。省略时，合并私有 `peers.json`（若存在）与 `AuthRegistry` 自动发现的在线桌面/服务器节点（排除本机自身与 `android`/`ios` 移动设备，按端点去重），并行探测至多 16 台，探测总期限 15 秒。经认证的 v2 网关在 `controlMethods` 广告 `_kite/host/placement`，按请求的 provider 和绝对 `cwd` 验证可用性与真实路径白名单，并通过本机 Node 的只读资源接口返回分数。资源分数不可用或能力缺失的 peer 不参与默认选机。
- 创建只发往选中的一台主机。成功结果包含实际 `peer`。提交、查询、读回及恢复继续使用这个 peer 和该会话 ID。创建失败、超时或断线时不得改选并重发。模型与权限校验、路径约束、写锁及启动预算仍由目标主机执行。
- 子任务继续派发时执行同一默认算法。调用端使用自己的可信 peer 清单，血缘指向实际发起派发的直接父会话。根会话与直接父会话的位置不限定子任务的执行主机。

---

## 2. 异步会话控制与协作治理（RFC 0033）

### 2.1 控制面与恢复

- 网关在 ACP v1 `initialize` 的 `_meta.kite` 发布 `controlPlaneVersion: 2` 与 `controlMethods`。CLI 和 MCP 提供 `spawn`、`send`、`answer`、`decide`、`status`、`read`、`list`、`wait_any`、`cancel`、`release`。Agent 发起的新任务统一使用 v2。同步 `kite acp task` 和 `kite_remote_task` 保留给已有自动化。
- `send` 通过既有 owner 启动一轮，收到 owner 确认后即可返回稳定 `turnId`。可短等至多 30 秒。关闭提交连接或等待超时只结束当前等待。恢复时以 `status` 的活跃或最近轮次和 `read` 返回为准。投递结果不明确时先查事实再决定是否发送。
- 子任务的结构化问题经 `status` 和 `wait_any` 交给直接父会话。父任务有把握时直接答复，遇到不确定的决策时在自己的会话中提问，获得答复后再逐级回传。CLI/MCP 从本机核实调用者，执行端 `_kite/session/answer` 匹配已记录的直接父会话与当前 `questionId`。阻塞表单使用原请求 ID，异步表单按 call ID 关联，轮次结束后通过原会话续答。父任务在已有授权范围内处理独立审批请求，使用 `_kite/session/decide` 匹配当前 `approvalId` 并选择 provider 提供的单次决定。超出授权或有疑问时逐级提问，只有根任务向用户提问。普通答复不能作出审批，断线不重放。
- `status`、`list` 和 `wait_any` 读取 owner 的活动、交互和终态。单次等待至多 60 秒，支持状态 `revision` 游标。跨 peer 聚合由 CLI/MCP 并发发起，首个就绪结果返回后关闭其他观察连接。MCP 对读取、取消、等待和提交分别限制并发。只读观测接口（`list` / `status` / `read` / `wait_any`）面向已认证同用户暴露所有受支持 `CHAT_PROVIDERS` 会话（含默认建在 `$HOME` 或原 worktree 已删除的历史会话，且在目录不存在或位于 `--workspace` 外时不触碰其工作目录文件系统），并显式返回 `inWorkspace`、`cwdExists` 与 `preview`；`list` 默认按最近更新时间倒序排列并支持 `query` 过滤。写/执行类操作（`spawn` / `submit` / `session/new` / `session/resume` / `attachment`）与 `cancel`/`release` 仍严格受 `--workspace` 白名单约束（其中 `cancel`/`release` 允许回收位于 `--workspace` 内但工作目录已删除的会话），并在 `initialize` `_meta.kite.workspaces` 及越界报错中明确给出允许的根目录列表。
- `read` 按轮次取回公开回复与工具摘要，默认预算 64 KiB，响应硬上限 256 KiB。裁剪保留尾部并设置 `truncated`。除已完成的近期持久化投影与原始历史轮次外，还支持回读进行中（`working`）轮次的实时阶段输出、崩溃/未闭合最后一轮已落盘回复（标记 `completed: false`），以及通过 `recentTurns`（1–16，与 `turnId` 互斥）按时间顺序取回最近多轮用户消息、回复与工具摘要用于跨机上下文交接。历史轮次超过窗口时返回不可用。
- `cancel` 按目标会话显式中断当前轮次。空闲可直接返回当前终态。`release` 对活跃任务默认返回保留状态，调用方可显式请求先取消。回收前由既有生命周期适配器验证 owner 身份、空闲状态和持久化，保留目录与原始历史。

### 2.2 目录、工作区和人工介入

#### 任务分工与会话来源

- 当前任务的拆解与并行步骤直接派发为子任务，由当前父会话汇总结果。用户已明确要求顶层独立会话时，直接使用 `--standalone`（MCP `standalone: true`）。
- 途中发现与主任务无关的异常或缺陷时，先简述发现与影响，主动提议另开顶层独立会话排查。子任务按第 2.1 节逐级转达，根会话优先通过 provider 结构化提问工具征得用户同意后再创建。不得静默启动后台任务、在当前上下文展开排查或将其派为子任务。
- **全体 provider 使用同一套调用方核验规则。** CLI 和 MCP 在 `spawn`、`answer`、`decide` 每次请求时都由[会话层](../../packages/providers/src/acp-caller.ts)核实本机来源。适配器负责提供可核验的运行时信息。会话层必须匹配唯一未归档的会话，给出机器、Kite 会话 ID 和 provider。创建时按下节读取当前权限。工具参数、工作目录、最近活跃记录均不能证明调用方身份。
- 受管 harness 使用 `KITE_SESSION_ID`，Codex 命令行使用 `CODEX_THREAD_ID`。Kite 为 Codex 启动的 ACP MCP 使用专属连接核验所属进程和当前线程，见[会话与 provider 规范](sessions-and-providers.md#42-各-provider-关键规则)。已提供的绑定无效、来源冲突、身份不唯一或会话已归档时直接报错，不得退回外部调用方策略或向对端创建会话。
- `kite acp spawn` 与 `kite_session_spawn` 均禁止同时指定 `standalone: true` 和 `parent`。默认绑定 `delegation.parent`，显式父引用必须匹配调用方。独立会话只写 `delegation.spawnedBy`，发起方无权代答、代批。完全没有受管绑定的外部调用方须提供完整父引用或显式选择独立会话，后者不写 `parent` 和 `spawnedBy`。
- `SessionDelegation` 中的 `parent?: SessionParent` 与 `spawnedBy?: SessionParent`（Rust `spawned_by: Option<SessionParent>`，协议字段 `spawnedBy`）互斥。目录写入与 CAS 更新保留可选 `delegation`，`session/list` 在有值时返回 `_meta.kite.spawnedBy`。旧记录沿用独立会话语义。遇到格式合法但当前适配器不认识的 provider 时，读取隔离该条目，后续目录写回完整保留其原始 JSON。
- 目录支持按父机器、父会话、标签和状态筛选。仅 `parent` 参与父机器、父会话筛选和配额统计。每台执行主机按父机器与父会话组合最多保留 16 个未释放子会话，独立会话不占用此配额。
- Rust Core 将已认证机器身份和会话 ID 用于统一投影 Codex 原生后代及派生会话（附带 `delegation_policy`、`inherited_from_parent`、`role`、`label` 与多 Agent 阶段汇总 `workflow_summary`）。离线的派生任务标记为离线。打开目标会话绑定主机与会话后统一发布选中状态。查看子任务不会把它的提问或审批交给用户。
- 会话和轮次可选模型及思考强度需通过 owner 目录验证。服务档位使用目标 Codex 模型公布的值。附件为执行主机上的本地文件引用，路径和 cwd 均需经过真实路径白名单校验。显式声明写入的会话在同一真实 cwd 竞争写锁时返回冲突，Git 工作区可查询分支与工作树路径。

#### 独立会话默认设置

- macOS 设置、Android 主机设置和 Windows 主机管理提供独立会话的模型服务、模型、推理强度和权限选项。各客户端在本地保存一份偏好，离线可改，适用于该客户端的全部工作区。主机和其他设备均不同步此配置。
- 「模型新开的独立会话」只设置一组启动选项。选择智能体会替换这组设置中的智能体，不会修改该智能体的全局默认。切换智能体重置模型和推理档位，权限保持不变。手动新建、当前会话和子任务（子会话）均不应用此设置。
- 模型与推理强度使用选择器。即使智能体跟随 Kite 默认，也直接显示该智能体的候选项。明确选择模型或推理档位时固定对应智能体。模型名称只用于展示，保存 ID。默认模型和同一型号的固定选项之间切换时，保留推理档位。实际型号改变时才清空档位。
- 预览只显示 Kite 明确指定且目录支持的默认档位，其余由执行主机决定，不能将当前聊天的档位推断为新会话默认值。默认项保持参数缺省。列表外模型可手动输入 ID 和可选强度，已保存的档位移出列表时保留原值并提示。
- 候选项优先采用本机已连接聊天的真实模型目录，其次使用最近一次连接时在本机保存的该智能体目录。首次离线使用随客户端提供的 Antigravity 和 Codex 参考目录，其他智能体可保留默认值。参考目录不授予访问权限，不能向真实目录补入额外型号或推理档位。打开设置不启动会话，也不向主机读写偏好。
- 后端协议第 10 版允许客户端随 `turn/start` 附带 `_kiteStandalone`。未配置或恢复默认后省略该参数，沿用原有选机、模型和权限行为。参数只在内存中关联到实际执行的消息和发起连接，轮次结束或连接断开即释放，禁止写入配置、模型输入、队列文件或会话历史。
- 受管 owner 在实际投递或出队时才切换参数，排队回执不影响仍在执行的消息。各代节点均通过当前 owner 私有套接字读取。Codex 代理在转发前移除参数，成功回执才生效。支持热交接的节点通过私有 Unix 套接字向新代提供仍由旧连接持有的参数，后续接管或清空后旧连接不得删除新值。
- CLI 和 MCP 只在已核实的 `spawnedBy` 独立会话启动前按当前调用方获取本轮参数。子任务和外部请求沿用原有行为。新会话仍按原协议记录实际采用的选项。
- 显式指定的启动参数优先。切换模型服务会清除原模型和推理强度，切换模型会清除原推理强度。执行主机校验可用选项。用户打开会话时，客户端依据执行端记录的 `acp_selection` 和实际权限显示选择，用户修改过的选项优先。基础委派策略不代表接管后的实时权限，禁止将推断的权限作为用户编辑回写。
- 默认权限跟随发起会话。用户还可选择人工审批、严格限制或要求自动执行。自动执行与显式 `--turbo` 使用同一校验，条件不足时在启动前报错。保存偏好不会授予额外权限。

#### 创建与提交的权限校验

子任务与顶层独立会话按同一规则核验调用方当前权限。CLI/MCP 以本机目录和权威运行态为准，`strict` 限制优先。自动档位包括 Antigravity / Pi `tool_permission = turbo`、Ply `approval_mode = bypass | auto`、Codex 经 `pid`/`start_ticks` 绑定核实的单轮 `approvalPolicy = never` 或 live/config `approval_policy = never`，以及本机核实的 `auto` / `isolated_auto` 会话。

| 调用方 | 默认策略 | 继承与限制 |
| --- | --- | --- |
| 已核实的 Turbo / Full-Auto 会话 | `auto` | 继承时设 `inheritedFromParent: true`。显式选择 `human_in_the_loop`、`strict` 或 `isolated_auto` 时不设此标记。 |
| 已核实的普通人工审批会话 | `human_in_the_loop` | 禁止申请 `auto`。 |
| 已核实的 `strict` 会话 | `strict` | 禁止申请 `auto` 或 `isolated_auto`。 |
| 外部父引用、未核实的外部独立会话、无来源的原始 ACP 请求 | `strict` | 禁止申请 `auto`，不得设置 `inheritedFromParent`。 |

- 执行端 `/acp` 的 `session/new` 必须拒绝同时携带 `parent` 与 `spawnedBy`。令 `provenance = delegation.parent ?? delegation.spawnedBy`。若 `policy === "auto"` 或 `inheritedFromParent === true`，则两者必须同时成立且 `Boolean(provenance)` 为真。
- `_kite/session/submit` 以目录中的当前基础策略为准。禁止从 `strict` 提权到 `auto` / `isolated_auto`，仅基础策略为 `auto` / `isolated_auto` 时才允许使用 `auto`。
- `strict` 仅对完整命令与 cwd 均匹配白名单的请求放行一次。`human_in_the_loop` 下，子任务由直接父会话逐项处理，无需执行主机有在线用户。仅独立会话的人工审批要求执行主机的 Kite Node 可达，问题与审批直达用户客户端和 Inbox。
- `auto` 复用目标 provider 的会话级自动档位（Antigravity / Pi `turbo`、Codex `approvalPolicy: "never"` 并自动放行匹配审批、Ply `bypass`/`auto`），不强制独立 Git linked worktree，仍须校验 `realpath` 工作区白名单与 `writeLock`。`isolated_auto` 必须校验显式声明的独立 Git linked worktree 与已知活动会话的工作目录无重叠，且 `kite_session_spawn` / `kite acp spawn` 在未显式传入 `worktreeIsolated: true` 时即前置拒绝。
- **显式 Turbo 门禁（fail-closed）**：`kite_session_spawn` / `kite acp spawn` 支持显式 `turbo: true`（CLI `--turbo`）。若显式传入非自动策略（`strict` / `human_in_the_loop`）直接报错；若调用方已是已核实的 `auto` 则解析为 `auto`；若调用方非 `strict` 且显式声明 `worktreeIsolated: true` 则解析为 `isolated_auto`；否则立即报错，禁止静默降级为人工审批。`spawn` 回执在 `_meta.kite.turboActive` 显式回报目标会话是否处于自动/Turbo 档位。
- 经 ACP 提交的 `strict` 和 `human_in_the_loop` 轮次显式采用 Antigravity / Pi 的常规权限档位（`default`），或已公布的 Ply `ask` 档位。兼容的短任务同样采用严格审批。

#### 人类接管与降权

仅对存在 `delegation` 且无 `delegation.parent` 的顶层独立会话，在用户从 Kite UI 直接发起 `turn/start` 时处理（受管 harness 的 `_kiteRequireIdle !== true`，或 Codex 客户端代理流中的 `turn/start`）。仅查看、经 ACP 提交或在派生子会话中发起轮次均不触发此变更。

- 原策略为 `strict` 时，无论用户选择手动（如 `default` / `on-request`）还是自动档位（如 `turbo` / `bypass` / `never`），宿主机均将 `sessions.json` 中的 `delegation.policy` 改为 `human_in_the_loop` 并清除 `inheritedFromParent`。
- 原策略为 `auto` / `isolated_auto` 时，仅在该轮显式切回人工审批（`tool_permission` 非 `turbo`、`approval_mode` 非 `bypass` / `auto`，或 Codex `approvalPolicy` 非 `never`）时执行同样的更新。不得将缺省参数视为降权。Codex 省略 `approvalPolicy` 时保持当前线程的权限及其进程绑定记录。用户选择“使用当前主机设置”时，客户端发送前重新读取主机配置，校验并提交具体值，代理据此更新进程绑定记录与委派策略。无法确认有效设置时拒绝发送。
- 本轮执行与后续派发子任务或独立会话时，均以用户选定的实时权限为准。用户选择 Turbo / Full-Auto 后可按核实结果继承，降权后不得沿用旧的自动权限或通过 ACP `submit` 恢复 `auto`。

### 2.3 独立网关的版本

Linux 安装器更新 `kite-node` 后可在安装结果中报告活跃的 `kite-acp.service`。Node 热交接涵盖 Node 的监听器和连接，网关的适配器版本由其独立单元启动时确定。旧网关应在受管任务空闲，且确认单元的停止范围后安排刷新。

验收证据见 [RFC 0033 实施记录](../../rfcs/0033-cross-provider-async-session-control.md#8-实施与验收记录)。
