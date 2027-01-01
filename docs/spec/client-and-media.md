# 客户端分界、通道与多端原生规范

> 所属规范：[SPEC.md](../../SPEC.md) · 状态：生效 · 更新：2026-12-28
> 相关提案：[RFC 0001](../../rfcs/0001-architecture.md)、[RFC 0002](../../rfcs/0002-ios.md)、[RFC 0003](../../rfcs/0003-persistent-desktop.md)、[RFC 0004](../../rfcs/0004-chat-desktop-workspace.md)、[RFC 0005](../../rfcs/0005-mobile-operation-and-session-entry.md)、[RFC 0010](../../rfcs/0010-hybrid-input-and-clipboard.md)、[RFC 0011](../../rfcs/0011-compact-desktop-controls.md)、[RFC 0015](../../rfcs/0015-desktop-client-and-host.md)、[RFC 0016](../../rfcs/0016-desktop-audio.md)、[RFC 0027-mac](../../rfcs/0027-macos-client.md)、[RFC 0028-keychain](../../rfcs/0028-macos-keychain-access.md)、[RFC 0031](../../rfcs/0031-windows-client.md)、[RFC 0037](../../rfcs/0037-tailscale-identity-and-keyless-connectivity.md)、[RFC 0038](../../rfcs/0038-ssh-key-fallback-connectivity.md)、[RFC 0040](../../rfcs/0040-project-workspaces-and-display-slots.md)、[RFC 0041](../../rfcs/0041-runtime-identity-and-herdr-core.md)

## 1. Rust 与原生界面的职责边界

| 归 Rust（`crates/*`） | 归原生（Kotlin / Swift / C# / GTK） |
| --- | --- |
| 网络与协议：SSH、Kite Node 终端 API、Moonlight 串流协议、主机 Node IPC | 平台生命周期：Activity / Scene、前台服务、画中画（PiP）、后台策略 |
| 对话解析、统一 Item/Block 模型与完整消息缓存 | 渲染：Compose / SwiftUI / WPF / GTK、Markdown、富文本与 diff 展示 |
| 领域状态：主机、连接、agent、聊天消息、状态行与通知游标 | 布局、导航、手势、动画与虚拟渲染窗口 |
| 本地持久化：主机配置、SSH 主机信任指纹（`trusted_keys`）、Sunshine 配对证书、会话缓存、本机订阅状态与 `device_id` | 输入采集：触控、键盘、输入法、仿真鼠标与指针捕获 |
| 双模 SSH 认证：`kite-auth` 免密钥优先，非 Tailscale 或标准 `sshd` 自动回退 `ssh-ed25519` 公钥与严格主机指纹校验 | 面向用户的文案与本地化资源 |
| 串流配对、会话、组帧与视频/音频输出 | 硬件解码与显示/播放：MediaCodec / VideoToolbox / Media Foundation / AudioTrack |
| 重连、超时、重试策略与会话图谱关系 | 敏感数据安全存储：Android Keystore / Apple Keychain / Windows DPAPI |
| 主机侧剪贴板经 SSH 读写 | 本机剪贴板、系统通知展示、权限申请与系统分享 |

易划错边界的明确约定：

- **状态行 `ActivityLine`**：Rust 决定展示哪一条及刷新节流（优先级、每秒最多一次、每条至少停留 1.5 秒），输出结构化数据；原生层按本地化模板拼句并决定样式。
- **安全存储（`SecretStore`）与双模 SSH 认证（RFC 0037 / 0038）**：`SecretStore` 回调同时加密存储客户端设备 SSH 私钥（`ssh-ed25519`，初始化时复用既有私钥，缺失时生成新 Ed25519 密钥对）与 Sunshine 串流凭据（`sunshine-identity`），由原生层写入平台安全存储（Android Keystore / Apple Keychain / Windows DPAPI），私钥明文不得写入 `kite-store`（`hosts.json`）或日志。连接时，对命中 `kite-auth`（默认 Tailscale）且服务端接受 RFC 4252 `none` 的主机免密钥直连（免公钥分发与指纹确认）；对未命中 `kite-auth`（局域网 IP、`.local`、公网/映射端口等）或服务端拒绝 `none`（如标准 `sshd`）的主机，自动回退使用 `ssh-ed25519` 公钥并在发起公钥签名或放行前严格核对服务端主机公钥指纹（未知返回 `UnknownHostKey` 进入 `AwaitingTrust` 人工确认，变化返回 `HostKeyChanged` 阻断）。UniFFI、Windows 进程内 C ABI 与全部四个原生客户端（Android、iOS、macOS、Windows）同时保留持久 `device_id`，并提供 `device_key`（展示与复制 OpenSSH 公钥供非 Tailscale 或标准 `sshd` 主机加入 `~/.ssh/authorized_keys`）、`pending_host_key` / `AwaitingTrust` / `HostKeyChanged`、`host_key_fingerprint`、`trust_host` 与 `forget_host`。
- **接管输入**：原生采集事件并映射为统一的源桌面坐标/输入事件，Rust 负责编码与发送。

---

## 2. 三条跨边界通道

| 通道 | 方向 | 用途 | 机制 |
| --- | --- | --- | --- |
| 命令 | 原生 → Rust | 用户操作（连接、发消息、审批、接管、配对等） | UniFFI async 方法；Windows 通过进程内 C ABI 在原生工作线程调用 |
| 状态 | Rust → 原生 | 视图模型快照与聊天增量事件 | UniFFI observer 回调；Windows 回调通知 revision 后由原生拉取最新快照/增量 |
| 媒体 | 双向 | 视频帧与音频帧（Rust → 原生）、串流输入（原生 → 原生→Rust） | Android JNI + direct ByteBuffer；Apple 与 Windows C ABI |

### 2.1 UniFFI / C ABI 接口约定

- **单入口对象**：原生进程启动时创建唯一 `KiteCore`，注入数据目录、缓存目录、设备信息与 `SecretStore`；整个进程复用同一实例，不随界面重建。
- **类型与命令**：长生命周期对象用 Object，数据用 Record，状态用 Enum；命令方法以动词开头，耗时操作必须 async，同步方法不得做 I/O。
- **快照与增量**：各视图模型带单调递增 `revision`，原生丢弃旧版本；聊天正文采用增量更新。
- **回调线程纪律**：Rust 在工作线程触发回调，原生实现必须立即返回，不得阻塞也不得同步回凋 Rust；UI 更新切回主线程。
- **错误与 panic**：导出函数返回 `Result<T, KiteError>`；`KiteError` 为稳定错误码枚举，字段不得命名为 `message`（避免与 Kotlin `Throwable.message` 冲突），`details` 仅作次要诊断信息。Release 构建保持 `panic = "unwind"`，禁止用 panic 做正常控制流。
- **数据边界**：ID 用不透明字符串，时间用 Unix 毫秒（`i64`），小字节数组限 64 KB 内，禁止跨边界传递裸指针。
- **同次构建**：绑定每次随库生成且不提交，Rust 与原生同版发布，FFI 不保留旧入口兼容层。

---

## 3. 媒体通道、远程桌面交互与音频

### 3.1 媒体通道与解码指标

- `kite-stream` 只依赖抽象 `MediaSink` trait 与统一输入事件，不感知 JNI 或平台图形 API。
- Surface、解码器配置与渲染生命周期归原生层；帧回调内不得分配大对象或阻塞等待 UI 线程。
- 同一路串流的输入事件必须走同一有序通道。
- **流畅与响应优先级**：保持源桌面分辨率，外网带宽预算优先调低压缩码率；Android 优先硬件解码，临时输入缓冲压力不得立即丢弃参考帧，允许丢弃已解码的陈旧显示帧追上实时画面。性能指标（接收/提交/显示帧率、排队 P95）仅采有界数值，不得采集画面、按键内容或账号信息。

### 3.2 桌面交互、输入合并与剪贴板（RFC 0004 / 0005 / 0010 / 0011）

- **观看与操作分离**：观看模式缩放和平移不发送输入；操作模式不自动暂停 agent，agent 暂停与桌面接管完全独立。SSH 临时断线自动恢复桌面串流时必须强制保持只看模式（`takeover = false`）。
- **Chat ↔ Desktop 上下文交接**：客户端经 Rust `capture_desktop_handoff(host_id)` 只读调用目标主机的 `kite-node desktop-handoff`，获取有界 PNG 截图（`<= 2 MiB`）与活动窗口标题等结构化上下文。用户触发“交回 Agent”时，必须先退出接管（`set_takeover(false)`），再将截图作为附件上传并仅预填可编辑草稿上下文，**严禁自动发送聊天消息**。
- **源坐标系与紧凑控件**：显示与输入共用统一源桌面坐标系。紧凑控件按“桌面 / 可收起触控板（仅上下分屏）/ Chat / 底部输入框”排列；全屏保留鼠标形状控件与右侧操作栏，展开后鼠标箭头与左右键保持固定屏幕相对偏移，经 `DesktopViewport` 反算源桌面像素。
- **固定合并窗口**：操作模式的鼠标移动与滚轮使用固定 `16ms` 合并窗口（连续动作不得重置期限）；文字输入使用固定 `200ms` 窗口；点击和按键屏障按序立即提交。切回只看、失焦、退后台或销毁串流时立即取消待发并释放已按状态。
- **双向文本剪贴板**：限绑定主机身份、当前操作会话、大小与超时上限，不落盘记录剪贴板内容。
- **Surface 独立生命周期（Android）**：Surface 重建会重建对应 renderer，但工具栏控件引用与文字 flush 回调仅在该控件真正退出 Compose 时按控件身份清理。

### 3.3 远程桌面声音（RFC 0016）

- 声音经专用媒体通道传输，Rust 管传输与格式，Android 使用独立工作线程和有界缓冲解码 Opus 并经 `AudioTrack` 播放（不阻塞视频、不记录声音内容）。
- 静音、音量、音频焦点与播放生命周期归原生设置；声音开关独立于观看/操作模式，关闭串流释放音频资源。

---

## 4. 多端原生平台约定

### 4.1 共同规则

- 所有客户端遵循同一份 [客户端设计规范与色板](client-design.md) 与 [客户端交互与渲染规范](client-interaction.md)（会话行信息预算、标题栏与“更多”菜单分类、轮次轨道零遮挡几何、浮层与反馈）。相同内容、状态和操作使用相同的视觉语义。平台差异由原生控件、输入方式和窗口适配处理。
- 有会话工作区的客户端必须以会话作为侧栏入口，统一展示跨主机会话，并将跨主机统一收件箱（Inbox，展示来自 Rust 快照的 `pending_actions` 与 `pending_action_count`，以及通知记录）作为一级入口呈现；未读不在收件箱内分类，而是由客户端按 `(host_id, session_id)` 汇总通知列表后显示在会话行头像右上角，打开会话即调用 `mark_session_notifications_read` 清除（见[交互规范 §2.1](client-interaction.md#21-行结构)）；点击任意收件箱条目或系统通知仅导航至 `(host_id, session_id)`，不得自动审批、自动作答或自动发送。主机是执行资源，管理入口独立于会话列表。跨机任务按直接父会话关联，打开会话及接管任务使用完整的主机与会话身份。详见[跨主机会话侧栏](network-acp-and-collaboration.md#11-跨主机会话侧栏)。
- 新建会话界面打开时，必须查询 Rust Core 的[默认选机建议](network-acp-and-collaboration.md#13-基于资源的默认选机)。用户可改选执行主机，当前窗口内的选择保持固定，提交时传入该主机及其可用的 provider。无建议时由用户选择。
- **统一总控台（Control Room）与账户额度**：Rust `ClientCore` 在 `Snapshot.control_room: ControlRoomSummary` 中跨全部已保存主机实时聚合集群 KPI（主机总数/在线数/运行中/待处理/未读）、选机推荐、每台主机的连接与 `terminal_backend` 状态、工况遥测与资源评分，以及缓存的多供应商额度（Codex / Antigravity / Claude，附带脱敏 `account_label`）；提供 `refresh_control_room()` 命令主动刷新全部已连接主机的遥测与额度。断线或瞬时刷新失败时保留最近已知有效供应商读数并标为过期（`stale`），不丢失缓存；同服务的完全相同读数可合并显示来源，不据此推断同一账户，也不相加额度，Claude 仅按套餐与可用状态诚实展示而不编造剩余百分比。总控台入口与侧栏主机管理相邻（Android 为 `ControlRoomSheet`、macOS 经工作区底部的“更多”菜单或 `⌘⇧R` 在同一工作区内放大显示并可返回上一页、Windows 为侧栏总控台对话框）。
- **多 Agent 协作阶段汇总、权限徽章与跨机/跨 Provider 会话交接**：Rust `ClientCore` 在 `ConversationSession` / `SessionInfo` 与 `SubagentInfo` 中统一投影 `workflow_summary: Option<WorkflowStageSummary>`（运行中 / 待审批 / 待回答 / 已完成 / 失败计数）、`delegation_policy`、`inherited_from_parent`、`role`、`label` 与 `handoff_origin: Option<SessionHandoffOrigin>`；原生端在关联任务区直接渲染阶段计数胶囊、子任务权限徽章（区分继承 Turbo / 全自动 / 人工审批 / 严格白名单 / 隔离自动）与一键“打开并接管子会话”；会话自身的权限策略与交接来源只在“会话信息”中展示，不得常驻会话行或聊天标题栏。通过 `prepare_session_handoff(host_id, session_id)`（只读采集 `<= 64 KiB` 交接摘要）与 `execute_session_handoff(request)` 支持跨主机/跨供应商交接（入口统一为主聊天“更多”菜单与会话行右键/长按菜单；macOS `⌘⇧H`、Windows `Ctrl+Shift+H`），默认安全走**草稿优先（`send_immediately = false`）**仅创建带持久化 `handoff` 来源的新会话并预填草稿，绝不自动发送；仅在用户显式二次确认选择立即发送（`send_immediately = true`）时提交单次轮次且断线绝不重试重放。
- **项目级 Git Worktree 与无 Herdr 体验（RFC 0040 / 0041）**：侧栏支持持久化的“按项目分组”切换（组标题展示仓库名）并支持按仓库或分支检索；`repo@branch` 与 linked / 写锁在“会话信息”与桌面悬停提示中展示，不常驻会话行；新建会话与会话交接共享 Worktree 选择器，支持通过 `list_worktrees` / `create_worktree` / `remove_worktree` 选择、创建或受保护删除分支工作树（禁止删除主仓库或存在活跃会话的工作树，脏目录须经显式二次确认后以 `force = true` 删除）。主机详情、菜单与总控台清晰标注 `herdr-core` / `独立 Harness`（`None`）后端徽章；当主机处于无 Herdr 模式时仅提供平静提示且**不得**弹出 Herdr 缺失报错横幅。
- **Skill 选择与框内展示（桌面 `/` 内联菜单 · 移动端搜索列表 Sheet）**：对支持 `skills` 且 Composer 就绪的会话，**桌面端**（macOS、Windows）**必须**支持在输入框内通过 `/` 唤起紧贴输入框上方的内联 Skill 浮层菜单（`+` / `Skills` 按钮作为辅助入口，复用同一内联菜单）；**移动端**（Android 全部尺寸、后续 iOS / iPadOS）**不得**由输入 `/` 唤起任何浮层，`/` 一律作为普通文本，Skill 只能经输入区 `+` 菜单的显式入口打开原生“搜索 + 列表”底部 Sheet，规则见[交互规范 §5.6](client-interaction.md#56-移动端列表选择搜索--列表-sheet)。两端均不再使用全页跳转或需手动点“完成”的复选弹窗。以下“触发与过滤”“导航、选择与自动收起”两条仅适用于桌面端；过滤字段与排序、加载/失败/空/无匹配状态和框内展示两端共用：
  - **触发与过滤**：当光标无选区、处于文本开头或空白字符之后的单段 `/<query>` 末尾（`<query>` 不含空白、换行与额外 `/` 路径分隔符，且光标后无非空白字符）时自动唤起菜单并按 `display_name` / `name` / `short_description` / `description` 实时过滤（名称匹配优先于简介匹配）；首次唤起且尚未加载时自动调用 `refresh_skills`，清晰区分加载中、加载失败、空列表与无匹配状态，并提供手动刷新入口。
  - **导航、选择与自动收起**：菜单支持键盘 `↑` / `↓` 方向键移动高亮并自动滚动入视口，支持滚轮与触控板滚动浏览；通过 `Enter` / `Tab`（无修饰键且不在输入法组词态）或点击/点按任意项选中 Skill 后，**必须**立即自动收起菜单、清除草稿中本次用于唤起/筛选的 `/<query>` 片段（保留前后文本与光标位置）并将焦点保持在输入框；`Esc`、删除 `/`、输入空白/换行/路径 `/`、切换会话或点击外部均关闭菜单且保留原草稿，按 `Esc` 关闭后不得对同一 `/` 片段重复自动重开。移动端选中后同样立即收起 Sheet，但不涉及 `/<query>` 清除。
  - **输入框内展示与移除**：已选中的 Skill 以紧凑可移除标签直接展示在**输入框容器内部**（正文输入区上方，共享输入框底色、圆角与聚焦描边），点击标签可移除；光标位于正文开头且无选区、无输入法组词态时，按 `Backspace` 可快捷移除最后一个已选 Skill（移动端仅在连接硬件键盘时适用，软键盘以标签移除为准）。Skill 选择状态继续由 Rust `SkillDraft`（`refresh_skills` / `select_skill`）统一管理，发送成功清除、失败保留。
- ViewModel 只做三件事：映射只读快照为 UI 状态、转发用户操作为 Rust 命令、选择本地化文案；不得在 ViewModel 中写网络、协议或业务规则，不得就地修改 Rust 快照。
- 自动生成的 FFI 绑定禁止手改；所有可见文案放在平台字符串资源中。

#### 4.1.1 长对话职责与版本

消息的先后关系、异步请求的有效期和恢复顺序遵守 [Chat Panel 消息顺序与同步](chat-panel.md)。本节约定如何消费增量和派生展示行。

以下五节约束原生聊天时间线。macOS 与 Android 按此验收。Windows 已有聊天工作区，现有分页和展示须遵守同一数据边界，长对话引擎、导航和基准列为后续对齐目标。iOS 在接入聊天工作区时对齐。仅提供主机面板的 Linux GTK 不在范围内。各端实现进度见[长对话验收矩阵](../testing/long-transcript.md)。

- 主机提供历史页、游标和实时事件。Rust Core 按 [完整会话规则](sessions-and-providers.md#63-完整会话与界面稳定性rfc-0013) 管理历史范围、游标校验、去重合并、持久缓存和增量日志。原生使用 Rust 从 `ConversationKey` 派生的 `conversationContext`，不得解析或重拼。打开时复用缓存并请求最近页，向前翻页每次手势或操作至多调用一次 `loadOlderHistory(context)`，不得连拉全史。
- 原生通过 `conversationSince(context, revision)` 或对应的 C ABI 消费 `ConversationDeltaInfo { context, revision, reset, edits }`。核对当前会话与请求代次，丢弃迟到结果。按顺序在 **Item** 坐标应用 `(at, remove, items)`，每步相对上一步结果校验边界。整批成功才发布展示镜像、版本及变更范围。空增量不重建。权威 `reset` 从空序列重放，同会话复用未变行和工具组身份。切换会话清空旧镜像、锚点与待执行导航。不得把 `revision` 用作持久阅读游标。
- 原生负责 Markdown 切块和缓存、折叠行、虚拟化、阅读锚点、轮次索引、本地书签与已加载内容查找。它们不改变 Rust 的 Item、Block、附件或会话订阅。书签、查询、命中、选中项和继续查找意图不得写入服务端协议、主机目录或 provider 历史。

#### 4.1.2 增量流式 Markdown 与缓存

- 以同一段可连续解析的 Markdown 为单位，按顶层语法确定性切分。识别段落、ATX / Setext 标题、分隔线、列表、引用、缩进与围栏代码、GFM 表格。保留原换行与分隔符，`stablePrefix + openTail` 必须还原输入。未闭合围栏、可续写的容器和表格、可能被下一行改判的相邻块留在尾部。相同前缀不因分片方式不同而改变块身份。
- 追加时冻结已确定的前缀，复用解析结果和展示 ID，只解析变化尾部及新封闭且未缓存的块。原位改写从失效边界重新切分。独立限制稳定块、流式文档和定稿文档缓存的容量，频繁流式更新不得挤出定稿文档。键须区分源码、实际解析文本、附件链接权限及影响结果的解析配置。定稿与已缓存流式结果等价时直接晋升，新增解析次数必须为零。临时补符仍未被原文闭合、正文或配置变更时，以真实定稿为准。
- 引用链接或脚注定义可改变前文。扫描整段时跟踪引用层级、列表续行缩进、转义及跨行标签，识别 `[label]:`、`[^id]:` 等定义后自动回退全文解析，包括定义晚于已冻结引用的情形。按容器内的相对缩进、同种标记和足够长度识别反引号或波浪号围栏。围栏内的伪定义不得触发回退，闭栏或退出容器后不得漏扫真实定义。定稿须与本平台同配置一次全文解析等价，保留解析器对不支持语法的原有行为。
- 仅对正在输出的最后一个正文段落内可确认的未闭合强调做临时显示修正。不得改写历史、已封闭块、代码、转义或链接目标，不得在复制结果中引入补符。完成时撤销临时修正。相同显示内容不得因阶段切换打断选择或重建原生文本视图。
- 缓存与后台预解析须支持并发，预热限于视口邻域和有界工作量。只共享不可变结果，布局、可变 span 和控件绑定归所属视图。后台结果发布前复核会话、内容版本和配置。主聊天与子任务继续复用[同一内容渲染路径](sessions-and-providers.md#61-富文本与特殊信封渲染rfc-0008)。

#### 4.1.3 时间线头插与阅读锚点

- 仅相邻且只含一个工具块的 Item 折叠成组，公开中间回复、错误与混合内容保持独立。非空 `splice(at=0, remove=0)` 在已有历史前插入无冲突的 Item 时，只投影新页与接缝，批量插入并偏移行索引。不得重新投影全部旧 Item 或逐条重写旧索引。新页末组与旧首组相邻时，按时间顺序合并 call，沿用**旧首组**的行 ID、展开态和定位锚点。追加与同 ID 替换仍须能定位新旧 call。身份冲突或无法证明安全时退出快路径。
- 时间线须向派生索引发布与镜像同版的变更信息，至少能判别基准版本、`reset`、受影响的旧/新行范围、是否仅替换末行、本次头插的 Item ID 及其目标行 ID（含并入旧组的 call ID）。行数可不变。多次编辑或 UI 合并多个版本时合并全部变化，缺少连续证据时重建相关索引。不得仅凭数量、首尾 ID 或最后一条编辑推断变化。
- 虚拟化只限制已挂载、测量和预热的行，不丢已加载正文。区分跟随最新与阅读历史。跟随时在测量布局中结算真实尾部目标，并按[聊天视口平滑跟随规则](client-interaction.md#58-聊天视口脱离态无感知加堆与底部平滑跟随)以 24/48 滞后区间与 64 ms 指数平滑呈现内容增长（同时保留原子几何修正与脱离态零漂移）。向前翻阅、检查内容、选择文本或定位历史时立即暂停跟随。用户主动返回最新后恢复。布局钳位、瞬时不可滚动和被动刷新不得自行恢复跟随，活动手势优先。
- 阅读时以可见且存续的正文行稳定 ID 和内容顶边相对视口顶边的有符号偏移为锚，允许首行部分裁切。头插、加载按钮保留或移除、流式追加、行高收敛、窗口及键盘变化均须在绘制前保持同一锚点，**零漂移**按[像素验收](../testing/long-transcript.md)判定。不得锚定加载按钮或按插入 Item 数平移。锚行删除时优先改用存续的可见邻行，超出可滚动范围时仅钳位到合法边界。
- **显式行高布局**（如 AppKit `NSTableView`、自管行高的 WPF 列表）按内容与有效宽度估高，缓存实测值并在内容或宽度改变时失效。按稳定 ID 批量更新，计入首尾间距，先结算插入行与重测高度再恢复锚点。空闲预测量受行数与时间预算限制，滚动时暂停。
- **Compose `LazyColumn`** 使用稳定 `key`、`contentType` 和实测 `LazyListLayoutInfo`。优先让列表按 key 保位，显式修正时按最新行映射、前置辅助行、`contentPadding` 和原偏移定位，避免重复补偿。尺寸变化在测量阶段协调跟随，禁止每个 token 强制滚底、全量离屏测量或复制桌面行高表。

#### 4.1.4 轮次、书签与会话内查找

- 轮次按真实用户提问顺序建立，以用户 Item ID 定位。忽略全局指令、纯 `SkillContext`、工具、错误和空提问，保留有效的问答回执、附件名等预览。回答取本轮最后一条有内容的正式助手回复，缺失时取最近的中间回复。预览折叠空白并限长。只有连续变更明确证明仅同一末行助手消息被原位替换时，才可只刷新末轮。非尾行同 ID 编辑、头插、角色变化及 `reset` 后的结果必须与完整重建一致。
- 书签以会话和稳定轮次 ID 为键，仅在设备本地有界保存，离线可读写。不得保存整段正文或按易变的行号、轮次序号定位。尚未加载的书签不得误跳到同序号的新行。交互入口见[长对话导航与查找](client-design.md#长对话导航与查找)。
- 查找仅扫描当前会话已加载的不可变展示快照，按字面量忽略大小写，按命中行从新到旧排列，上一个/下一个循环。默认覆盖正文、问答、附件名与已选 Skill 名，跳过全局指令。显式开启 `Include Tools` 才加入工具名称、摘要、已有参数与输出、Skill 上下文。不得因搜索下载附件或请求工具详情。输入防抖，后台检索可取消，合并高频刷新，过期结果不得覆盖新查询或新选择。
- **被动刷新永不导航**。流式吐字、普通向前翻页、重同步仅刷新结果和计数，按稳定 ID 尽量保留选择。即使由零命中变为有命中、原选择消失，也不得发出跳转、改变跟随状态或抢焦点。用户发起新查询、改变选项、步进或点选轮次/书签才可主动定位。
- **加载更早并继续**是一次独立的显式操作。绑定会话、查询、选项、请求代次和起始版本，只请求一页。等待对应增量应用后，仅在本次实际前插的 Item 中选最新命中，至多跳一次。若新增 call 合入原首行工具组，必须按新增 call 自身匹配，再映射到保留的组 ID，即使新增行数为零。仅旧 call 命中、同时到达的尾部命中和中间补页均不可触发跳转。无新增、无命中、失败、取消、切会话、查询或选项变化、`reset` 或归属不明时清除该意图，不把它留给下一次普通翻页。

#### 4.1.5 长对话性能基线与开发者 HUD

- 各端使用[统一离线场景与指标](../testing.md#long-transcript-performance-benchmarks)。Rust Core 覆盖 5k/20k 解析合并和 `app_core_20k_e2e`，原生覆盖 20k 打开与投影、5k 头插零漂移、6k 流式 Markdown、长列表滚动和查找。输出 `[KITE-BENCH]` 结构化记录，区分 Item 与折叠后行数、纯逻辑与原生绘制。固定种子，正确性断言独立于机器耗时。
- HUD 默认关闭。关闭和离开界面后不得保留指标回调、定时任务、专用读钟、计数、内存轮询或采样分配。启用时仅采有界数值，区分布局耗时分位数、超预算次数、行数、缓存覆盖率和实际内存口径。只有独立的真实帧时间数据才可报告对应帧率或掉帧，禁止从布局时间推算渲染 FPS，禁止记录正文和查询词。

### 4.2 Android

- 包结构：`io.github.wenshiqi0.kite.{core, ui, data, media}`。
- 用户打开或接管远程桌面时，默认上方显示桌面、下方显示聊天。旋转设备保留分屏，点全屏按钮才进入全屏，返回聊天时恢复原布局。分屏操作栏只显示图标，保留无障碍名称和模式菜单内的手势说明。
- 分屏时优先保留聊天和输入空间。窗口过矮时收起触控板，输入法占用空间过多时可暂时收起桌面预览，保留串流和编辑器。
- 主机内存预警以单行透明浮层显示在聊天消息区顶部，无底色、描边或卡片阴影，出现和消失时不占用消息布局空间。点按整条提示可打开对应主机的资源详情，查看对新会话和现有任务的影响。资源详情页顶栏固定显示所查看主机的名称，随资源所属主机切换。
- 文案在 `strings.xml`，敏感数据用 Android Keystore 加密存储。
- 长对话沿用 Compose Material 3、Markwon 和现有 coroutines。按 §4.1 使用 `LazyColumn`、顶栏“更多”菜单中的查找和轮次/书签底部 Sheet。书签使用独立的私有 `SharedPreferences`，不得写入 §5 的迁移源。纯 JVM 与 Android 原生验收分开记录。
- Kotlin 绑定使用本次构建配置中首个 ABI 的 `libkite_ffi.so`。绑定生成任务须随构建 ABI 的配置变化重新选库。
- 使用 `MediaCodec` + `SurfaceView` + 预分配 direct `ByteBuffer`；SSH 瞬断重连期间保留 `VideoSurface` 挂载以便 Rust 自动以只看模式恢复串流；后台在系统 PiP 中保留视频否则暂停；前台服务管理 SSH 生命周期，并妥善处理快速失败时先升前台再停止服务的顺序；提供默认网络状态事实，服务重建按 Rust 持久化意图恢复；支持通过 `register_push_channel` 注册 FCM 及无 GMS 的自建推送通道（`ntfy` / `unifiedpush`），内置零三方依赖的原生 `UnifiedPushReceiver` / `UnifiedPushConnector` 支持本机已安装 UnifiedPush distributor 发现、一键连接与进程冷唤醒收件（仅导航，零自动审批/发送）。

### 4.3 iOS（iPhone & iPad，RFC 0002）

- 使用 XcodeGen 维护 `ios/project.yml`（最低 iOS 17，单通用 App 覆盖 iPhone/iPad），编译前脚本 `ios/scripts/build-rust.sh` 构建静态库并输出绑定到 `ios/Generated/`。
- 目录：`ios/Kite/{App, UI, Data, Resources}`；文案用 `Localizable.xcstrings`；设备 SSH 私钥（`ssh-ed25519`）与串流凭据（`sunshine-identity`）存 Keychain（`ThisDeviceOnly`，不同步 iCloud）；UI 更新限 `@MainActor`。
- **布局原则**：必须由 `size class` 和可用宽度决定，不得按设备型号判断（iPad 窄分屏等同 iPhone 布局）；硬件键盘与指针按连接状态检测。
- 当前 `HostCheckView` 只覆盖主机连接。接入聊天后，紧凑布局遵循 §4.1 移动端导航，宽屏可展示常驻轮次导航。

### 4.4 macOS（RFC 0015 / 0027-mac / 0028-keychain / 0029）

- macOS 14+ 原生 SwiftUI/AppKit 客户端，XcodeGen 维护 `macos/project.yml`，同次生成 FFI 绑定。
- 聊天使用 AppKit 虚拟列表与 SwiftUI 行内容，按 §4.1 验收显式行高、右侧独立边距中的轮次轨道（[零遮挡几何](client-interaction.md#41-桌面轮次轨道零遮挡几何)）、`⇧⌘F` 查找、`UserDefaults` 本地书签和 `⌥⌘P` 性能 HUD。
- Apple 媒体通过 FFI 共享 `media` 模块 C ABI 回调与不透明整数 handle 传输，由 VideoToolbox 解码、Metal 展示、原生音频播放。
- **所有 macOS 客户端**统一以灵动岛作为常驻入口和会话工作区，取消独立的 Kite 状态栏图标，不显示 Dock 图标或启动主窗口。有刘海的显示器上，收起的灵动岛贴合刘海两侧。无刘海的显示器上，收起的灵动岛显示为屏幕顶部的胶囊。灵动岛展示跨主机待处理/未读角标，并提供设置、退出应用和切换显示器的操作。展开后默认展示跨主机会话列表，提供一级收件箱入口及“按项目分组”切换，并接入 `UNUserNotificationCenter` 系统通知（仅点击导航）。总控台经工作区底部的“更多”菜单或 `⌘⇧R` 在同一工作区内放大显示并可返回上一页，远程桌面按需经工具栏按钮或 `⌘⇧D` 在独立窗口打开，内含 Agent 上下文栏与草稿级“交回 Agent”。关闭桌面只停止串流，收起灵动岛保留 SSH 与会话连接。
- 客户端与本机主机双角色独立：本机服务窗口通过结构化 `kite-node` CLI 管理 launchd 用户服务；关闭应用不停止后台节点或 agent。初始化、连接恢复与剪贴板监控由应用生命周期承载，不依附灵动岛的展开或收起状态；桌面失焦或关闭立即释放接管输入。
- 本机开发版采用固定证书签名 + 只安装一次、按需启动的原生钥匙串组件（校验证书与 bundle ID，通过私有管道读写设备 SSH 私钥 `ssh-ed25519` 与串流凭据 `sunshine-identity` 等既定条目），正常读写无弹窗，禁止静默降级或重建设备身份。
- Mac 正式分发使用只读 DMG，由同一标签的 CI 构建、挂载验证并纳入 Release 清单与校验和；现阶段采用预构建应用加本机固定证书安装入口，必须能从只读卷完成首次配置和升级。升级复用既有证书、钥匙串组件与机内设备私钥/串流凭据，不分发私钥或签名私钥。未完成 Developer ID 签名、公证时必须在安装包与发布说明中明确标注。

### 4.5 Windows（RFC 0031）

- Windows x64 使用 C# / WPF 实现**纯客户端**（支持远程主机管理、独立多主机连接、聊天、审批、问题、附件和远程桌面），**不包含**本机主机角色（不打包 Node、Herdr、Sunshine 或 Bun）。
- 现有 WPF `ListBox` 复用容器、`ChatItemControl` 渲染条目。后续按 §4.1 对齐增量渲染、右侧轨道、`Ctrl+Shift+F` 和本地书签。逻辑滚动单位不能直接当作 DIP 偏移，须用容器实测位置验收。
- 通过 `kite-ffi` 的进程内 C ABI（同次构建、显式生命周期、捕获 panic，含收件箱、推送通道注册、`capture_desktop_handoff`、总控台 `control_room`/`refresh_control_room`、Git Worktree `list_worktrees`/`create_worktree`/`remove_worktree` 与跨机交接 `prepare_session_handoff`/`execute_session_handoff` 命令）与独立 C 媒体通道通信；原生工作线程执行命令，UI 线程仅呈现；设备 SSH 私钥（`ssh-ed25519`）与串流凭据（`sunshine-identity`）使用当前用户 DPAPI 保存，损坏或解密失败显式报错而不静默重建身份。
- Linux MinGW 交叉出包与 Windows 实机验收须分开记录。

### 4.6 Linux 原生主机面板

- `kite-desktop`（Rust/GTK）仅作主机控制面板与 X11 托盘展示，通过结构化 CLI 调用 `kite-node`，不得引入 provider 逻辑或迁入 Bun/TypeScript。关闭面板或退出托盘不得停止后台服务。

---

## 5. 历史升级与兼容基线（M1）

- M1 的 `SharedPreferences` / `UserDefaults` 仅作只读迁移源，迁移主机记录与 `trusted_keys` 幂等且不覆盖冲突（冲突返回 `ConflictingTrust`）；`SecretStore` 复用既有 `ssh-ed25519` 设备私钥与 `sunshine-identity` 串流凭据不重建；`kite-store` 读取与写回 `hosts.json` 时同时完整保留 `trusted_keys`（兼容 `0.2.20`–`0.2.24` 缺少该字段的文件）与 `device_id`。
- 跨版本升级时 FFI 库与绑定同次生成，不维护废弃 FFI 入口。
- 串流与桌面验收必须分别核验真实 Herdr Core 终端连接、持续视频接收、实际解码呈现与输入到达，不能仅以编译通过或数据包计数代替端到端画面与操作证据。
