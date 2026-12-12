# Herdr Core 主机切换与回退

适用于通告 `backendProtocol=6`、`terminalBridgeApi=2` 的 Kite Node。客户端、Node 和安装器使用同版构建。默认安装 Herdr Core，显式选择无终端模式的主机会保留该选择。主机配置的 `herdr` 键供 Node 热交接期间的两代进程读取，状态接口通过 `configuration.terminal.executable` 公布有效路径。

## 选择后端

| 场景 | 操作 |
| --- | --- |
| 已部署主机常规更新 | `kite-setup host --terminal-backend auto` |
| Linux x86_64 上使用 Core 0.1.23 | `kite-setup host --terminal-backend hc` |
| 只使用可脱离终端运行的 Provider | `kite-setup host --terminal-backend none` |
| Mac 主机选择已安装的 Core | `kite-node host install --terminal-path /absolute/path/to/herdr-core` |
| Docker 构建时选择 Core | `KITE_TERMINAL_BACKEND=hc docker compose -f deploy/docker/compose.yaml build host` |

测试版本需要同一提交构建的安装包和安装器，使用已有的 `--archive`、`--sums-file` 入口。搭配原主机的工作区、ACP、Sunshine 和技能选项。只做 Node 升级时可使用匹配安装包内的 `bun install.js --enable --terminal-backend hc --terminal-path /absolute/path/to/herdr-core`。单独安装时指定已核实的可执行路径。

Linux 引导器固定校验归档与二进制的 SHA-256。在 `~/.local/lib/kite/core/0.1.23/herdr-core` 安装独立启动器，选择 `HC_SESSION=kite`。Node、SSH 客户端和 ACP 使用同一路径。命名会话只隔离终端地址，不隔离同一用户的权限。Node 按需启动 Core。安装器仅为 Sunshine 写入 systemd 启动覆盖文件。更换终端程序后，需要重新连接客户端以刷新可执行路径。

## 切换窗口

1. 用 `kite status --refresh` 核对机器、Node ID、原后端路径和服务归属。保存私有配置副本、安装包版本、原二进制指向和 systemd 覆盖文件。备份权限限定当前用户。
2. 核对 `kite sessions`、`kite resources`、ACP 子任务、未完成的提问和审批。等待旧终端、受管进程及子任务空闲并正常释放。禁止强杀外部终端。无法确认归属时保留原运行环境。
3. 切换配置并执行 Node 热交接。独立的 ACP 服务在启动时读取后端，确认其没有活跃工作后单独刷新。重连客户端以重新探测能力。
4. 检查 `kite status --refresh` 返回 `terminalBackend=herdr_core`、`terminalBridgeApi=2`、`coreEventsConnected=true`、`health=ready`。检查通知扫描、归档扫描时间和 Linux 内存预算。单独确认经过认证的 ACP 连接。
5. 用一次性会话验证新建、反复打开、原线程恢复、归档和删除。核对会话 ID、原生线程 ID 和归档标记。主机读取保存的目录时将原生引用统一为 `kite:codex` 或 `kite:claude`，清理已失效的终端绑定，下次保存目录时写入结果。遇到仍有旧进程登记的会话，先核实并正常释放原进程。
6. 对需要人工接管的终端，在主机交互 shell 或分配了 PTY 的 SSH 连接里运行 `kite terminal observe hc:t1` 只读观察，或 `kite terminal attach hc:t1` 接管。用 Ctrl+反斜杠退出。终端地址来自实际运行时，示例中的 t1 不能作为持久身份。进程级暂停需要支持 Node 桥接的新版客户端。

## Linux 资源保护复查

Core 启动的 shell 和 Codex app-server 来自不同父进程。Kite 先核对终端标签、会话记录和前台进程，再把两者放进同一个 `kite-agent-*.scope`。前台 Codex 从 shell 继承该限制。Core 新建 scope 时启用 `Delegate=yes`，用于后续附着新终端。共享上限仍由父级 `kite-agents.slice` 执行。Core 的共享 holder 保持独立运行。

验证时让一次性 Codex 会话跨过一次五分钟的自动复查。核对 shell、前台 Codex 与 app-server 的 `/proc/<pid>/cgroup` 路径一致，且 `~/.local/state/kite/resources/budget.json` 中对应 scope 的 `created_ms` 已更新。复查前后均应确认 `kite resources` 返回 `limit_enforced=true`、`problem=null`，并在内存充足时允许新建会话。核对内核 `memory.max` 与迁移预留之和等于配置预算。迁移前已占用的内存在进程存活期间保留预留，不能手动清除账本。

## 恢复与回退

Core 重启后，Node 自动重新订阅。收到事件、快照或漏报提示时重新读取当前状态，保留对非终端 Provider 的定时核对。不会重放输入、应答或审批。Kite 自建临时终端随前台程序结束自动移除，机器重启后使用已落盘的 Provider 线程重新打开。运行中进程不能跨系统重启保持。

回退前先停止发起新工作并等待 Core 会话正常释放。使用切换前的安装包和配置备份恢复原 Node 与服务，然后检查 ACP。保留当前会话目录、删除标记、SSH 信任、设备身份和 Sunshine 配对。不要把旧 `sessions.json` 整体覆盖到新进度上。

## 可重复的验证

```sh
bun run check
cargo test --release --locked -p kite-agent -p kite-terminal -p kite-app -p kite-setup --features kite-app/host-node
bun packages/providers/test/qa/herdr-core.ts /absolute/path/to/raw/herdr-core
```

最后一项使用原始 Linux 可执行文件、独立临时 HOME 和随机 Core 会话。验证 70 和 30 个短任务的完整清单与释放、终端输入输出及 Core 重启后屏幕恢复。不会调模型。完整操作系统重启、多客户端并发、Claude 实际登录以及真实提问和审批需要分开验证。
