# 跨供应商长会话协作开发规范

> 范围：内部开发；在实施、修改或排查 [RFC 0033](../../rfcs/0033-cross-provider-async-session-control.md)（跨供应商长会话异步控制面）时阅读。
> 状态：开发规范（与 RFC 0033 草案配套；以 [SPEC](../../SPEC.md) 和 [网络 ACP 规范](../spec/network-acp-and-collaboration.md) 为边界）。

本文面向具体编码与验收环节，明确跨供应商长会话控制面的**代码落点、协议校验红线、状态机约束、安全边界与分阶段测试验收标准**。

---

## 1. 模块边界与代码落点

任何实现必须通过 `bun run check`（含 `scripts/check-boundaries.ts`）与 `cargo test`，严格遵守既有单向依赖：

| 层次 / 文件 | 负责内容 | 禁止事项 |
| --- | --- | --- |
| `packages/protocol/src/index.ts`<br>`packages/protocol/src/acp.ts` | 校验 `SessionParent`、`SessionDelegation`（`parent` 与 `spawnedBy` 互斥）、`DelegationPolicy`、`RemoteSessionState`，定义 `ACP_READ_LIMIT`（`256 KiB`）、`ACP_MAX_CHILDREN_PER_PARENT`（`16`）等常量 | 不得引入 Node/Bun 进程或文件系统依赖；不得使用 `any` 或跳过字段校验 |
| `packages/providers/src/catalog.ts` | 在 `SessionRecord` 读写与原子修订号 CAS 更新中保留可选 `delegation` 及来源，持久化人类接管后的策略 | 不得破坏旧版 `sessions.json` 读取；不得在目录中存对话正文或密钥 |
| `packages/providers/src/owner.ts`<br>`packages/providers/src/codex.ts`<br>`crates/kite-app/src/host_node/proxy.rs` | 在受管 harness、Bun Codex 代理与原生 `kite-node` Codex 代理的 `turn/start` 识别人类接管和显式降权 | 不得因 ACP 提交触发接管或改写派生子会话策略 |
| `packages/providers/src/acp.ts`<br>`packages/providers/src/acp-control.ts` | `KiteAcp` 发布 v2 能力，透传 `model`/`effort`/`serviceTier`，实现异步控制、四档权限校验、交互路由和同 `cwd` 写锁检测。`session/list` 返回已有的 `spawnedBy` | **严禁**在 `KiteAcp` 中新增独立模型循环；**严禁**绕过 `HarnessLifecycle` 直接 `kill` 未知进程；**严禁**在断线时重放 prompt 或审批 |
| `packages/providers/src/acp-caller.ts` | 统一核验 `spawn`、`answer`、`decide` 的调用方，提供创建时的实时权限 | 不得从工具参数推断权限或把核验失败的受管调用当作外部调用 |
| `packages/host/src/acp.ts` | 提供 `kite acp` CLI 与 MCP v2 工具及兼容 `kite_remote_task`，依照核验结果绑定任务来源，跨 peer 并行 `wait_any` 与读写分桶限流 | 不得把 token、SSH 私钥或 provider API key 打印到 stdout/stderr/日志，不得取消 `StrictHostKeyChecking=yes` |
| `crates/kite-agent/src/sessions.rs`<br>`crates/kite-agent/src/subagents.rs` | 保留 `SessionDelegation.spawned_by`（协议字段 `spawnedBy`）。仅 `parent` 使 `is_delegated_child()` 返回 `true`，与 Codex 原生后代统一投影为 `AssociatedTask` | 不得在 Rust 中拼接 UI 文案；不得把缺失实时事实伪造成 `working` |
| `crates/kite-app/src/core.rs`<br>`crates/kite-app/src/host_node/` | 多主机目录下关联父子会话、推送待审批/待回答通知（复用 RFC 0017）、处理客户端“打开并接管”原子切主机切会话 | 不得在点击通知时自动批准或发送消息；不得在切换选中项时丢失后台运行态 |
| `crates/kite-ffi/` 与原生客户端（`android/`、`macos/`、`windows/`） | 暴露更新后的 `AssociatedTask`（含来源主机、provider、状态与打开接管动作）；与主聊天复用同一条目渲染组件 | 不得在 ViewModel 实现协议逻辑；不得手改 UniFFI 生成绑定 |
| `docs/agent/collaboration.md` | 仅在能力真实落地验收后，同步更新暴露给运行中 Agent 的精简使用指南 | 未实现的能力不得提前写入 `docs/agent/` |

---

## 2. 状态机与幂等红线

### 2.1 状态推导规则

服务端 `_kite/session/status` 必须按真实 owner 运行事实推导 `RemoteSessionState`，优先级如下：

1. 已归档且无运行 owner → `released`
2. owner 存在未决审批请求 → `waiting_approval`
3. owner 存在未决提问请求 → `waiting_question`
4. owner 存在进行中 turn → `working`
5. 最近一轮 turn 终态为 `failed` 或 owner 异常中断 → `failed`
6. 其余空闲态 → `idle`

禁止凭“WebSocket 刚发完请求”或过期缓存猜测状态；无法核实 owner 状态时必须返回明确错误，不得静默伪装为 `idle`。

### 2.2 不重放与幂等边界

| 操作 | 是否幂等 | 断线 / 超时处理规则 |
| --- | --- | --- |
| `list` / `status` / `read` / `wait_any` | **是** | 允许调用方安全重试 |
| `spawn` | 否（新建会话） | 断线后先按 `label` 查 `list`，仅子任务追加父机器和父会话过滤，避免重复创建 |
| `send` / `_kite/session/submit` | **否** | **绝不自动重放**；调用方须先 `status` 检查 `activeTurnId` / `lastTurnId` 再决定是否 `read` 或补发 |
| `cancel` | 准幂等 | 若目标已空闲返回当前终态而非破坏状态 |
| `release` | 准幂等 | 校验活跃 turn（默认拒绝释放运行中任务）；复用 `HarnessLifecycle` 确保上下文已落盘后再回收 |

---

## 3. 安全与资源防护要求

1. **工作区与附件路径边界**：
   - `cwd` 与所有本地附件 `resource_link` 路径都必须经 `realpathSync` 校验位于 `--workspace` 配置根目录内，拒绝符号链接逃逸与 `..` 穿越。
2. **四档权限策略校验与人类接管**
   - `spawn` 中 `standalone: true` 与显式 `parent` 互斥。遵循[统一调用方核验规则](../spec/network-acp-and-collaboration.md#任务分工与会话来源)，覆盖受管 harness、Codex 命令行和没有命令行线程标识的 Codex MCP。默认绑定 `parent`，独立会话只记 `spawnedBy`。两者均按本机权威运行态解析权限。
   - 仅已核实的 Turbo / Full-Auto 调用方默认继承 `auto` 并设 `inheritedFromParent: true`，显式选择其他三档时省略标记。`auto` 保留 `realpath` 与 `writeLock` 校验，不强制独立 Git linked worktree。
   - 普通人工审批调用方默认 `human_in_the_loop`。`strict` 调用方默认 `strict`，并禁止 `isolated_auto`。无任何受管绑定时，外部父引用与显式独立会话均默认 `strict`，后者不写 `parent` 或 `spawnedBy`。上述调用方均不得申请 `auto` 或设置继承标记。
   - 执行端 `session/new` 拒绝同时携带 `parent` 与 `spawnedBy`，无来源的原始请求默认 `strict`。`auto` 与 `inheritedFromParent: true` 必须成对出现且 `delegation.parent ?? delegation.spawnedBy` 有值。`_kite/session/submit` 只允许基础策略为 `auto` / `isolated_auto` 的会话使用 `auto`，并禁止 `strict` 提权到 `isolated_auto`。
   - `strict` 仅放行 `allowCommands` 精确匹配且 `raw.cwd === session.cwd` 的命令。`isolated_auto` 须显式声明 `worktreeIsolated: true`，并由执行端验证为独立 Git linked worktree、与已知活动会话无目录重叠且 provider 允许该档位，否则拒绝 `spawn` / `send`。
   - `human_in_the_loop` 下仅独立会话要求执行主机的 Kite Node 可达，问题与审批直达用户客户端与 Inbox。`spawnedBy` 无权代答、代批。子任务由直接父会话检查完整参数，按原请求 ID 分别通过 `_kite/session/answer` 答复问题、`_kite/session/decide` 作一次性决定。存疑或缺少授权时在自己的会话提问，再逐级回传。
   - 仅当 `delegation` 存在且无 `parent` 时，受管 harness 的 `turn/start`（`_kiteRequireIdle !== true`）或 Codex 客户端代理流的 `turn/start` 才可触发人类接管。原策略为 `strict`，或原为 `auto` / `isolated_auto` 且该轮显式切回手动审批时，将目录策略改为 `human_in_the_loop` 并清除 `inheritedFromParent`。本轮执行与后续派发按 UI 实时权限核验，ACP `submit` 不得恢复已撤销的 `auto`。
3. **写锁与并发防踩踏**：
   - 同一 `cwd` 上存在 `writeLock: true` 且状态为 `working` / `waiting_approval` / `waiting_question` 的会话时，拒绝新的 `writeLock: true` 会话（除非调用方显式指定不同 worktree 路径）。
4. **配额与防爆上下文**：
   - 每台执行主机按 `parent.machine` 与 `parent.sessionId` 统计，未释放子会话上限为 `16`。独立会话不计入配额。
   - `_kite/session/read` 默认截断上限 `64 KiB`，显式 `maxBytes` 最大 `256 KiB`，超长输出按尾部优先保留并显式标注 `truncated: true`；
   - `kite acp mcp` 读写分桶：写/长等操作与只读 `status`/`read`/`list`/`cancel` 互不阻塞。

---

## 4. 分阶段测试与验收矩阵

遵循 [SPEC 治理与验收基线](../spec/governance.md)，四类证据必须分别通过并记录，不得互相替代：

### 阶段 P0：异步控制面与协议层

- **静态与边界检查**：`bun run typecheck && bun run lint`（含 `scripts/check-boundaries.ts`）。
- **Bun 单测与真实 Socket 夹具**（`packages/providers/test/acp.test.ts`、`packages/host/test/acp.test.ts`）：
  - `submit` 非阻塞立即返回 `turnId`，长任务超过原超时窗口不断线丢失；
  - 模拟传输中途断开后重连，通过 `status` + `read` 准确取回断线后完成的最终回复与工具摘要，且确认远端 turn 仅执行 1 次（无重放）；
  - `wait_any` 多会话并发中，首个完成/进入等待审批立即返回，超时返回 `timedOut: true` 不取消远端任务；
  - `model` / `effort` 非法值拒绝、有效值准确送达后端；
  - `release` 拒绝释放运行中会话（除非 `forceCancel: true`），空闲会话确认落盘后释放 owner 且保留历史；
  - 超过每父会话 16 个子会话配额、越界路径、`read` 超字节上限均被正确拦截或截断。

### 阶段 P1：血缘、父任务决策与客户端收纳

- **Rust 单测**（`cargo test`）：`SessionDelegation` 序列化兼容旧目录、`AssociatedTask` 合并 Codex 原生后代与跨供应商派生会话、离线主机不误标为运行中、点击通知仅导航不自动审批。
- **真实跨供应商联调验收**（本机 `wen-h255` 与/或 `wen-mini`，真实启用两个不同 provider，如 Antigravity ↔ Codex 或 Codex ↔ Ply）：
  - 主会话派生子会话执行真实代码/测试任务，途中主会话模拟断线/重置上下文后，通过 `list` + `status` + `read` 恢复并验收真实工具退出码；
  - 触发一次子任务审批，验证直接父任务通过 `wait_any` 收到请求且用户端无子任务通知。父任务通过 `decide` 回传决定后验证远端继续执行。
  - 结束后调用 `release`，确认目标主机子会话 owner 进程退出、内存回落且会话历史仍可在 Kite 查看。

### 阶段 P2：隔离协作与对称扩展

- **Worktree 隔离验证**：两个不同供应商并发在同仓库不同 worktree 写入无冲突；指向同一 `cwd` 声明 `writeLock: true` 时被明确拦截。
- **权限边界验证**：验证 `isolated_auto` 在未隔离目录或不受管理约束允许时被拒绝，绝不修改全局 provider 配置。
