# RFC 0037：可插拔认证层（`@kite/auth` 与 `kite-auth`）及默认 Tailscale 免密钥接入

> 编号：0037 · 状态：已实现 · 创建：2026-12-05
> 相关：[RFC 0001](0001-architecture.md)、[RFC 0014](0014-linux-host-node.md)、[RFC 0024](0024-bun-server-monorepo.md)、[RFC 0030](0030-network-acp-and-shared-workspaces.md)、[RFC 0033](0033-cross-provider-async-session-control.md)、[RFC 0034](0034-resource-aware-session-placement.md)、[RFC 0038](0038-ssh-key-fallback-connectivity.md)

> **修订注记（2026-12-07）**：本 RFC 建立的服务端 `@kite/auth`（`--auth auto|tailscale|token`、LocalAPI 身份校验与自动发现）与客户端 `kite-auth` 可插拔架构继续保持有效；其中客户端“仅允许纯免密钥 SSH、移除设备密钥与主机指纹”的排他限制已由 [RFC 0038](0038-ssh-key-fallback-connectivity.md) 修订为“**免密钥优先 + SSH Ed25519 设备密钥与严格主机指纹兜底**”。历史正文保留原样以记录演进脉络，当前生效规则以 [SPEC.md](../SPEC.md) 及 [docs/spec/](../docs/spec/architecture.md) 为准。

## 背景

Kite 的跨机器连接最初存在三类耦合与运维瓶颈：

1. **跨机器 Agent 协作（`kite acp`）**：每台执行主机仅监听 loopback 并生成随机 `token`；每台调用主机必须预先建立 SSH 免密与 `known_hosts`、手动拷贝所有对端主机的 `token` 文件、手工维护 `~/.config/kite/acp/peers.json`，且每次控制面调用都要派生临时 `ssh -N -L` 转发进程。在 $N$ 台主机组成的个人网络中，新增一台主机需要修改其余全部 $N-1$ 台主机的配置与密钥，呈 $O(N^2)$ 运维复杂度。
2. **多端客户端连接主机（`kite-ssh` 与全端 UI）**：客户端过去需要在首次启动时生成本机 Ed25519 私钥，并在全部原生端暴露“复制本机公钥”与“人工核对 SSH 主机指纹”流程。即使客户端与主机同处已认证的 Tailscale 网络且主机已启用 Tailscale SSH，每次新增手机/桌面设备或新装主机仍需手工将客户端公钥写入 `~/.ssh/authorized_keys` 并逐台确认指纹，带来了沉重的配置噪音与跨端界面维护负担。
3. **认证策略与底层传输耦合**：若将 Tailscale 地址段、LocalAPI 查询或特定身份校验硬编码进 `@kite/runtime`、`@kite/host` 与 `kite-ssh`，会导致基础传输层绑定单一网络厂商，后续引入 Headscale、NetBird、OIDC 或 mTLS 等认证提供方时不得不修改多个核心包与 crate。

在已部署 Tailscale 的个人多机环境中，`tailscaled` 已通过 WireGuard 节点密钥与控制面账号完成了双向设备加密与身份绑定。通过将全部认证、身份校验与对端发现抽离为独立的 **`@kite/auth`**（Bun 服务端包）与 **`crates/kite-auth`**（Rust 客户端基础 crate），既能让 `@kite/runtime`、`@kite/host` 与 `kite-ssh` 保持彻底的厂商无关，又可以将 Tailscale 作为默认内置实现开箱启用（`--auth auto` 默认开启），在不降低安全边界的前提下消除静态 token 拷贝与手工 `authorized_keys` 分发。

## 目标

- **拆分独立认证模块，解耦厂商逻辑与核心传输**：
  - Bun 服务端新增 `@kite/auth`（`packages/auth`），集中承载服务端鉴权、对端解析与节点发现注册表（`AuthRegistry` / `MeshAuthProvider`）；`@kite/runtime/acp` 移除全部厂商实现，只暴露通用 `AcpServerAuthenticator` / `AcpClientAuthenticator` 传输鉴权契约；`@kite/host` 仅通过 `@kite/auth` 完成监听策略与 peer 发现。
  - Rust 客户端新增基础层 crate `crates/kite-auth`（`kite-auth`，零内部依赖），定义 `SshIdentityProvider` trait 与 `AuthRegistry`；`kite-ssh` 移除硬编码的 Tailscale IP 判断，委托 `kite-auth::AuthRegistry` 决定预认证传输通道。
- **开箱默认支持 Tailscale 免密钥接入（并保留未来扩展能力）**：
  - `kite acp serve` 默认启用 `--auth auto`（未显式传 `--token-file` 强制纯 token 模式时）：同时监听 loopback + Bearer Token，并在本机运行 `tailscaled` 时自动启用内置 Tailscale 监听（默认端口 `49940`）。
  - `kite acp serve` 支持 `--auth tailscale`（或未来已注册的 `<provider>`），仅绑定提供方认证接口（Tailscale WireGuard IP，绝不绑定 `0.0.0.0` / `::` 或局域网地址），通过本机 `tailscaled` Unix Socket LocalAPI（`/localapi/v0/status` 与 `/localapi/v0/whois`）校验入站连接的真实节点与用户身份；默认仅放行同一 Tailnet 个人账号且非 Tagged 的节点（支持 `--allow-tailscale-login` / `--allow-tailscale-tag` 显式扩展），拒绝本机自连绕过本地用户隔离，保留拒绝浏览器 `Origin` 头。
  - 完整保留 `--auth token` 纯 loopback + Bearer Token + SSH 端口转发模式，兼容非 Tailscale 环境。
  - 调用端通过 `@kite/auth` 的 `AuthRegistry` 统一完成 peer 解析与默认选机自动发现：支持免 `tokenFile`、免 `sshTarget` 直连 Tailscale peer（含 `peers.json` 无密钥别名覆盖，如 `{"mini":{"auth":"tailscale","host":"wen-mini"}}`），并在未显式配置或省略 `--peer` 时自动发现同账号在线桌面/服务器节点参与资源选机（`_kite/host/placement`）。
- **客户端通过 `kite-auth` 全面切换至纯免密钥 SSH 连接并移除全端公钥/指纹交互**：
  - `kite-ssh` 严格委托 `kite-auth::AuthRegistry` 判定对端网络身份（默认注册 `TailscaleIdentityProvider`，覆盖 IPv4 `100.64.0.0/10`、IPv6 `fd7a:115c:a1e0::/48` 及 IPv4 映射 IPv6；离线进程内测试使用 `LoopbackTestProvider` / `AuthRegistry::loopback_for_test()`）。
  - 在 SSH 握手前即校验真实 TCP 对端 IP：未被任何已注册提供方授权的地址（局域网 IP、公网 IP 等）直接返回 `SshError::UnauthorizedPeer` 拒绝连接，杜绝未受保护网络上的外部 SSH 服务绕过身份校验；经授权对端在预认证传输通道上仅发起 RFC 4252 `none` 用户认证，不再使用客户端 SSH 密钥对，也不再要求交互式主机指纹确认。
  - 从 Rust `State`、UniFFI、Windows C ABI 以及全部四个原生客户端（`android/`、`ios/`、`macos/`、`windows/`）彻底移除 `device_key`、`pending_host_key`、`AwaitingTrust`、`HostKeyChanged`、`trust_host` 与 `forget_host`；设备标识改由 `kite-store` 持久化的 `device_id` 提供，`SecretStore` 仅保留用于加密存储 Sunshine 串流凭据（`sunshine-identity`）。

**不做的事：**

- 不在 Kite 内置 WireGuard 协议栈或绑定 `tsnet` Go 库，仅通过操作系统现有的网络接口与 LocalAPI Unix Socket 交互。
- 不替代 Sunshine 自身的 Moonlight PIN 首次配对机制（因此保留原生 `SecretStore` 仅用于 `sunshine-identity`）。
- 不在客户端保留旧版 `ssh-ed25519` 公钥认证回退或交互式主机指纹确认界面，避免维护两套平行认证路径与 FFI 废弃兼容壳。

## 设计

### 1. `@kite/runtime/acp` 厂商无关边界与 `@kite/auth`（Bun 服务端认证层）

- **厂商无关传输接口（`packages/runtime/src/acp.ts`）**：
  - 移除全部 Tailscale 代码与引用，`@kite/runtime` 仅依赖 `@kite/protocol`，专注于通用进程/socket/WebSocket ACP 传输。
  - 定义 `AcpServerAuthenticator`（`mode`、`validateHostname`、`authorize`、可选 `challengeHeaders`）与 `AcpClientAuthenticator`（`mode`、`validateEndpoint`、`verifyChallenge`、可选 `headers`）；保持既有 `serveAcp({ token, ... })` 与 `connectAcp(url, token, ...)` 简写兼容。
  - 收到请求时先拦截浏览器 `Origin` 头（返回 `403`），再按认证器契约执行 `x-kite-acp-challenge` 探针与 WebSocket upgrade 鉴权。
- **独立认证注册表包（`packages/auth/`，`@kite/auth`）**：
  - 允许依赖严格限定为 `@kite/protocol` 与 `@kite/runtime`（由 `scripts/check-boundaries.ts` 强制校验）。
  - 定义 `MeshAuthProvider` 契约与 `AuthRegistry`：
    - 服务端接口：`resolveServerAuthenticator(options)` 返回 `{ hostname, defaultPort, authenticator }`（在 `auto` 模式下不可用时返回 `undefined`）；
    - 客户端接口：`parsePeerConfig`（解析 `peers.json` 中 `{ auth: "<id>", ... }`）、`resolveImplicitPeer`（未显式配置 `--peer` 时的隐式发现）、`discoverPeers`（自动发现可供默认选机探测的在线主机节点，排除本机与 `android`/`ios` 移动设备）、`connectPeer`（建立 `AcpClient`）。
  - `packages/auth/src/token.ts`：封装 `acpToken`、loopback/SSH 隧道 `TokenPeer`、HMAC 探针认证器（`createTokenServerAuthenticator` / `createTokenClientAuthenticator`）与受信任 SSH 端口转发（`ssh -N -L`）。
  - `packages/auth/src/tailscale.ts`：封装零外部依赖的 Tailscale LocalAPI 只读客户端（`/var/run/tailscale/tailscaled.sock` / `/run/tailscale/tailscaled.sock`，支持 `KITE_TAILSCALE_SOCKET` 或参数注入离线夹具单测，全部 `unknown` JSON 经 `@kite/protocol` 收窄）、`isTailscaleIp`（`100.64.0.0/10` 与 `fd7a:115c:a1e0::/48`）、入站授权判定（拒绝同节点自连、Tagged 节点需命中 `allowTags`、个人节点默认同 `userId` 或命中 `allowLogins`）以及 `tailscaleAuthProvider`（默认端口 `49940`）。
  - `packages/auth/src/index.ts`：导出 `AuthRegistry` 与默认预注册 `[tailscaleAuthProvider]` 的 `defaultAuthRegistry()`；未来新增 `Headscale`、`NetBird`、`OIDC` 或 `mTLS` 提供方时只需注册新的 `MeshAuthProvider`，无需修改 `@kite/runtime` 或 `@kite/host`。

### 2. 网络 ACP 网关与调用端接入（`@kite/host/acp`）

- `@kite/host` 新增对 `@kite/auth` 的单向依赖，并将 `kite acp` 的服务端鉴权、对端解析与默认选机发现全部委托给 `defaultAuthRegistry()`：
  - **`--auth auto`（默认，且未由 `--token-file` 强制纯 token 模式）**：启动 loopback Bearer Token 监听（未指定 `--port` 时默认为随机端口 `0`），同时尽力启动 `defaultAuthRegistry()` 中可用的 mesh 提供方（本机运行 `tailscaled` 且未设 `KITE_TAILSCALE_DISCOVER=0` 时同步绑定 Tailscale WireGuard IP，端口为 `--port` 或默认 `49940`），退出时统一关闭全部监听器并在启动输出中报告主 `url` 与可选 `meshUrls`。
  - **`--auth tailscale`（或任意已注册 `<providerId>`）**：拒绝 `--token-file`，要求对应提供方就绪并仅绑定其认证接口地址（未传 `--port` 时默认 `49940`），不生成静态 token 文件。
  - **`--auth token`（或仅显式传入 `--token-file`）**：仅启动 loopback + Bearer Token 监听，保持既有行为完全兼容。
- **对端解析与自动发现**：
  - 默认读取 `~/.config/kite/acp/peers.json`（若存在，支持 token 与 `{ "auth": "<provider>", ... }` 别名覆盖）并自动结合 `AuthRegistry` 发现同账号在线主机参与显式 `--peer` 回退与省略 `--peer` 时的默认选机（上限 16 台、总期限 15 秒，复用 `_kite/host/placement` 评分）。
  - 显式传入 `--peers <path>` 且未开启 `--tailscale-socket` / `KITE_TAILSCALE_DISCOVER=1` 时，仅使用指定 `peers.json`，不探测宿主 `tailscaled.sock`，保证隔离环境与单测确定性。

### 3. 客户端纯 `kite-auth` 免密钥连接与全端移除公钥交互

- **基础层 crate `crates/kite-auth`（零内部依赖）**：
  - 定义 `SshPeerContext`（`host`、`port`、`peer_ip`、`username`）、`SshIdentityProvider` trait（`id()` 与 `allows_ssh_none_auth(&SshPeerContext)`）以及线程安全的 `AuthRegistry`：
    - `AuthRegistry::default()` 默认启用内置 `TailscaleIdentityProvider`（`100.64.0.0/10`、`fd7a:115c:a1e0::/48` 及 IPv4 映射 IPv6 `::ffff:100.x.y.z`）；
    - `AuthRegistry::empty()` 提供零提供方注册表（拒绝全部对端）；
    - `LoopbackTestProvider` 与 `AuthRegistry::loopback_for_test()` 专供隔离进程内单测与本地测试夹具放行 `127.0.0.1` / `::1`，绝不削弱生产默认 `AuthRegistry::default()`；
    - `AuthRegistry::with_providers(...)` 支持调用方或未来厂商注入自定义 `SshIdentityProvider`。
- **纯 `kite-auth` 厂商无关 SSH 传输（`crates/kite-ssh`）**：
  - `kite-ssh` 仅依赖 `kite-auth`，移除所有硬编码的 Tailscale 地址逻辑，并彻底移除 `KeyPair`、`generate_ed25519`、`describe_private_key`、`fingerprint_of`、`SshError::UnknownHostKey`、`SshError::HostKeyChanged`、`SshError::InvalidKey` 及全部 `private_key_openssh` / `trusted_host_key` 参数。
  - `Session::connect(target)` 内部委托 `Session::connect_with_auth(target, &AuthRegistry::default())`：
    1. 建立 `tokio::net::TcpStream` 读取真实 `socket.peer_addr()`；
    2. 在 SSH 握手前向 `AuthRegistry` 查询 `allows_ssh_none_auth(&SshPeerContext)`，返回 `false` 时立即返回 `SshError::UnauthorizedPeer { host, peer_ip }`（不发起 SSH 握手，且恢复层将其与 `AuthRejected` 一同视为不可自动重连错误）；
    3. 经 `russh::client::connect_stream` 建立 SSH 传输（对端身份已由 `kite-auth` 底层预认证网络如 Tailscale WireGuard 密码学保证，不再要求交互式主机指纹确认）；
    4. 严格仅通过 `handle.authenticate_none(target.username)` 完成用户认证，被拒时返回 `SshError::AuthRejected`。
- **持久化与全端 FFI / 原生 UI 精简（`kite-store`、`kite-app`、`kite-ffi` 与四端客户端）**：
  - `kite-store` 从 `Data` 移除 `trusted_keys` 并简化 `import_legacy`；因不启用 `deny_unknown_fields`，既有磁盘上的 `state.json` 若仍含历史 `trusted_keys` 字段会被无害忽略，同时持久化稳定的 `device_id`。
  - Rust `kite-app::State`、UniFFI（`kite-ffi/src/core_bridge.rs`）、Windows JSON C ABI（`kite-ffi/src/windows.rs`）与全部四个原生客户端（`android/`、`ios/`、`macos/`、`windows/`）同步移除 `device_key`、`pending_host_key`、`AwaitingTrust`、`HostKeyChanged`、`trust_host` 与 `forget_host`，并在快照中新增非空持久字段 `device_id`。
  - 原生 `SecretStore` 回调（Android Keystore / Apple Keychain / Windows DPAPI）继续保留用于加密保存 Sunshine 串流凭据（`sunshine-identity`），不再在初始化阶段读写 `ssh-ed25519`。
- **主机侧运维要求与自动隧道回退**：主机只需在 Tailnet ACL 的 `ssh` 规则中配置 `"action": "accept"`（避免需要浏览器交互重验的 `"check"`）并执行 `sudo tailscale set --ssh`，无需安装 `openssh-server` 或维护 `~/.ssh/authorized_keys`；因 Tailscale SSH 默认禁用 `direct-tcpip` 转发，`kite-ssh::Session::open_tunnel` 在收到 `ChannelOpenFailure` 时自动回退为受控 `exec` 本地回环桥接（`python3` / `bun`），对上层 Herdr 与 Sunshine 控制调用完全透明。

## 备选方案

1. **将 Tailscale 校验直接保留在 `@kite/runtime` 与 `kite-ssh` 内部，不单独拆分 `@kite/auth` / `crates/kite-auth`**：
   - 未采用原因：将特定网络厂商逻辑硬编码进核心运行时和 SSH 传输 crate 会污染依赖边界；拆分为独立的 `@kite/auth` 与 `crates/kite-auth` 后，核心层彻底厂商无关，同时默认内置启用 Tailscale 仍保持零配置体验，未来接入 Headscale、NetBird、OIDC 或 mTLS 只需实现并注册新提供方。
2. **通过 `tailscale serve` HTTPS 反向代理注入 `Tailscale-User-Login` 请求头，网关仍监听 `127.0.0.1`**：
   - 未采用原因：若网关监听 `127.0.0.1` 并仅凭 HTTP 请求头信任身份，同机任意非特权进程直连 `127.0.0.1` 即可伪造 `Tailscale-User-Login` 头绕过鉴权；且每台主机还需额外维护 `tailscale serve` 后台映射配置。直接绑定本机 Tailscale IP 并经内核连接四元组反查 `tailscaled.sock` `WhoIs` 更简洁且无请求头伪造面。
3. **用 GCP Secret Manager / 外部密钥中心定时同步静态 ACP Token**：
   - 未采用原因：仍保留静态对称密钥分发与轮换负担，且每次调用仍需建立额外 SSH 端口转发。
4. **在客户端同时保留 `publickey` 回退、设备公钥复制与主机指纹确认界面**：
   - 未采用原因：同时维护 `kite-auth` 免密钥路径与传统 `ssh-ed25519` + `authorized_keys` + 主机指纹弹窗会在四端原生 UI、UniFFI、Windows C ABI 与存储层长期残留双轨复杂度。全端统一为纯 `kite-auth` 预认证传输（默认 Tailscale WireGuard，未来可通过注册新的 `SshIdentityProvider` 扩展其他可信网络）后，客户端零密钥分发、零指纹弹窗，且未授权网络地址在 SSH 握手前即被硬拦截。

## 对 SPEC 的影响

- 更新 [SPEC.md](../SPEC.md)：在架构、客户端分界与网络 ACP 索引行中补充 `kite-auth` / `@kite/auth` 及本 RFC 引用。
- 更新 [docs/spec/architecture.md](../docs/spec/architecture.md)：在 Rust 基础层新增 `kite-auth`、更新 `kite-ssh` 为纯 `kite-auth` 免密钥传输、更新 `kite-store` 移除新指纹写入并说明忽略历史 `trusted_keys`；在 Bun 服务端包分层新增 `@kite/auth`，保持 `@kite/runtime` 厂商无关并更新 `@kite/host` 允许依赖。
- 更新 [docs/spec/client-and-media.md](../docs/spec/client-and-media.md)、[docs/spec/sessions-and-providers.md](../docs/spec/sessions-and-providers.md) 与 [docs/spec/governance.md](../docs/spec/governance.md)：明确客户端切换纯 `kite-auth` 免密钥 SSH 认证、`SecretStore` 仅保留用于 `sunshine-identity`，并移除四端公钥与主机指纹交互契约。
- 更新 [docs/spec/network-acp-and-collaboration.md](../docs/spec/network-acp-and-collaboration.md)：补充 `@kite/auth` 与 `@kite/runtime/acp` 认证边界、`--auth auto|tailscale|token` 行为以及经 `AuthRegistry` 的对端解析与自动发现选机规则。
- 同步更新 [docs/agent/collaboration.md](../docs/agent/collaboration.md)、[docs/backend-setup.md](../docs/backend-setup.md)、[docs/macos.md](../docs/macos.md)、[docs/macos-host.md](../docs/macos-host.md)、[docs/windows.md](../docs/windows.md) 与 [docs/linux-desktop.md](../docs/linux-desktop.md)。

## 待定问题

无。

## 实施与验收记录

- **依赖边界与静态检查**：`scripts/check-boundaries.ts` 校验 `@kite/auth` 仅依赖 `@kite/protocol` / `@kite/runtime`、`@kite/runtime` 不含厂商实现、`@kite/host` 单向依赖 `@kite/auth`；Rust 侧 `crates/kite-auth` 零内部依赖且 `kite-ssh` 单向依赖 `kite-auth`。
- **Bun 服务端测试（`packages/auth/test/auth.test.ts`、`packages/runtime/test/acp.test.ts`、`packages/host/test/acp.test.ts`）**：
  - 覆盖 Tailscale `100.64.0.0/10` 与 `fd7a:115c:a1e0::/48` 地址边界、LocalAPI `status`/`whois` 解析、同账号放行、本机自连拒绝、Tagged 节点白名单、`Origin` 跨站拦截与无 Bearer Token WebSocket JSON-RPC 往返；
  - 覆盖可插拔验证：向 `AuthRegistry` 注册自定义模拟 `MeshAuthProvider`，不依赖 Tailscale 即可完成节点发现、peer 解析与 WebSocket ACP 连接。
- **Rust 客户端测试（`crates/kite-auth`、`crates/kite-ssh`、`crates/kite-store`、`crates/kite-app`、`crates/kite-ffi`、`crates/kite-terminal/tests/ssh_check.rs`）**：
  - 覆盖 `kite-auth` Tailscale IPv4/IPv6/映射地址边界、`AuthRegistry::default()` 默认启用、`AuthRegistry::empty()`、`LoopbackTestProvider`（`AuthRegistry::loopback_for_test()`）以及自定义 `SshIdentityProvider`；
  - 进程内 `russh` 夹具验证 `AuthRegistry::default()` 对未授权地址（如 `127.0.0.1`）在握手前直接返回 `SshError::UnauthorizedPeer`、`AuthRegistry::loopback_for_test()` 经 `auth_none` 执行命令与服务端拒绝 `auth_none` 时返回 `SshError::AuthRejected`、`kite-store` 兼容加载含历史 `trusted_keys` 的旧 `state.json` 并持久化 `device_id`，以及四端原生客户端彻底移除公钥与主机指纹交互。
