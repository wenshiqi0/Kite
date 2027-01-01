# Kite

A native workspace for local and remote coding agents, built around [Herdr Core](https://herdr.dev/core/). Follow conversations, open a machine's desktop, and operate it when needed.

[Download the latest release](https://github.com/wenshiqi0/Kite/releases/latest) · [Set up your host](docs/backend-setup.md) · [Linux desktop host](docs/linux-desktop.md)

[Build the macOS client](docs/macos.md) — native SwiftUI workspace, shared Rust Core and Apple desktop decoding.

[Windows client and Linux cross-build](docs/windows.md) — native WPF client with remote host management, shared Rust Core and Windows desktop decoding. Windows does not run a local host node.

[Download Windows x64](https://github.com/wenshiqi0/Kite/releases/latest) — unzip the full folder and run `Kite/Kite.exe`.

## What you can do

- Run a Linux host node with a native control panel and taskbar status; agents and host services continue when the panel closes.
- See connection status on simple host cards, connect or enter a workspace, and edit settings separately.
- Set the provider, model, reasoning effort and approval policy for agent-launched standalone sessions. Each client saves its own choices locally and passes them with the next message.
- Follow Claude / Codex conversations and tool calls, send prompts, and respond to supported terminal approval choices.
- Start Antigravity sessions on a configured host, follow tool activity, respond to approvals and resume the same conversation. [Host setup](docs/backend-setup.md#google-antigravity).
- Start Pi sessions (`@earendil-works/pi-coding-agent` via `pi --mode rpc`) on a configured host using Pi's own subscriptions or API keys, with model/thinking selection, images, skills, mid-turn steering, tool approvals and session resume. [Host setup](docs/backend-setup.md#pi).
- View Codex plan allowance, available reset cards and their earliest expiry alongside model and reasoning selection.
- Keep complete synchronized conversation history, continue saved sessions, and archive them while their tasks keep running. See running, waiting-for-answer and attention states directly in the Android session list.
- Read compact, collapsible tool activity while public progress updates and interim conclusions stay visible; answer model questions with choices or text and see live response feedback.
- Choose a Codex model, reasoning effort and available speed, and send images, files and audio attachments. Preview, zoom and save Codex-generated images, with offline access after download. Open image, audio and text attachments in drafts or history.
- Select skills from the composer's plus menu, search their names and descriptions, and remove selected skill chips before sending.
- Keep the live desktop in a draggable window, dock it to the edge, use split view or fullscreen, and continue watching in Android picture-in-picture.
- Switch between Watch and Operate. Zoom and pan, type with the system keyboard, and use a collapsible split-view trackpad or compact fullscreen mouse with a visible arrow pointer. Buttons and scrolling stay aligned as you zoom and pan, with visual and tactile wheel feedback. Pause or resume an agent separately when needed.
- Listen to remote desktop sound, control it with the phone’s media volume, and mute or enable it from the workspace menu.
- Enable automatic text clipboard sharing with one switch in settings, then copy and paste normally between phone and desktop.
- Fit the full desktop to your phone while preserving its source resolution, with responsiveness as the priority.

## Get started

1. Install the client package for your device (Android APK, Apple Silicon Mac DMG, or Windows x64 ZIP) from [Releases](https://github.com/wenshiqi0/Kite/releases/latest).
2. Enable the matching [Linux desktop host](docs/linux-desktop.md) or [Mac local host](docs/macos-host.md) with Herdr Core, Sunshine, and either Tailscale SSH (`sudo tailscale set --ssh` with `"action": "accept"` in your tailnet ACL `ssh` rules) or standard SSH (`sshd`). Its native panel can close while the background node and agents continue.
3. Add your host address, SSH username, and port in Kite and connect. Same-tailnet Tailscale SSH hosts connect keylessly out of the box—no SSH key distribution or host-fingerprint prompts are needed. For LAN IP, `.local`, container/mapped ports, or standard `sshd` hosts, [authorize Kite's device public key](docs/agent/host.md#ssh-device-authorization) and verify the host fingerprint on first connection. Kite reconnects to the host agent automatically, preparing a default Codex session when needed. Additional project sessions are optional.
4. Open the desktop and pair with Sunshine when prompted. Use the fullscreen orientation button even when phone auto-rotation is off.

The Android app currently uses a Chinese interface. Codex is connected and validated; Claude sessions can be saved as pending connections. iOS supports the host connection flow; desktop viewing on iOS is still in progress. Android supports remote desktop sound; host local playback stays enabled. Structured history requires herdr session integration; unsupported transcripts remain available as terminal output. Operate keeps the agent running unless you pause it explicitly.

The [desktop product](docs/desktop.md) targets both client and host roles on Linux and macOS. The Linux package delivers the host node and management panel. The [Mac app](docs/macos.md) provides a native remote workspace and independent local host management. See the [Mac host acceptance boundaries](docs/product/2026-11-03/macos-host/acceptance.md); desktop privacy setup and physical media validation remain separate. Linux client UI is a later stage.

## Documentation

Agent consumers can use `kite docs desktop` for Linux X11 operations or `kite docs` for the short index. CLI, standard MCP and a shared lightweight Skill bundle use the same versioned guides; see [agent integration](docs/agent/harnesses.md). These source features do not imply every published version already contains them.

- [Host setup and troubleshooting](docs/backend-setup.md)
- [Proactive tasks after Outline Auto-Dream](docs/proactive.md)
- [Docker server deployment](docs/docker-host.md)
- [Agent notifications and system push setup](docs/notifications.md)
- [Desktop client and host](docs/desktop.md)
- [Implementation status and next stages](docs/implementation-plan.md)
- [Build and development](docs/development.md)
- [Testing](docs/testing.md)
- [Releases and CI](docs/releases.md)
- [Architecture and engineering specification](SPEC.md) ([modular specs](docs/spec/architecture.md), [RFCs](rfcs/README.md))

## License

[GPL-3.0-only](LICENSE). Third-party notices are in [NOTICE.txt](NOTICE.txt).

Server development uses the [Bun workspace](docs/development/bun-server.md) alongside Rust crates. Linux UI is the native `kite-desktop` Rust/GTK executable; Bun/TypeScript runs only server adapters.
