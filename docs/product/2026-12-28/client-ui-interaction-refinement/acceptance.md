# Kite 客户端统一 UI 与交互规范验收证据

> 对应规范：[客户端交互与渲染规范](../../../spec/client-interaction.md) · [设计规范与色板](../../../spec/client-design.md) · [多端共同规则](../../../spec/client-and-media.md#41-共同规则) · 基线 `de0ff92` / `814c9d3` · PR [#100](https://github.com/wenshiqi0/Kite/pull/100)

本目录记录 Kite 跨端（macOS、Android、Windows）客户端 UI 去噪、主聊天标题栏与“更多”菜单收敛、桌面端零遮挡轮次轨道重构及移动端原生“搜索 + 列表”单模态 Sheet（§5.6 / §6）的**隔离样例截图与自动化验证结果**。全部截图保持同平台同尺寸同深色主题、未裁切，并明确区分本地隔离合成样例、远端模拟器与 `windows-2025` CI 渲染截图。

## 1. 截图与验证环境总览

| 平台 | 对比基线与目标 | 视口 / 设备尺寸 | 主题与色板 | 证据类型与范围边界 |
| --- | --- | --- | --- | --- |
| **macOS** | 基线 `de0ff92` → PR #100 | 窄屏 `468×630 pt`（`936×1260 px` @2x）、宽屏 `760×630 pt`（`1520×1260 px` @2x）、超窄 `380×630 pt`（`760×1260 px` @2x） | Kite 24 色深蓝 + 风筝橙（`kite.colors.json` 未变更） | 成对 BEFORE/AFTER 隔离合成样例（`KiteHarness.app` 离屏 Retina 渲染）+ 本地 `swiftc`/CLT XCTest shim + GitHub Actions `macOS Client` 完整 Xcode CI |
| **Android** | 基线 `de0ff92` → PR #100 | `1116×2480 px` @ `480 dpi`（`372 dp` 竖屏，API 36 `sdk_phone64_x86_64`） | 同上深色主题 | 成对 BEFORE/AFTER 远端 `wen-mini` 离线隔离模拟器（GPU 渲染、纯触控模式）+ 全部 JVM 单元测试 + 完整 CI `android-presentation.yml` Compose 仪器测试 |
| **Windows** | 基线 `de0ff92` → PR #100 | `1044×788 px`（`windows-2025` CI `--ui-smoke` 与 `--ui-acceptance`） | 同上深色主题（24/24 色值对齐） | Linux `.NET 10.0.405` Release WPF 交叉编译（0 warning / 0 error）+ `Kite.LogicTests` 行为与几何测试 + GitHub Actions `windows-2025` 真实 WPF 运行时截图（1 张欢迎态冒烟 + 4 张有数据 AFTER 截图，Run [52451482652](https://github.com/wenshiqi0/Kite/actions/runs/52451482652)）。**不含旧版 `de0ff92` Windows BEFORE 截图**——已获 2026-12-28 用户明确裁决豁免（见 §4 原文）；真实远端主机联调交互仍与离线合成样例分开记录 |

---

## 2. macOS 前后对比与验证

### 2.1 前后截图对比（同尺寸 @2x Retina，隔离合成样例）

| 场景 | 改造前（`de0ff92`） | 改造后（PR #100） |
| --- | --- | --- |
| 会话列表（`468×630 pt`） | ![macOS 改造前会话列表](macos-before-session-list.png) | ![macOS 改造后会话列表](macos-after-session-list.png) |
| 窄屏聊天与轮次轨道空闲态（`468×630 pt`） | ![macOS 改造前窄屏空闲](macos-before-chat-narrow-idle.png) | ![macOS 改造后窄屏空闲](macos-after-chat-narrow-idle.png) |
| 窄屏悬停预览（`468×630 pt`） | ![macOS 改造前悬停预览](macos-before-chat-narrow-hovered.png) | ![macOS 改造后悬停预览](macos-after-chat-narrow-hovered.png) |
| 宽屏聊天与单行标题栏（`760×630 pt`） | ![macOS 改造前宽屏空闲](macos-before-chat-wide-idle.png) | ![macOS 改造后宽屏空闲](macos-after-chat-wide-idle.png) |
| 主聊天“更多”菜单（`468×630 pt`） | ![macOS 改造前更多菜单](macos-before-chat-more-menu.png) | ![macOS 改造后更多菜单](macos-after-chat-more-menu.png) |
| 超窄自动隐藏轨道 + 菜单回退（`380×630 pt`） | —（旧版在 `<400 pt` 仍无独立边距） | ![macOS 改造后 380pt 菜单回退](macos-after-chat-narrow-380-menu.png) |

### 2.2 macOS 验证要点

- **会话行与列表（§1.4 / §2）**：固定两行无边框（`minHeight: 52 pt`，随系统字号缩放不裁切），28 pt harness 图标叠 8 pt 状态点（运行中仅青点、待回答/待审批/失败/离线带状态标签、已完成/空闲无标签），移除主机前缀、`repo@branch`/写锁/交接第三行与闪电按钮；收敛为 3 项筛选（`全部 / 运行中 / 待处理`）与单一列表选项菜单；统一 `SessionStatusResolver` 覆盖 `ResponsePhase.isInProgress` 避免顶栏与列表状态漂移（B-5）。
- **标题栏与“更多”菜单（§3）**：宽屏单行（`55 pt`）、窄屏两行（`74 pt <= 76 pt`），移除第 3 行徽章条；关闭态 Tasks/Swarm 按钮无底板，运行计数角标统一 `Running`/`Background`；主聊天“更多”菜单 ≤8 项 ≤3 组、统一 SF Symbols、红色 `删除…` 置底；标题点击打开 320 pt `SessionInfoPopover`（§3.5）；修复 `WorkspaceNativeMenu` Shift+Command `keyEquivalent` 大小写，消除对普通 `⌘R`/`⌘F`/`⌘H` 的误拦截。
- **轮次轨道与纯文本预览（§4）**：轨道位于 44 pt 独立右侧边距（`12` 间隙 + `18` 轨道 + `14` 滚动条区），实测 `468 pt` 与 `760 pt` 均满足 `rail.minX - content.maxX = 12.0 pt >= 12 pt`；420/400 滞后阈值生效（`380 pt` 隐藏轨道并在菜单显示 `轮次与书签…`）；无底板轨道 + `Link` 书签刻度 + 刻度居中悬停预览（`<= 0.5 pt` 偏差、轨道零位移、CommonMark 线性有界纯文本净化）。
- **自动化验证**：
  - 本地 macOS `swiftc`（Apple Swift 6.3.3, `-target arm64-apple-macosx14.0`）完整编译 PASS（修改文件 0 warning / 0 error）；34 个测试文件（268 方法）通过本地 CLT XCTest shim 编译，可运行用例 **82/82 PASS**（含 `ChatTurnNavigationAndFindTests` 25/25、`SessionIslandListTests` 10/10、`AssociatedTaskTests` 8/8、`WorkspaceManagementTests` 9/9、`WorkspaceMoreMenuTests` 含 Shift+Command 回归）；`KiteHarness.app` 离屏实时几何断言 **67/67 PASS**。
  - GitHub Actions `macOS Client`（完整 Xcode CI）Round 1 [Run 52437604865](https://github.com/wenshiqi0/Kite/actions/runs/52437604865) 暴露 `ControlRoomParityTests:194` `⌘R` 快捷键大小写根因，修复后于 [Run 52452737037](https://github.com/wenshiqi0/Kite/actions/runs/52452737037) 全量 **PASS**。

---

## 3. Android 前后对比与验证

### 3.1 前后截图对比（`1116×2480 px` @ `480 dpi`，API 36 隔离模拟器，深色主题）

| 场景 | 改造前（`de0ff92`） | 改造后（PR #100） |
| --- | --- | --- |
| 会话抽屉 | ![Android 改造前会话抽屉](android-before-session-drawer.png) | ![Android 改造后会话抽屉](android-after-session-drawer.png) |
| 主聊天界面 | ![Android 改造前主聊天](android-before-chat-main.png) | ![Android 改造后主聊天](android-after-chat-main.png) |
| 主聊天顶栏“更多”菜单 | ![Android 改造前更多菜单](android-before-chat-more-menu.png) | ![Android 改造后更多菜单](android-after-chat-more-menu.png) |
| 轮次与书签底部 Sheet | ![Android 改造前轮次 Sheet](android-before-chat-turns-sheet.png) | ![Android 改造后轮次 Sheet](android-after-chat-turns-sheet.png) |
| 会话内查找条 | ![Android 改造前查找条](android-before-chat-find-bar.png) | ![Android 改造后查找条](android-after-chat-find-bar.png) |

### 3.2 新增与重做的 §3.5 / §5.6 / §6 移动端原生单模态 Sheet（零数据类 `DropdownMenu`，零叠层模态）

| 会话信息 Sheet（§3.5） | Skill 搜索列表 Sheet（§5.6） | 模型与推理 Sheet（§5.6） |
| --- | --- | --- |
| ![Android 会话信息 Sheet](android-after-session-info-sheet.png) | ![Android Skill 搜索列表 Sheet](android-after-skill-picker-sheet.png) | ![Android 模型与推理 Sheet](android-after-model-settings-sheet.png) |

| 新建会话 Sheet（§5.6 / §6 / B-6） | 交接任务 Sheet（§5.6 / §6 / B-6） | 单模态内嵌仓库与 Worktree 选择子视图（§5.6 / §6 / B-6） |
| --- | --- | --- |
| ![Android 新建会话 Sheet](android-after-new-session-sheet.png) | ![Android 交接任务 Sheet](android-after-handoff-sheet.png) | ![Android 单模态 Worktree 选择子视图](android-after-worktree-picker-sheet.png) |

### 3.3 Android 验证要点

- **会话抽屉（§1.4 / §2）**：固定两行无边框（`heightIn(min = 64.dp)`），统一 32 dp 圆角图标底板 + 8 dp 状态点，长按触发行菜单（移除常驻 `⋯` 与所有禁列徽章），3 项筛选 + 单一列表选项菜单，底栏去重为 `主机` + `总控台`；统一 `(hostId, sessionId)` 实时状态解析（B-5）。
- **主聊天顶栏、更多菜单与工具组（§1.1 / §3 / §5.2）**：手机端操作区严格 ≤3 槽位，关闭态 Tasks/Swarm 无底板，计数角标统一 `16 dp`（48×48 px @480dpi）；“更多”菜单距右边缘 10 dp、≤8 核心项 ≤3 组、统一前导图标、收件箱溢出项采用 `收件箱` + 尾部角标、红色 `删除…` 置底；收起工具组收敛为单行省略；标题点击打开 `SessionInfoSheet`（复制按钮顶对齐）。
- **轮次 Sheet、查找条与严格单模态原生 Sheet 体系（§4.4 / §4.5 / §5.4 / §5.6 / §6）**：
  - 所有底部 Sheet 遵守 `statusBarsPadding()` 不遮挡系统状态栏；轮次 Sheet 实心与空心书签均采用 `Link` 色且无圆形底板，预览使用线性有界 CommonMark 纯文本净化（含 `fenceQuoteDepth`、两行引用定义、空提问守卫）；查找条收敛为 ≤2 行。
  - 彻底关闭移动端输入 `/` 弹浮层（`/` 纯文本保留），Skill、模型与推理、新建会话、会话交接、主机/仓库/Worktree 全部迁移至原生 Sheet（全仓数据类 `DropdownMenu`/`ExposedDropdownMenu` 清零）。
  - 严格满足 §6“同一时间只能有一个模态层”：`NewSessionDialog`、`SessionHandoffDialog` 内嵌 `HostPickerSubView` / `WorktreePickerSubView` / `RepoPickerSubView` / 删除确认 / 立即发送确认子视图（带顶部返回箭头、返回键逐层回退，且将搜索词、列表滚动状态与主表单滚动状态提升至 `when (subView)` 外部以在子视图往返间完整保留草稿、筛选词与滚动位置）；`ModelSettingsDialog` 的 `!composer.ready` 诊断改为内联卡片（全仓零叠层模态，仪器测试验证全流程 `windowId` 不变）。
- **远端 `wen-mini` 自动化验证**：
  - `:app:testDebugUnitTest`：**45 套件，240/240 PASS**（`ClientInteractionSpecTest` 9/9、`ChatTurnIndexTest` 7/7、`SkillPresentationTest` 7/7、`SwarmPresentationTest` 10/10）。
  - `:app:assembleDebug :app:assembleDebugAndroidTest`（`x86_64`）：**PASS**。
  - 完整 `.github/workflows/android-presentation.yml` 仪器测试套件 + `ClientInteractionPresentationTest`：**59/59 PASS，0 FAIL，0 SKIP**（含 `SkillPickerPresentationTest` 6/6、`SwarmPanelPresentationTest` 3/3、`AssociatedTaskPresentationTest` 1/1、`WorkspaceRefinementPresentationTest` 24/24、`NativePresentationTest` 19/19、`ChatStabilityPresentationTest` 1/1、`ClientInteractionPresentationTest` 5/5）。
  - GitHub Actions `Android presentation` Run [52443139085](https://github.com/wenshiqi0/Kite/actions/runs/52443139085)：**54/54 PASS**（Round 3 推送后复跑全量验证）。

---

## 4. Windows 真实 `windows-2025` WPF 截图与验证

全部 5 张 Windows 截图均由 GitHub Actions `Windows Client`（`windows-2025` 实机虚拟环境）Run [52451482652](https://github.com/wenshiqi0/Kite/actions/runs/52451482652) 运行真实 `Kite.exe --ui-smoke` 与 `Kite.exe --ui-acceptance` 生成（统一 `1044×788 px` 深色主题，离线合成样例，`self-test.log`: `PASS: Windows native client self-test`，`ui-acceptance.log`: `PASS`，运行时实测 `RailVisible && RailClearance >= 12`）。

> **Windows 视觉验收范围用户明确裁决（2026-12-28，针对 PR #100 B-7）**：
>
> 「明确豁免旧版 `de0ff92` Windows BEFORE 截图（以现有 5 张 `windows-2025` AFTER/smoke 实机图 + `acceptance.md` 基线对照 + `Kite.LogicTests` 作为本 PR 完整 Windows 视觉验收范围，原文记入 PR 与 `acceptance.md`）」
>
> **改造前基线代码行为对照（无旧版 Windows BEFORE 截图）**：`de0ff92` 旧版 Windows 客户端在会话行标题拼接 `[policy]` 后缀、每行堆叠 3–4 行元数据并内嵌关联任务 `Expander`、输入区并排摆放“发送 / 中断 / 暂停”文字按钮、聊天正文无右侧轮次轨道且存在多处硬编码中文。本目录仅包含改造后在 `windows-2025` CI 采集的 5 张真实 WPF 渲染截图（1 张欢迎态冒烟 + 4 张有数据交互态），不包含也不声称包含旧版 Windows BEFORE 截图。

### 4.1 改造后 `windows-2025` 真实 WPF 渲染截图（`1044×788 px`）

| 主聊天、两行会话列表与右侧轮次轨道（零遮挡） | 轮次轨道刻度悬停预览（锚定第 6 轮书签刻度） |
| --- | --- |
| ![Windows 主聊天与右侧轮次轨道](windows-ui-chat-rail.png) | ![Windows 轮次轨道悬停预览](windows-ui-turn-hover.png) |

| 主聊天顶栏 3 分组暗色“更多”菜单（红色删除置底） | 标题点击 320 DIP `会话信息` 浮层（§3.5） |
| --- | --- |
| ![Windows 主聊天三分组更多菜单](windows-ui-more-menu.png) | ![Windows 会话信息浮层](windows-ui-session-info.png) |

| 空欢迎态 `--ui-smoke` 冒烟截图（左对齐副标题，无空态设置齿轮） |
| --- |
| ![Windows 欢迎态冒烟截图](windows-ci-smoke.png) |

### 4.2 Windows 自动化验证要点

- **规范对齐与 PR Round 1–3 根因修复（B-1..B-4 / B-7 / B-8）**：
  - 24/24 色值对齐 `kite.colors.json`，生产代码（`Strings.cs`/`SelfTest*.cs` 外）硬编码中文清零；两行无边框会话行（`MinHeight = 52`、移除 `[policy]` 后缀与内嵌关联任务 `Expander`）；顶栏 ≤5 槽位（`Desktop` 固定位于 `⋯` 左侧，关闭态 Tasks/Swarm 无底板，16 DIP `Running`/`Background` 与 `Warning`/`OnWarning` 计数角标）、≤8 项 ≤3 组无图标暗色“更多”菜单、320 DIP `会话信息` 浮层、统一单行输入区与 `36×36` 橙色圆形发送 / 原位 `Link` 中断按钮。
  - 44 DIP 独立右侧轮次轨道（400..1400 步长 20 全扫 `rail.minX - content.maxX >= 12`、`windows-2025` 运行时实测通过、420/400 滞后、无底板 `Link` 书签、150 ms Y 滑动独立预览卡与真实状态机 `TurnPreviewStateMachine` 行为测试 B-7）、CommonMark 线性有界纯文本净化。
  - 绑定独立 `UserNavigationGeneration` 与一次性 `PendingPrependJump` 的 `FindLoadOlderTracker` + 统一 `ChatFindController`（B-1 / B-4 / B-8：异步后台查找防抖/取消/合并，并发尾部流式更新不取消显式头插查找，较新用户导航使在途旧页跳转失效，并在同一把锁内原子校验原始代次后才认领/丢弃延迟被动刷新，防止旧延迟刷新取消回调中同步发起的新查询）；工具调用详情严格按显式展开懒加载 `ToolCallDetailLoader`（B-2）；单行折叠 `已加载全局指令` 提示（B-3）；安全 `Json.Raw()` 防护 `Undefined` JSON 字段。
- **验证命令与结果**：
  - `.NET 10.0.405`（`mcr.microsoft.com/dotnet/sdk:10.0`）`dotnet build windows/Kite/Kite.csproj -c Release -p:EnableWindowsTargeting=true -p:TreatWarningsAsErrors=true`：**PASS（0 Warning / 0 Error）**。
  - `dotnet build windows/Tests/Kite.LogicTests.csproj -c Release -p:TreatWarningsAsErrors=true` + `dotnet run`：**PASS**（覆盖 §1.4–§5.5、B-1..B-4、B-7 状态机、B-8 并发查找与 400..1400 几何全扫）。
  - `python3 -m unittest windows/Tests/test_release.py`：**7/7 OK**。
  - GitHub Actions `Windows Client`（`windows-2025`）Run [52451482652](https://github.com/wenshiqi0/Kite/actions/runs/52451482652)：**PASS**（完整编译 + `--self-test` + H.264 解码 + `--ui-smoke` + `--ui-acceptance` 全部通过）。

---

## 5. `client-interaction.md §8` 验收清单核对

- [x] **列表行（§2.1 / §2.2）**：macOS、Android、Windows 均收敛为两行无边框、`minHeight`（52 pt / 64 dp），移除所有禁列标签与常驻 `⋯`，状态语义与 §1.4 一致并统一 `(hostId, sessionId)` 实时响应阶段（B-5）；macOS/Android 已提供成对 BEFORE/AFTER 截图，Windows 已提供 `windows-2025` AFTER 截图（旧版 BEFORE 截图按 2026-12-28 用户裁决豁免）与单测验证。
- [x] **标题栏与“更多”菜单（§3）**：三端操作区槽位、条件顺序、无底板关闭态、16 dp/pt 计数角标色板、≤8 项 ≤3 组“更多”菜单与 `会话信息` 均已通过单测与实渲染截图核验（macOS 离屏 Retina 成对 BEFORE/AFTER、Android API 36 模拟器成对 BEFORE/AFTER、Windows `windows-2025` CI AFTER/smoke 截图并按 2026-12-28 用户裁决豁免旧版 BEFORE 截图）。
- [x] **桌面轮次轨道零遮挡与预览（§4.1–§4.4）**：macOS（400..1400 几何扫测 + 实测 `gap = 12.0 pt` + 预览卡中心偏差 `<= 0.5 pt` + 截图）与 Windows（400..1400 几何扫测 + `windows-2025` 运行时 `RailClearance >= 12` + `TurnPreviewStateMachine` 行为测试 + 轨道与悬停预览截图）均通过。
- [x] **移动端轮次 Sheet 与查找条（§4.5 / §5.4）**：Android 轮次 Sheet 标出当前轮次、无底板 `Link` 书签、纯文本预览、避让状态栏；查找条 ≤2 行。
- [x] **移动端列表选择与单模态层（§5.6 / §6 / B-6）**：Android 关闭 `/` 内联浮层（纯文本保留），Skill、模型与推理、新建会话、会话交接、主机/仓库/Worktree 全部迁移至严格单模态原生 Sheet（数据类 `DropdownMenu`/`ExposedDropdownMenu` 清零、叠层模态清零）。
- [x] **规范互链与仓库卫生**：`SPEC.md`、`docs/spec/` 与本验收文档全部相对路径及锚点检查 0 错误，`kite.colors.json` 未修改。
