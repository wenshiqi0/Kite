# PR 独立评审与用量控制

适用于 `wenshiqi0/Kite`。见 [AGENTS.md](../AGENTS.md) 与 [规范治理与验收基线](spec/governance.md)。
实现方负责派发、修复与 CI。每轮只派一名独立评审者，使用全新上下文。每个 PR 最多自动两轮。合并仍须满足当前 HEAD 的评审与 CI 条件。

## 何时派发

1. **先定稿。** 草稿 PR（Draft）、临时验证分支、依赖变更仍在改变本轮范围、正在补代码或本轮引起的 CI 失败，均先等待。把同一批修复、测试和说明一起推送。Ready 后确认适用的本地静态与离线验证已覆盖本轮改动（见 [testing.md](testing.md) 与 [governance.md](spec/governance.md)），才可派发。受限项如实记录；其余平台 CI 可并行运行。
2. **先核对已有结果。** 固定 PR 的目标分支和远端 HEAD，核对正在运行的会话、GitHub reviews 与 comments。一个 PR 只由一个实现会话负责派发。跨机器接手先确认原任务已停止，交接已用轮次与用量。已有当前 HEAD 的有效结论、非作者人工审批或待处理的请求修改时，不再自动派发。
3. **按需同步基线。** 不为评审单独 rebase 或强推。在隔离 worktree 同步目标分支 `main`，核对与上游重叠的代码、冲突解决结果及相关契约，避免每次上游推送都重开全量审查。

## 实现方派发前必须执行

在 PR 已推送 HEAD 的干净工作区运行 [pr_review_plan.py](../scripts/pr_review_plan.py)。需要 Python 3、Bun（与仓库一致的 `1.3.14+`）及已安装的 `parse5` 工作区依赖（`bun install --frozen-lockfile`，用于 `Bun.markdown` CommonMark/GFM + `parse5` WHATWG HTML5 结论行核验）、Git、对 `wenshiqi0/Kite` 有读取权限的 `gh` 和本地提交对象。预检只读 GitHub，不调用模型、不写远端。预览可选，真正派发前必须加 `--claim`。

```bash
python3 scripts/pr_review_plan.py "$PR"
python3 scripts/pr_review_plan.py "$PR" --claim
```

**只有退出码 0 且本次返回 `action=dispatch` 才能启动一名评审者。** 不把预览、旧输出、脚本报错或缺少 Git 对象当作允许派发。补齐缺失历史再核对，不自动回退到全量。涉及 SSH/认证、权限/隔离、宿主机热升级、发布签名、安全/隐私或跨模块协议变更须加 `--high-risk`，保留对应领域专项验证。

| 返回值 | 下一步 |
| --- | --- |
| `preview` | 查看计划，不启动模型。 |
| `wait` / `stop` | 处理原因或沿用当前有效结论。已 BLOCKED 且补丁未变时先处理问题。 |
| `verify` | 补丁指纹相同且上轮 PASS。先按下节验证等价性，不启动模型。 |
| `pause` | 停止自动派发，核对已有任务或提交裁决。 |
| `dispatch` | 按返回的轮次和范围派发一名独立评审者，使用默认档或本轮获准的替代档。 |

脚本按全 PR 的有效可信评审标记取最大轮号，换 HEAD 或换问题编号都不重置。领取记录存于 `$(git rev-parse --git-common-dir)/kite-pr-review/<PR>/`，同一克隆各 worktree 共享，同一轮排他创建（仅在同一克隆内防并发）。领取后中断或未发出结论，先找回原会话和实际消耗，保留领取记录；获准换档时先确认原会话已结束，沿用原轮次并汇总用量；其他无法恢复的情况交人工处理。

**超过两轮**，先向用户汇报已审范围、未闭合条目、已用量、下一轮模型和理由。可由非作者真人审查，或经用户明确同意后仅追加指定一轮。在 `--claim` 命令上加 `--approved-round "<下一轮号>@<完整HEAD>"`，限指定版本与轮次，同样适用于等价性无法确认或纯空白语义修复命中 `equivalence/wait` 但确需复核的情况。该参数只校验轮次和 SHA，不能证明授权；不得自行添加、批量预批或将“继续修复”解释为追加评审。预算用尽、无人确认和检查未完成都不能记 PASS。

## 复核范围与等价补丁

- **首轮 `full`**：审当前 PR 从实际合并基点 `base` 到远端 `head` 的完整改动。先用 `git diff --stat <base> <head>` 查看范围，再用 `git diff <base> <head>` 检查改动。差异以外只定向查核直接受影响的调用方、契约、测试与 `SPEC.md` / `docs/spec/*.md`。一次报告本轮有证据的问题，由实现方按根因汇总修复。
- **同基线 `delta`**：用 `git diff <previous_head>..<head>`，核对上一轮未闭合项、改动和直接影响。若重复命中同类问题，检查该领域在整个 PR 的相关位置。不要重拉整份 PR diff、全部历史评论或整段 CI 日志。
- **基线变化 `range-diff`**：用 `git range-diff <previous_base>..<previous_head> <base>..<head>` 比较两组补丁，另核对两次基线间的相关变化、合并结果和新引入的行为。不能把两个 HEAD 直接相减当作 PR 增量。大范围冲突、范围实质重写或无法界定影响时暂停，由用户决定是否重新全审，计入同一 PR 的轮次。
- **等价性**：`git patch-id --stable` 忽略空白差异，`range-diff` 可能漏看合并结果，两者都只是核查线索。
  - 只有已存在独立 PASS、两段 `range-diff` 证明补丁等价、逐字节比较原始差异（含空白与二进制）一致、无相关基线影响、无未决阻断项时，才能贴证据并以**原轮号**在评论末尾重标新 BASE / HEAD 的 PASS。
  - 若上轮 `BLOCKED` 后仅提交会影响语义的纯缩进/空白修复，`patch-id` 相同会按 fail-closed 命中 `equivalence/wait`；须人工核验后经用户同意使用 `--approved-round` 显式放行。
  - 涉及高风险行为或无法证明等价时，保留阻断并申请专项复核或非作者真人审批。严禁把 BLOCKED 沿用为 PASS。

## 模型与消耗

首轮、增量、高风险专项和额外获准的模型评审统一指定 **GPT-6.3 Astra Medium**（`gpt-6.3-astra`，`medium`，禁止继承 `max`）。指定模型或强度无法使用时，先询问用户是否同意本轮换用具体的替代模型和强度，得到确认后再派发，并记录实际选型和用量。

- **单轮预警**：未缓存输入 ≥ 150,000 或输出 ≥ 10,000 token。该阈值为预警而非宿主硬杀：能观察实时用量时，达到阈值即收束范围、汇报已验证项与缺口，缺少完成证据时不得给 PASS；仅有结束回执时按回执事后告警。
- 评审者在正文注明范围、使用的模型与强度，无法核实时注明未知。实现方在结束时按实际用量回执登记：输入分开记缓存与未缓存，输出不重复加推理子项；未知参数省略（保留 `null`），不填 `0` 或用计划值冒充。回执与申请档位不同时，`selection_differs` 会提示核对实际选型。按 PR 汇总本地 `usage-*.json`，交接时带上告警与缺失项。

```bash
# 示意数据，仅在获得对应实际回执时传入
python3 scripts/pr_review_plan.py "$PR" --record 1 --actual-model gpt-6.3-astra \
  --actual-effort medium --uncached-input 120000 --cached-input 900000 --output 8000
```

## 通过 Kite ACP v2 派发独立评审

在 Kite 托管会话中，统一通过 `kite_session_*` MCP 工具或 `kite acp` v2 派发独立评审会话（禁止嵌套派发）：

1. **创建隔离只读 worktree**（路径须位于目标节点 `kite-acp.service` 允许的 `--workspace` 根目录下，下文用 `<workspace-root>` 与 `<peer>` 表示）：

```bash
git worktree add --detach "<workspace-root>/Kite-review-pr-${PR}" "$HEAD_SHA"
```

2. **创建全新 Codex 独立评审会话**（显式指定 `provider=codex`、`model=gpt-6.3-astra`、`effort=medium`，不传 `--write-lock`，留空 parent 由 Kite 自动绑定已验证父会话）：

```bash
kite acp spawn --peer <peer> \
  --cwd "<workspace-root>/Kite-review-pr-${PR}" \
  --provider codex --model gpt-6.3-astra --effort medium \
  --label "kite-pr-${PR}-review-r${ROUND}" --role pr-reviewer
```

3. **仅传事实坐标**（`kite_session_send` 或通过标准输入传给 `kite acp send`，如 `< prompt.txt` 或 heredoc）。评审者自己查阅上轮结论与用户裁决，**不传**实现者的解释、推荐结论或对问题的转述：

```bash
kite acp send --peer <peer> --session "$SESSION_ID" <<'EOF'
你是 wenshiqi0/Kite PR #<n> 的独立评审者，直接完成第 <k> 轮，禁止再派发。
范围 <full / delta / range-diff>，高风险专项 <是/否>，本轮 base <sha> head <sha>。
复核时另给 previous_base <sha> previous_head <sha>。
只读 worktree <绝对路径>。遵守其中 docs/pr-review-loop.md、docs/pr-reviewer.md。
评审模型 gpt-6.3-astra，强度 medium，未缓存输入 / 输出预警 150000 / 10000。
EOF
```

4. **等待、收口与清理**：`kite acp wait`（`kite_session_wait_any`）单次 `--timeout-ms` 上限为 60,000 ms（60 秒），需循环调用 `kite acp wait --target "<peer>/${SESSION_ID}"`（或附 `/<REVISION>` 等待下一状态变更）直到终态或出现 `waiting_question` / `waiting_approval`（若策略为 `human_in_the_loop`，按规则通过 `answer` / `decide` 处理）。随后运行 `kite acp read --peer <peer> --session "$SESSION_ID"` 核查回复，确认只读 worktree 无任何本地改动（`git status --porcelain` 为空），运行 `kite acp release --peer <peer> --session "$SESSION_ID"` 释放空闲会话并删除临时 worktree，最后执行 `scripts/pr_review_plan.py "$PR" --record <k> ...` 登记用量。

**本地未建 PR 的预评审（可选补充）**：当任务要求在建 PR 或推送前先完成一次独立评审时，仍沿用上述隔离只读 worktree + `kite acp spawn --provider codex --model gpt-6.3-astra --effort medium`，传入 `base=$(git merge-base origin/main HEAD)` 与 `head=$(git rev-parse HEAD)`，指示评审者将完整中文评审正文与 `PR-REVIEW: ROUND 1 BASE <base> HEAD <head> PASS|BLOCKED` 直接输出在会话回复中，不写 GitHub。本地预评审不替代 PR 合并前的 `pr-review-gate` 校验。

## CI 门禁与分支保护说明

- **零 LLM 机械门禁**：[.github/workflows/pr-review-gate.yml](../.github/workflows/pr-review-gate.yml) 仅使用内置 `github.token`（`contents: read`、`pull-requests: read`、`statuses: write`）在 `ubuntu-24.04` 上运行 [scripts/pr_review_gate.py](../scripts/pr_review_gate.py)，将提交状态 `pr-review-gate` 写回 PR 当前 `head.sha`，**不在 CI 内调用任何模型，也不需要额外 Secrets / Variables / Self-hosted Runner**。
- **公开仓库防伪造（Fail-Closed）**：因 `wenshiqi0/Kite` 为公开仓库，门禁与预检脚本同时要求评审者/评论者为非 Bot 且 `author_association` 属于 `OWNER`、`MEMBER` 或 `COLLABORATOR`（缺省或外部 `NONE` / `CONTRIBUTOR` 一律忽略）。仓库所有者通过 `gh pr review --comment` 发布的独立评审 `PR-REVIEW:` 标记生效；人工 GitHub `APPROVED` / `CHANGES_REQUESTED` 仍排除 PR 作者本人，且当前 HEAD 上有效的人工 `CHANGES_REQUESTED` 永远阻断合并。Draft、已关闭 PR 及 Fork PR 均跳过门禁，不执行 Fork 代码。
- **契约单测**：[.github/workflows/android-release.yml](../.github/workflows/android-release.yml) 在 PR 与 `main` 推送上运行 `python3 -m unittest -v scripts/test_pr_review_gate.py scripts/test_pr_review_plan.py`。
- **仓库分支保护（`main` Ruleset）与发版 bypass**：`wenshiqi0/Kite` 已为 `refs/heads/main` 启用 Repository Ruleset（禁止删除与强推、合并需经 PR 并解决全部 review thread、启用严格最新基线校验，且强制通过 `pr-review-gate` 状态检查，GitHub Actions `integration_id: 15368`；bypass 列表包含仓库管理员 `RepositoryRole: 5` 与 `DeployKey`）。[.github/workflows/release.yml](../.github/workflows/release.yml)（`Publish Release`）通过写入权限的 SSH Deploy Key（仓库 secret `RELEASE_DEPLOY_KEY`，`ssh-strict: true`）原子推送 `HEAD:refs/heads/main` 与注释标签 `refs/tags/v<version>`，既可安全绕过 `main` Ruleset，又会自动触发 `android-release.yml`（`push.tags: ['v*.*.*']`），不再额外调用 `gh workflow run` 以防同一标签重复构建。
- **CI 盯守分工**：CI 由实现方负责，评审者只在开始时取一次检查快照，不轮询、不等待 pending。

## 评审核对什么

先读 `AGENTS.md`、`SPEC.md`、受影响的 `docs/spec/*.md` 与本文件（仅在改动对应子系统时按需读 `docs/development/harness-integration.md` 或 `docs/development/cross-provider-collaboration.md`）。按本轮范围读取 PR、检查快照及相关历史。自动格式与 lint（`cargo fmt`、`clippy`、`biome`）覆盖的内容不重复报告。

### 通用工程与规范

- **根因而非绕过**：掩盖症状的兼容分支、重试/超时兜底、消费侧启发式、放宽断言、按输入特判。
- **反向也查过度工程化**：多余的防御分支、无证据的抽象层或扩展点、未确认兼容面就擅加的旧接口兼容壳。
- **规范引用**：违反具体规范条款时引用 `SPEC.md` / `docs/spec/<文件>.md` 章节或 `AGENTS.md`。
- **无无关夹带**：不夹带无关清理、格式化或越权改动。

### 本仓 Kite 专项必查项

1. **核心架构边界（`SPEC.md`、`docs/spec/architecture.md`）**
   - 保持“Rust 管做什么、原生管怎么呈现”、单向状态流（`CoreSnapshot` + `conversation_since`）、媒体与高频输入不走 UniFFI、网络/控制层不新增平行模型循环。
   - 遵守 `packages/*` 单向依赖边界与原生分离约束（`scripts/check-boundaries.ts`，服务端源码与 `desktop/linux` 不引入 Python 运行时依赖）。
2. **会话、Provider 生命周期、C/S 一致性与前向容错（`docs/spec/sessions-and-providers.md`、`docs/spec/governance.md`）**
   - 严格落实 C/S 协议一致性：不得为旧版主机或旧版客户端保留降级兼容分支、逐项 `*Api`/`supports_*` 特性探针回退、客户端拼接远端 shell 脚本兜底，或在统一抽象层按 provider/harness 保留并行旧协议路径；不兼容协议变更须递增 `BACKEND_PROTOCOL` 并在握手阶段 fail-closed 拦截。
   - 清单类只读响应（`harness-scan`、`catalog-read`、`account-usage`）新增未知 provider 或扩展字段时须按项容错跳过，严禁整包拒收；显式写/恢复入口保持 fail-closed。
   - 受管 Owner 保持流式优先与完整生命周期事件；避免单 socket 队头阻塞、写前截断丢数据、ext4 inode 复用越界恢复、中断残留进程组或 cgroup OOM 恢复后复死。
   - 保留 `catalog-write` 版本与 CAS、定长附件分帧及原生历史兼容合同。
3. **网络 ACP 与跨供应商权限隔离（`docs/spec/network-acp-and-collaboration.md`）**
   - 严格非提权要求子任务与独立会话仅从已核实的 Turbo / Full-Auto 调用方继承 `auto`。创建 `auto` 会话须有 `inheritedFromParent: true` 及 `parent`、`spawnedBy` 中恰好一项。普通人工审批、`strict` 和外部调用方不得申请 `auto`，`strict` 还禁止 `isolated_auto`。`submit` 不得将非自动策略提权至 `auto` 或覆盖人类降权。`realpath` 工作区边界、`writeLock` 与 `@kite/auth`（Tailscale `WhoIs` / loopback HMAC+Bearer）校验不可削弱。
4. **SSH、安全、隐私与发布完整性（`docs/spec/client-and-media.md`、`docs/spec/host-and-operations.md`、`docs/releases.md`）**
   - `crates/kite-ssh` 严防通道泄漏、并发限流耗尽、permit 析构序错位与关闭态竞态；保留 `trusted_keys`、`device_id`、`SecretStore`（`ssh-ed25519` / `sunshine-identity`）及既有用户数据迁移安全。
   - 严禁提交或打印私钥、API key、token、签名 keystore、凭据或私有内容；PR workflow 不得访问发布签名密钥（`ANDROID_ALPHA_KEYSTORE_BASE64`）；私有配置文件与夹具显式 `0600`（留意 CI `umask 0022`）。
   - FFI 库与生成的 Kotlin / Swift 绑定须同次构建；版本号递增、注释标签与 Release 产物不可覆盖。
5. **分级验收证据与 `docs/agent/` 预算（`docs/spec/governance.md`、`docs/testing.md`）**
   - 严格区分静态/离线检查、协议/夹具回归、真实模型/主机联调与原生设备/标签发布四级证据，不得互相替代。
   - 修改 `docs/agent/*` 或 MCP 工具定义时不得超出 `docs-budget.ts` token 预算；纯仓库协作与评审规范留在 `AGENTS.md` / `docs/`，不写入 `docs/agent/`。
6. **不该报的内容（What NOT to flag）**
   - diff 周边未修改代码、未恶化的既有技术债、自动工具覆盖的纯格式项、与源一致的生成物或版本更新、未引入错误运维或协议指令的纯文档措辞改动。

判断不了的（产品取舍、范围划分、优先级）明说「需要人复核」，不要猜一个结论。

## 结论格式

使用中文输出（代码标识符、路径、配置 key、model id 与协议名用英文）。每条 finding 带六样：

1. **编号**：`B-<n>` / `N-<n>`，在整个 PR 内递增、跨轮稳定；后续轮次引用、关闭、复开沿用同一编号，不重排。
2. `文件:行`。
3. 违反的规范条款（优先引用 `SPEC.md` / `docs/spec/*.md` / `AGENTS.md`）。
4. 当前写法为什么不成立。**Blocking 必须附可执行的证据**：复现命令与输出、现有测试的失败或指到行的代码推演；不得用概括性文字代替可执行的证明。
5. **同类检查范围与全部命中**：按根因说明查了哪个范围，列出该范围内全部同类位置。
6. 期望的修法方向。

- **Blocking**：违反明文规范、编译/panic/数据丢失/安全隐私泄漏/权限提权/协议破坏/通道或进程泄漏/发版破坏或证据缺失。必须修复或由用户裁决。
  **「将来可能出问题」「加个兜底更稳」「需多重极端故障同时叠加的理论反例」不是 Blocking**。
  Blocking 区分**实现缺陷**与**验证缺口**；评审方只指出验证缺口，不替实现方补测试。
- **Non-blocking**：建议，可以不修但需回一句。没有条款支撑的偏好只能进这一档，仅写在总评正文，不挂阻断合并的 inline review thread。

第 2 轮起，正文末尾结论标记之前放一张**未闭合条目表**：编号、首次轮次、当前状态（`open` / `fixed-待复核` / `disputed` / `已裁决`），只列未闭合条目。

正文**最后一行非空文本**必须为独立顶层段落的结论标记（若前文为列表、引用、表格、代码围栏或 HTML 块如 `</details>`，须空一行再写结论标记；不得包在代码围栏、行内格式或未闭合 HTML 标签/注释内，不得缩进或引用，其后不得再附正文，且 `BASE` 与 `HEAD` 必须使用**完整 40 位十六进制 SHA**；门禁与预检脚本经 `Bun.markdown` CommonMark/GFM 与 `parse5` WHATWG HTML5 树构建双重校验此行并要求精确匹配当前 HEAD）：

```text
PR-REVIEW: ROUND <n> BASE <40-char-base-sha> HEAD <40-char-head-sha> PASS
PR-REVIEW: ROUND <n> BASE <40-char-base-sha> HEAD <40-char-head-sha> BLOCKED
```

发表前再次核对远端 HEAD，若已变化，停止发表并告知实现方。发到 PR 的命令为 `gh pr review <n> --comment --body-file <正文文件>`，可定位的 Blocking 写明文件与行号。

## 实现 agent

- 按编号逐条回应，一条都不能静默跳过：改了的写改法与 commit sha，不同意的引规范或贴测试/校验结果。
- 修一条 finding 时先按它的根因再查一遍同类位置，一次改完，回应里写「同类位置已查，命中 N 处，均已改」。
- **同一领域第二次被点名，换收口方式**：不再逐处打补丁，把该领域的完整行为列全并一次收口。
- 多轮迭代若改变了机制边界，push 前同步更新 PR 正文与验证证据。
- 推送后重新检查派发条件。同一问题反复出现或需要产品判断时，先提交裁决。
- 不许为过评审而放宽断言、删测试或把 finding 记成「后续再说」——那是新的 Blocking。

## 完成判据

- 每轮独立结论在 PR 留存，记录轮号、BASE、HEAD 与原文；Blocking 逐条修复或经用户裁决并记录依据。
- [门禁](../scripts/pr_review_gate.py)校验当前 HEAD 的可信有效 PASS 或非作者可信真人 GitHub APPROVED；当前 HEAD 上仍有效的可信真人 CHANGES_REQUESTED 一律阻断；Draft 跳过检查不能视为通过。
- 全部适用的必需 CI（含 `pr-review-gate`）通过。未达到条件时如实报告缺项，不得声明可以合并。
