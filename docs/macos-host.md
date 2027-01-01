# Mac 本机服务

Kite 的“本机服务”窗口让手机和其他电脑通过 SSH 连接此 Mac。它与客户端工作区独立：Mac 可以同时连接 Linux，后台节点仍可接受其他设备；关闭窗口、退出 Kite 或停用外连不停止本机 agent。

## 开始

1. 打开 Kite 工具栏的 **本机服务**（也可从菜单栏纸飞机进入）。安装 Herdr Core 0.1.23；聊天使用已安装、已登录的 Codex 0.166.0+，或已安装的 Claude。组件详情提供缺失依赖的官方安装入口。Bun 和 `kite-node` 随 Mac 应用交付。
2. 点击 **安装并启用本机节点**。用户级 launchd 节点登录后启动，按需连接 Herdr Core。无需管理员权限。状态查询和普通启动不读取 Kite Keychain 身份（设备 SSH 私钥与串流凭据），也不触发其授权流程。
3. 配置 SSH 访问（二选一，客户端自动适配）：
   - **Tailscale SSH 免密钥直连（推荐）**：将此 Mac 与另一台 Kite 客户端设备登录至同一 Tailscale 网络，确认 Tailnet ACL 的 `ssh` 规则使用 `"action": "accept"`（勿用需要浏览器交互重验的 `"check"`），并在主机侧启用 Tailscale SSH（`sudo tailscale set --ssh`；`kite-ssh` 会自动桥接控制端口，无需配置端口转发开关）。
   - **局域网 / `.local` 或标准 `sshd` 密钥兜底**：若不使用 Tailscale SSH，可在系统设置 → 通用 → 共享中启用 **远程登录**（`sshd`），并在另一台设备的 Kite 客户端中复制其设备 SSH 公钥，加入此 Mac 的 `~/.ssh/authorized_keys`。
4. 在另一台设备的 Kite 客户端中填写此 Mac 的地址（Tailscale IP / MagicDNS 或局域网 IP / `.local`）、SSH 用户名与端口（默认 22）连接：命中同账号 Tailscale SSH 时经 `kite-auth` 免密钥直连，无需公钥与指纹确认；连接局域网地址或系统标准 `sshd` 时自动回退设备 `ssh-ed25519` 公钥认证，并在首次连接时核对 SSH 主机指纹。
5. 需要桌面时安装官方 Sunshine Mac 应用，点击 **启动 Sunshine**。首次按 macOS 提示授予 Sunshine 屏幕录制、辅助功能及需要的音频权限；首次 Web 管理设置和 PIN 配对在 Sunshine 中完成。Kite 不重置系统授权，不覆盖已有 Sunshine 身份、配置或配对。

主机角色不自动启用系统 SSH、不自动授权新设备，也不修改用户全局 Codex 配置或凭据。Codex 安装在专用目录时可使用 `~/.local/lib/kite/macos/codex/node_modules/.bin`；安装器将其与常用 Homebrew、Bun、Cargo、NVM 路径放入后台服务的明确 PATH。Mac 上低于 0.166 的 Codex 不在可用 provider 目录显示。

## 启停和更新

本机面板分别显示会话服务、Herdr Core、SSH 和 Sunshine；串流服务在线仅证明管理接口在线，不能替代画面、输入和声音验收。状态窗口打开时 5 秒刷新，后台菜单状态 15 秒刷新；失败清空旧报告并保留操作错误。

**停用节点**只停用 Node，不终止 Herdr、Sunshine 或 provider。**更新并重启节点**安装新的私有组件代并重启 Node；客户端需要重连，后台任务、节点 ID、会话目录和 provider 历史保留。Mac 当前不声明 systemd 的无缝连接交接能力。

```sh
# 应用内相同的结构化管理入口
"$HOME/Applications/Kite.app/Contents/Resources/host/Kite Host.app/Contents/MacOS/kite-node" host inspect
"$HOME/Applications/Kite.app/Contents/Resources/host/Kite Host.app/Contents/MacOS/kite-node" host install
"$HOME/Applications/Kite.app/Contents/Resources/host/Kite Host.app/Contents/MacOS/kite-node" host enable
"$HOME/Applications/Kite.app/Contents/Resources/host/Kite Host.app/Contents/MacOS/kite-node" host update
"$HOME/.local/bin/kite-node" status
"$HOME/.local/bin/kite-node" mcp
```

安装器同时原子创建 `~/.local/bin/kite → kite-node`（与 Linux 一致；不覆盖用户自有的同名非符号链接文件），会话级 Kite MCP（含 `kite_session_title`）依赖该入口，缺失时回退到 `kite-node`。私有配置在 `~/.config/kite/node.json`，IPC 在 `~/.local/state/kite/node/host.sock`，组件代与私有日志在 `~/.local/lib/kite/macos/`。后台以固定位置、固定 bundle ID 和证书要求的 `~/.local/lib/kite/macos/Kite Host.app` 运行，文件访问授权不会绑定到每次变化的摘要目录。首次访问受系统保护的文件时，授权对象为 **Kite Host**；状态刷新不触发权限申请。安装器串行化所有安装/启停操作。GUI 关闭不结束 launchd；登录自动启动不等于系统重启前的原进程可以存活。

## 能力范围

Mac Node 通告 `api=1`、`backendProtocol=9`、`harnessApi=2` 和 `terminalBridgeApi=2`。Darwin 的 PID、UID 和微秒启动时间用于校验进程身份，主机经 Core 查询终端标签与前台进程。Mac 的新 Codex 会话在接入终端前创建并命名，确保空会话已经落成可恢复的 legacy rollout；不会为初始化发送模型提示。

Mac 暂不支持 Linux cgroup 共享内存硬限额、进程暂停、X11 agent 桌面操作。Node 返回 `resourceApi=0`，限额写入明确拒绝，provider `pause=false`，MCP 不声明 X11 工具。Sunshine 的 Moonlight 视频/输入服务独立于这些能力。

Android **Alpha 69 及以上**增加 Mac 捕获尺寸探测：通过 SSH 调用 Mac Node，由实际 Sunshine 监听进程和选定 CGDisplayID 取得像素尺寸；若显示器处于休眠状态，探测程序会自动通过 macOS 电源管理用户活跃声明唤醒显示器并重试（不解锁锁屏，不改动系统隐私设置），首次由 Kite 初始化的 Sunshine `apps.json` 也会为 `Desktop` 写入 `caffeinate -u` 唤醒预处理命令。不会套用 Linux X11、固定 720p 或 SSH 登录默认显示器。首次桌面授权、配对、手机安装和物理音频分别验收。

参见 [本轮验收](product/2026-11-03/macos-host/acceptance.md)、[RFC 0029](../rfcs/0029-macos-host.md) 和 [官方 Sunshine Mac 支持说明](https://docs.lizardbyte.dev/projects/sunshine/latest/md_docs_2getting__started.html)。
