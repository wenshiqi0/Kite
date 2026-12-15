# RFC 0042：Pi RPC 接入

> 编号：0042 · 状态：已实现 · 创建：2026-12-15
> 相关：[RFC 0020](0020-session-owner-lifecycle.md)、[RFC 0023](0023-harness-capability-parity.md)、[RFC 0026](0026-session-permissions.md)、[RFC 0032](0032-antigravity-acp.md)、[RFC 0035](0035-provider-system-prompt-and-mcp.md)、[RFC 0041](0041-runtime-identity-and-herdr-core.md)

## 背景与协议选型

Kite 将官方 Pi CLI（`@earendil-works/pi-coding-agent`）作为受管聊天 provider 接入，稳定 provider ID 为 `pi`（纳入 `MANAGED_PROVIDERS` 与 `CHAT_PROVIDERS`，沿用 [RFC 0020](0020-session-owner-lifecycle.md) 的托管生命周期与 [RFC 0041](0041-runtime-identity-and-herdr-core.md) 的 `kite:harness` 会话身份）。

本方案选择**直接以子进程驱动未修改的官方 `pi --mode rpc`**（stdin/stdout 严格 LF 分帧 JSONL），而不是在进程内封装 `pi-agent-core` 或引入社区 ACP 桥接层，原因如下：

1. **订阅与凭据合规**：直接运行官方 `pi` CLI，完整复用主机上 Pi 自身的登录态与认证存储（`~/.pi/agent/auth.json`）及多供应商体系——包括 Google AI Ultra 计划（含 30 天试点/月度额度）、OpenAI ChatGPT / Codex 计划、GitHub Copilot、Kimi Code 及各类 API key——Kite 不提取、不转发、不复制任何账号凭据。
2. **无平行模型循环与进程隔离**：遵守 [SPEC](../SPEC.md) 核心铁律，由官方 Pi 进程持有真实模型循环、工具执行、自动重试与上下文压缩；独立子进程天然纳入宿主机 cgroup v2 内存预算与进程组回收边界，无需额外维护非官方 ACP 适配桥。
3. **严格协议分帧**：Pi RPC 协议要求单条 JSON 记录以 LF（`0x0A`）结尾，禁止按 Unicode 行分隔符（`U+2028` / `U+2029`）切分。Kite 适配器使用自研字节流 `readStrictJsonl` 读取器（仅按 `0x0A` 切分，剥离可选尾部 `0x0D`，单条受 `RPC_LIMIT` 上限约束），通过唯一字符串 `id` 关联异步命令与 `response`。

## 主机发现、配置与能力声明

安装与登录步骤见[主机配置指南](../docs/backend-setup.md#pi)。

- **显式启用与配置**：
  - `KITE_ENABLE_PI=1`：必须精确为 `1` 才启用 `pi`。
  - `KITE_PI_COMMAND`：可选 JSON `string[]` argv 覆盖，默认 `["pi", "--mode", "rpc"]`；未覆盖时按 `PATH` 查找 `pi`，并回退检查 `~/.local/bin/pi`。
  - `KITE_PI_PROVIDER` / `KITE_PI_MODEL`：可选新建会话默认 provider 与模型（默认空；`KITE_PI_MODEL` 支持 `provider/id` 或裸 `id`）。
  - `PI_CODING_AGENT_DIR`：可选 Pi 配置与凭据目录（默认 `~/.pi/agent`）。主机 Node `Config::validate()` 白名单允许 `KITE_ENABLE_PI`、`KITE_PI_COMMAND`、`KITE_PI_PROVIDER`、`KITE_PI_MODEL`、`PI_CODING_AGENT_DIR`、`OPENAI_API_KEY`、`ANTHROPIC_API_KEY`（及既有 `GEMINI_API_KEY` 等）；探针环境透传（`PROBE_ENV_KEYS`）另包含 `PI_CODING_AGENT_SESSION_DIR`、`PI_OFFLINE`、`ANTHROPIC_OAUTH_TOKEN`、`ANTHROPIC_AUTH_TOKEN`、`AWS_PROFILE`、`AWS_REGION` 与代理环境变量。
- **只读发现与探针**：与 Antigravity 一致，Pi 通过 RPC `get_available_models` 发现可用模型，不使用 HTTP `HEALTH_URL` / `modelIds()` 探测。后台发现核验开关与启动命令；只读探针（`inspect: true`）附加 `--no-session`（不写会话文件、不加载系统提示词与运行期扩展、不预加载 MCP、不启动模型轮次），校验 `get_state` 与非空 `get_available_models` 后关闭 stdin 退出。
- **能力声明**：
  - `managed_chat: true`、`models: true`、`attachments: true`、`skills: true`、`release: true`
  - `usage: false`、`pause: false`、`terminal: false`
- **客户端集成**：Android、macOS 与 Windows 从主机验证的 `providers` 目录展示 **Pi**（独立品牌图标与标签），复用同一套 Rust Core 会话、聊天、模型/思考强度、附件、Skills 与审批交互，不展示 Antigravity 专属 Swarm 或额度控件。

## 模型、思考强度、附件、Skills 与事件投影

- **模型与思考强度**：启动时并行调用 `get_state` 与 `get_available_models`，并调用 `get_commands` 刷新命令与 Skills 缓存。由于 Pi 可同时暴露多家后端模型，Kite 使用 `${provider}/${id}` 作为唯一模型 ID（例如 `google-ai-ultra/gemini-4-neon`、`openai-codex/...`），展示名为 `<name> (<provider>)`；目录上限 512 项，超出时优先保留当前活跃模型与 `KITE_PI_MODEL` / `KITE_PI_PROVIDER` 匹配项。思考强度仅在 `model.reasoning === true` 时按 `thinkingLevelMap` 派生可用档位（`off`、`minimal`、`low`、`medium`、`high`、`xhigh`、`max`，`null` 排除，`xhigh`/`max` 仅在映射表声明时提供）。新建无历史会话优先应用 `KITE_PI_MODEL` / `KITE_PI_PROVIDER`（或运行时默认配置）；每轮提交前按需调用 `set_model`（拆分 `provider` 与 `modelId`）和 `set_thinking_level`。
- **附件**：图片以 Pi 原生 `images: [{ type: "image", data, mimeType }]` 随 `prompt` 与 `steer` 发送；普通文件保留在宿主机上传目录供 Pi 工具读取。
- **Skills 与斜杠命令**：`get_commands`（上限 512）经 `skills/list` 暴露给客户端，保留原生命令名（如 `skill:<name>`），对 `source === "skill"` 条目提供去除 `skill:` 前缀的 `interface.displayName`。发送消息时将前导 `$skill` 改写为 Pi 原生 `/skill:<name>`（非 skill 命令为 `/<name>`），并将结构化问答回执信封（`<send_user_message_question_reply>`）解包为可读文本。
- **公开事件投影**：`message_update` 中的 `text_delta` / `text_end`（以及 `message_end` 未流式文本兜底）投影为 `assistant/message`；`tool_execution_start` / `tool_execution_end` 按 `toolCallId` 关联并保留 `isError`、`exitCode` 与文本/图片工具内容；`thinking_start` / `thinking_delta` / `thinking_end` 保持私有，绝不写入公开聊天历史。

## 系统提示词、MCP 注入与会话权限

为满足 [RFC 0035](0035-provider-system-prompt-and-mcp.md) 与 [RFC 0026](0026-session-permissions.md) 且不改写用户 `~/.pi/agent/`、项目 `AGENTS.md` 或 `mcp.json`，每个非探针会话在 `0700` 私有临时目录（`kite-pi-*`）中生成三份 `0600` 运行期文件：

1. `system-prompt.md`：写入 `kiteSystemPrompt({ cwd })`（含全局 Kite 指令、条件共享记忆索引与低磁盘警告），通过 `--append-system-prompt <path>` 传入。
2. `policy.json`（同时经 `KITE_PI_POLICY_FILE` 传入）：保存 `{ "toolPermission": "turbo" | "default" }`。
3. `kite-extension.mjs`（源码内联于 `@kite/providers`，单文件打包零额外资产），通过 `--extension <path>` 加载并调用 Pi 官方扩展 API：
   - **会话级 MCP 注入**：遍历 `kiteMcpServers()`（`kite`、`kite_acp` 及条件注入的 `knowledge`，显式转发 `KITE_SESSION_ID`），调用 `pi.registerMcpServer(name, { command, args, env?, exposure: "direct" })`；若与用户 `mcp.json` 重名或处于 `--no-mcp` 模式，静默忽略且不阻断启动。
   - **工具审批门控**：注册 `pi.on("tool_call", ...)` 钩子。当 `policy.json` 为 `turbo`（新建会话默认值，与 Pi 默认自主执行及 Antigravity 默认 Turbo 一致）时直接放行；切至 `default` 时，放行只读内置工具（`read`、`grep`、`find`、`ls`）及声明 `annotations.readOnlyHint === true` 的 MCP/扩展工具，对写/执行工具（`bash`、`powershell`、`write`、`edit` 及非只读 MCP 工具）调用 `ctx.ui.confirm(...)`。

Pi 在 RPC 模式下将 `ctx.ui.confirm` / `select` / `input` / `editor` 输出为 `extension_ui_request`，Kite 桥接为统一审批请求（`item/commandExecution/requestApproval`），收到用户显式批准或拒绝后回写 `extension_ui_response`；拒绝时 `tool_call` 返回 `{ block: true, reason: "Tool execution declined by user" }`。单向 UI 通知（`notify`、`setStatus`、`setWidget`、`setTitle`、`set_editor_text`）忽略不阻塞。

切换 `tool_permission` 时原子重写 `policy.json` 并持久化至 `native.json`，**无需重启 Pi 进程**即可对后续工具调用生效，绝不自动批准已挂起审批，也不改变全局配置或其他会话。在网络 ACP（`kite acp` v1/v2）中，`acpTurnSettings` 将 `auto` / `isolated_auto` 映射为 `tool_permission = "turbo"`、`strict` / `human_in_the_loop` 映射为 `tool_permission = "default"`；`inspectParentAutoPermission` 将 Pi `tool_permission === "turbo"` 识别为已核实的 Turbo 父会话。

## 轮次执行、运行中追加（`steer`）、中断与关闭

- **轮次收尾**：`prompt` 接收确认超时 30 秒；若返回 `data.disposition === "handled"`（例如扩展命令直接消费），立即完成本轮；否则持续等待直至收到 `agent_settled`（而非仅到 `agent_end`，从而正确覆盖自动重试、上下文压缩与 steering 续轮）。
- **运行中追加**：活跃轮次内用户追加输入（可附带图片）通过 Pi RPC `steer`（超时 10 秒）立即下发，Pi 在当前工具调用完成后、下一次模型调用前插入上下文。
- **中断**：显式取消先取消全部挂起扩展对话框（回写 `cancelled: true`），再发送 `clear_queue` 与 `abort`；若 5 秒内未收尾，关闭 RPC 传输并终止子进程组。
- **有序关闭**：`close()` 关闭子进程 stdin 触发 Pi 有序退出，分别在 500 ms 与 1500 ms 向独立进程组发送 `SIGTERM` 与 `SIGKILL`，并删除会话私有临时目录。

## 会话持久化、恢复与资源释放

- **原生会话存储**：每个 Kite 托管会话在 `<stateDir>/pi-sessions`（即 `~/.local/state/kite/harnesses/<thread>/pi-sessions`）下存放 Pi 原生 JSONL 会话文件。新建会话传入 `--session-dir <sessionDir>`；恢复已有会话传入 `--session <saved.sessionFile> --session-dir <sessionDir>`。
- **`native.json` 持久化字段**：`{ sessionId, sessionFile?, hasHistory, restorable, toolPermission }`。每轮结束后尽力调用 `get_state` 刷新 `sessionId`、`sessionFile` 与 `thinkingLevel`，并按 `sessionFile` 磁盘实际存在性更新 `restorable`。
- **归档释放与冷启动防丢**：`HarnessLifecycle`（`managedLifecycleFact`）对 `pi` 采用与 `antigravity` 一致的可恢复门槛——含历史的归档会话仅在 `restorable === true` 时才释放空闲 owner，保留 Kite 公开历史与 Pi 原生会话文件。若 `hasHistory === true` 的会话在冷启动恢复时找不到磁盘上的 `sessionFile`，适配器 fail-closed 报错（`saved Pi session is missing`）并保留 Kite 侧历史，绝不静默启动空白会话。

## 明确不做的事

- **不做套餐余量监控（`usage: false`）**：Pi 同时承载 Google AI Ultra、OpenAI/ChatGPT、GitHub Copilot、Kimi Code、多种 Token Plan 及按量 API key，当前 Pi RPC 协议未提供统一的只读账户额度查询接口。Kite 明确声明 `usage: false`，不在总控台或模型设置中展示或伪造额度。
- **不做进程暂停与终端接管（`pause: false`、`terminal: false`）**：Pi 运行在无终端 RPC 子进程中，不依赖 Herdr Core 终端，亦不将进程暂停与 `abort` 混淆。
- **不改写用户全局 Pi 配置或提取认证凭据**。

## 对 SPEC 的影响

同步更新 [SPEC.md](../SPEC.md)、[docs/spec/sessions-and-providers.md](../docs/spec/sessions-and-providers.md)、[docs/spec/architecture.md](../docs/spec/architecture.md)、[docs/spec/network-acp-and-collaboration.md](../docs/spec/network-acp-and-collaboration.md)、[docs/spec/host-and-operations.md](../docs/spec/host-and-operations.md)、[docs/backend-setup.md](../docs/backend-setup.md#pi) 与 [docs/development/harness-integration.md](../docs/development/harness-integration.md)。

## 验证依据

在宿主机真实安装官方 `@earendil-works/pi-coding-agent` 1.10.0 验证 `pi --mode rpc` 握手、`get_state`、`get_available_models`、`get_commands`、运行期 `--extension` 注册 `pi.registerMcpServer` 与 `tool_call` 钩子行为；配套离线 Pi RPC 夹具测试覆盖严格 LF 分帧、模型/思考强度目录、流式文本与工具事件、图片附件、Skills 改写、运行中 `steer`、`clear_queue` + `abort`、`extension_ui_request` 双向审批、热切换 `tool_permission`、冷启动 `--session` 恢复、缺失会话 fail-closed 与宿主网络 ACP 集成；Rust Core 单测覆盖 provider 目录校验、会话匹配与历史解码；Android / macOS / Windows 同步补齐品牌图标、文案与单测。
