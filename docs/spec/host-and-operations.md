# 主机节点、资源预算与运维能力规范

> 所属规范：[SPEC.md](../../SPEC.md) · 状态：生效 · 更新：2026-12-24
> 相关提案：[RFC 0014](../../rfcs/0014-linux-host-node.md)、[RFC 0015](../../rfcs/0015-desktop-client-and-host.md)、[RFC 0017](../../rfcs/0017-agent-notifications.md)、[RFC 0018](../../rfcs/0018-live-node-upgrade.md)、[RFC 0019](../../rfcs/0019-agent-docs-and-linux-desktop.md)、[RFC 0022](../../rfcs/0022-host-resources-and-agent-budget.md)、[RFC 0028-docker](../../rfcs/0028-docker-linux-host.md)、[RFC 0029](../../rfcs/0029-macos-host.md)、[RFC 0038](../../rfcs/0038-ssh-key-fallback-connectivity.md)、[RFC 0040](../../rfcs/0040-project-workspaces-and-display-slots.md)、[RFC 0041](../../rfcs/0041-runtime-identity-and-herdr-core.md)

## 1. 主机节点架构（Linux & macOS）

### 1.1 Linux 主机节点（RFC 0014）

- 使用 `kite-app::host_node` 可选运行时统一承载私有 IPC、服务策略、主机适配器调度、原生统一 pane 端点代理（`kite-node backend proxy --pane <pane>`，原生桥接受管 harness `0600` Unix NDJSON `owner.sock` 与 Codex `0600` Unix WebSocket `codex-*.sock` 及 `turn/start.approvalPolicy` 旁路状态，替代每连接拉起 Bun `proxy` 子进程）、Linux 预 Tokio 单线程 `kite-node exec-harness` 启动器与 MCP；`kite-node` CLI 仅处理参数与退出码。
- `kite-desktop`（GTK 面板与常驻托盘）共用同一状态轮询器，仅调用结构化 CLI，不实现服务领域逻辑；面板负责图标、文案、单实例窗口与登录自启动。
- 节点仅复用或启动明确配置的服务，不得停止外部拥有的 provider、Herdr 或 Sunshine；关闭面板或退出托盘不得停止后台节点或运行中的 agent。

### 1.2 macOS 本机主机角色（RFC 0029）

- macOS 节点沿用 SSH、私有 IPC 与既有会话协议，进程机制使用 Darwin API，服务管理走 launchd 用户服务。
- macOS 主机通过纯 Rust 零子进程 `kite-telemetry::macos`（Mach / `sysctl` / `libproc` / `IOKit` / `AppleSMC` / `IOReport`）提供只读主机资源与工况遥测，并以 `budget_supported=false`、`limit_enforced=false`、`resourceApi=0` 如实声明不支持 Linux cgroup 内存硬限额（限额与准入写入接口仍显式拒绝），同时不声明进程暂停或 X11 桌面 MCP 能力；客户端独立持有机内 Keychain 身份（`ssh-ed25519` 设备私钥与 `sunshine-identity` 串流凭据）与应用支持目录，不跨设备迁移私钥材料。

---

## 2. Docker Linux 纯服务端部署（RFC 0028）

- 作为用户级 Linux 安装之外的独立交付路径，Docker 镜像为**纯服务端**：只包含 `kite-node`、Herdr Core、Sunshine、Bun 以及用于桌面采集的 systemd、Xorg/Xfce、音频、输入法与中文字体；不构建或安装 `kite-desktop` 面板、托盘或客户端。
- 容器外客户端继续使用同一 SSH / Node / 媒体接口及真实 cgroup v2 agent 预算。
- 每台专用 Linux 服务器仅运行一个完整桌面容器实例；镜像不包含任何用户凭据，home 与 SSH 身份独立持久化。
- 容器替换属于维护重启，不得宣称为 Node 的原位无缝热交接。容器脚本位于 `deploy/docker/`，部署命令归 `@kite/linux-host`。

---

## 3. 保留连接的 Linux Node 升级（RFC 0018）

- 采用 `systemd` 持有 listener（`kite-node.socket`）、新代准备就绪后接管新连接、旧代自然排空已有连接的交接方式。
- 主机适配器按源码摘要固定路径释放，确保旧代连接在排空期间始终执行匹配版本的脚本。
- 通知与推送单写者在旧代排空后才启用新代观察任务；交接过程绝不重放用户命令。
- GUI 升级仅提示并等待托盘隐藏空闲或正常重启，不得强制关闭用户正在操作的控制面板。
- 首次从无交接能力的旧版迁移与普通进程重启必须与无缝热交接严格区分，不得混称无缝升级。

---

## 4. 主机资源、工况遥测与共享 Agent 内存预算（RFC 0022）

- 独立轻量工具 crate（`crates/kite-telemetry`）在 Linux 上以零子进程方式直接读取内核 `/proc`、`/sys` 与 cgroup v2，在 macOS 上以零子进程方式直接调用 Mach / `sysctl` / `libproc` / `IOKit` / `AppleSMC` / `IOReport`，统一采集电源工况（`power_profile`）、CPU 物理核数/逻辑线程数/频率/占用/负载、GPU 利用率/显存/温度/频率、温度与功耗传感器及内存/Agent 资源事实；Rust 管理 CPU 差分（按逻辑线程数归一化）、热态调度惩罚、内存预警，并在支持 cgroup 的 Linux 主机上管理共享预算与启动预留（macOS 诚实标记 `budget_supported=false`、`limit_enforced=false`，依据真实主机内存与 VM 压力评估可用性而不编造硬限额）。
- **Linux cgroup v2 写入与范围收编双端同一契约**：Rust `kite-node exec-harness`（单线程预 Tokio 路径，由 Node 默认与 ACP 探测按能力启用）负责受管/Codex 新建 owner 的启动准入、热 slice 快速校验 / D-Bus `SetUnitProperties`、transient scope 收编与原地 `execve`；`@kite/platform` 负责 `configure` / `set_limit`、`exec-agent`、`attachCoreTerminal`、账本核对与孤儿回收、OOM 诊断及非原生 `exec-harness` 回退。两端**必须**共享同一 v1 `budget.lock` / `budget.json` 账本与 `kite-agents.slice` 契约；所有非显式 `set_limit` 的启动准入与迁移路径在持 `budget.lock` 后**必须**以账本内现行权威预算（`limit_bytes` / `high_bytes`）为准，严禁以锁外过期准入快照反向抬高已被调低的内核硬上限。
- `TelemetryRecorder` 以有界环形缓冲定点记录最近工况历史（默认 60s 采样、温度/CPU 突变 15s 补记、每 5 分钟惰性原子落盘至 `telemetry-history.json`，常驻内存 < 30 KiB），经 `resources`、`resources --summary`、`resources --history` 与 `status.telemetry` 暴露给前端与 CLI。资源同步独立于聊天通道。
- **资源准入摘要**。支持工作区推送的主机在订阅建立或准入状态、内存压力、预算发生变化时推送摘要，省略历史采样点与进程明细。客户端合并摘要时保留已缓存的详情，迟到的完整响应不得用较旧的读数覆盖当前指标。旧节点沿用 10 秒间隔的资源读取。
- **资源详情**。Android 与 macOS 在主机资源页可见时订阅完整视图，关闭页面后结束观察。手动刷新、总控台主动刷新和预算操作按需读取完整视图。主机侧启动准入以实时预算与内核限额为准。
- **预算口径**：
  - 所有受管 provider 及本地工具子进程的实际常驻内存计入共享 agent 预算；
  - 可回收的未映射文件缓存和内核缓存独立展示，**不计入**面板用量、预警、启动准入或调低校验；
  - 控制服务本身不计入 agent 预算；
  - 内核硬上限保持不高于设定预算，随常驻分配自动回收缓存，不因缓存放宽实际内存上限；
  - `kite-agents.slice` 维持 `MemorySwapMax=0`（与 `memory.reclaim` 的 `swappiness=0` 一致），禁止受管子进程借主机 swap 绕过共享内存预算或引发磁盘抖动与整机 PSI 卡顿。
- **Scope OOM 隔离、诊断与回收**：
  - 逐 owner 的 transient scope（`kite-agent-*.scope`）在创建时**必须**显式声明 `OOMPolicy=continue`（保持内核 `memory.oom.group=0`），确保触达共享硬上限时仅由内核 OOM killer 终止超额子进程，保留 `harness-owner` / provider 主进程与会话树，避免 `DefaultOOMPolicy=stop` 级联撕毁整个会话范围；父级 `kite-agents.slice` 的分层 `memory.events`（`oom_kill`）继续如实上报 OOM 事实。
  - 对不支持 scope 级 `OOMPolicy` 的旧版 systemd（`< 253`），仅在 D-Bus 明确返回 `OOMPolicy` 不受支持错误时回退省略该属性，其他失败继续 fail-closed；已创建的既有 scope 保持其创建期策略直至 owner 重启。
  - `@kite/platform` 提供零抛错、非 Linux 安全空操作的 OOM 诊断原语：轮次开始时以零子进程方式采样本 scope 及父 slice 的 `memory.events`（`oom_kill`）与有效限额基线；运行期仅读取当前 `budget_unit` scope 自身的 `memory.events` 以识别子进程 OOM（隔离同 slice 兄弟会话）；冷恢复时结合 `kite-agents.slice` 计数增量与有界超时（2s）的 `journalctl --user -u <budget_unit> -o json`（核验 `SD_MESSAGE_UNIT_OUT_OF_MEMORY` / `UNIT_RESULT=oom-kill` 与 `MEMORY_PEAK`）精准归因并排除兄弟会话 OOM、旧轮次残留与重启计数归零误报，在 journald 不可用时保守回退至 slice 增量。
  - **非 root `oom_score_adj` 工程边界**：Linux 用户级 `systemd --user` 默认运行在非 root 且无 `CAP_SYS_RESOURCE` 权限下（Debian/Ubuntu 实测继承 `DefaultOOMScoreAdjust=200`），进程无法向下调低自身 `oom_score_adj`（即使降至 `0` 也返回 `EACCES`），`.scope` 单元亦不提供 `OOMScoreAdjust=`；而向上调高 `oom_score_adj` 会随 `fork`/`exec` 单向棘轮继承且第三方 provider（`agy`/`codex`/`claude`/`ply`/`dsh`/`pi`）直接拉起工具子 shell，无法在不侵入工具环境或引入竞态 `/proc` 轮询的前提下稳定区分 provider 主进程与高内存构建子进程。因此 Kite **不得**在非 root 宿主机注入脆弱的 `oom_score_adj` / shell 包装 hack，而是依靠内核 cgroup v2 按 RSS 比例的原生 OOM 评分 + `OOMPolicy=continue` + OOM 诊断与一次性恢复上下文保护会话。
  - 正常退出、空闲释放、会话删除与孤儿清理仍由 `CollectMode=inactive-or-failed` 及显式 `KillUnit`（`killScope` / `reapOrphans`）保障。
- 已有进程迁移保守预留旧内存账目；系统严重压力或未落实限额时拒绝新启动，且不自动重放任务。
- 限额修改原子持久化；调低至当前实际用量以下时拒绝；安全调低前先回收缓存并核验总量。

### 4.1 主机账户额度

- 客户端通过已连接主机的 Kite Node 读取额度总览，Rust 最多并行读取四台主机。主机按本机配置分别查询 Codex、Antigravity 与 Claude 的只读额度来源：其中 Claude 通过 `claude auth status --json`（有界超时）只读探测套餐标识与认证状态，诚实映射 `noAccount` / `unsupportedAuth` / `noData` 与 `plan` 而不编造剩余百分比，并严格剥离 `email`、`orgId`、`orgName` 与凭据。额度查询不绑定会话、创建线程或启动模型轮次。
- 主机支持私有本地别名文件 `~/.config/kite/account-labels.json`（常规非符号链接文件、严格 `0600` 权限、标签长度 `1..=48` 且拒绝 `@` 与控制字符），为 Codex / Antigravity / Claude 返回脱敏的 `accountLabel` 供总控台展示；非法或放宽权限的文件 fail-closed 忽略，绝不泄露真实邮箱或组织标识。
- Node 在内存中批量缓存额度。同一 Node 在五分钟内的总览请求共用一次刷新，首次读取、缓存到期后的读取才访问供应商。查询失败时保留上次已知窗口并标记为旧数据（`stale`）。已过重置时间的旧窗口仍按最后一次观察展示。
- 返回有界、结构化的供应商额度、窗口、时间和状态。账户邮箱、凭据与重置卡标识不随额度传输。原有会话内的额度仍按该会话 owner 的账户显示。

---

## 5. Agent 通知与多端回访（RFC 0017）

- Rust 持有通知事件身份、主机持久日志、移动端接收游标、去重逻辑、跨主机实时待处理动作聚合与目标主机/会话验证；原生层负责系统通知渠道、权限与点击导航。
- 工作区订阅建立时主机推送通知游标，有新通知时推送变更。客户端从持久游标补取通知页，应用后原子推进游标。
- 宿主机 `notificationFacts` 覆盖 `codex`、`antigravity`、`ply`、`dsh`、`pi` 与 `claude`，准确识别完成、审批、提问与失败终态而不丢失挂起交互。
- 主机推送同时支持 FCM HTTP v1（`channel: "fcm"`，保持向后兼容）与无 GMS 自建 HTTP 通道（`channel: "ntfy"` / `"unifiedpush"`，严格校验 `https://` 或环回/Tailscale `http://`，`ntfy` 必须包含非空 topic 路径，有界重试与 404/410 自动清理）；Android 端内置零三方依赖的原生 `UnifiedPushReceiver` / `UnifiedPushConnector`（支持 distributor 发现、常量时间 token 校验、64 KiB UTF-8 截断保护与冷启动等待 `KiteCore` 初始化后调用 `receive_push_payload` 原子落盘），冷唤醒全流程无需预先建立 SSH 连接即可持久化并弹出仅导航通知。主机侧隐私策略与可选 Bearer 凭据存放于私有 `0600` 非符号链接 `~/.config/kite/push.json`（经 `kite-setup push` 配置与诊断），默认 `generic` 锁屏安全模式，严禁在任何推送载荷或状态日志中携带提示词、消息正文、终端输出、命令参数或密钥。
- 点击通知**仅导航打开对应主机与会话**，绝不自动执行审批、跳过问题或发送消息。
- 后台保活连接收到的通知与进程被系统回收后的系统推送（如 FCM / `ntfy` / `unifiedpush`）必须分别验收，不能混作同一完成状态。

---

## 6. 统一 Agent 文档与 Linux X11 桌面控制（RFC 0019）

- Agent 能力经统一 `kite docs`、CLI 与标准 MCP（`kite mcp`）暴露，服务任意兼容 harness（Codex、Claude、DSH、Antigravity、Pi 等），不绑定特定 harness 私有命名空间或提示词插值。
- 文档正文仅维护一份于 [docs/agent/](../agent/index.md)，薄发现文件位于 [skills/kite/SKILL.md](../../skills/kite/SKILL.md)；按主题及调用方显式传入的 revision 渐进返回，不得维护全局“已读”状态假定。
- Linux X11 桌面动作由应用层校验与选择目标，Bun/TypeScript 平台适配器实现具体观测、输入与 `argv` 级进程启动（禁止经 shell 自动解释命令）。
- **每显示端口独占锁文件与多 Agent 排队协调**：Linux 桌面动作在节点私有 `0700` 目录（`desktop-locks/`）按规范化 `DISPLAY`（去尾 `.0`）维护 `0600` 非符号链接锁文件（执行锁 `exec.lock`、元数据锁 `meta.lock` 与原子写入租约 `lease.json`，严格按 `exec.lock -> meta.lock` 顺序加锁避免死锁）。所有交互与截屏动作（`screenshot`/`move`/`click`/`scroll`/`key`/`type`/`launch`）均按显示端口串行执行；多步任务通过 `lock`（默认 TTL 60s、范围 `1s..300s`，等待 `wait_ms` 默认 15s、上限 60s）获取随机 32 位十六进制 `token` 并在各步骤携带 `lock_token`（CLI 支持 `--lock-token` 或 `KITE_DESKTOP_LOCK_TOKEN`）自动续租，完成后经 `unlock` 常量时间核验释放。其他并发 Agent 请求或无令牌单步调用自动等待至锁释放/过期，超时返回带持有者与剩余时间的 `desktop_locked`；过期或错配的显式 `lock_token` 立即 fail-closed 拒绝，防止焦点切换后误操作。`status` 非阻塞返回 `lock` 状态（绝不暴露 `token`），客户端只读 `desktop-handoff` 与 `windows` 不受 Agent 锁阻塞，启动 GUI 进程前剥离 `KITE_DESKTOP_LOCK_TOKEN` 且不向 Bun 适配器透传 `lock_token`。
- 截图保存为私有制品并以标准 PNG 图像块返回，不得用 base64 文本消耗模型上下文；无视觉能力的消费者必须如实声明限制。
- 客户端 Chat ↔ Desktop 交接通过独立只读主机命令 `kite-node desktop-handoff`（别名 `kite-node desktop handoff`）返回有界 JSON 上下文（活动窗口元数据、尺寸、可选 `<= 2 MiB` PNG base64 与 SHA-256 及 `captured_ms`，在 macOS 或缺少 `DISPLAY`/X11 时优雅返回 `available: false`）；该命令**不得**暴露到 MCP `kite_desktop` 工具中，以防止 base64 数据污染 agent 模型上下文。

---

## 7. 项目级 Git Worktree 工作区与节点能力通告（RFC 0040 / 0041）

- **白名单工作区根路径**：`kite-setup workspaces {status|add <DIR>|remove <DIR>}` 管理私有 `~/.config/kite/workspaces.json`（非符号链接常规文件、严格 `0600` 权限、最多 32 个绝对路径，拒绝 `..` 与控制字符）；该文件不存在时兼容只读回退 `~/.config/systemd/user/kite-acp.service` 的 `--workspace` 参数，不得在无白名单时扫描整个 `$HOME` 或 `/`。
- **受保护 Git Worktree API**：`kite-node worktrees {list|create|remove}` 与对应私有 IPC 仅操作白名单根路径下的 Git 仓库，执行 `realpath` + `within()` 越界校验、`lstat` 悬空符号链接拒绝、`git check-ref-format --branch` 分支名校验与每仓库 `flock` 串行化；严禁删除主仓库根目录（`isMain`）或存在未归档活跃会话的工作树，脏工作树默认 fail-closed 拒绝删除（仅在显式 `force: true` 时允许）。
- **只读会话交接摘要 API（`handoffApi: 1`）**：`kite-node session-handoff-brief --session <id> [--terminal-path <path|none>]` 与对应私有 IPC 只读采集目标会话的结构化交接摘要（响应硬限 `<= 64 KiB`、15s 超时），返回 `session_id`、`title`、`provider`、`cwd`、`git_workspace`、有界 `git_status_summary`（`<= 2 KiB`）与 `git_diff_stat`（`<= 2 KiB`，严格过滤 `.env*` / 私钥文件且不含原始 patch）、脱敏公开 `recent_summary`（`<= 8 KiB`，不含工具 dump、推理过程或凭据）与可编辑 `suggested_prompt`；绝不启动或恢复模型轮次。
- **节点能力与终端后端通告**：`kite-node version` 与 `status` 显式暴露 `worktreeApi: 1`、`handoffApi: 1`、`terminalBackends: ["herdr_core", "none"]` 与实时探测的 `terminalBackend`。无 Herdr 主机允许配置 `configuration.terminal.executable: null` 并正常运行受管 harness / 直连 Codex；启用 `herdr_core` 时优先探测并规范校验可信 `PATH` 内的 `herdr-core` / `hc` 可执行文件（核验 `--version` 匹配 `hc [0-9]*` 或 `herdr-core [0-9]*`），禁止 `--terminal-path` 传入任意非受信任路径。

---

## 8. Auto-Dream 后的主动任务调度（[RFC 0043](../../rfcs/0043-proactive-schedule.md)）

- 调度默认关闭。由私有配置限定项目、活动主机、工作范围、策略和收尾动作。候选必须关联本批会话或经核实的 Outline 目标及版本。仅实际完成归并和索引同步的批次可产生计划。
- 全局待办可单独开启。每个本地自然日的会话单独汇总。按主会话和子任务的最新证据提取未完成的具体问题及下一步，有明确 Issue 或 PR 时附上。统一写入 Outline 全局待办文档，保留手动备注，排除该文档参与自动目标选择和知识审计。每日提醒按本地日期去重，Node 通过已有的收件箱事件导航至指定顶层会话，不发起模型轮次或审批。
- 仅在配置主机的 Kite 人工会话进入安静期后启动新工作，活动状态未知时推迟。已派发的任务继续观察，网络失败不得自动重放。调度产生的会话不能反向触发新任务。
- 复用工作树 API 和 ACP v2 的独立会话、写锁、`isolated_auto` 及版本校验。实现和验证产生可检查的本地提交。`review` 须人工批准该提交才可收尾，`auto` 可在相同检查通过后收尾。两档都不得替代仓库要求的独立评审或绕过现有审批。
