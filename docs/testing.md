# Testing

## Codex subagents and Android Swarm

Read-only inspection reuses the provider-history reader after validating the requested host, recorded parent and full descendant chain. Rust regressions reject unrelated, missing and cyclic ancestry and preserve the parent record. `WorkspaceRefinementPresentationTest.completedSubagentOpensReadonlyRecordsAndRefreshDoesNotChangeItsParent` covers the folded completion count, leaf click, recent-history display, refresh and return to the parent with synthetic data. Its source compilation and actual device execution are separate checks; no physical-handset run is claimed for Alpha 85.

Provider tests verify metadata-only descendant discovery across active/archived pages, parent-first ordering, ancestry isolation, bounded rollout outcomes, runtime flags and read failures. The private host-owner regression also carries a child through the actual discovery bridge while preserving the parent target and exactly-once prompt forwarding. Rust checks runtime precedence, unloaded workers, saved parent/child/grandchild edges and stale-state removal. Android keeps the associated-task list flat. The Codex Swarm panel consumes native descendants from the current session snapshot, keyed by thread ID. Delegated Kite sessions remain in associated tasks. Only Antigravity uses the polled message board. Real provider metadata checks start no model turn. Android device rendering and macOS validation are recorded separately from compilation in the [acceptance record](product/2026-11-04/codex-subagents/acceptance.md).

The Android presentation workflow runs `AssociatedTaskPresentationTest.chatHeaderLeavesRoomForTheTitleAndOpensNativeCodexSwarm` with `qa_native_history=true` on an isolated emulator with no saved hosts. It exercises the actual chat header, the full-title dialog, native member counts, read-only inspection and provider changes. `SwarmPresentationTest` covers duplicate nicknames, nested descendants, unavailable status and disconnection. `SwarmPanelPresentationTest` checks Antigravity board navigation and recovery.

## Android chat presentation

- `WorkspaceRefinementPresentationTest.wideTableOpensScrollableViewerWithoutLosingOtherMarkdown` opens a 40-row GFM table, reaches the last row and column, checks alignment and returns to the surrounding Markdown. Small tables retain their native row spans. The full-size viewer shares the existing cell spans, fixes the header, and pins the first column if it uses at most 38% of the viewport.
- `WorkspaceRefinementPresentationTest.mcpToolCardUsesTheOperationAndKeepsTheOriginalFailureInDetails` checks compact tool labels and the original call details. The Rust test `antigravity_mcp_titles_do_not_publish_raw_arguments_as_activity` covers both observed Antigravity ACP call-title formats and a generic result title.

## Structured report presentation

`Message::presentation` exposes the Markdown body of a complete `status` / `summary_markdown` / `deliverables` / `risks` / `followups` report while retaining the original JSON and message identity in history and caches. Domain regressions cover escaped newlines, headings/links, saved history, cache restoration and strict non-report fallbacks. The FFI regression checks the exact text delivered to native Markdown. This is a client-side fix: install Alpha 77+ for existing saved messages to gain the presentation without rerunning the job. An opt-in `existing_transcript_report_reaches_presentation_without_editing_source` test accepts `KITE_REPORT_HISTORY_FIXTURE` and verifies an authorized real transcript without copying conversation content into the repository.

## Nested Codex session identity

Managed Codex discovery checks the pane's live owner and loaded threads before publishing a chat reference. A separate `codex exec` may inherit Herdr hook variables, but its report cannot redirect the parent's history or input. Provider regressions cover valid thread changes, independent child panes, ambiguous/unavailable owners and external terminals. The host test uses a real private WebSocket owner and registry with a stale child report, keeps client stdin open, and verifies the parent identity, unchanged terminal, exactly-once forwarding and read-only owner requests. No model turn is sent.

## Codex terminal failures

Provider projection tests preserve `task_complete.error` in paged conversation history, carry only an outcome flag in notification controls, and rebuild the old cache that discarded failures. Rust regressions cover failed versus successful completion, stable per-turn error identity and source ordering, serialization/backfill, and failure notification deduplication after restart. Historical errors use a separate message kind across the native boundary. Android timeline tests keep them outside collapsed tool groups; `WorkspaceRefinementPresentationTest.historicalTurnErrorsShowTheCauseAndRecoveryHint` renders the actual capacity error, recovery hint and missing-details fallback using synthetic data. No model turn is required.

## Explicit Skills

Skill instruction history is projected into read-only `SkillContext` blocks. Rust regressions cover complete and multiple envelopes, CRLF, untouched source/cache records, assistant text, malformed/quoted examples and ordinary `$name` prompts. Mixed provider content retains adjacent user text and attachments in order. FFI verifies the exact name/path/Markdown fields exposed to native clients. `SkillPresentationTest` distinguishes pure context from mixed user messages; `SkillPickerPresentationTest.transcriptSkillCardsFoldIndependentlyAndKeepTheUsersOwnTextVisible` exercises default folding, source/Markdown display and independent expansion using synthetic data. Device execution and physical-handset acceptance are recorded separately.

Main chat and related-task history both call `ChatEntryContent` for the complete row. `WorkspaceRefinementPresentationTest.subagentHistorySharesGlobalInstructionsSkillCardsAndMessageBubblesWithMainChat` renders the same fixture through the shared main row and the real read-only inspector, checks the compact global-instruction notice and Skill card, and expands the child Skill without exposing raw global instructions. Read-only histories supply disabled desktop capabilities and their own attachment callbacks.

Rust composer regressions verify cwd-scoped enabled catalogs, duplicate removal, descriptions and partial failures, interface display metadata and legacy summary fallback, friendly-name ordering, draft cancellation/refresh/success behavior, native skill references alongside attachments, and unchanged plain-text input. Display metadata never replaces the machine name or path sent to Codex. Core tests reject stale skill publications across hosts and provider threads and restore the original session's draft. `SkillPresentationTest` (Android), `SkillSlashMenuTests` (macOS), and `Kite.LogicTests` (Windows) check friendly titles/summaries, `/` slash trigger boundaries (rejecting paths, URLs, inline slashes, and active selections), trigger cleanup preserving surrounding text and caret position, ranked filtering, wrap-around highlight navigation, and fallback for absent/blank fields. `SkillPickerPresentationTest` and `SkillSlashMenuTests` exercise inline `/` invocation, live filtering, keyboard arrow/Enter/Esc handling, auto-collapse on selection, in-input-box removable skill chips, and distinct empty/loading/error states without sending a model turn. Native test source compilation and device execution are separate checks.

## Agent notifications

Rust notification tests cover transition provenance, fast Codex turns, persistence/deduplication, cursors, private token rotation/revocation and independent storage failures. Backend tests check lifecycle fact privacy and bounded FCM responses/retry without network calls. `AgentNotificationTest` uses the real Android NotificationManager and requires granted POST_NOTIFICATIONS; cancellation assertions await Android's asynchronous propagation. `LiveAgentNotificationTest` is opt-in (`qa_notifications=true`) and guarded to the owned emulator SSH profile and exact Alpha 28 QA cwd. It creates one disposable Codex conversation and one tool-free turn, checks a durable completion event, actual system posting and PendingIntent return, then prepares an existing event for an external cold-start tap. Remove temporary authorization and only those owned resources afterward.

The exact public-APK results and the distinction between connected notifications, cold-start navigation and actual FCM process-reclamation delivery are recorded in [Alpha 28 acceptance](product/2026-11-01/agent-notifications/acceptance.md). Full system-push acceptance requires a real configured project/device, not an injected callback.

## Chat allowance and input refinements

`ChatTailMarginTest` checks native scroll thresholds. Rust `usage` tests cover provider facts, missing data, account/notification races and stale results. `WorkspaceRefinementPresentationTest` renders synthetic allowance cards and checks the real workspace's scroll affordance, editor bounds and native text changes; its history case requires `qa_native_history=true`, injects only a native display mirror and restores it from Rust afterward.

`LiveQuotaAndDesktopTest` is opt-in (`qa_live_quota=true`). It requires the owned `10.0.2.2:22223` / Sunshine `48200` profile and a cwd under `/home/wenshiqi/.cache/kite-alpha20-qa-20261101/`. It creates an owned empty Codex session, reads quota, checks model-picker placement and stops desktop setup from the workspace menu while retaining chat. Set `qa_video_required=true` only with an isolated paired Sunshine fixture to additionally require actual frames. Records distinguish setup cancellation from active-video acceptance. No model turn is submitted. The guarded `qa_phase=public-key` phase exports only the validation device's public key; temporary authorization stays outside the repository and is removed afterward.

## Sustained video and continuous input

`StreamingCadenceTest` is opt-in (`qa_stream_perf=true`, `qa_seconds=12`, range 10–30). It requires the owned `10.0.2.2:22223` / Sunshine `48200` host and an isolated 1920×1080 moving scene. It requires actual presented frames, warms the decoder, samples receive/render counters across fresh core statistics, and records UI-frame cadence plus available decoder metrics. It then sends a 60-sample continuous fullscreen pointer sweep through VideoSurface → DesktopInput → JNI; compare the independently recorded host motion count and span to detect delivery delayed until gesture end. It submits no model prompt and closes its desktop on success. Keep fixture routing, scene, public APKs and warmup identical for A/B results; the old APK has no new decoder metrics. Test View dispatch and host arrival timing are not physical finger-to-photon latency. See [performance acceptance](product/2026-11-01/streaming-performance/acceptance.md).

## New sessions and interrupted desktops

`NewSessionRegressionTest` is opt-in (`qa_new_session=true`) and requires the owned QA host plus the exact owned Alpha 24 project path. Baseline mode sends no prompt; final mode creates two disposable Codex sessions, sends one tool-free marker prompt, checks the first reply and retained history after reconnect, and detects false sync failures, automatic terminal presentation and cross-session content bleed. It writes owned session IDs privately for precise cleanup.

`DesktopRecoveryTest` is opt-in (`qa_desktop_recovery=true`) on the same isolated host/Sunshine port guard. It requires three actual 1080p video cycles, a usable idle/reconnect presentation, and an explicit failed state after a controller stops only the owned Sunshine instance. Production desktop services must not be targeted. See [acceptance](product/2026-11-01/new-session-and-recovery/acceptance.md).

`AudioStreamTest` is opt-in (`qa_audio_stream=true`) with the same guarded QA host. It requires an isolated PulseAudio server and a non-silent synthetic test signal, then checks real Opus decoding, AudioTrack playback-head progress, menu mute/resume, transient focus loss/return and audio-thread release across three 1080p stream cycles. It does not record microphone or system audio and does not prove physical speaker/Bluetooth audibility or WAN A/V synchronization. The private audio server and tone generator are cleaned up separately from user audio services.

## Linux status UI

The client is native Rust/GTK 3. With Bun, Xvfb and a session D-Bus:

```sh
cargo test -p kite-desktop -p kite-app --features kite-app/host-node --locked
cargo build -p kite-node -p kite-desktop --locked
bun test packages/linux-host/test
xvfb-run -a dbus-run-session -- bun run packages/linux-host/test/qa/native-panel.ts
```

The native probe checks actual GTK rendering, a valid screenshot, single-instance activation, D-Bus actions and clean exit against an isolated CLI fixture. Rust presentation tests cover command deduplication, retained failures, timeout state and deferred upgrades. Installation tests cover native binary installation, custom sockets, preserved preferences and interrupted handover. The server X11 probe separately verifies pixels, Unicode input/keymap restoration and standard MCP images. These checks never query real user sessions or stop real Herdr/Sunshine services.

For live upgrades, a **real systemd user manager** is required:

```sh
cargo build -p kite-node --locked
bun run packages/linux-host/test/qa/live-upgrade.ts --binary target/debug/kite-node --evidence /owned/output/live-upgrade.json
```

This probe installs into a temporary user tree, routes manager operations only to uniquely named `kite-qa-upgrade-*` socket/service units and uses the actual installer and generated units. It continuously verifies duplex framed data across an executable replacement, a blocked exactly-once write, the same controlled detached agent PID/heartbeat, new connections on the new generation, old-generation drain, incompatible/broken candidates, corrupt persistent state, MAINPID notification failure/rollback, replacement adoption and automatic recovery after its death while old streams remain open, a notification transition without duplicate writers and concurrent push-registration retention. The interpreter supplies only owned notification facts; no real model, catalogue, FCM credentials, Herdr or Sunshine service is used. All owned processes/units are removed. CI runs it only when a user manager is available and explicitly reports a skip otherwise. This is transport/control acceptance, not actual mobile video, physical network latency or real-model generation acceptance.

The resident-memory kernel probe uses a small owned Rust allocation peer, so its 64 MiB test limit measures native allocations rather than an interpreter's baseline:

```sh
cargo build -p kite-node --example resource_probe --locked
bun run packages/platform/test/qa/resource-budget.ts
```

It verifies cache exclusion, safe cache reclamation, a charged resident allocation and an OOM only in its disposable transient cgroup. It never changes the production agent budget.

## Offline checks

Agent docs/desktop acceptance uses an owned Node and X11 fixture:

```sh
cargo build -p kite-node --locked
xvfb-run -a dbus-run-session -- bun run packages/linux-host/test/qa/agent-desktop.ts --binary target/debug/kite-node
bun run packages/linux-host/test/qa/docs-budget.ts --binary target/debug/kite-node
bun run packages/linux-host/test/qa/skill-consumers.ts --binary target/debug/kite-node --dsh-source /path/to/installed/deepseek-harness
```

The desktop fixture receives actual mouse, key/chord and UTF-8 events, including the maximum documented text size; screenshots verify PNG bytes, crop origin, private permissions, image blocks and conditional omission. Its process identity/focus is checked before input, it records only counters and known-text hashes, and it never uses real catalogue facts. Run it on a real desktop only through that desktop's launch environment and keep interaction confined to the owned window. The live-upgrade probe additionally checks managed-skill installation and preservation of user edits. Documentation tests cover missing-node access, multi-topic cache invalidation and fresh-context refetch; no global read marker is permitted.

Token budgets use pinned `js-tiktoken` reference encodings (`packages/linux-host/package.json` and `bun.lock`). They report bytes, common first-load paths, unchanged responses and MCP schemas separately; they do not claim native Claude/DeepSeek token accounting or include image/reasoning costs. Consumer-loader tests use installed Codex/DeepSeek Harness metadata APIs without a model turn or harness config edits; missing optional installations are not evidence of live-model compatibility. Claude's common Agent Skills/MCP contract is separately documented.

The domain and foundation suites use in-process SSH / HTTP fixtures and do not require an external host:

```bash
cargo test --workspace --locked
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo fmt --all --check
bun install --frozen-lockfile
python3 -m unittest -v scripts/test_pr_review_gate.py scripts/test_pr_review_plan.py
./android/gradlew -p android :app:assembleDebug :app:lintDebug :app:testDebugUnitTest
```

Android JVM tests now cover the pure source-to-viewport transform, inverse touch mapping, letterbox rejection, pinch focus, pan limits and orientation preservation. CI runs `:app:testReleaseUnitTest` with Release assembly and lint. A future `NO-SOURCE` result must not be counted as a passing test suite.

Fullscreen pointer regressions are recorded in the [Alpha 14 acceptance](product/2026-10-31/virtual-pointer/acceptance.md). `DesktopPointerTest` checks the shared hotspot under zoom/pan, source and viewport edges, source-resolution changes and target clearing. `NativePresentationTest` draws the actual cursor view. `LiveVirtualMouseTest` is explicitly opt-in (`qa_live=true`, `qa_session=kite-qa-history-...`) and rejects a host other than `10.0.2.2:22223` / Sunshine `48200`; compare its exported source coordinates with the isolated host's button, release and wheel log. Refresh accessibility bounds after moving the control so the test cannot tap an obsolete button location.

The [Alpha 15 acceptance](product/2026-10-31/compact-mouse-and-hosts/acceptance.md) adds `ControlsPresentationTest` for real wheel tap/drag/cancel gestures, press state, feedback requests and host-card affordances. `WheelDetentsTest` checks accumulation, reversal, cancellation reset and rate limiting. The guarded live test also verifies upper/lower wheel taps and actual compact-control dimensions. Platform vibrator-manager history can confirm real system haptic dispatch; callback assertions and emulator motor emulation are not physical-phone tactile acceptance.

## Desktop acceptance

A host check, a listening Sunshine service or receipt of encoded packets is insufficient. Validate all of these on the same build and host:

- The existing device SSH key (`ssh-ed25519`), host records, pinned SSH host keys (`trusted_keys`), `device_id` and Sunshine pairing survive upgrade.
- SSH and the Kite Node terminal bridge stay available after the initial check.
- Pairing succeeds, and the saved client identity is reused on reopen.
- MediaCodec actually presents frames, with source and video dimensions recorded.
- Phone rotation preserves the source resolution and aspect ratio.
- View-only mode sends no input; takeover clicks, scrolling, keys and UTF-8 text reach a controlled host window.
- A host-side response is visible in the returned video, not just in an input-send result.
- Closing the desktop retains SSH; background and foreground transitions pause and resume video correctly.
- Disconnects and repeated connection failures do not crash the foreground service.

The earlier desktop baseline used an ARM64 Android API 36 emulator, a Linux X11 desktop and Sunshine v2026.914.233613 over LAN. A 1920×1080 source was decoded at 1920×1080, with a 60fps request; the host refreshed at 50Hz and a SurfaceFlinger sample showed approximately 50 presented frames per second. This is a historical emulator measurement, not a fresh Alpha 11 frame-rate result or physical-phone/WAN acceptance. Source changes, build checks, host state and user-perceived latency are separate evidence. The later Alpha 11 interaction and released-APK checks are recorded below.

## Chat and desktop workspace acceptance

Android Alpha 2 was exercised on the same API 36 ARM64 emulator and real Linux SSH, terminal and Sunshine services. A clearly labelled Claude-format test process supplied deterministic history, approval choices and heartbeats; no model was invoked and no example tool command was executed. Checks cover:

- Structured messages, tool cards and UTF-8 prompt submission through the selected terminal.
- Allow / reject choices sent once, with stale session / state / prompt rejection in Rust tests.
- Floating-window movement, edge docking, portrait split and landscape watch / takeover.
- A host click during takeover while agent heartbeats continue.
- Explicit process pause while video continues; app restart followed by identity-checked resume.
- Remote Unicode entry, trackpad movement and Android PiP return.

This validates the client transport and product flows with controlled data. It does not establish real-model completion, voice-recognition quality, physical-phone latency or WAN performance. See the [product acceptance record](product/2026-10-29/acceptance.md) for the recorded result and screenshots.

## Alpha 5 phone feedback regression

The phone usability fixes have dedicated source-pixel viewport tests, plus real emulator gestures injected through the independent `ui-probe` package. Runtime acceptance checks operation-mode pinch without host click / wheel events, click targeting after zoom + pan, trackpad right-click / scroll, orientation controls with system auto-rotation off, automatic default-agent preparation and same-session reconnect, connection failures, terminal keys and PiP decoder reuse. See the [phone feedback record](product/2026-10-29/phone-fixes.md).

The Kite terminal SSH fixture also checks workspace creation followed by `agent.start` in the returned public pane, preservation of project-directory text and reporting a failed create once without starting an agent. Provider `interactive_ready` is a **managed-launch** flag; it is not a gate for agents started directly in Herdr Core.

## Alpha 11 hybrid input and clipboard

The [Alpha 11 acceptance record](product/2026-10-30/hybrid-input/acceptance.md) covers one-switch automatic text clipboard sharing, direct touch combined with held virtual mouse buttons, wheel events, zoomed source-pixel targeting, sidebar dismissal and richer Markdown control labels. The herdr-core restoration experiment is [recorded separately](product/2026-10-30/herdr-core-migration.md); it does not establish a production migration or desktop-client completion.

This delivery passed 60 Rust tests, 10 host-adapter tests, 4 publisher tests, 13 Android JVM tests and 6 native API 36 tests. The [23 recorded runtime cases](product/2026-10-30/hybrid-input/results.json) include checks on the exact public Release APK, with [source/checksum/CI evidence](product/2026-10-30/hybrid-input/published-release.json). Its emulator update retained SSH identity, desktop pairing and the clipboard preference; the released bytes passed automatic clipboard sharing in both directions. Alpha 11 physical-phone responsiveness and WAN performance remain pending.

## Optional integration tools

| Tool | Scope |
| --- | --- |
| `crates/kite-app/examples/desktop_probe.rs` | Real SSH, Kite Node terminal bridge, pairing and encoded transport; no decoder assertion |
| `crates/kite-app/examples/product_agent_fixture.py` | Controlled Claude-format transcript, choices and process-heartbeat fixture; no model or command execution |
| `crates/kite-app/examples/desktop_fixture.py` | Linux GTK3 animated target; records input counters and one exact test-text match |
| `android/ui-probe` | Independent test-only accessibility package for entering Unicode in the app's text composer |

The host fixture is not a product runtime dependency. It restores the prior focus on exit and does not change the display mode. Input testing must target that live fixture. Remove temporary SSH authorizations and test helper apps afterward; keep the user's desktop session and normal Sunshine service.

A screenshot-based click round trip includes input-dispatch and screenshot overhead. Do not report it as a pure touch-to-photon latency measurement. Likewise, a requested 60fps mode is not proof of sustained 60fps presentation.

## Compact controls and paged history

Alpha 12 adds tests for fixed-window IME batching, Unicode deletion/chunking, portrait geometry budgets, zoomed one-finger panning, IME composition/key ordering, history cursor traversal and invalidation, cross-page tool merging, bounded bidirectional windows and non-destructive host saving. Chat grouping keys use a separate content revision; video telemetry does not invalidate them.

The opt-in `LiveDesktopInputTest` verifies the real IME → 200 ms scheduler → JNI → Sunshine path against an isolated GTK fixture. It skips unless explicitly enabled with `qa_live=true` and an owned `qa_session`. Its fixed host/port guards must not be relaxed to target a production desktop. Keep its authorization and fixture data outside the repository, remove only owned test records, and retain existing host services and phone keys.

Controlled runtime evidence is recorded separately from host/JVM checks. Android API 36 emulator behavior does not establish physical-phone latency or WAN acceptance.

The completed [Alpha 12 acceptance](product/2026-10-31/compact-controls/acceptance.md) links native screenshots, the public APK checksum, passing CI runs, in-place install/retention checks and owned-resource cleanup.


## Complete conversations and local rendering

The [Alpha 13 revision](product/2026-10-31/complete-transcript/acceptance.md) replaces UI-driven history pagination with independent full synchronization, complete per-session caches and versioned message edits. Native tests use 10,000 records and a 3MiB tool result, inspect actual rich-text view allocation and verify that telemetry does not replace message objects. The owned-source-unavailable check verifies local scrolling after a fresh cache reopen; the append check compares visible message text and pixel bounds. Large tool details use bounded virtual text chunks.

The optional long-transcript test accepts qa_live, a strictly owned qa_session and qa_records (10000 by default). Never point these opt-in tests at a user's desktop. They do not establish physical-phone/WAN performance.


## Session activity and generated images

`SessionStatusTest` covers list labels and disconnected-state precedence. Rust session tests cover attention after completion, active requests, pause/start priority and failures. Host adapter tests cover native hosted/extension image records, large-result projection, byte-exact download, malformed/oversized images, cache repair and archived live sessions. The PR build also compiles debug Android instrumentation sources.

`SessionImagesPresentationTest` uses an owned synthetic PNG and a native overlay to check offline image-cache reuse, explicit status badges, preview and expansion/dismissal. It submits no model turn and needs no host. Its device execution is separate from CI compilation. A controlled real Codex generation and local history/image round trip are recorded in [session/image acceptance](product/2026-11-01/session-images/acceptance.md).


## Public commentary and reset cards

`ChatTimelineTest` and `ChatTimelineStateTest` now require non-tool assistant text to remain outside collapsed tool groups. The incremental case first shows commentary, appends a tool, updates history and resets the mirror; the text remains a Message row throughout. `CreditExpiryTest` covers countdown boundaries. Rust `usage` tests cover authoritative reset-card counts, complete/partial/absent expiration details, duplicate/redeemed rows, rolling updates, stale data and account switches.

`WorkspaceRefinementPresentationTest` adds native cases for visible public commentary beside collapsed tools, card counts/countdowns and unavailable expiry. These cases are compiled in PR CI; device execution is separate. [Finding and acceptance scope](product/2026-11-01/readable-progress-and-cards/acceptance.md).


## Pending questions and latest navigation

`ResponsePresentationTest` requires question/approval attention to override thinking/tool/responding presentation and restores the actual phase after resolution. Native presentation adds the explicit waiting label. `ChatTailMarginTest` uses 240/96 dp thresholds and replays tall historical user answers, negative scroll deltas, real tail/spacer bounds, added footer rows, growing replies, invalid layouts and transient cannot-scroll flags. Once visible, the button can hide only on a measured tail inside the buffer or an explicit reset. The guarded native drag uses the enlarged show threshold. [Finding and acceptance scope](product/2026-11-01/question-wait-and-tail/acceptance.md).


## Attachment previews and CJK Markdown

`MarkdownNormalizationTest` covers CJK closing punctuation before adjacent text and preserves code/escapes/destinations. `NativePresentationTest` checks actual Markwon strong spans and literal code for this boundary. `AttachmentPreviewTest` covers image/audio/text selection, media time labels, UTF BOM and bounded text reading. Rust SSH fixtures exercise attachment frames and name/size/checksum failures. Host adapter tests reject traversal, symlink and FIFO paths and retain exact bytes. The owned live-upgrade heartbeat writer uses atomic replacement to eliminate its empty-read race. [Acceptance boundaries](product/2026-11-01/attachment-preview-and-markdown/acceptance.md).

## Bun adapters and native Linux UI

See [Bun server development](development/bun-server.md) for the strict typecheck, lint, fixture tests and owned X11 native panel probe. The old Python GUI probes are replaced by `scripts/native-desktop-probe.ts`; all client UI code is native.

## Streaming chat stability

`NativePresentationTest.responsePhaseChangesKeepTheSameSelectableMarkdown` retains the native text object across phase changes and completion of an already displayed strong span, while unfinished final markers still follow CommonMark. `WorkspaceRefinementPresentationTest.streamingRepliesRetainTheirViewAndFollowOnlyWhileReadingTheTail` uses the production tail follower with synthetic long replies. It awaits each of 24 actual Android draws and measured text heights, checks native-view retention and absence of hidden/zero-height draws, preserves a reader's history position, resumes explicit tail following and handles completion with a shorter reply and removed feedback. These are local native presentation checks; physical-handset flicker remains separate acceptance.

The [dropdown and chat list regressions](product/2026-11-24/android-list-stability/acceptance.md) retain an open permission menu when settings are inserted before it, preserve a model popup's identity and bounds during chat updates, and verify a bounded pool of native Markdown views during local scrolling. Native recycling checks remove old selection and attachment actions without discarding unchanged rendered text. The viewport fixture also combines resizing with appended/removed rows and checks the tail on every draw. The continuously animated streaming fixture awaits rendered content and geometry instead of global UI idleness.

## Long-transcript performance benchmarks

按[长对话共同规则](spec/client-and-media.md#411-长对话职责与版本)验收。下表给出跨端目标，当前实现覆盖、边界用例和 Android 分工见[长对话验收矩阵](testing/long-transcript.md)。上文 Alpha 12/13 的记录仅描述当时版本，当前打开会话与用户翻页遵循[分页规则](spec/sessions-and-providers.md#63-完整会话与界面稳定性rfc-0013)。

### 离线运行

使用 `SplitMix64` 和固定种子 `0x4B49544520260001`。生成器须在同一实现内重复生成相同 ID、内容与顺序。样本混合用户提问、连续工具调用、助手中间与正式回复、CJK、标题、列表、围栏代码、GFM 表格和周期性错误。Rust 按逻辑 `items` 计数，一次工具调用及其结果可占多条 JSONL。原生按折叠后正文 `rows` 计数，不含加载按钮、错误提示栏、审批与底部占位。各端数据分布可对照，不要求 Rust 与原生夹具逐字相同。原生流式基准使用与 macOS 夹具相同的 BMP 字符和 LF 换行，Unicode 组合字符及代理对另作正确性回归。

以下命令从仓库根目录运行。依赖与工具链提前备齐，基准不连接真实主机、不调用模型、不读取用户历史。Rust 仅使用进程内回环 SSH 夹具。macOS 需要 Xcode、XcodeGen 和可运行 AppKit 的会话。Android 工具链见[构建说明](development.md#android)。

```bash
cargo test --locked --offline -p kite-app --test long_transcript_perf -- --nocapture

macos/scripts/test.sh -only-testing:KiteTests/LongTranscriptBenchmarkTests \
  -only-testing:KiteTests/ChatTranscriptTests \
  -only-testing:KiteTests/ChatMarkdownStreamingTests \
  -only-testing:KiteTests/ChatTranscriptLayoutEngineTests \
  -only-testing:KiteTests/ChatTranscriptViewportTests \
  -only-testing:KiteTests/ChatTurnNavigationAndFindTests

./android/gradlew -p android :app:testReleaseUnitTest :app:compileDebugAndroidTestKotlin :app:lintRelease --console=plain
```

### 场景与指标

统一记录格式为 `[KITE-BENCH] scenario=<name> platform=<platform> scope=<scope> key=value ...`，每次测量输出一行。`scope=core` 为 Rust，`scope=jvm` 为 Android 宿主逻辑，`scope=native` 为实际平台视图。记录提交、构建变体、设备或宿主、窗口尺寸、缩放、种子、预热和缓存状态，按相同条件做前后对照。夹具生成在计时外，Rust 解析用例单独报告 `gen_ms`。用单调时钟计毫秒，`p50_ms` / `p95_ms` 取升序样本第 `ceil(p × n)` 个值。无样本或平台不可测的字段省略，不填零。断言失败时必须保留失败结果，不能仅依据耗时判定通过。

| `scenario` | 计时范围与正确性断言 | 主要字段 |
| --- | --- | --- |
| `parse_and_merge` | Rust 分别解析 5,000 和 20,000 个 Item，按 2,000 一页解析、以 16 个重叠项合并、执行 `Item::presentation()`，另测整份解析。核对 ID、角色、顺序和工具完成态 | `items`、`bytes`、`gen_ms`、`paged_total_ms`、`page_p50_ms`、`page_p95_ms`、`merge_ms`、`presentation_ms`、`single_shot_ms` |
| `app_core_20k_e2e` | Rust `AppCore` 打开最近 2,000 项并向前补齐 9 页，每页为一次 `(0,0)` 编辑。随后提交 200 次流式更新，首步插入、其余原位替换同一尾项。核对当前版本无编辑、旧版本超出日志后 `reset` 及完整尾文 | `items`、`pages`（实际服务次数）、`initial_open_ms`、`prepend_total_ms`、`prepend_p50_ms`、`prepend_p95_ms`、`stream_steps`、`stream_total_ms`、`stream_p50_ms`、`stream_p95_ms`、`stream_max_ms` |
| `stress_20k_open_and_timeline` | 先测投影到恰好 20,000 行，再测挂载到尾行可见且底部稳定。断言离屏行按需创建，记录出现过的不同正文行数 | `items`、`rows`、`timeline_ms`、`open_ms`、`appeared`、`rss_mib` |
| `history_prepend_5k_anchor` | 从末尾 300 行开始，10 批各前插 470 行至 5,000 行，末批移除加载按钮。每批从应用页面到锚点稳定，核对同 ID、零漂移、未回底，`total_ms` 只累加各批耗时。另测合并到旧组且行数不变 | `rows`、`batches`、`p50_ms`、`p95_ms`、`total_ms`、`max_drift_px`、`rss_mib` |
| `streaming_6k_markdown_growth` | 用 `seed XOR 0x53545245414D` 生成约 6,000 字符的多节回复，按 `ceil(chars × step / 150)` 给出 150 个累积前缀。分测规范化与解析、布局，核对前缀复用、等价定稿零重解析和全文等价性 | `chunks`、`chars`、`sections`、`parse_p50_ms`、`parse_p95_ms`、`layout_p50_ms`、`layout_p95_ms`、`final_reparses`、`total_ms`、`rss_mib` |
| `scroll_up_long_transcript` | 从 5,000 行底部上滚 60 步，每步 140 个平台逻辑单位，测滚动与布局，检查可见行挂载、无空洞、离开跟随态。统计超过 16.7 ms 的步骤 | `rows`、`steps`、`appeared`、`p50_ms`、`p95_ms`、`over_budget_steps`、`rss_mib` |
| `find_long_transcript` | 20,000 行中插入唯一测试词到两条正文及同组两个 call。`Include Tools` 关、开分别测 20 次完整扫描，计时不含输入防抖和滚动。按行分别命中 2、3 行，按出现次数为 2、4 次。另测取消、被动零跳转与边界合并 | `rows`、`queries`、`include_tools`、`matched_rows`、`matches`、`p50_ms`、`p95_ms`、`passive_jumps` |

`scope=jvm` 可跑相同数据规模的时间线、头插定位模型、Markdown 切分/纯解析、滚动定位模型和查找。标明 `stage` 与实际计时对象，模型结果单列为 `anchor_errors`、`lookup_p95_ms`、`split_p95_ms` 等。不得以 JVM 结果填报原生 `open_ms`、`max_drift_px`、`appeared`、布局或渲染指标。`:app:compileDebugAndroidTestKotlin` 只验证编译。原生锚点与文本选择需另跑设备或平台 UI 用例，`NO-SOURCE` 或跳过用例不算通过。

### 既有记录与 HUD

- [Rust 夹具](../crates/kite-app/tests/long_transcript_perf.rs) 在 `36c40fdd` 输出 `[KITE-RUST-BENCH]`。汇总时映射为 `[KITE-BENCH]`、`platform=rust`、`scope=core`，保留原日志。`pages` 不等于逻辑页数时按每次实际收到的编辑验收。
- [macOS XCTest](../macos/Tests/LongTranscriptBenchmarkTests.swift) 已输出全部五个原生场景（含 `find_long_transcript`），按 `platform=macos scope=native`、`rss_mib`、独立 `parse`/`layout` 分位数、`final_reparses`、`over_budget_steps` 与 `max_drift_px` 记录；列表窗口为 1100 × 900 pt，流式正文宽 620 pt。早期 `36c40fdd` 记录中的 `rss_mb` 实为 MiB、`frame_*_ms` 为解析与布局之和、`dropped` 为超预算步骤数，历史对比时不得混同。
- [Android JVM 基准](../android/app/src/test/java/io/github/wenshiqi0/kite/ui/LongTranscriptBenchmarkTest.kt) 输出全部五个 `platform=android scope=jvm` 场景（`timeline_ms`、`anchor_errors`、`split_p50_ms`/`parse_p50_ms`/`final_reparses`、`find_long_transcript`）；[Android 设备基准](../android/app/src/androidTest/java/io/github/wenshiqi0/kite/ChatNavigationPresentationTest.kt) 提供独立隔离的 `platform=android scope=native` 绘制与像素零漂移用例。
- [macOS HUD](../macos/Kite/UI/ChatPerformanceHUD.swift) 用 `⌥⌘P` 切换。用可计数的时钟、采样源与回调测试关闭、开启、关闭和退出页面。关闭时专用读钟、注册、分发和采集次数增量均为零。启用时验证最近 120 个布局样本的 P50/P95、`Over`（耗时大于 16.7 ms）、`Rows`、实测高度缓存覆盖率与可用的进程 RSS。帧时间戳另设窗口。只有帧源时才展示对应帧率，布局、滚动步骤和视频帧均不得充当聊天渲染帧。Android 若只取得堆占用，应标为 `heap_mib`。
