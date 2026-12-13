# RFC 0041：会话身份与终端运行时解耦

> 编号 0041 · 状态 已实现 · 创建 2026-12-08
> 相关 [RFC 0032](0032-antigravity-acp.md)、[RFC 0034](0034-resource-aware-session-placement.md)

Kite 会话在切换终端、归档或恢复时继续使用同一个 Provider 线程。将线程身份与临时终端地址分开，也让独立 harness 和直连 Codex 能在无终端的主机运行。

## 会话与终端身份

- 会话目录以 `record.id` 标识一条记录，以 Provider 原生引用定位历史。Codex 与 Claude 的原生 ID 分别使用 `kite:codex` 和 `kite:claude`。Antigravity、Ply 和 DSH 使用 `kite:harness`，并核对各自的 Provider。
- `RuntimeAttachment` 记录当前运行时及其临时句柄。Herdr Core 使用 terminal address，独立 harness 使用各自的 owner，直连 Codex 使用 `codex:<uuid>`。运行时类型为 `herdr_core`、`kite_harness` 或 `direct`。
- 主机会话目录与客户端缓存读取旧引用时统一原生 ID 的来源。原记录 ID、历史缓存键、设置键和删除标记沿用现有值。旧目录里已经失效的终端附着在读取时清理，下次写入时落盘。仍有进程登记的记录阻止重复打开，直到原进程正常释放。
- 目录写入基于修订号做比较并交换，拒绝录入已停用的终端附着。已删除的原生线程仍受删除标记约束。

## Kite Node 终端桥接

- 安装器默认选择 Herdr Core。指定 `none` 的主机支持受管 harness 和直连 Codex。主机状态报告 `terminalBackend` 与 `configuration.terminal.executable`。
- 客户端通过 `kite-node terminal-api` 列举终端、读取进程与屏幕以及发送输入。Node 核验 `--terminal-path` 指向的程序，适配器再通过 `hc connect` 调用 Core。通知监听 `events.subscribe`，收到事件后刷新清单并核对 Provider owner。断线恢复订阅时只刷新状态。
- `kite-node api-version` 通告 `backendProtocol=6` 和 `terminalBridgeApi=2`。客户端与 Node 使用匹配版本，移动端和桌面端绑定随 Rust 库一起生成。
- Linux 安装器核验下载归档及 Core 二进制的 SHA-256，并使用专用的命名会话。Node 按需启动 Core。远程状态、资源保护、附着和回退步骤见 [主机指南](../docs/herdr-core.md)。

## 验收

终端与无终端主机分别验证。覆盖目录中的原生引用归一化、归档恢复、删除标记、过期终端附着和 Node 桥接的输入输出。可重复的夹具与真实 Herdr Core 验证入口见 [主机指南](../docs/herdr-core.md#可重复的验证)。
