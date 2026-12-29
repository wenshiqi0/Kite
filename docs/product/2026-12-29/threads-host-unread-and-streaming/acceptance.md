# Kite 会话列表主机提示、头像未读角标、待处理收件箱与 Android 流式防溢出验收证据

> 对应规范：[客户端交互与渲染规范](../../../spec/client-interaction.md)（§1.5 / §2.1 / §2.2 / §3.2 / §5.7 / §8） · [设计规范与色板](../../../spec/client-design.md) · [多端共同规则](../../../spec/client-and-media.md#41-共同规则) · [跨主机会话侧栏](../../../spec/network-acp-and-collaboration.md#11-跨主机会话侧栏) · 基线 `v0.2.70`（`bb6219f`）

本目录记录 Kite 在 `v0.2.70` 基础上新增的四项跨端 UI 与交互优化的**隔离样例前后对比截图与自动化验证结果**：
1. **多主机最小执行主机提示（§2.1 / §2.2）**：仅在工作区 `hostsWithSessions >= 2`（跨 ≥2 台拥有未归档会话的不同主机，且随筛选/搜索/分组保持稳定）时，在会话行第 2 行右侧、相对时间正下方以 11 号 `Muted` 等宽数字、中间截断、最大宽度 `min(96, 0.3 × 主文字列宽)` 展示别名优先且去域名的主机提示（禁止 IP / 端口 / 用户名 / SSH 目标，含多词别名内嵌 IP 检测）。
2. **类微信头像右上角 `Link` 未读数角标（§1.5 / §2.1 / §3.2）**：移除第 1/2 行未读点与收件箱“未读”分类；每条会话按 Core `AgentNoticeInfo` 未读数在头像右上角以 `Link`/`Background` 计数胶囊（`1..99` / `99+`，高 16、内边距 5、外加 2 行底色描边，`top = avatar.top - 4`、`right = avatar.right + 4` 向左生长）呈现；从任意入口打开会话成功即调用 `mark_session_notifications_read` 清除；收件箱改为仅计待处理（`待处理` + 居中中性 `通知记录` 两段式，角标仅用 `Warning` 计待处理数）；其他会话未读汇总以 `Link` 角标展示在返回列表入口（Android 抽屉按钮、macOS 标题栏返回箭头）。
3. **macOS `Selected` 对比度修复（§2.1）**：会话行摘要由 `mutedPreview`（在 `Selected` 上仅 4.18∶1）统一改为 `Muted`（5.52∶1，满足 ≥4.5∶1）。
4. **Android 流式输出零气泡溢出与字素级平滑推进（§5.7）**：修复 `AndroidViewHolder` 与 `TextView.checkForRelayout()` 同帧不同步及 `UNSPECIFIED` 回退全屏宽度导致的流式越界，新增纯呈现层字素安全 `StreamingRevealPacer`（200 ms 固定截止自适应追赶、不拆散 ZWJ / 代理对 / 国旗、结束/选字/切会话立即补齐、遵循减少动态效果）。

---

## 1. 截图与验证环境总览

| 平台 | 对比基线与目标 | 视口 / 设备尺寸 | 主题与色板 | 证据类型与范围边界 |
| --- | --- | --- | --- | --- |
| **macOS** | `v0.2.70`（`bb6219f`）→ 本 PR | `468×630 pt`（`936×1260 px` @2x Retina） | Kite 24 色深蓝 + 风筝橙（`kite.colors.json` 未变更） | 隔离合成样例（`KiteHarness.app` 离屏 Retina 渲染）+ 本地 `swiftc`/CLT XCTest shim 65/65 PASS + 73/73 几何断言（完整 Xcode CI 随 PR 复跑） |
| **Android** | `v0.2.70`（`bb6219f`）→ 本 PR | `1116×2480 px` @ `480 dpi`（`372 dp` 竖屏，API 36 `sdk_phone64_x86_64`） | 同上深色主题 | 远端 `wen-mini` 离线隔离 GPU 模拟器 + 250/250 JVM 单元测试 + 62/62 Compose 仪器测试（含逐帧 `OnDrawListener` 气泡防溢出验证） |
| **Windows** | `v0.2.70`（`bb6219f`）→ 本 PR | `1044×788 px`（`windows-2025` CI `--ui-acceptance`） | 同上深色主题（24/24 色值对齐） | Linux `.NET 10.0.405` Release WPF 交叉编译（0 warning / 0 error）+ `Kite.LogicTests` 全量 PASS + `test_release.py` 7/7 OK；6 张 `windows-2025` 真实 WPF 运行时截图（`chat-rail`、`single-host`、`inbox`、`turn-hover`、`more-menu`、`session-info`）待 PR 推送触发 `Windows Client` CI 后拉回审图并补入 §4 |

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
- **本地验证**：Apple Swift 6.3.3 `swiftc` 完整应用编译 PASS（修改文件 0 warning / 0 error）；34 个测试文件（271 方法）编译通过，65/65 非前台测试 PASS；`KiteHarness` 离屏几何断言 73/73 PASS。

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
- **§5.7 流式输出零气泡溢出与字素级平滑推进**：
  - `ChatMessageCard` 显式 `.clip(RoundedCornerShape(19.dp))` 并向 `MarkdownTextView` 传递精确内宽；`MarkdownTextView` 禁用水平滚动、有界化 `UNSPECIFIED` 回退、`onDraw` 严格 `clipRect(0, 0, width, height)`，并经 `SyncAndroidViewLayoutElement` + `forceLayout()` 消除 `AndroidViewHolder` 同帧不同步。
  - `StreamingRevealPacer` 仅在呈现层按全串 `BreakIterator` 推进，200 ms 固定截止自适应追赶在突发追加时不重置既有截止时间（实算 12 帧 ≈ 200 ms 完成），原子暂缓未闭合 ZWJ 序列/国旗/代理对并在定稿、选字、切会话或减少动态效果时立即完整呈现。实测 `android-after-chat-streaming.png` 四角完整（底边距输入框 139 px），代码块左右严格 45 px（15 dp）内边距。
- **远端 `wen-mini` 自动化验证**：
  - `:app:testDebugUnitTest`：**250/250 PASS**（`StreamingTextRevealTest` 6/6、`ClientInteractionSpecTest` 12/12、`InboxPresentationTest` 6/6）。
  - `:app:assembleDebug :app:assembleDebugAndroidTest`（`x86_64`）：**PASS**。
  - 仪器测试：`ClientInteractionPresentationTest` **8/8 PASS**（`MarkdownTextView.onDraw` 与 `ViewTreeObserver.OnDrawListener` 逐帧零溢出断言）+ `ChatStabilityPresentationTest` **2/2 PASS** + CI `android-presentation.yml` 套件：**62/62 PASS**。

---

## 4. Windows 代码与逻辑验证（待 `windows-2025` CI 补图）

- **已通过的设计审查与逻辑验证**：
  - `SessionHostFormatter`（`alias -> control_room.hosts[].host_label -> host.host`、多词内嵌 IPv4 拒绝、中间截断与宽度上限）、`ThemeIcons.BuildHarnessBadge`（外环 `-6/-6` 偏移使内层 `Link` 蓝色胶囊精确落于 `top = avatar.Top - 4`、`right = avatar.Right + 4` 并向左生长）、`SessionReadCoordinator`（保留 WPF UI `SynchronizationContext` 线程亲和、仅在 `open_session` 成功后确认已读、自动切换邻近会话时同步确认）、两段式待处理收件箱（`InboxProjection.BuildWindowSignature` 跟踪主机标签更新）。
  - Linux `.NET 10.0.405` Release（`-p:TreatWarningsAsErrors=true`）：`Kite.csproj` **0 Warning / 0 Error**，`Kite.LogicTests.csproj` **0 Warning / 0 Error**，`Kite.LogicTests` **PASS**；本地 `python3 -m unittest windows/Tests/test_release.py`：**7/7 OK**；生产代码硬编码中文 **0 处**。
- **待补实渲染截图**：PR 推送后由 GitHub Actions `Windows Client`（`windows-2025`）运行 `Kite.exe --ui-acceptance` 生成 6 张真实 WPF 截图（`windows-ui-chat-rail.png`、`windows-ui-single-host.png`、`windows-ui-inbox.png`、`windows-ui-turn-hover.png`、`windows-ui-more-menu.png`、`windows-ui-session-info.png`），经视觉复核通过后补入本节并再进入独立 PR 评审。
