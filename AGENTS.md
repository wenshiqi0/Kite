# Kite 项目协作约定

- 用户询问问题时，提供可核查的具体证据来源。
- 本项目桌面 UI 测试默认使用 Codex 自带 Computer Use（`cua_repl`）观察和操作；仅在用户明确要求时使用 Tactero。使用运行中的安装版完整路径选择 Kite，避免同 bundle ID 的构建/验证副本造成混淆。测试结论区分隔离夹具与当前真实主机连接。
- 仅在新增、修改或排查聊天 harness/provider 接入时，按需读取 [内部接入规范](docs/development/harness-integration.md)；实施或排查跨供应商长会话协作时按需读取 [跨供应商协作开发规范](docs/development/cross-provider-collaboration.md)；普通功能开发和 Kite CLI/MCP 使用不加载这些内部实施文档。
- **Kite 要求客户端与服务端（`kite-node`）保持版本/协议一致**：重构或演进 C/S 协议时**不得**保留旧协议兼容分支、逐项能力降级探针（如 `supports_*` / `*Api` 旧主机回退）、客户端拼接远端 shell 脚本兜底或按 provider/harness 拆分的并行旧路径；统一收口到最新服务端契约并递增 `BACKEND_PROTOCOL`，由版本校验显式拦截不匹配的旧节点。仅对磁盘上的既有用户数据、M1 主机配置、SSH 信任指纹与设备私钥做安全保留或幂等迁移；FFI 库与绑定同次生成，不保留旧 FFI 入口。
- 本地测试仍由各开发环节处理，可以生成本地测试包；正式交付包必须由 GitHub 标签 CI 构建、验证并发布到 GitHub Release，仅交付本地安装包链接不算完成。
- 正式版使用 `X.Y.Z` / `vX.Y.Z`，发布为非 prerelease 并标为 latest；Alpha 使用 `X.Y.Z-alpha.N` / `vX.Y.Z-alpha.N`，必须标记为 prerelease，不能标为 latest。每次新发布递增版本号和 Android versionCode。
- GitHub 的 `Publish Release` 工作流是正式发版入口：从 `main` 输入新版本和发布说明，自动更新 `android/version.properties`、提交版本、创建注释标签并启动同标签构建。`android/scripts/release-alpha.py` 保留既有 CLI 和构建/发布校验。源码必须已提交；标签和附件不可覆盖，重复执行只能恢复同一提交、同一内容的发布。
- 发布签名密钥必须稳定并留在仓库外；CI 签名材料只能配置到 GitHub Actions encrypted secrets，不得提交到源码、附件或日志。设备私钥与本机测试授权不上传。发布前后保留其他工作区的未提交修改。
- Android CI 在 main / PR 构建 Release 变体；PR 只生成未签名校验包，不获得签名密钥。标签 CI 同时验证 Android/Linux、Windows 和 Mac 客户端及安装包，通过后将全部产物发布到同一 GitHub Release；对用户交付包以该 Release 附件为准。Mac 采用预构建应用加本机固定证书安装入口时，必须明确本机签名与未公证的边界，不得把 ad hoc 应用直接描述为可运行的正式安装版。

工程架构遵循 [SPEC.md](SPEC.md)（分模块规范见 `docs/spec/`，独立设计提案见 [rfcs/](rfcs/README.md)），发布方法见 [docs/releases.md](docs/releases.md)。

## 所有 PR 的独立评审

- 仅实现方负责派发。草稿、依赖未定和正在修复时先不审。Ready 且适用本地验证完成后，按 [独立评审流程](docs/pr-review-loop.md) 运行 `python3 scripts/pr_review_plan.py <PR号> --claim`。仅 `action=dispatch` 时通过 `kite acp` / `kite_session_spawn` 派出一名使用全新上下文的[独立评审者](docs/pr-reviewer.md)。默认使用 `gpt-6.3-astra`（`medium`，禁止继承 `max`），换档须按评审规范先征得用户确认。已是评审者则直接执行，禁止嵌套派发。
- 每个 PR 自动最多两轮。首轮检查合并基点到当前 HEAD 的完整 diff，后续按增量或专项复核；按流程记录实际用量（单轮预警 15 万未缓存输入 / 1 万输出 token），达到轮次上限先汇报并交用户决定。合并须满足当前 HEAD 的可信独立 `PASS` 或非作者可信真人 `APPROVED` 及 [pr-review-gate](.github/workflows/pr-review-gate.yml) 通过；禁止自行追加轮次、重复全审或越过门禁。
