# Kite 会话列表主机提示、头像未读角标、待处理收件箱与聊天视口/单字素流式验收证据

> 对应规范：[客户端交互与渲染规范](../../../spec/client-interaction.md)（§1.3 / §1.5 / §2.1 / §2.2 / §3.2 / §5.7 / §5.8 / §8） · [设计规范与色板](../../../spec/client-design.md) · [多端共同规则](../../../spec/client-and-media.md#41-共同规则) · [跨主机会话侧栏](../../../spec/network-acp-and-collaboration.md#11-跨主机会话侧栏) · 基线 `v0.2.70`（`bb6219f`）

本目录记录 Kite 在 `v0.2.70` 基础上新增的跨端 UI 与聊天面板核心交互优化的**隔离样例前后对比截图与自动化验证结果**：
1. **多主机最小执行主机提示（§2.1 / §2.2）**：仅在工作区 `hostsWithSessions >= 2`（跨 ≥2 台拥有未归档会话的不同主机，且随筛选/搜索/分组保持稳定）时，在会话行第 2 行右侧、相对时间正下方以 11 号 `Muted` 等宽数字、中间截断、最大宽度 `min(96, 0.3 × 主文字列宽)` 展示别名优先且去域名的主机提示（禁止 IP / 端口 / 用户名 / SSH 目标，含多词别名内嵌 IP 检测）。
2. **类微信头像右上角 `Link` 未读数角标（§1.5 / §2.1 / §3.2）**：移除第 1/2 行未读点与收件箱“未读”分类；每条会话按 Core `AgentNoticeInfo` 未读数在头像右上角以 `Link`/`Background` 计数胶囊（`1..99` / `99+`，高 16、内边距 5、外加 2 行底色描边，`top = avatar.top - 4`、`right = avatar.right + 4` 向左生长）呈现；从任意入口打开会话成功即调用 `mark_session_notifications_read` 清除；收件箱改为仅计待处理（`待处理` + 居中中性 `通知记录` 两段式，角标仅用 `Warning` 计待处理数）；其他会话未读汇总以 `Link` 角标展示在返回列表入口（Android 抽屉按钮、macOS 标题栏返回箭头）。
3. **macOS `Selected` 对比度修复（§2.1）**：会话行摘要由 `mutedPreview`（在 `Selected` 上仅 4.18∶1）统一改为 `Muted`（5.52∶1，满足 ≥4.5∶1）。
4. **跨端聊天视口脱离态无感知向下加堆与底部平滑跟随（§5.8）**：macOS、Android、Windows 三端统一规范底部判断范围（进入 `D ≤ 24`、离开 `D > 48` 方向滞回，`80 ms` 离散滚轮/键盘静止窗口）；任意微小上滑/滚轮/键位/滚动条操作立即脱离跟随；脱离态以 `(conversationContext, stableRowID, signedViewportY)` 预绘制钉住（含锚点删除后的存活邻接回退），流式增长、百条新气泡、工具重排、头插历史与缩放均保持 **0 物理像素漂移**；贴底跟随态按 `64 ms` 指数平滑公式 `advance = min(e, 96) × (1 - exp(-dt / 64))`（`dt ≤ 33⅓ ms`，`0.5 px` 到位阈值）推进；显式回到最新与经确认的成功发送按 `180 ms` 三次缓出短距返回（长距/未测距原子跳转），并受 `(context, navigationGeneration)` 保护。
5. **跨端严格单字素渐进流式输出与零气泡溢出（§5.7）**：macOS、Android、Windows 三端统一硬不变量——活跃流式期间每个实际绘制帧最多推进 `{0, 1}` 个扩展字素簇，按 `B ∈ [8, 64]` 平滑插值 `24 ms → 显示帧周期 P`（分数帧配额、丢帧绝不连发追赶、废除旧 200 ms 批量追赶期限），完整保护组合音符 `é` / ZWJ `👨‍👩‍👧‍👦` / 国旗 `🇨🇳` / 肤色修饰符 / UTF-16 代理对，在流式完成、取消、选字/查看或减少动态效果时立即 100% 呈现；圆角气泡真实裁切零水平/垂直溢出，增量 Markdown 冻结前缀零重解析，Rust Core 权威文本与复制/选字来源不受影响。

---

## 1. 截图与验证环境总览

| 平台 | 对比基线与目标 | 视口 / 设备尺寸 | 主题与色板 | 证据类型与范围边界 |
| --- | --- | --- | --- | --- |
| **macOS** | `v0.2.70`（`bb6219f`）→ 本 PR | `468×630 pt`（`936×1260 px` @2x Retina） | Kite 24 色深蓝 + 风筝橙（`kite.colors.json` 未变更） | 隔离合成样例（`KiteHarness.app` 离屏 Retina 渲染）+ 本地 `swiftc`/CLT XCTest shim **112/112 PASS**（含 §8 F1–F9 & S1–S6、240+ 实绘帧圆角气泡防溢出 S5）+ 7 场景 `KiteJitterStress`（`0.00 pt` 漂移）+ 73/73 几何断言（完整 Xcode CI 随 PR 复跑） |
| **Android** | `v0.2.70`（`bb6219f`）→ 本 PR | `1116×2480 px` @ `480 dpi`（`372 dp` 竖屏，API 36 `sdk_phone64_x86_64`） | 同上深色主题 | 远端 `wen-mini` 离线隔离 GPU 模拟器 + **245/245** JVM 单元测试 + **33/33** Compose 仪器测试（含 `ClientInteractionPresentationTest` 9/9 实绘帧 `{0,1}` 单字素 + 表格流式 + 零溢出 + 预绘制 `0 px` 漂移 + 拟合 `tau ≈ 64 ms`） |
| **Windows** | `v0.2.70`（`bb6219f`）→ 本 PR | `1044×788 px` 主窗 / `560×580 px` 收件箱（`windows-2025` CI `--ui-acceptance`） | 同上深色主题（24/24 色值对齐） | Linux `.NET 10.0.405` Release WPF 交叉编译（`0 warning / 0 error`）+ `Kite.LogicTests` 全量 PASS（含 §8 F1–F9 & S1–S6）+ `test_release.py` 7/7 OK + GitHub Actions `Windows Client`（`windows-2025` Run [`52553000001`](https://github.com/wenshiqi0/Kite/actions/runs/52553000001)，`1c3d0a3`）实机 WPF `--ui-acceptance` PASS（`pacerFrames=260, visibleFrames=162, codeFrames=86, containmentFrames=259`）与 6 张刷新截图全数视觉通过 |

---

## 2. macOS 前后对比与验证

### 2.1 前后截图对比（`468×630 pt`，`936×1260 px` @2x Retina，隔离合成样例）

| 场景 | 改造前（`v0.2.70`） | 改造后（本 PR） |
| --- | --- | --- |
| 多主机会话列表（L2 主机提示 + `1`/`12`/`99+` 头像角标 + `Muted` 对比度） | ![macOS v0.2.70 会话列表](macos-before-session-list.png) | ![macOS 改造后多主机会话列表](macos-after-session-list.png) |
| 单主机会话列表（`hostsWithSessions < 2` 隐藏主机提示） | —（同左侧无主机提示基线） | ![macOS 改造后单主机会话列表](macos-after-session-list-single-host.png) |
| 窄屏聊天标题栏（返回箭头 `‹ 99+` 未读汇总 + 待处理收件箱） | ![macOS v0.2.70 窄屏聊天](macos-before-chat-narrow-idle.png) | ![macOS 改造后窄屏聊天与未读汇总](macos-after-chat-narrow-idle.png) |
| 两段式收件箱（`待处理` + 中性 `通知记录`，去 `.local` 域名） | — | ![macOS 改造后两段式收件箱](macos-after-inbox.png) |

### 2.2 macOS 验证要点

- **多主机提示与对比度（§2.1 / §2.2）**：`hostsWithSessions >= 2` 在工作区层面计算，切换全部/运行中/待处理、搜索、归档与按项目分组时保持不变；`SessionHostLabelFormatter` 按空白分词校验并拒绝 IPv4/IPv6/端口/用户名/SSH 目标（含多词别名内嵌 IP，保留合法多词别名），`wenshiqideMac-mini.local` 去域名后在 468 pt 窄窗中中间截断为 `wenshiq…ac-mini` 且与第 1 行相对时间右边缘对齐（误差 ≤ 0.5 pt）；摘要色由 `mutedPreview` 改为 `Muted`（`Selected` 上 5.52∶1）。
- **未读角标、打开清零与两段式收件箱（§1.5 / §2.1 / §3.2）**：`SessionUnreadCountBadge` 外描边位于胶囊外侧，内层蓝色胶囊精确落于 `top = avatar.minY - 4`、`right = avatar.maxX + 4`，`1`/`12`/`99+` 向左生长且距标题 ≥ 6 pt；选中行不显示角标，失败行红点与蓝标分居对角，离线仅图标降为 40%；`openSession` 默认 `markSessionRead: true` 且仅在打开成功并校验选中后确认已读，Core 异常时经 `refreshNotifications()` 回滚乐观状态；收件箱移除 `未读` 筛选，卡片主机名复用同一格式化器；标题栏返回箭头展示 `‹ 99+` 未读汇总。
- **§5.7 严格单字素流式输出与 §5.8 聊天视口平滑跟随**：
  - `ChatTranscriptViewport.swift` 实现规范 `24/48` 滞回状态机、`80 ms` 离散滚轮/键盘静止窗口、`TranscriptVerticalScroller` 窗口坐标预拦截零阈值上滑脱离、脱离态顶行阅读锚点（含宽+高同缩与行 0 移除 `16 pt` 顶部内边距补偿）、DisplayLink 驱动的 `64 ms` 指数平滑跟随与 `180 ms` 显式三次缓出返回，以及 `ClientModel.send` 仅在 `promptAgent` 成功且上下文/导航代次一致时触发返回。
  - `ChatStreamingReveal.swift` 实现 `O(delta)` 扩展字素缓存、`{0, 1}` 实绘门控（`StreamingDrawCommitProbe` 校验 `(scope, messageID, cursor)`）、`24 ms..P` 节拍曲线、多段共享配额、`AB🇨` / ZWJ / 组合音符边界保护、非尾段独立收口、无爆发未确认围栏处理、动态 `AuthoritativeCopyBox` 权威复制及 `19 pt` 圆角气泡真实裁切。
- **本地验证**：Apple Swift 6.3.3 `swiftc` 完整应用编译 PASS（修改/新增文件 0 warning / 0 error）；本地 CLT XCTest shim **112/112 PASS**（含 `ChatViewportFollowSpecTests` F1–F9、`ChatStreamingRevealTests` S1–S6 及 240+ 实绘帧圆角气泡边界断言、`ChatMarkdownStreamingTests` 15/15）；7 场景 `KiteJitterStress` 全绿（`0.00 pt` 脱离锚点漂移）；`KiteHarness` 离屏几何断言 73/73 PASS（前台 `CGEvent` 滚轮测试由 `macos-15` Xcode CI 覆盖）。

---

## 3. Android 前后对比与验证

### 3.1 前后截图对比（`1116×2480 px` @ `480 dpi`，API 36 隔离模拟器，深色主题）

| 场景 | 改造前（`v0.2.70`） | 改造后（本 PR） |
| --- | --- | --- |
| 多主机会话抽屉（L2 主机提示 + 精确 `-4/+4 dp` `1`/`12`/`99+` 角标） | ![Android v0.2.70 会话抽屉](android-before-session-drawer.png) | ![Android 改造后多主机会话抽屉](android-after-session-drawer.png) |
| 单主机会话抽屉（`hostsWithSessions < 2` 隐藏主机提示） | —（同左侧 64 dp 无主机提示基线） | ![Android 改造后单主机会话抽屉](android-after-session-drawer-single-host.png) |
| 主聊天顶栏（抽屉按钮 `14` 未读汇总 + 待处理角标） | ![Android v0.2.70 主聊天](android-before-chat-main.png) | ![Android 改造后主聊天未读汇总](android-after-chat-main-unread-badge.png) |

### 3.2 两段式收件箱与 §5.7 流式输出防溢出实渲染截图

| 两段式收件箱（`待处理操作` + 中性 `通知记录`，去 `.local` 域名） | §5.7 活跃流式回复（emoji、长 URL、代码块、四角完整、零溢出） |
| --- | --- |
| ![Android 改造后两段式收件箱](android-after-inbox-sheet.png) | ![Android 流式输出零溢出截图](android-after-chat-streaming.png) |

### 3.3 Android 验证要点

- **多主机提示与精确头像角标（§1.5 / §2.1 / §2.2）**：列表级单一 `BoxWithConstraints` 计算 `min(96, 0.3 × textColumn)`（无逐行 `BoxWithConstraints`），L2 主机提示中间截断并与第 1 行时间右对齐；多词别名内嵌 IP/引号 IP/端口/SSH 目标在会话行与收件箱卡片均被拒绝。实测 `android-after-session-drawer.png` 内层 `Link` 蓝色胶囊精确落于 `1`: `(120, 738)–(168, 786)`、`12`: `(101, 936)–(168, 984)`、`99+`: `(83, 1134)–(168, 1182)`（误差 0 px，严格向左生长，2 dp 外环距标题 ≥ 6 dp）。
- **打开清零、并发竞争与两段式收件箱（§2.1 / §3.2）**：`SessionOpenCoordinator` 校验当前请求代次与非空 `(hostId, sessionId)` 精确匹配；`CopyOnWriteArraySet<AutoAckSuppression>` 防止失败打开后的在途刷新误清未读；`applyOptimisticNoticeUpdateWithRollback` 在异常与取消时在 `NonCancellable` 下重同步且仅在 `readCurrent() == optimistic` 时写回，不覆盖期间到达的新通知；收件箱移除 `未读` 筛选，顶栏抽屉按钮展示 `14` 汇总角标。
- **§5.7 严格单字素流式输出与零气泡溢出 + §5.8 聊天视口无感知加堆与平滑跟随**：
  - `ChatMessageCard` 显式 `.clip(RoundedCornerShape(19.dp))` 并向 `MarkdownTextView` 传递精确内宽；`MarkdownTextView` 禁用水平滚动、有界化 `UNSPECIFIED` 回退、`onDraw` 严格 `clipRect(0, 0, width, height)`，并经 `SyncAndroidViewLayoutElement` + `forceLayout()` 消除 `AndroidViewHolder` 同帧不同步。
  - `StreamingRevealPacer` + `StreamingMessageRevealCoordinator` 废除旧 200 ms 批量追赶期限，实现严格 `{0, 1}` 字素/实绘帧（`MarkdownTextView.onDraw` `drawnCurrentContent` + `(blockIndex, cursorOffset)` 作用域门控）、`24 ms..P` 平滑节拍曲线、多块顺次共享配额、离屏块不阻塞可见后续块、`OK👍\uD83C` / `AB🇨` / `AB👨\u200D` 边界保护、内联附件原子推进、`DisposableEffect` 配对弹窗恢复、`MessagePrefixMemo` 跨 2,200+ 冻结块零重解析。实测 `android-after-chat-streaming.png` 四角完整（底边距输入框 139 px），代码块左右严格 45 px（15 dp）内边距。
  - `ChatViewportFollowStateMachine` + `ChatTailFollow` + `ChatViewport` 实现 `24/48` 滞回（含触控与 `80 ms` 离散滚轮/键盘手势内回拉保活）、`onPreScroll` 零阈值即刻脱离、`ViewTreeObserver.OnPreDrawListener` 同步预绘制精确锚点还原（纯稳定 key 查表、宽变清缓存、预绘制校正 `0 px` 首帧漂移）、`64 ms` 指数平滑跟随与 `180 ms` 显式三次缓出、`HostCheckViewModel` 全局单调导航代次（A→B→A 延迟回执防护）及 `executeConfirmedSubmission` 异常原样透传。
- **远端 `wen-mini` 自动化验证**：
  - `:app:testDebugUnitTest`：**245/245 PASS**（46 套件全绿，含 `StreamingTextRevealTest` S1–S6、`ChatTailMarginTest` F1–F9、`ClientInteractionSpecTest` 12/12、`InboxPresentationTest` 6/6、`ChatAnchorTest` 8/8、`MarkdownDocumentCacheTest` 8/8）。
  - `:app:assembleDebug :app:assembleDebugAndroidTest`（`x86_64`）：**PASS**。
  - GPU 模拟器仪器测试：**33/33 PASS** — `ClientInteractionPresentationTest` **9/9 PASS**（含多块 + 长 URL + 活跃表格 `onDraw` 逐帧 `{0,1}` 单字素与零溢出、前驱离屏增高 + 主锚点删除逐帧 `0 px` 漂移、以及拟合 `tau ≈ 64 ms` 平滑跟随）+ `ChatStabilityPresentationTest` **2/2 PASS** + `NativePresentationTest` **19/19 PASS** + `WorkspaceRefinementPresentationTest` **3/3 PASS**。

---

## 4. Windows 实机 WPF 验收截图与自动化验证（`windows-2025` CI Run `52553000001`）

### 4.1 实机 WPF 验收截图（`1044×788 px` 主窗 / `560×580 px` 收件箱，隔离合成样例，深色主题）

| 场景 | 改造后（本 PR，`1c3d0a3`） |
| --- | --- |
| 多主机会话侧栏 + 轮次轨道（L2 主机提示 + `1`/`12`/`99+`/`3` 精确角标与 `PI` 避让 + 离线降透明图标） | ![Windows 多主机会话侧栏与轮次轨道](windows-ui-chat-rail.png) |
| 单主机会话侧栏（`hostsWithSessions < 2` 隐藏主机提示，`99+` `PI` 清晰避让） | ![Windows 单主机会话侧栏](windows-ui-single-host.png) |
| 两段式待处理收件箱（左对齐卡片、去 `.local` 域名、深色细滚动条） | ![Windows 两段式收件箱](windows-ui-inbox.png) |
| 轮次轨道刻度悬浮预览卡（零遮挡气泡） | ![Windows 轮次悬浮预览](windows-ui-turn-hover.png) |
| 主聊天顶栏三分段更多菜单 | ![Windows 更多菜单](windows-ui-more-menu.png) |
| 会话信息弹出卡（主机、项目与诊断入口） | ![Windows 会话信息卡](windows-ui-session-info.png) |

### 4.2 Windows 验证要点

- **多主机提示、头像未读角标与两段式收件箱（§1.5 / §2.1 / §2.2 / §3.2）**：
  - `SessionHostFormatter`（`alias -> control_room.hosts[].host_label -> host.host`、多词内嵌 IPv4 拒绝、中间截断 `wens…mini` 与宽度上限）、`ThemeIcons.BuildHarnessBadge`（外环 `-6/-6` 偏移使内层 `Link` 蓝色胶囊精确落于 `top = avatar.Top - 4`、`right = avatar.Right + 4` 并向左生长；实测 `windows-ui-chat-rail.png` 与 `windows-ui-single-host.png` 中 `PI` 距 `99+` 外环留白 2 px、距右下红点外环留白 6 px，离线 `gpu-box` 图标降透明而 `3` 蓝标保持全不透明）、`SessionReadCoordinator`（保留 WPF UI 线程亲和、仅在 `open_session` 成功后确认已读）、两段式待处理收件箱（左对齐卡片、去 `.local` 域名、深色细滚动条）。
- **§5.8 聊天视口与 §5.7 单字素流式输出**：
  - `ScrollUnit.Pixel` + `VirtualizationMode.Recycling` 真实 DIP 滚动、`ChatViewportFollowController`（`24/48` 滞回、`80 ms` 离散手势、`CancelQueuedProgrammaticScroll` 同步取消排队滚动、触控 `handledEventsToo: true` 惯性完整生命周期、脱离态多轮预绘制 `0 px` 锚点还原与原地集合对账、`CompositionTarget.Rendering` `64 ms` 指数平滑与 `180 ms` 显式三次缓出、`ExecuteSendAndReturnOnConfirmAsync` 上下文/代次防护）、`StrictSingleGraphemePacer`（分块 UAX #29 字素缓存、`{0,1}` 实绘门控、`24 ms..P` 节拍、`AB👨 + \u200D` 零截断与零悬空 ZWJ、`BuildEmptyPlaceholderParagraph` 消除空段落 12 DIP 高度塌陷、`IncrementalMarkdownEngine` 每文档前缀复用跨 2,100+ 冻结块 0 重解析与等价定稿 0 重解析提升、19 DIP 圆角气泡真实 `RectangleGeometry` 裁切）。
- **自动化与 CI 实机验证**：
  - Linux `.NET 10.0.405` Release（`-p:TreatWarningsAsErrors=true`）：`Kite.csproj` **0 Warning / 0 Error**，`Kite.LogicTests.csproj` **0 Warning / 0 Error**，`Kite.LogicTests` **PASS**（全量 F1–F9 & S1–S6）；本地 `python3 -m unittest windows/Tests/test_release.py`：**7/7 OK**；生产代码硬编码中文 **0 处**。
  - GitHub Actions `Windows Client`（`windows-2025` Run [`52553000001`](https://github.com/wenshiqi0/Kite/actions/runs/52553000001)，`1c3d0a3`）：`Kite.exe --self-test` PASS，`Kite.exe --ui-acceptance` **PASS**（`[ui-acceptance] Live §5.7/§5.8 check PASS (pacerFrames=260, visibleFrames=162, codeFrames=86, containmentFrames=259)`，全部 error log 0 B），6 张刷新 WPF 截图全数通过 Design Director 视觉验收。
