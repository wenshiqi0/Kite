# RFC 0039：共享记忆 v2（结构化契约、跨 Provider 注入、本地 CJK 混合检索与 Dream 整理）

> 编号：0039 · 状态：已实现 · 创建：2026-12-07
> 相关：[RFC 0035](0035-provider-system-prompt-and-mcp.md)

## 背景

Kite 在 commit `243bc3c`（`v0.2.22`）于 `crates/kite-setup` 引入了自托管 Outline 知识库栈及原生 stdio `knowledge` MCP 服务（`search` / `read` / `submit`），为多主机与多模型提供了人类可读的共享知识底座。但在实际使用中，模型记录的共享记忆质量不稳定，存在四类结构性瓶颈：

1. **写入契约与跨 Provider 引导缺失**：`packages/providers/src/kite-context.ts` 的 `KITE_SYSTEM_PROMPT` 与 `kiteMcpServers()` 未接入 `knowledge` MCP，也未给出统一的记忆分类与负向排除规则；`configure-mcp` 仅写入 `~/.gemini/config/mcp_config.json` 与 `~/.codex/config.toml`，导致不同 provider 行为分裂。
2. **实现缺陷拉低信噪比**：旧版 `submit` 默认 `status = "draft"`（Outline 中不发布，后续 `documents.search` 难以召回）、写入 `updated` 时传入空字符串 `""`、更新已有 `id` 时未强制校验 `expected_revision`、且 `read` 将 Metadata 头部与正文混在一起返回（二次提交易嵌套双层头部）；`search` 未返回 `status / tags / updated_at / author`，幂等缓存仅驻留进程内存。
3. **中文与跨术语召回偏弱**：自托管 Outline 使用默认 `postgres:16-alpine` `tsvector`，未装 CJK 分词扩展，连续中文子串检索命中率低；MCP 缺少目录浏览工具，模型搜不到就容易重复新建。
4. **缺少读写分离与异步整理**：主代理在上下文紧张时直接写入，易产生碎片化、流水账、重复条目与过期代码引用，缺少离线核验、去重与索引维护闭环。

## 目标

- 保持自托管 Outline 作为人类可读、可编审的单一真源（SSOT）与零外部重依赖的单文件 `kite-setup` 形态；
- 将 `knowledge` MCP 升级至 **v2 强结构化契约**（`list_index` / `search` / `read` / `submit` / `deprecate`），补齐 `kind` / `trigger` / `summary` / `code_refs` / `supersedes` 字段、真实 UTC `updated_at`、更新强制 CAS、干净分离的 `read`、持久化幂等记录，以及写前相似候选拦截；
- 在 `kite-setup` 内实现纯 Rust **本地 CJK bigram + Latin 字段加权 BM25 索引缓存**（`~/.cache/kite/knowledge-index.json`），与 Outline 远端搜索按 RRF 融合，并提供 `kite-setup outline sync-index`；
- 新增离线整理命令 `kite-setup outline dream`，自动审计 `draft_inbox`、`legacy_metadata`、`broken_code_refs`、`stale_entries`、`duplicate_clusters`，支持 `--apply --sync-index-doc` 同步项目目录页与 `--emit-prompt` / `--prompt-out` 输出受控整理提示词；
- 在 `@kite/providers` 的 `kite-context.ts` 中为所有受管 provider（Codex / Antigravity / Ply / DSH）条件注入 `knowledge` MCP、统一共享记忆系统提示词宪法，并在本地索引缓存存在时零网络阻塞注入当前项目的有界索引摘要（硬限 20 条 / 3072 字节）。

**不做的事：**

- 不替换 Outline 底座，不引入图数据库、向量数据库服务或额外的 Cargo / C 原生依赖；
- 不在会话启动阶段发起任何同步网络请求拉取 Outline；
- 不在 `knowledge` MCP v2 中保留旧版静默覆盖或虚假的 `git.committed` 兼容字段；
- 不在 `kite-setup` 中直接内置独立模型循环（Dream 整理提示词交由既有 Kite 会话/ACP 代理按需执行）。

## 设计

### 1. 模块落点与兼容边界

- **`crates/kite-setup/src/outline/`**（无新增内部或外部 crate 依赖）：
  - `mod.rs`：保留既有 Docker / Tailscale 部署、API Key 签发、`configure-mcp`、`import-knowledge` 与 `OutlineBackend` 抽象；
  - `schema.rs`：纯 Rust UTC ISO-8601 编解码、`KnowledgeKind`（`decision | pitfall | convention | environment | reference | project_state`）、`KnowledgeStatus`（`draft | verified | deprecated`）、v2 Markdown 渲染与防嵌套头剥离、对历史 v1 文档的宽容读取解析（标注 `legacy: true`）、严格 v2 写入校验（拒绝 `"conversation"` 等伪来源、限制 `body <= 32 KiB`、`title/trigger/summary <= 200` 字符）；
  - `index.rs`：本地同步索引缓存（`~/.cache/kite/knowledge-index.json`，权限 `0600`，schema `version: 2`）、CJK bigram + Latin 分词器、字段加权 BM25 + 精确子串加权、RRF 混合融合、同项目写前重复候选检测（Dice/Jaccard 阈值 `0.42`）与写透刷新；
  - `mcp.rs`：`kite-outline-knowledge` v2.0.0 stdio MCP 服务，持久化幂等状态至 `~/.local/state/kite/knowledge-idempotency.json`（上限 512 条），暴露 `list_index`、`search`、`read`、`submit`、`deprecate` 五个工具；
  - `dream.rs`：`sync-index` 与 `dream` 审计/索引页同步/提示词生成引擎；
  - `auto_dream.rs`：运行在中心 Outline 主机的 `outline auto-dream [install | run | status | uninstall]`：通过只读跨机采集器增量抓取本机与 Tailscale SSH 节点上的 Antigravity / Codex / Claude Code 会话摘要（敏感信息脱敏、活跃静默期、防自循环哨兵与 6h/活跃度门控），交由无头本地代理（默认 `agy`，备选 `codex`）经 `knowledge` MCP v2 按策略归并入库，完成后自动刷新全部 `[INDEX]` 目录页并推进水位线，配套 `kite-outline-auto-dream.timer` / `.service` 用户级定时器。
- **`packages/providers/src/kite-context.ts` 及 4 个 provider 适配器**：
  - `KITE_SYSTEM_PROMPT` 追加精简共享记忆宪法（允许的 6 类高信噪比知识、4 类禁止内容、写前先查索引优先合并/替代原则）；
  - `kiteMcpServers()` 在存在 `~/.config/kite/outline.json`（或 `OUTLINE_URL` + `OUTLINE_API_KEY`）且找到 `kite-setup` 时自动注入 `knowledge` MCP（可通过 `KITE_DISABLE_KNOWLEDGE_MCP=1` 禁用）；
  - `renderProjectMemoryIndex()` 从本地缓存读取与当前 `cwd` basename 匹配的项目及 `global`（`convention`/`decision`/`environment`）已验证条目，硬限 20 条与 3072 UTF-8 字节，缺失或损坏时静默回退；`codex.ts`、`native/antigravity.ts`、`native/dsh.ts`、`native/ply.ts` 统一透传 `cwd`。
- **兼容面（已确认）**：
  - MCP `submit` / `read` / `deprecate` 直接切换 v2 契约（更新已有 `id` 强制 `expected_revision`，默认 `status = "verified"`，移除假 `git.committed` 字段）；
  - 既有 Outline 历史 v1 条目在 `read`、`list_index`、`search` 与 `dream` 中宽容解析，首次更新或 Dream 整理时平滑补齐 v2 元数据。

### 2. 安全与资源边界

- 本地索引缓存（`~/.cache/kite/knowledge-index.json`）与幂等记录（`~/.local/state/kite/knowledge-idempotency.json`）均使用原子写入与 `0600` 权限，仅缓存正文前 4 KiB 预览，不存储 API Key；
- `submit` 单条正文硬限 `32 KiB`，会话启动索引注入硬限 `20` 条与 `3072` 字节，避免上下文膨胀。

## 备选方案

- **在 Outline PostgreSQL 容器中定制编译 `zhparser` / `pg_bigm` 镜像**：需要维护自定义 Postgres 镜像、重建索引并增加升级复杂度；采用 `kite-setup` 侧纯 Rust 本地 CJK BM25 缓存 + RRF 融合后，标准官方 `postgres:16-alpine` 无需改动，同时顺带提供离线索引与写前查重能力。
- **替换为独立向量/图数据库（如 Qdrant / Neo4j / Graphiti）**：失去 Outline 人类可读编审界面，且大幅增加单机运维复杂度，不符合 Kite 轻量化单文件自举定位。

## 对 SPEC 的影响

- 更新 [SPEC.md](../SPEC.md)：在分模块规范表与近期关键能力列表中登记 RFC 0039；
- 更新 [docs/spec/architecture.md](../docs/spec/architecture.md)：在 `kite-setup` 职责中补充共享记忆 v2 MCP、本地 CJK 混合检索索引与 Dream 整理能力；
- 更新 [docs/spec/sessions-and-providers.md](../docs/spec/sessions-and-providers.md)：在 4.1 节受管会话注入条款中补充条件注入 `knowledge` MCP、共享记忆写入纪律与零网络有界项目索引注入约束。

## 待定问题

- 后续如跨词同义检索需求进一步增大，可在 `index.rs` 的 RRF 融合槽位无缝叠加可选本地/远端轻量 Embedding 召回通道，无需改动 v2 MCP 契约与 Outline 文档格式。
