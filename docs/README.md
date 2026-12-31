# Documentation

- [macOS client](macos.md): native workspace, LAN host names, desktop input, build and validation scope.

- [Host setup](backend-setup.md): SSH, Herdr Core, Sunshine, pairing and troubleshooting.
- [Proactive schedule](proactive.md) for opt-in follow-up after Outline Auto-Dream.
- [Desktop client and host](desktop.md): dual roles, connections to other machines and independent local-service lifetime; current delivery and pending client acceptance.
- [Linux desktop host](linux-desktop.md): install Kite Node, its native panel and taskbar status, reuse services and expose MCP queries.
- [Docker server deployment](docker-host.md): complete desktop image, remote deployment, persistent identity and operation.
- [Plan allowance](account-usage.md): view real Codex account windows and reset times from the left-hand model picker.
- [Implementation status and next stages](implementation-plan.md): delivered Android features, Herdr Core rollout, desktop nodes and multi-machine MCP.
- [Development](development.md): source layout, Android / iOS builds and generated bindings.
- [Testing](testing.md): offline checks, integration fixtures and acceptance boundaries.
- [Chat Panel ordering and synchronization](spec/chat-panel.md) and [cross-client regression cases](testing/long-transcript.md#消息顺序与同步).
- [PR independent review and quota control](pr-review-loop.md): `gpt-6.3-astra` (`medium`) independent review loop, `pr_review_plan.py` preflight, [reviewer prompt](pr-reviewer.md) and `pr-review-gate` CI contract.
- [Alpha releases](releases.md): CI, stable signing, version tags and GitHub prereleases.
- [Product reference](product/2026-10-29/README.md): original chat / desktop mockups and confirmed interaction rules.
- [Client design guidelines and color palette](spec/client-design.md) shared by Android, iOS, macOS, Windows and Linux.
- [Engineering specification](../SPEC.md): root index, core invariants and links to [modular specs](spec/architecture.md).
- [RFCs](../rfcs/README.md): independent design decisions and implementation scope.
- [Cross-provider collaboration development guide](development/cross-provider-collaboration.md): implementation spec for [RFC 0033](../rfcs/0033-cross-provider-async-session-control.md).

## Delivery and evaluation records

- [DSH conversations and verified provider choices](product/2026-11-02/dsh/acceptance.md): opt-in SDK sessions, real tool/reconnect checks, Android presentation, public Alpha 45 and matching host deployment.
- [Re-signed APK installer test](product/2026-11-01/apk-resign/acceptance.md): long-lived certificate evidence, explicit SDK signing, public-package verification and Android 16 system-installer update.
- [New sessions, desktop audio and recovery](product/2026-11-01/new-session-and-recovery/acceptance.md): clean new-session state, first message/reconnect, sustained Opus/AudioTrack playback, mute/focus, actual video and interrupted-host recovery.
- [Streaming performance](product/2026-11-01/streaming-performance/acceptance.md): continuous pointer delivery, fixed input windows, preserved 1080p, public APK comparison and matching Linux deployment.
- [Chat tail, allowance and desktop disconnect](product/2026-11-01/chat-tail-and-allowance/acceptance.md): scroll margin, compact composer, allowance in the left-hand model picker and explicit media disconnect.
- [Linux taskbar status](product/2026-10-31/linux-taskbar/acceptance.md): resident tray, shared service health, single-window lifecycle, disconnect/timeout recovery and missing-tray behavior.
- [Anchored fullscreen input and Linux node](product/2026-10-31/anchored-input-and-linux-node/acceptance.md): fixed control-relative hotspot, real quiet-window timing, persistent host/panel/MCP and owned provider chat.
- [Attachment-only composer menu](product/2026-10-31/attachments-only-menu/acceptance.md): three resource entries, retained desktop navigation, current skill-picker support and public APK verification.
- [Compact mouse, tactile wheel and simple host cards](product/2026-10-31/compact-mouse-and-hosts/acceptance.md): smaller controls, bidirectional wheel taps, actual system haptic dispatch and connection-only card presentation.
- [Fullscreen virtual pointer](product/2026-10-31/virtual-pointer/acceptance.md): explicit arrow, source-coordinate mouse buttons/wheel, held dragging and real host event comparisons.
- [Complete transcript and dark workspace](product/2026-10-31/complete-transcript/acceptance.md): 10,000-record data/cache checks, real native view counts, independent scrolling and mouse-reference fullscreen.

- [Alpha 12 native controls and history](product/2026-10-31/compact-controls/acceptance.md): collapsible portrait trackpad, compact fullscreen mouse, direct system IME, host cards and paged virtual history; includes published APK verification and retention checks.
- [Accepted compact controls prototype](product/2026-10-30/compact-controls/README.md): archived interactive design reference; native evidence is recorded above.
- [Alpha 11 interaction acceptance](product/2026-10-30/hybrid-input/acceptance.md): automatic text clipboard, hybrid mouse/touch, rich text and sidebar fixes; includes public APK verification and upgrade results.
- [herdr-core restoration evaluation](product/2026-10-30/herdr-core-migration.md): same-thread recovery with the existing provider and after a fresh provider process restart; remaining migration requirements.
- [Alpha 10 installation investigation](product/2026-10-30/install-signatures/acceptance.md): signing checks, emulator update and subsequent user-reported handset installation success.
- [Earlier product acceptance](product/2026-10-30/acceptance.md): Alpha 6 model settings, attachments, approvals and native regression results. Later records are linked from [Testing](testing.md).
