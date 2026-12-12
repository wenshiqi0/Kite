# RFC 0038：客户端双模 SSH 连接（`kite-auth` 免密钥优先与 SSH Ed25519 密钥/主机指纹兜底）

> 编号：0038 · 状态：已采纳 · 创建：2026-12-07
> 相关：[RFC 0001](0001-architecture.md)、[RFC 0027-mac](0027-macos-client.md)、[RFC 0028-docker](0028-docker-linux-host.md)、[RFC 0028-keychain](0028-macos-keychain-access.md)、[RFC 0031](0031-windows-client.md)、[RFC 0037](0037-tailscale-identity-and-keyless-connectivity.md)（修订其客户端纯免密钥排他限制）

## 背景

[RFC 0037](0037-tailscale-identity-and-keyless-connectivity.md) 将认证逻辑抽离为独立的服务端 `@kite/auth` 与客户端 `crates/kite-auth`，并在默认 Tailscale 环境下实现了 `kite acp` 免 token 协作与客户端免密钥 SSH 连接。这一架构在“两端同属一个 Tailnet 且主机已开启 Tailscale SSH”的场景中显著降低了配置成本。

然而，RFC 0037 在客户端侧引入了排他性的“纯免密钥 SSH”限制：非 `kite-auth` 授权对端在 SSH 握手前直接返回 `UnauthorizedPeer`，且从存储、应用层、FFI 与四端原生界面移除了客户端 `ssh-ed25519` 密钥对、主机公钥指纹固定（`trusted_keys`）与交互确认流程。这在以下实际场景中造成了接入阻断：

1. **非 Tailscale 主机**：局域网直连主机（如 `192.168.x.x`、`10.x.x.x`、mDNS `.local`）、公网或端口映射主机，以及通过默认 SSH 端口（如 `2222`）暴露标准 `sshd` 的 Docker 服务端容器，均无法通过默认 `TailscaleIdentityProvider` 检查。
2. **Tailscale 网络上运行标准 `sshd` 的主机**：部分主机虽已加入 Tailnet 并使用 Tailscale IP / MagicDNS 访问，但出于运维策略或平台差异（例如 macOS 开启系统“远程登录”或 Linux 维持传统 `openssh-server`）未开启 `tailscale set --ssh` 或 Tailnet ACL 未配置 `"action": "accept"`，服务端会拒绝 RFC 4252 `none` 用户认证。
3. **存量升级平滑性**：此前版本已将设备 `ssh-ed25519` 私钥存入平台安全存储并将主机指纹固定在 `hosts.json` 的 `trusted_keys` 中；纯免密钥模式下升级后无法继续通过原有公钥与信任记录连接标准 `sshd` 主机，且写入 `hosts.json` 时存在丢失 `trusted_keys` 的风险。

因此，本 RFC 在**完整保留 RFC 0037 服务端 `@kite/auth` 与客户端 `kite-auth` 分层架构及 Tailscale SSH 免密钥直连体验**的基础上，修订客户端 SSH 认证规范为“**免密钥优先 + SSH Ed25519 设备密钥与严格主机指纹兜底**”。

## 目标

- **双模客户端 SSH 认证（免密钥优先、密钥与严格指纹兜底）**：
  - 保留 `crates/kite-auth`（零内部依赖）与 `kite-ssh -> kite-auth` 单向边界；
  - 对命中 `kite-auth::AuthRegistry`（默认内置 `TailscaleIdentityProvider`）的对端，优先在预认证传输上尝试 RFC 4252 `none` 免密钥认证：认证成功时免公钥分发、免交互指纹确认直接建立会话；
  - 当命中 `kite-auth` 的对端拒绝 `none` 认证（如 Tailscale IP 运行标准 `sshd`）时，自动回退至 `ssh-ed25519` 公钥认证，但**在发起任何公钥签名或放行会话之前**，必须严格核对握手阶段捕获的服务端主机公钥与 `trusted_keys`（未知阻断并返回 `UnknownHostKey` 进入 `AwaitingTrust`，变更阻断并返回 `HostKeyChanged`）；
  - 当对端未命中 `kite-auth`（局域网 IP、`.local`、公网/映射端口、Docker 容器端口等）时，默认双模入口不再直接报 `UnauthorizedPeer`，而在 SSH 握手阶段即严格校验服务端主机公钥指纹，匹配后以 `ssh-ed25519` 公钥认证；
  - 保留纯免密钥入口 `Session::connect_keyless(target, auth)`（供显式纯 `kite-auth` 校验与单测验证）及 `Session::open_tunnel` 的 `direct-tcpip` 优先、受控 `exec` 回环桥接自动回退机制。
- **存量数据零丢失与兼容持久化**：
  - `kite-store` 在 `hosts.json` 中同时持久化 `trusted_keys`（含 `#[serde(default)]` 兼容 `0.2.20`–`0.2.24` 缺少该字段的文件，以及幂等旧版迁移 `import_legacy` 与冲突错误 `ConflictingTrust`）与 `device_id`、`hosts`、`paired_servers`，确保升级及 `commit` 写回时绝不丢失既有 `trusted_keys` 或 `device_id`；
  - 原生 `SecretStore` 同时加密保管 `ssh-ed25519`（复用既有私钥，缺失时生成新 Ed25519 密钥对）与 `sunshine-identity`，严禁将私钥明文写入 `kite-store` 或日志。
- **跨端契约与四端原生体验一致恢复**：
  - 恢复 `kite-app`、UniFFI（`kite-ffi/src/core_bridge.rs` 与 `lib.rs`）与 Windows 进程内 C ABI JSON（`kite-ffi/src/windows.rs`）的设备公钥、待确认主机指纹、指纹变更错误以及信任管理命令，同时保留 `device_id`；
  - macOS、Android、iOS、Windows 四端恢复设备 OpenSSH 公钥展示与复制（供非 Tailscale 或标准 `sshd` 主机加入 `~/.ssh/authorized_keys`）、未知指纹人工核对弹窗（`AwaitingTrust` -> `trust_host`）与指纹变更阻断及重置信任（`HostKeyChanged` -> `forget_host`），并提供清晰的双模引导文案。
- **维持严格重连与信任安全边界**：
  - 认证被拒（免密钥与公钥均失败）、未知主机指纹（`AwaitingTrust`）、主机指纹变化（`HostKeyChanged`）以及纯免密钥入口的未授权对端（`UnauthorizedPeer`），一律不得自动重连或静默放行。

**不做的事：**

- 不修改服务端 `@kite/auth`、`@kite/runtime/acp` 与 `kite acp`（`--auth auto|tailscale|token`、Tailscale LocalAPI `WhoIs` 校验与自动发现完全维持 RFC 0037 规范）。
- 不引入 SSH 密码认证（`password` / `keyboard-interactive`）、自动首次信任（静默 TOFU）或忽略主机指纹变更的绕过开关。
- 不改变既有依赖边界（`kite-auth` 保持零内部依赖，`kite-ssh` 仅单向依赖 `kite-auth`），也不在 FFI 层维护废弃旧入口兼容壳（库与绑定同次生成）。

## 设计

### 1. `crates/kite-ssh` 双模连接状态机与安全不变量

`crates/kite-ssh` 维持仅依赖 `kite-auth` 的基础层定位，恢复 Ed25519 密钥管理与主机密钥错误变体，同时保留 `UnauthorizedPeer` 与 `open_tunnel` 的 `direct-tcpip` -> `exec` 回退能力：

- **恢复与保留的公开类型及函数**：
  - 密钥与指纹工具：`KeyPair`、`generate_ed25519`、`describe_private_key`、`fingerprint_of`；
  - 错误枚举 `SshError`：保留 `UnauthorizedPeer { host: String, peer_ip: IpAddr }`、`AuthRejected(String)`、`ExecRejected`、`OutputTooLarge`、`Timeout`、`Io`、`Protocol`，恢复 `UnknownHostKey { fingerprint: String, public_key: String }`、`HostKeyChanged { trusted: String, presented: String }`、`InvalidKey(String)`；
  - 隧道能力：`Session::open_tunnel` 继续优先打开 `direct-tcpip` 通道，在收到 `ChannelOpenFailure`（例如 Tailscale SSH 禁用端口转发）时自动回退至受控 `exec` 本地回环桥接（`python3` / `bun`）。
- **双模连接入口与判定流**：
  - 默认入口 `Session::connect(target, private_key_openssh, trusted_host_key)` 委托 `Session::connect_with_auth(target, &AuthRegistry::default(), private_key_openssh, trusted_host_key)`：
    1. 建立 `TcpStream` 读取真实 `socket.peer_addr().ip()`，构造 `SshPeerContext { host, port, peer_ip, username }` 并查询 `auth.allows_ssh_none_auth(&peer_context)`。
    2. **分支 A — 对端命中 `kite-auth`（`allows_ssh_none_auth == true`）**（如 Tailscale WireGuard IPv4/IPv6 或测试夹具中的 `LoopbackTestProvider`）：
       - 建立 SSH 传输并在 `Handler::check_server_key` 中捕获服务端呈现的 `PublicKey`；
       - 首先尝试 RFC 4252 `handle.authenticate_none(target.username)`；
       - 若 `none` 认证成功（例如主机启用 Tailscale SSH 且 ACL 为 `"action": "accept"`），直接返回已认证 `Session`，无需预先固定 `trusted_host_key`，也不触发客户端公钥签名或主机指纹确认弹窗；
       - 若服务端拒绝 `none` 认证（例如 Tailscale IP 上运行标准 `sshd`），**必须在发起公钥签名或放行连接之前**，严格核对握手阶段捕获的服务端 `PublicKey` 与 `trusted_host_key`：
         - `trusted_host_key` 为空：立即断开并返回 `SshError::UnknownHostKey { fingerprint, public_key }`；
         - `trusted_host_key` 与呈现公钥不一致：立即断开并返回 `SshError::HostKeyChanged { trusted, presented }`；
         - 完全一致：解析客户端 `private_key_openssh`（无效返回 `SshError::InvalidKey`）并执行 `handle.authenticate_publickey(...)`，仍被拒则返回 `SshError::AuthRejected`。
    3. **分支 B — 对端未命中 `kite-auth`（`allows_ssh_none_auth == false`）**（如局域网 IP、`.local`、公网/映射端口、Docker 容器端口）：
       - 不再直接返回 `UnauthorizedPeer`；
       - 在 SSH 握手阶段 `Handler::check_server_key` 内立即执行严格主机公钥校验：未知直接拒绝并返回 `SshError::UnknownHostKey { fingerprint, public_key }`，与已存记录不一致直接拒绝并返回 `SshError::HostKeyChanged { trusted, presented }`；
       - 仅当主机公钥严格匹配后，使用客户端 `ssh-ed25519` 私钥执行 `handle.authenticate_publickey(...)`，被拒返回 `SshError::AuthRejected`。
  - **纯免密钥入口 `Session::connect_keyless(target, auth)`**：保留给显式要求仅允许预认证网络免密钥通道的调用与单元测试——未命中 `auth.allows_ssh_none_auth` 时在握手前直接返回 `SshError::UnauthorizedPeer`，命中时仅尝试 `authenticate_none`。

### 2. `crates/kite-store` 与 `SecretStore` 持久化契约

- **`kite-store`（`hosts.json`）**：
  - `Data` 结构同时包含 `hosts`、`selected_host`、`#[serde(default)] pub trusted_keys: BTreeMap<String, String>`、`paired_servers`、`completed_imports` 与 `device_id`。
  - `#[serde(default)]` 保证无缝加载 `0.2.20`–`0.2.24` 写出的不含 `trusted_keys` 的 `hosts.json`，同时完整反序列化并保留历史版本已保存的 `trusted_keys`；任何 `commit` 原子写回均不得丢弃 `trusted_keys` 或 `device_id`。
  - 恢复规范化地址键 `address(host, port)`、`StoreError::ConflictingTrust(String)`、`trust_host`、`forget_host` 以及幂等旧版导入 `import_legacy(source, host, trusted_keys)`（已有不同指纹时返回冲突而不静默覆盖）。
- **平台 `SecretStore`（Android Keystore / Apple Keychain 及 macOS 固定钥匙串组件 / Windows DPAPI）**：
  - 同时安全存储并隔离两类私密凭据：`ssh-ed25519`（客户端设备 SSH 私钥）与 `sunshine-identity`（Sunshine 串流身份）。
  - `kite-app` 初始化时优先从 `SecretStore` 读取已有 `ssh-ed25519` 并经 `describe_private_key` 复用其公钥与指纹；仅在条目不存在时调用 `generate_ed25519` 生成并持久化。若安全存储读取失败或数据损坏，必须显式报错，**严禁静默覆盖或重建既有私钥**。
  - 私钥材料严禁写入 `hosts.json`、状态快照正文或日志（日志与快照仅允许暴露 OpenSSH 公钥、指纹与 `device_id`）。

### 3. `kite-app`、`kite-ffi` 与四端原生客户端契约

- **`kite-app` 应用层与重连策略**：
  - 恢复 `DeviceKey`、`HostKeyPrompt`、`ConnectionPhase::AwaitingTrust`、`FailureCode::HostKeyChanged`、`LegacyImport.trusted_keys`、`trust_host`、`forget_host`；
  - `Snapshot` 同时包含 `key`（设备 SSH 公钥与指纹）、`device_id`、`pending_key`（待人工核对主机指纹）与 `host_key_fingerprint`；
  - 自动重连边界：遇到临时网络/IO 超时继续按指数退避（`1 / 2 / 4 / 8 / 16 / 30` 秒）自动重连；遇到认证被拒（`Authentication` / `AuthRejected`）、未知主机指纹（`AwaitingTrust`）、主机指纹变化（`HostKeyChanged`）或纯免密钥模式下的 `UnauthorizedPeer` 时，必须停止自动重连并等待用户显式处理。
- **UniFFI（`crates/kite-ffi/src/core_bridge.rs` 与 `lib.rs`）**：
  - 恢复类型：`TrustedHostRecord { address, public_key }`、`LegacyData { source, host, trusted_keys }`、`DeviceKeyInfo { public_key_openssh, fingerprint }`、`HostKeyConfirmation { host_id, address, fingerprint }`；
  - 恢复状态与错误：`ConnectionStatus::AwaitingTrust`、`FailureKind::HostKeyChanged`、`KiteError::{UnknownHostKey { fingerprint, host_key }, HostKeyChanged { trusted_fingerprint, presented_fingerprint }, InvalidKey { details }}`；
  - `CoreSnapshot` 同时暴露 `device_key: Option<DeviceKeyInfo>`、`device_id: String`、`pending_host_key: Option<HostKeyConfirmation>` 与 `host_key_fingerprint: Option<String>`；
  - `KiteCore` 恢复命令方法：`trust_host(host_id, fingerprint)` 与 `forget_host(host_id)`。
- **Windows 进程内 C ABI JSON（`crates/kite-ffi/src/windows.rs`）**：
  - 恢复命令 `op: "trust_host"`（`host_id`、`fingerprint`）与 `op: "forget_host"`（`host_id`），`LegacyData` 包含 `trusted_keys`；
  - 快照 JSON 同时包含 `device_key`、`device_id`、`pending_host_key`、`host_key_fingerprint`，状态枚举包含 `"AwaitingTrust"`，错误类型包含 `"HostKeyChanged"`。
- **四端原生客户端（`macos/`、`android/`、`ios/`、`windows/`）**：
  - 恢复设置与主机编辑入口中的设备 SSH 公钥查看、指纹展示与一键复制，同时保留 `device_id` 展示；
  - 恢复 `AwaitingTrust` 首次连接主机指纹确认表单/弹窗（展示地址与 SHA-256 指纹，用户确认后调用 `trust_host`）与 `HostKeyChanged` 阻断提示及显式重置信任入口（调用 `forget_host`）；
  - 双模用户文案明确告知：Tailscale SSH 同账号主机可免密钥直连；局域网/IP/`.local`/容器或标准 `sshd` 主机需将设备 SSH 公钥加入目标主机 `~/.ssh/authorized_keys`，并在首次连接时核对主机指纹。

### 4. 安全不变量汇总

1. **绝不降级主机密钥校验**：除“命中 `kite-auth` 且 `authenticate_none` 成功”的预认证免密钥通道外，任何进入 `authenticate_publickey` 的连接都必须在发送公钥签名前完成与 `trusted_keys` 的逐字节严格比对；命中 Tailscale IP 但回退公钥时不得豁免指纹校验。
2. **绝不静默覆盖信任或私钥**：未知指纹必须进入 `AwaitingTrust` 由人工确认；指纹变化必须返回 `HostKeyChanged` 阻断直至用户显式 `forget_host` 后重新核对；既有 `ssh-ed25519`、`sunshine-identity` 与 `trusted_keys` 在升级与写回时必须无损保留。
3. **不削弱服务端 `@kite/auth` 边界**：`kite acp` 的 WebSocket `/acp` 鉴权、LocalAPI `WhoIs` 校验、本机自连拒绝与 `Origin` 拦截保持不变。

## 备选方案

1. **维持 RFC 0037 纯免密钥限制，要求所有主机一律部署 Tailscale SSH**：
   - 未采用原因：局域网离线环境、独立 Docker `sshd` 容器、公网映射端口及部分仅开放系统 `openssh-server` 的主机无法直接使用 Tailscale SSH，且破坏 `v0.2.19` 及之前版本存量用户的升级连续性。
2. **在主机配置界面新增“Tailscale 免密钥 / SSH 密钥”手动模式开关**：
   - 未采用原因：增加配置字段与跨端 UI 复杂度，且用户往往并不清楚远端 22 端口当前由 `tailscaled` 还是 `sshd` 监听。采用确定性的“命中 `kite-auth` 优先 `none`、被拒时先严格校验指纹再回退 `publickey`；未命中 `kite-auth` 直接严格校验指纹走 `publickey`”策略，可在不增加主机配置项的前提下同时保证两类路径的零冗余与同等安全级别。
3. **对命中 Tailscale IP 但拒绝 `none` 的标准 `sshd` 主机跳过主机指纹校验，仅用 `ssh-ed25519` 登录**：
   - 未采用原因：当目标地址经端口转发、主机重装或容器重建导致 `sshd` 主机密钥变化时，跳过指纹校验会使客户端丧失对目标 `sshd` 身份变更的感知，且会在确认对端身份前暴露客户端公钥签名交互。强制在 `publickey` 回退前严格校验 `trusted_keys` 是更稳妥的最小信任设计。

## 对 SPEC 的影响

- 更新 [SPEC.md](../SPEC.md)：在架构、客户端分界、会话与交互索引行及近期关键能力中同步引入本 RFC，将客户端描述更新为“免密钥优先 + SSH Ed25519 密钥与严格主机指纹兜底”。
- 更新 [docs/spec/architecture.md](../docs/spec/architecture.md)：更新 `kite-ssh` 为双模 SSH 传输层（`kite-auth` 免密钥优先 + `ssh-ed25519` 与严格主机指纹兜底 + `open_tunnel` 自动 `exec` 回退），更新 `kite-store` 同时持久化 `trusted_keys` 与 `device_id`，更新日志保密条款涵盖设备私钥。
- 更新 [docs/spec/client-and-media.md](../docs/spec/client-and-media.md)：恢复 Rust/原生职责边界、`SecretStore`（`ssh-ed25519` + `sunshine-identity`）、四端（Android / iOS / macOS / Windows）公钥复制与主机指纹确认契约，以及 M1 升级兼容基线。
- 更新 [docs/spec/sessions-and-providers.md](../docs/spec/sessions-and-providers.md)：更新多主机共享安全存储描述与自动重连边界（认证拒绝、`AwaitingTrust`、`HostKeyChanged` 与纯免密钥 `UnauthorizedPeer` 均不得自动重连放行；非 Tailscale 地址在标准密钥模式下正常走密钥与指纹流程）。
- 更新 [docs/spec/host-and-operations.md](../docs/spec/host-and-operations.md) 与 [docs/spec/governance.md](../docs/spec/governance.md)：同步 macOS Keychain 身份范围、重构兼容面（保留 `trusted_keys`、`ssh-ed25519`、`sunshine-identity` 与 `device_id`）及发布保密红线。
- 同步更新 [rfcs/0037-tailscale-identity-and-keyless-connectivity.md](0037-tailscale-identity-and-keyless-connectivity.md) 顶部修订注记、[rfcs/README.md](README.md) 索引，以及用户与开发文档（[README.md](../README.md)、[docs/macos.md](../docs/macos.md)、[docs/macos-host.md](../docs/macos-host.md)、[docs/windows.md](../docs/windows.md)、[docs/backend-setup.md](../docs/backend-setup.md)、[docs/linux-desktop.md](../docs/linux-desktop.md)、[docs/docker-host.md](../docs/docker-host.md)、[docs/development.md](../docs/development.md)、[docs/testing.md](../docs/testing.md)、[windows/QUICKSTART.txt](../windows/QUICKSTART.txt)、[macos/Tests/README.md](../macos/Tests/README.md)）。

## 待定问题

无。

## 实施落点与验收基线

按 [规范治理与验收基线](../docs/spec/governance.md) 分级证据纪律，本 RFC 落地需分别通过以下层级验证（各项证据独立记录，不得互相替代）：

1. **静态与离线检查**：
   - `cargo fmt --check`、`cargo clippy --workspace --all-targets -- -D warnings`、`cargo clippy -p kite-ffi --features windows-client --all-targets -- -D warnings`、`bun run check`；
   - `crates/kite-store` 回归测试验证加载含 `trusted_keys` 与 `device_id` 的既有 `hosts.json` 以及缺少 `trusted_keys` 的 `0.2.20`–`0.2.24` 文件后执行 `commit` 均无损保留全部字段；
   - `crates/kite-ffi`（UniFFI 与 `--features windows-client`）单测验证 `device_key`、`device_id`、`pending_host_key`、`host_key_fingerprint`、`AwaitingTrust`、`HostKeyChanged`、`trust_host` 与 `forget_host` 跨端契约。
2. **进程内协议与夹具验收（`crates/kite-ssh`、`crates/kite-app`、`crates/kite-terminal`、`crates/kite-agent`）**：
   - 命中 `kite-auth` 的对端经 `authenticate_none` 免密钥直连成功（无预设 `trusted_host_key` 也通过）；
   - 命中 `kite-auth` 但服务端拒绝 `authenticate_none` 时，先触发 `UnknownHostKey` / `HostKeyChanged` 严格拦截，仅在显式信任匹配公钥后通过 `authenticate_publickey` 成功；
   - 未命中 `kite-auth` 的对端（如默认 `AuthRegistry::default()` 下的 `127.0.0.1`）在默认双模入口不报 `UnauthorizedPeer`，而在握手阶段严格执行主机公钥校验并经 `ssh-ed25519` 认证成功；
   - `Session::connect_keyless` 保持未授权对端握手前拦截 `UnauthorizedPeer` 与 `none` 被拒返 `AuthRejected`，`open_tunnel` 保持 `direct-tcpip` -> `exec` 回退。
3. **四端原生构建与离线单测**：
   - macOS（`KITE_MAC_ADHOC=1 macos/scripts/build.sh` 与 `macos/scripts/test.sh`）验证 Rust 静态库、UniFFI Swift 绑定同次生成及公钥展示/指纹确认交互测试；
   - Android、iOS、Windows 原生源码与测试逐字段对齐 UniFFI / Windows C ABI 契约，并经对应平台或 CI 工具链编译验证。
4. **真机连接与正式发布包验收**：
   - 真机分别验证（a）Tailscale SSH 主机零密钥直连与（b）非 Tailscale / 标准 `sshd` 主机复制公钥写入 `~/.ssh/authorized_keys`、首次指纹核对及升级保留既有密钥/信任记录；正式交付仍以 GitHub `Publish Release` 标签 CI 产物为准。
