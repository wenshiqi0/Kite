# RFC 0041：会话身份与终端运行时解耦及 `herdr-core` 双模兼容

> 编号：0041 · 状态：Phase 2 主机端试点 · 创建：2026-12-08
> 相关：[RFC 0032](0032-antigravity-acp.md)、[RFC 0033](0033-cross-provider-async-session-control.md)、[RFC 0034](0034-resource-aware-session-placement.md)

## 背景

Kite 早期假设所有非受管终端代理（Codex、Claude）都运行在 Herdr TUI（`herdr 0.9.5` `remote-api-bridge`）的 workspace/pane 中，导致“会话逻辑身份”与“Herdr 终端句柄”在多处强耦合：

1. **标识耦合**：`packages/providers/src/codex.ts` 中 `paneKey()` 仅接受 `w1:p1` 正则、`ensure()` 强制读取 `HERDR_PANE_ID` 与 `HERDR_SOCKET_PATH`、`sameReference()` 要求 `source` 字段字面完全相等（如 `"herdr:codex"`），导致同一条 Codex/Claude 原生会话在从 Herdr TUI 迁移到 `herdr-core`（`hc`）或无 Herdr 直连模式时会分裂出重复会话并丢失目录关联。
2. **宿主强依赖 Herdr 二进制**：`crates/kite-app/src/host_node/mod.rs` 的 `Config::validate()` 要求 `herdr` 必须为绝对路径，`validate_args()` 仅放行单一 `config.herdr` 路径，且 `notifications::start` 始终传参 `--herdr <config.herdr>`。这使得仅使用受管 harness（`antigravity` / `ply` / `dsh`）或直连 Codex `app-server` 的主机无法在无 Herdr 环境下正常接入 Kite。
3. **面向 `herdr-core` 演进**：上游 Herdr 正在向 headless 守护进程 + `hc` CLI（`herdr-core`）演进。Kite 必须在保持现有 `herdr 0.9.5` 生产主机零回归的同时，完成面向 `herdr-core` 与无 Herdr 主机的协议与存储解耦。

## 目标

- **持久化会话身份与临时运行时附着解耦**：
  - `SessionRecord` 的逻辑主身份固定为 `(record.id, reference)`；对于原生 `id` 类型会话（`codex` / `claude`），跨来源匹配键升级为规范三元组 `(agent, kind, value)`（允许 `herdr:*` / `hc:*` / `kite:*` 来源互通），保持已有 `record.id` 与历史投影缓存键（`history::key`）100% 不变；
  - 新增可选 `runtime` 附着对象记录当前承载后端，与历史字段 `terminal_id` / `pane_id` / `workspace_id` 并存，确保旧客户端零破坏。
- **双模终端后端与无 Herdr 优雅降级**：
  - 支持三种主机终端后端模式：`herdr_tui`（既有 `herdr 0.9.5` `remote-api-bridge`）、`herdr_core`（`hc` JSON CLI 适配）、`none`（无 Herdr 模式，受管 harness 与直连 Codex `app-server` 完整可用）；
  - 通过 `kite-node version` / `status`（`api-version`）显式通告 `terminalBackends` 与当前检测到的 `terminalBackend`，并在无 Herdr 主机上允许 `configuration.herdr.executable: null`。

**不做的事：**

- 不在 Wave 2 中删除或破坏既有 `herdr 0.9.5` 的 `remote-api-bridge` 协议、`pane.report_agent_session` 校验或现有 `sessions.json` 字段；
- 不允许通过 `--herdr` 桥接参数执行任意非受信任路径的二进制文件（即便支持 `hc`，也必须匹配受信任 `PATH` 中解析的唯一可执行 `hc`）；
- 不更改 `kite:harness`（`antigravity` / `ply` / `dsh`）的严格来源绑定语义。

## 设计

### 1. 会话身份与 `RuntimeAttachment` 模型

在 `sessions.json` 的 `SessionRecord` 中，保留现有扁平字段（向后兼容），新增可选 `runtime` 字段：

```json
{
  "id": "a1b2c3...",
  "provider": "codex",
  "title": "Fix auth flow",
  "cwd": "/workspace/demo",
  "archived": false,
  "reference": {
    "source": "herdr:codex",
    "agent": "codex",
    "kind": "id",
    "value": "11111111-2222-3333-4444-555555555555"
  },
  "terminal_id": "hc:t1",
  "pane_id": "hc:t1",
  "workspace_id": "hc",
  "runtime": {
    "backend": "herdr_core",
    "handle": "t1",
    "workspace_id": "hc",
    "owner_id": "11111111-2222-3333-4444-555555555555"
  }
}
```

- `runtime.backend` 枚举：`"herdr_tui" | "herdr_core" | "kite_harness" | "direct"`。
- `catalogWrite` 兼容策略：若新客户端写入 `runtime` 则校验字段合法性（禁止控制字符、限制长度）；若旧客户端执行 CAS 更新时未携带 `runtime`，主机端自动保留前序记录中的 `previous.runtime`，防止旧端覆盖清空。

### 2. 跨运行时规范匹配与删除围栏

- **规范引用匹配（`sameCanonicalReference`）**：
  - 精确相等快速路径保持不变；
  - 当 `agent ∈ {"codex", "claude"}`、`kind === "id"`、两端 `source` 均属于受信任前缀（`herdr:` / `hc:` / `kite:`）且 `value` 一致时，视为同一会话。
  - 当同一 Codex 线程原本在 `herdr:codex` 中发现、随后在 `hc:codex` 或 `kite:codex` 中恢复时，保留原 `record.id` 与完整聊天历史，不产生重复会话条目。
- **跨来源删除围栏（`deletionMarkers`）**：
  - 除既有 `id-<session_id>` 与 `ref-<sha256(source,agent,kind,value)>` 外，对 `codex` / `claude` 的 `id` 引用同时写入 `cref-<sha256(agent,kind,value)>` 标记；
  - 删除会话后，即使主机切换了终端后端（如从 `herdr` 迁移到 `hc`），已删会话也不会因 `source` 前缀变化而复活。

### 3. 泛化 Owner Handle 与无 Herdr Codex 支持

`packages/providers/src/terminal-backend.ts` 将原本仅匹配 `w1:p1` 的 `paneKey` 泛化为三类受校验 Owner Handle（均继续使用 `sha256(handle).slice(0, 20)`，对现有 `w1:p1` 键完全二进制兼容）：

| 运行时后端 | Handle 格式 | 资源隔离启动方式（Linux） | `HERDR_*` 环境变量要求 |
| :--- | :--- | :--- | :--- |
| `herdr_tui` | `<ws>:p<N>`（如 `w1:p1`） | `resources exec-agent`（绑定 pane shell） | 必填（既有逻辑不变） |
| `herdr_core` | `hc:<id>`（`[A-Za-z0-9_-]{1,64}`） | `resources exec-agent`（核验 `kite_record` 后将终端 shell 和 app-server 一起纳入 scope） | 不需要 |
| `direct` | `codex:<uuid>` | `resources exec-harness`（独立 scope） | 不需要 |
| `kite_harness` | `kite-harness-<uuid>` | `budgetCommand` (`exec-harness`) | 不需要 |

- 在 `ensure(pane, binary, explicitCwd?)` 中，`herdr_core` 与 `direct` 模式直接依据显式 `cwd` / `hc read <id> --json` / catalog `cwd` 启动 `codex app-server`，无需依赖 `HERDR_PANE_ID` 或 `HERDR_SOCKET_PATH`。
- 在 `sessionOpen(id, "none")` 下：
  - 受管 harness（`antigravity` / `ply` / `dsh`）完全无需任何终端后端直接打开；
  - `codex` 会话自动以 `codex:<uuid>` 句柄直连 `codex app-server`，并通过 `notificationFacts` 的直连 Codex 探针继续提供通知与状态更新。

### 4. `herdr-core`（`herdr-core` / `hc`）适配器契约

**当前主机路径**。Node 通告 `terminalBridgeApi=1` 时，客户端统一经 Node 查询经 owner 校正的终端清单、进程信息及读写终端。主机通过 `hc connect` 的 `terminal.list` 获取全量终端，常驻的 `events.subscribe` 订阅驱动通知刷新。已有客户端及旧版主机保留下面的 CLI 路径。

Host 侧 `packages/providers/src/terminal-backend.ts` 与 Core 侧 `crates/kite-herdr` 对齐经实机 `herdr-core 0.1.23` 核验的统一 CLI 契约（优先探测官方安装路径 `herdr-core`，其次 `hc`）：

- 能力探测：`herdr-core --version` / `hc --version`（4 秒超时，匹配 `hc <semver>`）
- 列举终端：`hc ls --json` -> 解析 `{"terminals":[{"address":"t1","agent":"...","cwd":"...","name":"...","state":"live"|"finished","status?":"...","turn":0}]}` 并归一化为带 `terminal_id: "hc:<address>"` 及 `runtime: { backend: "herdr_core", handle: "<address>" }` 的标准 `Agent` DTO（普通 shell 如 `bash`/`sh` 映射为 `agent: null`、`status: "idle"`）
- 读取屏幕：`hc read <address> --json` -> 解析 `{"complete":true,"how":"screen"|"history","text":"..."}`
- 读取进程状态：`hc get <address> --json` -> 映射 `pid` / `foreground` / `cwd` / `labels` 至 `pane.process_info`（退出码 `3` 或 `kind == "not_found"` 映射为 `not_found`）
- 创建终端：`hc run --bg --json [--cwd DIR] [--name NAME]`（`--name` 归一为 1..=32 小写 `[a-z0-9_-]`）-> 映射至 `workspace.create`
- 启动与发送输入：`hc send --json <address> -- <text>`（`hc send` 本身已自带粘贴并回车，无需额外 `hc keys enter`，`--` 防止 `-` 开头文本被参数解析误判）与 `hc keys --json <address> -- <keys...>`
- 会话标签：`pane.report_agent_session` 在 `herdr_core` 下以尽力写入 `hc label <address> kite_agent=<agent> kite_session_id=<id> --json` 辅助标记，仍以 `codex app-server` 注册表与 `sessions.json` 作为真源。

### 5. `host_node` 能力发现与安全校验

- `kite-node version` 与 `kite-node status`（`api-version`）新增字段：
  - `"terminalBackends": ["herdr_tui", "herdr_core", "none"]`
  - `"terminalBackend": "herdr_tui" | "herdr_core" | "none"`（实时探测顺序：显式 `""`/`"none"` -> `"none"`；`config.herdr` 指向 `hc` 且可执行 -> `"herdr_core"`；`config.herdr` 可执行 -> `"herdr_tui"`；否则在受信任 `PATH` 探测 `hc` -> `"herdr_core"`，缺失 -> `"none"`）
  - 当 `terminalBackend == "none"` 时，`status.configuration.herdr.executable` 返回 `null`，通知客户端进入无 Herdr 降级模式。
- `validate_args` 校验规则：
  - 放行 `--herdr none` 与 `--herdr ""`（供无 Herdr 主机执行 `session-facts` / `session-open` / `session-delete` / `session-archive-release`）；
  - 放行与 `config.herdr` canonical 路径一致的可执行文件；
  - 放行与受信任 `PATH` 解析到的首个 `hc` 可执行文件 canonical 路径一致的调用；
  - 拒绝任何其他路径（包括非受信任目录下的同名 `hc` 或任意系统二进制如 `/bin/ls`）。
- `notifications::start` 后台扫描使用 `effective_herdr_arg(&config)`，在无 Herdr 主机上自动传参 `--herdr none`，避免因找不到 `herdr` 二进制而中断受管 harness 与直连 Codex 的事件账本。

## 演进与迁移路径

1. **Phase 1（Wave 2，当前已落地）**：双模适配 + `runtime` 附着字段 + 跨源规范匹配与删除围栏 + 无 Herdr 模式可用；对所有既有 `herdr 0.9.5` 主机 100% 向后兼容。
2. **Phase 2（主机端试点）**。实现 Node 身份核验、原生清单与事件、Kite CLI 的只读观察和交互附着、安装器后端选择。图形客户端内部的完整 PTY 模拟器独立规划。见[切换与回退](../docs/herdr-core.md)。
3. **Phase 3（长期）**：在 `herdr-core` 稳定普及后将 `herdr_tui` 标记为兼容维护模式，逐步收敛历史 `pane_id` / `workspace_id` 字段读取逻辑至 `runtime`。

## 备选方案

- **在 `sessions.json` 中直接升级 schema 到 `version: 2` 并删除 `pane_id`**：会导致尚未升级的桌面/移动端客户端立即无法解析目录，破坏滚动升级能力；采用可选 `runtime` 字段与旧字段并存可实现零停机双向前向兼容。
- **直接将 `herdr` 替换为外部 `tmux`**：不具备 `herdr-core` 的结构化 JSON 协议与项目目标架构一致性，且会引入额外用户环境侵入。

## 对 SPEC 的影响

- 延续 `SPEC.md` 中“主机为唯一状态真源、严格参数白名单、私有 `0600` 状态文件、禁止破坏性修改用户环境”的全部不变量；
- Core（`crates/kite-herdr` / `crates/kite-app/src/core/`）与 Host（`packages/providers` / `crates/kite-app/src/host_node`）共同遵循本 RFC 定义的 `api-version` 与 `runtime` DTO 契约。
