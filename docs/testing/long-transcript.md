# 长对话验收矩阵

> [共同规则 §4.1](../spec/client-and-media.md#411-长对话职责与版本) · [场景、种子与指标](../testing.md#long-transcript-performance-benchmarks) · 对照版本 [36c40fdd](https://github.com/wenshiqi0/Kite/commit/36c40fddea5d10589303005ea5fc6a73c0a3174e)（[PR #93](https://github.com/wenshiqi0/Kite/pull/93)）

下列用例同时用作 macOS 回归和 Android 实施验收。源代码行号固定在对照版本。静态审计、宿主逻辑、隔离窗口或设备绘制、真实主机联调分别记录。Windows 的 [WPF 列表](../../windows/Kite/UI/MainWindow.cs#L165)已有虚拟化和[更早消息入口](../../windows/Kite/UI/MainWindow.cs#L573)，[条目控件](../../windows/Kite/UI/ChatItemControl.cs#L80)仍逐行构建 `FlowDocument`。iOS 的 [HostCheckView](../../ios/Kite/UI/HostCheckView.swift#L6) 与 [HostCheckModel](../../ios/Kite/UI/HostCheckModel.swift#L4) 目前覆盖主机连接。这两端未完成长对话验收。

## 跨端回归用例

| 编号 | 夹具与操作 | 必须满足的结果 |
| --- | --- | --- |
| T1 | 同一会话连续头插两页，再追加或替换接缝两侧的工具项。另一批先合法替换、后越界。另测空编辑、页内重复 ID、同会话 `reset`、切换后旧结果迟到 | 以保留旧组锚点的全量投影为参照，核对顺序、内容、行键、展开态、定位和对象复用。新页投影数不随旧行数增长。非法批次不留下部分写入，重复 ID 不走快路径，切换不串会话 |
| T2 | `[u1,a1,u2,a2]` 保留全部 ID，依次改 `a1`、改 `u2`、同批改 `a1+a2`、同长度 `reset`、仅改 `a2`。模拟 UI 跳过中间版本 | 每步轮次、提问与回答预览都等于完整构建。只有最后一次且基准版本连续时可只更新末轮。无正式回答时回退中间回复 |
| M1 | 不同分片送入相同的多节文本，包含 CRLF、CJK、emoji、Setext、任务列表、表格、代码、链接和附件。并发预热后切换链接权限、改写早期段落 | 对比绕过切分的一次解析，核对块序、正文、选择文本、链接目标、任务状态和表格。未变前缀 ID 不变，命中时不再解析。对相同定稿前后分别取计数差，再清空流式缓存，定稿缓存仍命中 |
| M2 | 先给 `[看][r]`，后到 `> - [r]: /real`、`[^n]: note` 或 `100. [multi\n     line]: /real`。再用下方围栏样例 | 真定义使整段回退，分块结果与本端完整解析一致。仅代码中的伪定义不回退。对每种输入分别跑流式、定稿和改写 |
| M3 | `**正在输出` 接真闭符、原样结束、尾随空格、转义星号、代码和 `**前段\n# 标题\n尾段`。新轮次尚在思考时检查上一轮未闭合的定稿 | 补符仅参与有效的末段显示。真闭合时保持选择对象，原样结束时显示字面标记。不得向无关段落补符或改变历史代码 |
| N1 | 两个主机下使用同名会话和相同的用户 Item ID。离线切换、重启、超容量淘汰，再插入更早的轮次 | 书签按不透明 `context` 隔离，仅保存稳定 ID。未加载目标不跳转，不发送协议命令。全局指令和纯 Skill 卡片不占轮次 |
| N2 | 快速替换查询，切换 `Include Tools`，等待中步进、关闭或切会话。普通翻页、流式更新使命中从 0 到 1、原选择消失 | 取消旧扫描，最后一次有效选择优先。被动刷新只更新结果与计数，导航回调增量恒为 0，锚点、焦点和跟随意图不变。不下载工具详情 |
| N3 | 旧首行 `work:c` 含 `[c,d]`，显式继续查找时尾部先命中，然后前插 `[a,b]` 或 `[u0,a,b]`，其中 `a,b` 是工具。分别让只有 `b`、只有 `c`、二者或均不命中 | 开启工具时仅 `b` 命中或新旧均命中才可因该组定位 `work:c` 一次。顺序为 `[a,b,c,d]`，新增行数可为 0。关闭工具时忽略该组。若 `u0` 也命中，按新到旧选最近的新命中 |
| N4 | 翻页完成状态先于正文、请求空返、失败、断线、只补中间空洞、`reset`、查询或选项变更、重复点击后再普通翻页 | 一次操作最多一页。先到的尾增量不消费继续意图，状态先到须等待对应镜像版本。操作结束或失效后无残留跳转。归属无法确认时保持阅读位置 |
| H1 | HUD 关 → 开 → 关 → 离开，连续执行头插、滚动、缩放和吐字。注入 140 个 8 ms 及 10 个 24 ms 的布局样本，再独立注入帧时间戳 | 关闭时无专用读钟、回调、计数和任务。最近 120 个布局样本 P50 为 8 ms、P95 为 24 ms、超预算 10 次。仅布局时无 FPS，帧源不污染布局窗口 |

M2 的两个最小反例分别要求 `requiresFullDocumentParse=false` 和 `true`。把波浪号替换为反引号、再外包一层引用重复验证。第二例去掉闭栏并退出列表时也必须恢复扫描。上表的 `\n` 代表实际换行。

```markdown
- ~~~md
  [fake]: /code
  **完成。**Kite
  ~~~
```

```markdown
[看][r]

- ~~~
  code
  ~~~

[r]: /real
```

### 消息顺序与同步

对应 [Chat Panel 规范](../spec/chat-panel.md)。先记录每一个中间状态的 Item ID 和出现次数，再比较补齐后的序列与一次完整读取的结果。表中的“已答”与“已在当前页找到回答正文”是两个独立条件。

| 编号 | 操作 | 断言 | 自动化用例 |
| --- | --- | --- | --- |
| T3 | 回答预算问题后，分别跨过 63 条及 64 条后续记录，再补中间缺页 | 当前 64 条窗口在第二种情况下只从控制索引得知已答。问答保持在原调用和后续工作之间，回填只替换对应项，出现一次 | [主机分页](../../packages/providers/test/history.test.ts) · [Core 缺页与回填](../../crates/kite-app/src/core/conversation.rs) |
| T4 | 回执已确认，再用不含该回执的历史页重置，翻回旧页 | 新窗口末尾没有旧回执，翻回后按原位置出现一次 | [Core 重置](../../crates/kite-app/src/core/conversation.rs) |
| T5 | 同轮先后出现 P1、P2、P3，历史最近页从 P2 开始。再切换到只有工具的窗口并追加 P4 | 不能出现 P2、P1 倒序，不能在工具之后重播 P1、P2。保留尚未落盘的 P3、P4 | [Core 流式回复](../../crates/kite-app/src/core/conversation.rs) |
| T6 | 发送追加指令后助手文本先落盘，或两次发送中后一次先收到回执 | 落盘不颠倒已经显示的先后关系。缺失的前序输入不越过后一次回执 | [本地输入与回执](../../crates/kite-app/src/core/pending.rs) |
| T7 | A 的头插或全量重读挂起时切到 B 再回 A，随后旧请求返回。另测同一增量重复投递和本次读取越界 | 即使下标合法，旧请求也不得修改新镜像或推进版本。重复投递无副作用。当前请求越界只重读一次 | [Android 镜像](../../android/app/src/test/java/io/github/wenshiqi0/kite/ui/ChatTimelineStateTest.kt) |
| T8 | 用隔离节点切换新旧历史能力，分别模拟纯追加、同文件改写与空闲后推送 | 重新握手后按能力选择读取路径，旧游标失效时可恢复，新消息只出现一次 | [SSH 与 Node 夹具](../../crates/kite-app/src/host_node/history_ssh.rs) |
| T9 | Android 显示本地问答和进度，再在同批更新里追加新指令并用正式记录替换本地问答 | 从控件实际屏幕坐标验证提问、答案、进度、后续指令依次排列 | [Android 界面测试](../../android/app/src/androidTest/java/io/github/wenshiqi0/kite/WorkspaceRefinementPresentationTest.kt) 中的 `answeredQuestionStaysBeforeProgressWhenItsEchoArrives` |
| T10 | 在独立的 systemd 测试服务上保持双向传输，执行 Node 热交接 | 原连接继续传输，进行中的写入只执行一次，新连接切换到新进程。该用例只验证传输与进程交接 | [热交接夹具](../../packages/linux-host/test/qa/live-upgrade.ts) |
| T11 | 分别重放同一版本的追加增量，再追加新指令并替换本地问答 | 重复增量不增加行数或推进版本，替换后的条目及顺序与全量投影相同 | [macOS](../../macos/Tests/ChatTranscriptTests.swift) · [Android](../../android/app/src/test/java/io/github/wenshiqi0/kite/ui/ChatTimelineStateTest.kt) |
| T12 | 补入题目和答案均相同的另一条历史问答，分别更换调用 ID 和题目下标 | 不同调用或不同题目的回执不得互相确认 | [问答身份匹配](../../crates/kite-agent/src/lib.rs) |
| T13 | 显示本地回答和新进度后重置历史，只保留后续进度与另一条指令的回执 | 回答仍在这些消息之前，补页后只剩源记录 | [Core 重置与补页](../../crates/kite-app/src/core/conversation.rs) |
| T14 | 连发两条同文消息，只有第一条已确认。通过重置页直接返回或后续补页返回第一条回执，另测回执缓存淘汰 | 第二条本地消息保持可见，直到收到自己的回执 | [Core 同文输入](../../crates/kite-app/src/core/conversation.rs) · [回执淘汰](../../crates/kite-app/src/core/pending.rs) |
| T15 | 依次确认 32 条输入并追加 33 条进度。重置后首条回执不在最近 64 条中。发送与首条同文的新输入，补回历史首条，再返回新回执 | 补页后 65 条历史与 1 条本地输入同时可见。新回执到达时只替换末项，仍为 66 条 | [Core 重置后发送与淘汰](../../crates/kite-app/src/core/conversation.rs) |

手动联调时，用同一组无敏感内容的会话分别验证 Android 和 macOS。分别在跟随最新、阅读旧消息时操作，核对正文顺序和视口位置。热交接需另记连接是否保留、订阅是否重建、是否发生历史重置。隔离重连测试和线上热交接的结论分开记录。

### 像素验收

1. 记录初始窗口尺寸与缩放，以手势结束后的可见内容行作锚点，记录 `(context, rowID, yPx)`。`yPx` 是行内容顶边减去列表可视区顶边，再按设备比例转换到整数物理像素。包括首行负偏移，排除状态栏、加载按钮、尾部空位和行外间距。更新前选好 ID，禁止事后挑选漂移最小的行。
2. 阅读态分别执行 10 次头插、末页移除按钮、边界合组、尾部增长及缩短、宽度重排、仅高度改变、键盘开合与异步重测。在更新的首次绘制及后续每次收敛绘制核对同一 ID，`max_drift_px = max(abs(yAfterPx - yBeforePx)) = 0`。记录原始偏移、最大误差和失败批次。禁止只看最终帧或以多批平均误差抵消抖动。
3. 锚行删除或目标超出合法范围时单列用例，核对存续邻行或边界钳位，不计入零漂移样本。跟随态改验真实尾部与底部间距。触摸、拖动、检查或选择期间不得强制跟随。用户回到底部后继续跟随。JVM 只断言索引和带符号偏移的换算，像素结果取自原生绘制。

## macOS 一致性审计

以下表格记录基线版本 `36c40fdd` 的逐项静态审计与缺口清单（对应代码缺口 T1/T2、M1–M3、N1–N4、§4.1.3 视口跟随、H1 HUD 与 `find_long_transcript` 基准已在本分支一并收口，实际 AppKit/XCTest 回归以 `macos-15` CI 为准）。文件名相对 [macos/Kite/UI](../../macos/Kite/UI/)，模型在 [Data](../../macos/Kite/Data/)，测试在 [macos/Tests](../../macos/Tests/)。PR #93 第 2 轮指出的三项分别对应 T2、M2、N3。

| 规则 | 已有证据 | 缺口与建议复核 |
| --- | --- | --- |
| §4.1.1 分页与版本 | [ClientModel.swift:467–501](../../macos/Kite/Data/ClientModel.swift#L467) 按快照版本更新，[675–689](../../macos/Kite/Data/ClientModel.swift#L675) 拉取增量并检查上下文。[ChatTimeline.swift:47–69](../../macos/Kite/UI/ChatTimeline.swift#L47) 预检整批索引，按顺序重放 | 基础分工已有。原生变更范围尚未随版本发布。Rust [conversation.rs:432–467](../../crates/kite-app/src/core/conversation.rs#L432) 和 [core_bridge.rs:2131–2146](../../crates/kite-ffi/src/core_bridge.rs#L2131) 只提供整批版本和 Item 编辑，行级信息由原生投影生成 |
| §4.1.2 切块与预热 | [ChatMarkdownStreaming.swift:145–160](../../macos/Kite/UI/ChatMarkdownStreaming.swift#L145)、[618–673](../../macos/Kite/UI/ChatMarkdownStreaming.swift#L618) 保留可改判尾部，[1556–1646](../../macos/Kite/UI/ChatMarkdownStreaming.swift#L1556) 重排行内 ID、加锁并分设三层缓存。[ChatPane.swift:382–399](../../macos/Kite/UI/ChatPane.swift#L382) 后台预热 | M1 已有基础。每次流式未命中仍扫描整段并遍历所有稳定块（[1806–1879](../../macos/Kite/UI/ChatMarkdownStreaming.swift#L1806)），只能据此断言复用解析结果。分别计切分、解析和布局，不能称总成本只与尾长有关 |
| §4.1.2 定稿晋升 | [ChatMarkdownStreaming.swift:1697–1751](../../macos/Kite/UI/ChatMarkdownStreaming.swift#L1697) 同键命中流式文档可直接写入定稿缓存 | [ChatMarkdown.swift:26–55](../../macos/Kite/UI/ChatMarkdown.swift#L26) 的 `EquatableView` 只比较显示文本、链接权限与间距。只变 `streaming` 时可能跳过调用 `cached` 的绘制体。把同键晋升放到绘制等价判断之外。M1 用实际阶段切换、清除流式缓存、再次定稿读取检验零新增解析 |
| **M2 容器围栏** | [ChatMarkdownStreaming.swift:214–280](../../macos/Kite/UI/ChatMarkdownStreaming.swift#L214) 的切块器知道列表围栏，[1204–1266](../../macos/Kite/UI/ChatMarkdownStreaming.swift#L1204) 的定义扫描另有状态 | 定义扫描在去容器前识别开闭栏，去前缀后不再识别围栏。列表行内开栏被漏过，缩进闭栏可能反成顶层开栏。另有 [1239–1242](../../macos/Kite/UI/ChatMarkdownStreaming.swift#L1239) 将长列表标记的续行误当缩进代码。统一容器栈和相对列宽，跳过栏内伪定义，退出后恢复多行标签扫描 |
| M3 尾段与代码字面量 | [ChatMarkdown.swift:603–626](../../macos/Kite/UI/ChatMarkdown.swift#L603) 检查流式、段首与末块类型 | 起始标记取最后一对换行之后，验证却用切分后的尾块，未验证补符确实闭合该段。CJK 规范化在 [643–669](../../macos/Kite/UI/ChatMarkdown.swift#L643) 只处理行首围栏。改为共享容器扫描，只在同一开放段验证真实强调。另见 [ClientModel.swift:363–366、660](../../macos/Kite/Data/ClientModel.swift#L363) 和 [ChatTimeline.swift:38](../../macos/Kite/UI/ChatTimeline.swift#L38)，新一轮发送、思考、工具阶段会将上次助手定稿视作流式。限定当前轮正在回复的目标 |
| T1 头插与工具组 | [ChatTimeline.swift:72–154](../../macos/Kite/UI/ChatTimeline.swift#L72) 只投影新增项，按 `rowIndexOffset` 偏移，接缝保留 `existingHead.anchor`。[ChatTranscriptLayoutEngineTests.swift:26–72](../../macos/Tests/ChatTranscriptLayoutEngineTests.swift#L26) 检查新旧 call 替换 | 已有投影快路径。数组拼接仍搬移旧元素，[ChatPane.swift:402–433](../../macos/Kite/UI/ChatPane.swift#L402) 重建行包装，[ChatTranscriptViewport.swift:982–999](../../macos/Kite/UI/ChatTranscriptViewport.swift#L982) 遍历存续行。分别测投影与端到端开销，利用变更范围收窄包装和检查。真实展开态需随视图复用验证 |
| T1 冲突防护 | [ChatTimeline.swift:92–96](../../macos/Kite/UI/ChatTimeline.swift#L92) 检查新旧 ID 碰撞 | 未检查页内重复 ID，后写的映射会覆盖先前位置。遇到重复行键，[ChatTranscriptViewport.swift:843](../../macos/Kite/UI/ChatTranscriptViewport.swift#L843) 的唯一键字典也有失败风险。补页内唯一性验证，冲突时退出快路径，拒绝发布冲突行并请求权威重同步。此项是异常输入防护，仅由此不能推断 Rust 会发出重复 ID |
| §4.1.3 虚拟化与锚点 | [ChatTranscriptLayoutEngine.swift:44–50、691–730、765–835](../../macos/Kite/UI/ChatTranscriptLayoutEngine.swift#L691) 提供估高、空闲计划和三种头插。[ChatTranscriptViewport.swift:902–1015](../../macos/Kite/UI/ChatTranscriptViewport.swift#L902)、[1395–1508](../../macos/Kite/UI/ChatTranscriptViewport.swift#L1395) 捕获、批量更新和收敛 | [605–620](../../macos/Kite/UI/ChatTranscriptViewport.swift#L605) 将间距变化与换会话一起重置跟随。[1075–1149](../../macos/Kite/UI/ChatTranscriptViewport.swift#L1075) 处理宽度重排，单独改变高度没有对应的持续对底分支。分离样式失效与会话重置，按旧跟随意图处理宽高变化。用逐帧像素验收验证，不能由静态代码断定实际漂移量 |
| **T2 轮次更新** | [ChatTurnIndex.swift:18–128](../../macos/Kite/UI/ChatTurnIndex.swift#L18) 过滤噪声并优先正式回答，末轮更新只回溯到最后提问 | [ChatPane.swift:319–332](../../macos/Kite/UI/ChatPane.swift#L319) 只比较 scope、行数和首尾 ID，漏掉早期答案与末轮提问的同 ID 编辑。[ChatTimeline.swift:47、157–171](../../macos/Kite/UI/ChatTimeline.swift#L157) 只返回成功与否。发布连续版本的受影响行与 `tailOnly`，其余重建。[现有测试:490](../../macos/Tests/ChatTurnNavigationAndFindTests.swift#L490) 只直接调用末轮更新，须覆盖调用方分支 |
| N1 轨道与本地书签 | [ChatTurnIndex.swift:374–405、417–524](../../macos/Kite/UI/ChatTurnIndex.swift#L374) 用 `UserDefaults` 限制 64 会话、每会话 64 书签。[720–775](../../macos/Kite/UI/ChatTurnIndex.swift#L720) 有轨道、预览和采样，[ChatFindBar.swift:445、481](../../macos/Kite/UI/ChatFindBar.swift#L445) 有 `⇧⌘F` | [ChatTurnIndex.swift:409–415](../../macos/Kite/UI/ChatTurnIndex.swift#L409) 为已包含主机身份的 [Rust context](../../crates/kite-app/src/core/key.rs#L21) 再拼主机。直接使用不透明值并保留已存书签。轨道按固定 24 个刻度与最小高度判断，另有 [ChatPane.swift:292–294](../../macos/Kite/UI/ChatPane.swift#L292) 上下共 98 pt 留白。按实际可用高度限量并验证窄窗可达性 |
| N2 被动刷新 | [ChatTurnIndex.swift:574–699](../../macos/Kite/UI/ChatTurnIndex.swift#L574) 按行从新到旧扫描，工具默认关闭。[ChatFindBar.swift:100–211](../../macos/Kite/UI/ChatFindBar.swift#L100) 有 120 ms 防抖、后台任务、取消传播和被动合并。[测试:361–426](../../macos/Tests/ChatTurnNavigationAndFindTests.swift#L361) 覆盖零变有与普通翻页不跳 | 无继续意图时被动分支不导航。第 137 行在扫描前捕获选择，第 179–187 行可能覆盖扫描期间的手动步进。提交时按当前选择 ID 重定位，查询变化期间禁用旧结果步进，增加受控延迟测试 |
| **N3 新增 call 命中** | [ChatFindBar.swift:165–179、214–239](../../macos/Kite/UI/ChatFindBar.swift#L214) 只取旧首行之前的行 ID。[ChatTurnIndex.swift:568–572、686–698](../../macos/Kite/UI/ChatTurnIndex.swift#L686) 仅保留组级结果 | 旧首行不变或移到新增行之后都漏掉并入它的新 call。[ChatPane.swift:345–351](../../macos/Kite/UI/ChatPane.swift#L345) 还会按首 ID 相等判空。按 T1 的新增 Item/行映射单独匹配新增 call，再选中对应组，禁止把旧组整体当作新命中 |
| N4 继续意图生命周期 | [ChatFindBar.swift:76–126](../../macos/Kite/UI/ChatFindBar.swift#L76) 仅保存布尔值与首行 ID，[ChatPane.swift:109–112、139–142](../../macos/Kite/UI/ChatPane.swift#L139) 先标记再发起加载 | 换非空查询、切换工具、错过 `loading` 边沿或请求未启动可能遗留意图。捕获查询与页请求代次，设单次消费和取消出口，空查询、请求在途禁用[继续按钮:400–421](../../macos/Kite/UI/ChatFindBar.swift#L400)。只接受可归属的新页，重置、失败和无进展不导航 |
| §4.1.5 基准 | [LongTranscriptBenchmarkTests.swift:349、409、527、619](../../macos/Tests/LongTranscriptBenchmarkTests.swift#L349) 已有打开、头插、流式和滚动四项 | [415–420、488–494、850–862](../../macos/Tests/LongTranscriptBenchmarkTests.swift#L488) 切换预投影数组，按推算索引允许 6 pt 误差。增加真实 `apply` 路径与每批 ID/像素断言。补 `find_long_transcript`、定稿解析差值、独立布局分位数、平台和测量范围，纠正 [585、706、715](../../macos/Tests/LongTranscriptBenchmarkTests.swift#L585) 的指标口径 |
| H1 关闭开销 | [ChatPane.swift:174–180、357–360](../../macos/Kite/UI/ChatPane.swift#L174) 关闭时传 `nil`、退出停止采样 | [ChatTranscriptViewport.swift:689、716、1122、1309、1762](../../macos/Kite/UI/ChatTranscriptViewport.swift#L689) 在检查回调前已读钟，[ChatPane.swift:353](../../macos/Kite/UI/ChatPane.swift#L353) 常驻行数监听。[ChatMarkdownStreaming.swift:1672–1687、1844、1879](../../macos/Kite/UI/ChatMarkdownStreaming.swift#L1672) 仍无条件统计字符并加锁。先判断采样是否开启，解析计数改用测试按需注入。保留空闲预测自身的预算计时 |
| H1 指标真实性 | [ChatPerformanceHUD.swift:218–266](../../macos/Kite/UI/ChatPerformanceHUD.swift#L218) 未接帧源时实际显示 P50/P95 与 `Over`，当前没有展示布局推算的 FPS | [166–205](../../macos/Kite/UI/ChatPerformanceHUD.swift#L166) 把帧间隔写入布局环并从混合均值计算 FPS，[测试:303–315](../../macos/Tests/LongTranscriptBenchmarkTests.swift#L303) 还要求仅布局时 FPS 大于 60。拆分样本源与窗口，重启清状态，改测无帧源时 FPS 不可用。RSS 读取失败时[第 30 行](../../macos/Kite/UI/ChatPerformanceHUD.swift#L30) 返回 0，改为不可用 |

## Android 并行实施与测试分工

以下为 Android 长对话模块的接口与文件分工（已完成实现、JVM 基准单测、`:app:compileDebugAndroidTestKotlin` 与 `:app:lintRelease` 验证；设备端 `scope=native` 绘制验收需在隔离设备运行），代码块只列签名。相对路径从 `android/app/src/` 起，`ui/` 表示 `main/java/io/github/wenshiqi0/kite/ui/`，`test/` 表示 `test/java/io/github/wenshiqi0/kite/ui/`，`device/` 表示 `androidTest/java/io/github/wenshiqi0/kite/`。每个文件只有一个写入方，未列出的调用方以保持原接口为先。

复用 [Gradle 现有依赖](../../android/app/build.gradle.kts#L98) 和[版本目录](../../android/gradle/libs.versions.toml)。不改 Gradle、Rust、协议或生成绑定。仅用现有 Compose Material 3、Markwon core/tables/strikethrough/tasklist、kotlinx-coroutines 和 JUnit 4。四路按以下签名开发。A 先提供变更类型，B 独立，C 的算法先以 `List<ChatEntry>` 和测试替身开发，D 先做夹具与 HUD，最后由 D 统一接入。A 的 `version`、`snapshotSince` 与 `rowIndexOf` 由 UI 在主线程读取，后台任务只拿该版本冻结的行和变更值。不得在多个分支复制同名占位实现。

### A　时间线与视口

- **修改** `ui/ChatTimeline.kt`、`ui/ChatViewport.kt`、`ui/ChatTailMargin.kt`、`test/ChatTimelineStateTest.kt`、`test/ChatTimelineTest.kt`、`test/ChatTailMarginTest.kt`。
- **新增** `ui/ChatTimelineChange.kt`、`ui/ChatAnchor.kt`、`test/ChatAnchorTest.kt`。保留 `prepareContext(next: String)`、`apply(delta: ConversationDeltaInfo)`、`messages`、`rows`、`appliedContext` 和 `revision` 供 [CoreController](../../android/app/src/main/java/io/github/wenshiqi0/kite/data/CoreController.kt#L223) 与现有测试使用。

```kotlin
data class TimelineVersion(val context: String, val revision: ULong, val generation: Long)
data class RowEdit(val oldRows: IntRange, val newRows: IntRange)
data class TimelineChange(
    val from: TimelineVersion?, val to: TimelineVersion, val reset: Boolean,
    val edits: List<RowEdit>, val tailOnly: Boolean,
    val prepended: Map<String, String> // 新 Item ID -> 最终 ChatEntry.key
)
data class TimelineSnapshot(val rows: List<ChatEntry>, val change: TimelineChange)
// ChatTimelineState 内部接口
val version: TimelineVersion
fun snapshotSince(from: TimelineVersion?): TimelineSnapshot
fun rowIndexOf(key: String): Int?
data class ChatAnchor(val key: String, val yPx: Int)
data class ChatPlacement(val index: Int, val scrollOffset: Int)
fun resolveAnchor(anchor: ChatAnchor, rowIndex: Int?, leadingRows: Int, beforePaddingPx: Int): ChatPlacement?
```

1. [ChatTimeline.kt:93–124](../../android/app/src/main/java/io/github/wenshiqi0/kite/ui/ChatTimeline.kt#L93) 当前头插进入全量 `chatEntries(messages)`。先按整批校验 `ULong` 边界再转 `Int`，避免加法溢出或非快照 Map 残留半次更新。已有数据、`at == 0`、`remove == 0`、非空且 ID 无冲突才走快路径。仅投影新页，拼接接缝 `Work(messages = new + old, stableKey = old.key)`，以 `addAll(0, ...)` 批量插入。用 `logicalRow = storedRow + rowOffset`，偏移量增加实际新增行数，合并组不另算一行。维护接缝新 call 和旧锚点映射，追加、替换、重建及切换会话也遵守相同坐标。
2. 在一次 `Snapshot.withMutableSnapshot` 内发布行、版本和变更。`RowEdit` 用 `start until endExclusive`，按编辑顺序分别指向该步前后的行。用本地 `generation` 区分同版本重置与切换。保留有界变更记录，`snapshotSince` 合并未消费的编辑，并用 `rowItems.toList()` 取得该版只读快照。多次编辑必须全部符合末行条件才标记 `tailOnly`。重置、版本缺口或新页归属不清时令 `tailOnly=false`，不得产生推测的继续跳转。空增量保留尚未消费的变更。版本有缺口时清空 `prepended`，重建派生索引。
3. [ChatViewport.kt:16–45](../../android/app/src/main/java/io/github/wenshiqi0/kite/ui/ChatViewport.kt#L16) 保留 `aheadFraction=0f`、`behindFraction=.5f`、测量阶段 `Snapshot.withoutReadObservation` 及末尾 `content` lambda。需要新增参数时放在 `modifier` 后、`content` 前并给默认值，兼容 `SwarmPanel.kt` 与 `ChatStabilityPresentationTest`。对当前正向列表，`yPx = item.offset - viewportStartOffset`，恢复时 `index = leadingRows + rowIndex`、`scrollOffset = beforePaddingPx - yPx`。只在自动 key 保位不足时进行一次测量前修正。目标缺失返回 `null`，不得滚到第 0 项。
4. **验收 T1/T2 与像素换算**。用 `assertSame` 检查旧行复用，验证无净增行、重复头插后对首尾 call 的原位更新、批量编辑与同长度重置。测试首行负偏移、前置项变化、键盘收缩、用户移动后取消补偿。保留 `ChatTailMargin` 的 240/96 dp 滞回以及实测尾部判据，区分用户回底、程序跳转和布局钳位。

### B　流式 Markdown 与 Markwon

- **修改** `ui/MarkdownMessage.kt`、`ui/MarkdownNormalization.kt`、`test/MarkdownNormalizationTest.kt`、`device/NativePresentationTest.kt`。
- **新增** `ui/MarkdownStreaming.kt`、`ui/MarkdownDocumentCache.kt`、`test/MarkdownStreamingTest.kt`、`test/MarkdownDocumentCacheTest.kt`。复用 `MarkdownTable.kt`、`MarkdownTableViewer.kt`、`ItemContent.kt` 和 `ChatEntryContent.kt`，保持它们的调用接口。

```kotlin
data class MarkdownSplit(
    val stableBlocks: List<IntRange>, val stablePrefix: String,
    val openTail: String, val requiresFullDocumentParse: Boolean
)
fun splitMarkdown(source: String, streaming: Boolean): MarkdownSplit
data class MarkdownKey(val raw: String, val effective: String, val allowAttachments: Boolean)
class MarkdownDocumentCache<T : Any>(val maxEntries: Int, val maxBytes: Long) {
    fun document(key: MarkdownKey, streaming: Boolean, parse: (String) -> T): List<T>
    fun prewarm(key: MarkdownKey, parse: (String) -> T)
}
// 仅 Android 适配层由 D 调用，内部用 itemContentRuns 和 inlineFileMarkdown 还原渲染输入
suspend fun prewarmMarkdown(context: Context, items: List<ItemInfo>)
```

1. 纯 Kotlin 分割器与缓存独立于 `android.*`。范围使用同一输入的 UTF-16 下标，不截断代理对或 CRLF。按 M1–M3 共用容器、围栏和转义扫描。遇定义走全段，脚注回退不引入新插件。将 [MarkdownMessage.kt:69–76、106–112、173–203](../../android/app/src/main/java/io/github/wenshiqi0/kite/ui/MarkdownMessage.kt#L69) 的表格预解析与普通绑定归到一个计划，取消每次试探强调时的 `markdown.parse(display)` 全文解析。对直接调用的 `MarkdownTextView.bind` 同样生效。
2. 按解析配置分实例，缓存键加入附件权限。稳定块、流式、定稿三个缓存按条数与文本成本限额。等价定稿晋升发生在“相同文本提前返回”之前。只在呈现结果确实变化时调用 `setParsedMarkdown`。预解析使用 `Dispatchers.Default`、独立解析器和有界队列，优先可视区附近的非流式内容。按 key 去重，取消过时任务，缓存锁内不执行长解析。
3. 保留单一可选择正文视图与既有大表格查看器，不能每块创建一个 `AndroidView`。用既有插件链分别调用 `Markwon.parse`、`render` 与 `setParsedMarkdown`，按块拼接时验证换行、段落 span 范围和链接索引。跨视图只复用不可变数据。可变 AST 限定单一所有者，不能把 `SpannedString` 的浅拷贝当作 span 隔离。[MarkdownTableRow](../../android/app/src/main/java/io/github/wenshiqi0/kite/ui/MarkdownTable.kt#L74) 持有宽度、画笔与布局，`CompactCodeSpan` 有可变绘制标记。按视图创建和测量，保留 `TableSpan`、`TableAwareMovementMethod`、小表行、宽表入口、首列固定和附件回调。
4. **验收 M1–M3**。纯 JVM 注入记录解析次数和解析字符数的函数，以固定输入验证命中、撤销补符、并发预热、淘汰及不同权限隔离。可用现有传递依赖 `org.commonmark.parser.Parser` 对照纯语法，不能由此宣称 Markwon span 正确。设备侧保留 `bind(value, inProgress, files, onFileClick)`、`bindParsed` 和 `resetForReuse`。复用时清选择、滚动与旧点击行为，即便正文相同也须重绑附件。复测同一 `TextView.text` 对象、表格首帧测量和跨宽度复用。

### C　轮次、书签与会话内查找

- **新增** `ui/ChatTurnIndex.kt`、`ui/ChatTurnBookmarks.kt`、`ui/ChatTranscriptSearch.kt`、`ui/ChatFindController.kt`、`ui/ChatNavigation.kt`、`test/ChatTurnIndexTest.kt`、`test/ChatTurnBookmarksTest.kt`、`test/ChatTranscriptSearchTest.kt`、`test/ChatFindControllerTest.kt`。
- **独占修改** `main/res/values/strings.xml`，包括 D 需要的 HUD 文案。利用 [ChatTopBar.kt:152–174](../../android/app/src/main/java/io/github/wenshiqi0/kite/ui/ChatTopBar.kt#L152) 已有的 `moreActions`，保留 48 dp 顶栏与末尾 lambda，无需改变顶栏签名。

```kotlin
data class TurnStop(val key: String, val question: String, val answer: String)
interface BookmarkStore {
    suspend fun read(context: String): Set<String>
    suspend fun toggle(context: String, key: String): Set<String>
}
data class FindHit(val rowKey: String, val count: Int, val itemIds: Set<String>)
fun buildTurns(rows: List<ChatEntry>): List<TurnStop>
fun updateTurns(old: List<TurnStop>, snapshot: TimelineSnapshot): List<TurnStop>
suspend fun search(rows: List<ChatEntry>, query: String, includeTools: Boolean): List<FindHit>
data class FindPage(val base: TimelineVersion, val query: String, val includeTools: Boolean, val requestId: Long)
// ChatFindController 的入口，导航由 D 在主线程按 key 执行
fun setQuery(text: String, includeTools: Boolean)
fun step(forward: Boolean)
fun refresh(snapshot: TimelineSnapshot)
fun beginContinue(base: TimelineVersion): FindPage?
fun finishContinue(page: FindPage, snapshot: TimelineSnapshot?)
fun close()
// Compose 入口
@Composable fun ColumnScope.ChatNavigationActions(controller: ChatFindController, dismiss: () -> Unit)
@Composable fun ChatFindBar(controller: ChatFindController, hasOlder: Boolean, loading: Boolean, onContinue: () -> Unit)
@Composable fun ChatTurnSheet(controller: ChatFindController, onJump: (String) -> Unit)
```

1. 用 `isGlobalInstructionsMessage`、`isSkillContextOnly`、`ItemInfo.tool` 和类型化块筛选。提问与回答预览可沿用 macOS 的 80/96 字符上限。仅 `tailOnly` 且 `from` 等于索引版本时重算末轮。用独立私有 `SharedPreferences` 文件保留有界有序 ID，读改写串行化。JVM 用内存实现验证按 context 隔离、顺序和容量，设备测重启。不得将查询词或预览落盘。
2. 新查询防抖可用 120 ms。工作线程检查 `ensureActive()`，逐行及长工具组内均可取消。新查询、选项或会话变更取消旧任务。相同查询在途只保留最新待刷新快照，避免持续吐字导致检索饥饿。结果按行聚合，`itemIds` 只收集**实际匹配**的 Item ID。被动 `refresh` 只能发布结果，按提交时的选中 key 保留选择。用户查询、步进与显式继续另发一次性定位事件。
3. `beginContinue` 拒绝空查询及重复请求。`finishContinue` 仅消费同一请求一次，取 `snapshotSince(page.base)` 的头插映射。按新到旧遍历命中行，至少一个 `hit.itemIds` 映射到 `hit.rowKey` 才可跳转。组中仅旧 call 匹配时交集为空。失败、过期或 `null` 清除意图。用可控暂停点和假导航接收器测试 T2、N1–N4，断言调用次数及目标 key。
4. 在 `ChatNavigation.kt` 由菜单、查找条、轮次 Sheet 共用 `ChatFindController(scope: CoroutineScope, store: BookmarkStore, onJump: (String) -> Unit)`。用 Material 3 `ModalBottomSheet` 与内部 `LazyColumn`，保留轮次和书签筛选，支持返回关闭、明确按钮语义与焦点。复用 `ProductIcon` 或文本按钮，无需图标库。

| 资源键 | 用途与中文文案 |
| --- | --- |
| `chat_find_open`、`chat_find_count`、`chat_find_empty` | 在对话中查找、`%1$d / %2$d`、无匹配内容 |
| `chat_find_previous`、`chat_find_next`、`chat_find_clear` | 上一个匹配、下一个匹配、清空查找 |
| `chat_find_include_tools`、`chat_find_loaded_only`、`chat_find_load_older` | 包含工具、仅查找已加载的消息、加载更早并继续查找 |
| `chat_turns_open`、`chat_turn_ordinal`、`chat_turn_no_reply` | 对话轮次、第 `%1$d` 轮、暂无助手回复 |
| `chat_bookmarks`、`chat_bookmark_add`、`chat_bookmark_remove`、`chat_bookmarks_empty` | 书签、加入书签、移除书签、暂无书签 |
| `chat_perf_toggle`、`chat_perf_layout`、`chat_perf_over`、`chat_perf_rows`、`chat_perf_heap` | 聊天性能面板、布局 P50/P95 `%1$.1f / %2$.1f ms`、超预算 `%1$d` 次、`%1$d` 行、堆内存 `%1$.1f MiB` |

关闭、加载中、重试和回到最新复用 `dismiss`、`history_syncing`、`retry_sync`、`history_latest`。保留 `chat_history_label` 的“聊天记录”，不复用跨会话 `search_sessions`、Swarm 留言板键或视频帧统计。

### D　工作区集成、HUD 与基准

- **独占修改** `ui/KiteWorkspace.kt`。**新增** `ui/ChatPerformanceHud.kt`、`ui/ChatPerformanceStats.kt`、`test/ChatPerformanceStatsTest.kt`、`test/SyntheticTranscript.kt`、`test/LongTranscriptBenchmarkTest.kt`、`device/ChatNavigationPresentationTest.kt`。用 C 提供的资源。已有 `LongTranscriptPresentationTest.kt` 的真实主机条件保持不变。
- **集成接口**。以 `fun jumpToRow(key: String)`、`fun requestOlder(page: FindPage?)` 统一处理 C 发出的定位与翻页操作。`page == null` 是普通翻页。`ChatPerformanceStats.recordLayout(durationNs: Long, rows: Int)` 只计算有界数值，`Modifier.chatLayoutMetrics(onSample: ((Long) -> Unit)?)` 在 `null` 时直接返回原 `Modifier`，`ChatPerformanceHud` 只消费采样结果。

1. 在 [KiteWorkspace.kt:210–294](../../android/app/src/main/java/io/github/wenshiqi0/kite/ui/KiteWorkspace.kt#L210) 按 `conversationContext` 建立控制器。观察 A 的 `timeline.version`，按各消费者上次处理的版本读快照，保留 `rememberLazyListState(cacheWindow = ChatHistoryCacheWindow)`。用 `snapshotFlow` 获取可见范围变化，只将邻近的非流式消息传入 B 的 `prewarmMarkdown`，切会话、滚动或离开时取消。查找自身的被动刷新不得调用 `jumpToRow`。主动定位先暂停跟随，再以最新 `rowIndexOf` 加实际前置项数量滚动，检查目标仍在该会话，优先用户手势。
2. 普通翻页和继续查找共享一处请求防重、锚点捕获和 `vm.engine.command { vm.engine.core.loadOlderHistory(context) }`。替换按 `firstChatKey` 判断到页的旧逻辑。核对已连接、上下文、`hasOlder`、`!loading`。记录请求前版本与用户移动代次，按有序历史状态和实际投影确认完成。命令返回只表示已尝试调度，[Rust 可无操作返回](../../crates/kite-app/src/core/conversation.rs#L555)，[CoreController.kt:181–236](../../android/app/src/main/java/io/github/wenshiqi0/kite/data/CoreController.kt#L181) 还可能合并状态且稍后才应用增量。不能单看 `loading=false`、首键或版本增长。待对应版本应用，若无可归属页则取消意图，未启动或未观察到终态须有界撤销。按请求 ID 防止旧任务清除新请求。有效显式命中优先于同页保位，用户已移动则不得回拉。
3. 在 [KiteWorkspace.kt:462–496](../../android/app/src/main/java/io/github/wenshiqi0/kite/ui/KiteWorkspace.kt#L462) 接菜单，查找条放在分屏桌面和触控板之后、[ChatViewport 之前](../../android/app/src/main/java/io/github/wenshiqi0/kite/ui/KiteWorkspace.kt#L551)，避免改变 `safeTop + 48.dp` 视频定位。对照 [575–609](../../android/app/src/main/java/io/github/wenshiqi0/kite/ui/KiteWorkspace.kt#L575) 计算启动错误、欢迎和 `history:older` 等前置项。保留 `conversation-tail`、审批、问题和阶段行，不把它们加入索引。切换会话、PiP、全屏或离开时撤销待跳转、关闭浮层，避免冲突现有 `BackHandler`。
4. HUD 开启才安装测量修饰符、计时及轮询，关闭和离开时拆除。测量回调不得写回触发同轮重测的 Compose 状态。布局数据、堆占用与视频性能分开，采不到的指标省略。用 H1 验证关闭成本。设备用例在隔离的 Compose 内容中观察实际绘制，按像素验收测量跳转与查找条开合。两个测试源集独立，`androidTest` 自建测试数据，不能导入 `src/test` 的 `SyntheticTranscript`。
5. `SyntheticTranscript` 复用[原生样本分布](../../macos/Tests/LongTranscriptBenchmarkTests.swift#L56)，用 `ULong` 的环绕运算和无符号右移实现 `SplitMix64`，每九项包含一次提问、三次连续工具调用和多条回复。先按投影行选足样本再展开成 Item，保留完整工具组，补固定尾行。20k 测实际 `ChatTimelineState.apply` 和 A 的定位。5k 按折叠行切批再还原 Item 送入 `apply`。另跑 B 的 150 次前缀处理、A 的 60 次定位和 C 的两组查找。用 `System.nanoTime()` 计时，JUnit 断言与 `[KITE-BENCH]` 输出并存。
6. 有设备时在新增的 `ChatNavigationPresentationTest` 中另设离线原生基准。按相同种子和规模挂载真实 `LazyColumn`、`ChatEntryContent` 与 Markwon，记录 20k 首次对底和不同挂载行数、5k 每批首帧与稳定帧偏移、6k 实际解析和布局、60 步滚动与查找回调。输出 `scope=native`，与宿主测试独立运行。

### Android 验证顺序

在仓库根目录使用[既有工具链](../development.md#android)，JDK 21 运行 Gradle，Kotlin/Java 输出目标为 17。`:app:testReleaseUnitTest` 在宿主 JVM 运行，仍由 [AGP 变体任务](../../android/app/build.gradle.kts#L186) 先构建 Rust 并从首个 ABI 生成 Kotlin 绑定。需要 Android SDK 37、NDK `30.0.16248370`、`cargo-ndk` 与默认 `arm64-v8a` 对应的 `aarch64-linux-android` 目标。无需连接设备、加载 Android 的 `.so` 或启动 `KiteCore`。所有工具与依赖已缓存时可加 `--offline` 并设置 `CARGO_NET_OFFLINE=true`。

1. **改动前基线**。已有 `ChatTimelineStateTest` 使用生成的 `ItemInfo`、`BlockInfo`、`ConversationEditInfo` 和 `ConversationDeltaInfo` 及真实 Compose 快照列表。沿用这些构造器，宿主测试层不调用 `Context`、`android.util.LruCache`、`android.text.*`、`SystemClock`、`Dispatchers.Main`、JNA 或真实 `SharedPreferences`。使用 Kotlin 集合、加锁的 `LinkedHashMap`、内存存储、注入时钟、`runBlocking` 和 `CompletableDeferred` 控制取消顺序。不需要 Robolectric、`kotlinx-coroutines-test` 或新增 Compose 测试库。

```bash
./android/gradlew -p android :app:testReleaseUnitTest \
  --tests '*ChatTimelineTest' --tests '*ChatTimelineStateTest' \
  --tests '*ChatTailMarginTest' --tests '*MarkdownNormalizationTest'
```

2. **分模块与基准验证**。以下按 A、B、C、D 顺序列出各模块对应测试命令。单独重跑基准时用 `--rerun` 强制重执行该测试任务，核对 JUnit XML 的实际用例数与标准输出。

```bash
./android/gradlew -p android :app:testReleaseUnitTest \
  --tests '*ChatTimeline*Test' --tests '*ChatAnchorTest' --tests '*ChatTailMarginTest'
./android/gradlew -p android :app:testReleaseUnitTest \
  --tests '*MarkdownStreamingTest' --tests '*MarkdownDocumentCacheTest' --tests '*MarkdownNormalizationTest'
./android/gradlew -p android :app:testReleaseUnitTest \
  --tests '*ChatTurn*Test' --tests '*ChatTranscriptSearchTest' --tests '*ChatFindControllerTest'
./android/gradlew -p android :app:testReleaseUnitTest --rerun \
  --tests '*ChatPerformanceStatsTest' --tests '*LongTranscriptBenchmarkTest' --info --console=plain
grep -F '[KITE-BENCH]' android/app/build/test-results/testReleaseUnitTest/TEST-*LongTranscriptBenchmarkTest.xml
```

3. **合流检查**。运行全量 Release 单测、Debug 仪器测试编译和 Release lint。只在隔离设备执行设备用例，单独报告结果。

```bash
./android/gradlew -p android :app:testReleaseUnitTest :app:compileDebugAndroidTestKotlin :app:lintRelease --console=plain
```

- **仪器测试**。`NativePresentationTest` 直接调用 `MarkdownTextView.bind` 并断言 span/选择对象。`WorkspaceRefinementPresentationTest` 覆盖 `ChatEntryContent` 末尾附件 lambda、表格、池化复用及 `ChatTailFollow`。`ChatStabilityPresentationTest` 检查每帧尺寸变化，`AssociatedTaskPresentationTest` 检查标题、面板和锚点。新增 `ChatNavigationPresentationTest` 使用现有 `InstrumentationRegistry`、合成状态与主线程绘制探针，覆盖 N2–N4 与像素验收。
- **保留真实主机限制**。[LongTranscriptPresentationTest](../../android/app/src/androidTest/java/io/github/wenshiqi0/kite/LongTranscriptPresentationTest.kt#L25) 依赖 `qa_live=true`、专属 `kite-qa-history-` 会话、指定模拟器主机和实际桌面帧。继续检查显式分页、视频遥测前后的对象身份、聊天记录语义和 `1..32` 个原生 Markdown 视图。该用例不得变成运行 5k/20k 宿主基准的前提。
- **Compose lint**。对 `FrequentlyChangingValue` 使用 `snapshotFlow` 或 `derivedStateOf` 隔离高频布局读。为控制器和可变状态使用按会话 `remember`，在 `LaunchedEffect`、`DisposableEffect` 或事件处理器中管理任务与回调，检查 `UnrememberedMutableState`、`CoroutineCreationDuringComposition`、`FlowOperatorInvokedInComposition`、`StateFlowValueCalledInComposition`。自定义 `Modifier` 保留接收者和调用顺序，检查 `ModifierFactoryUnreferencedReceiver`。按实际容器约束适配窄屏。
- **资源与平台 lint**。核对 `StringFormatInvalid`、`StringFormatMatches` 的位置、数量和实参类型。机器日志使用 `Locale.ROOT`，界面使用 `stringResource`。按 `minSdk=26` 检查 `NewApi`，本地书签写入使用 `apply()` 或现有 KTX 异步编辑方式。不得为通过 lint 全局关闭规则。
