# Host setup

Codex plan allowance uses the selected conversation’s existing app-server owner. With Codex 0.164.0 and a ChatGPT account, no additional credential or service is needed. API-key-only or unavailable allowance receives an explicit explanation. See [Plan allowance](account-usage.md) for the left-hand model-picker entry and refresh behavior.

Kite connects to the [Linux desktop host node](linux-desktop.md). SSH authenticates the client—using keyless Tailscale SSH (`kite-auth`) by default when available, or falling back automatically to the client's `ssh-ed25519` key with strict host-fingerprint pinning for LAN/non-Tailscale or standard `sshd` hosts—and carries requests into Kite Node, which forwards Herdr API, Codex/Antigravity/Pi chat, sessions/history and attachments. Node installs its matching private adapter as `~/.local/lib/kite/host.js`. Sunshine sends video/input over the private network, with its control requests tunneled over SSH. Codex shares the session's existing private app-server owner. The desktop panel can close while Node and agents continue. No public API port or global Codex daemon change is required.

This guide covers the current Android Alpha's supported host path: **Linux with an active X11 desktop**, with SSH, Herdr Core and Sunshine running as the same user. Automatic capture-size discovery currently requires Linux `/proc`, `ss` and `xrandr`. Wayland, Windows and macOS host discovery are not implemented in this Alpha, even where upstream herdr or Sunshine support them.

Agent completion, attention and question notifications use the matching Node event journal. Background system push additionally requires Firebase/Google Play services and private sender configuration; see [Agent notifications](notifications.md).

For the default Core runtime, see [Herdr Core installation, verification and rollback](herdr-core.md). Use a Node and installer built together.

## First connection from your phone

For Alpha 17+, install and enable the matching [Linux host package](linux-desktop.md) first. Existing host profiles, device SSH keys, pinned SSH host fingerprints (`trusted_keys`), `device_id`, Sunshine pairing and provider records are retained across upgrades. A missing Node is reported explicitly; the APK does not fall back to an earlier adapter.

1. Choose your SSH access mode (Kite handles both automatically):
   - **Tailscale SSH keyless mode (recommended)**: Sign both your phone and the Linux host in to your shared **Tailscale** tailnet, configure your tailnet ACL `ssh` rule with `"action": "accept"` (not `"check"`), and enable Tailscale SSH on the host (`sudo tailscale set --ssh`). You do not need `openssh-server`, `~/.ssh/authorized_keys`, or any port-forwarding ACL toggle.
   - **LAN / non-Tailscale or standard `sshd` fallback**: If the host is reached by LAN IP, `.local`, public/mapped port, or runs standard `openssh-server` without Tailscale SSH, copy the device's SSH public key from Kite's host settings and append it to the [authorization file for that SSH service and login](agent/host.md#ssh-device-authorization).
2. Open **Host settings** (主机设置), choose **Add host** (添加主机), and enter the host address reachable **from the phone** (Tailscale IP / MagicDNS name, or LAN IP / `.local` / mapped host), the SSH port (`22` by default) and your host username. A laptop SSH alias such as `wen.linux` is not automatically available on Android.
3. Choose **Save** (保存) to return to the host cards, then tap the card or **Connect** (连接), or choose **Save and connect** (保存并连接) in the editor. A card shows the host name and actual connection status; **Enter** (进入) returns to a connected workspace and **Retry** (重试) starts another attempt. An unconnected profile is labelled **Unconnected** (未连接), rather than assumed offline. Use the card's separate menu to edit its account, ports and advanced settings. Saving another host does not switch the active connection; changing the active host's connection settings disconnects its old connection. Same-tailnet Tailscale SSH hosts connect directly without a fingerprint prompt; LAN/non-Tailscale or standard `sshd` hosts prompt you to verify the server's SSH host fingerprint on first connection and block automatically if the host key changes later. Connection reasons and protocol details are collapsed in editing or **Connection settings** (连接设置), opened with the gear above the host list. That panel also provides **Copy diagnostics**, without exposing device SSH private keys, Sunshine streaming credentials or passwords.
4. Kite reconnects to the selected agent when available. On an empty host it can create a session using the installed providers. Sign in to Codex on the host before using it.
5. For first-run choices, open **Terminal output** (终端输出) and use its arrow / Enter / Esc controls. A waiting agent may need login, workspace trust or another explicit choice before it can accept chat. Failed starts retain their workspace for inspection; an uncertain start is not replayed automatically.
6. Open the remote desktop and pair with Sunshine. **Watch / Operate** (只看 / 操作) controls whether input reaches the desktop. The agent continues running independently.

## Rich chat requirements and upgrading an existing Alpha host

Install **Codex CLI 0.164.0 or newer** and **Python 3** under the SSH user, and sign in to Codex on the host. [Codex's app-server transport](https://learn.chatgpt.com/docs/app-server) is experimental; Kite currently ships this integration as Alpha. The host adapter uses the documented Unix WebSocket transport through SSH. Socket directories are private to the host user, and no API key or authentication token is copied to the phone.

Kite creates Core terminals for new Codex sessions. Reopen saved sessions using their original Kite IDs. Follow the [Core migration guide](herdr-core.md) before switching an existing host.

The chat composer reads the real `model/list` catalog and shows each model's supported reasoning efforts. Choices are stored per host and conversation; `turn/start` receives both values explicitly. These controls and attachment uploads currently require a Kite Codex pane; Claude terminal chat remains text only.

Use **+ → Image / File / Audio** to choose attachments with Android's system picker. Each message accepts up to five files, at most 25 MiB each. Uploads stream through SSH, verify SHA-256 and commit atomically under `~/.local/share/kite/uploads/`; failed uploads remain available to retry or remove. Files are retained on the host for the conversation. Images use Codex's native image input. Models advertising audio input use native audio; otherwise audio is a file for the agent's tools to read, and the UI says so. The microphone button performs **speech to text**, a separate feature.

Kite observes the existing thread on its current app-server. Recognized structured questions and approvals are answered through their correlated request IDs; terminal choices remain available for interactions handled by the foreground program. Approval always requires an explicit user decision. Unknown interactions can still be handled through **Terminal output**.

## Google Antigravity

Use a Kite client and host node with Antigravity support. Install Antigravity CLI 1.5.0 or newer on the host, using the account that runs Kite Node. Check `agy acp --help` and sign in with `agy acp --login`. Kite uses the host's cached login. [Google Antigravity ACP guide](https://antigravity.google/docs/cli/acp).

In the host's private `~/.config/kite/node.json`, add `"KITE_ENABLE_ANTIGRAVITY": "1"` to the existing `environment` object. Kite looks up `agy` on the host PATH and in `~/.local/bin`. For another location, set `KITE_ANTIGRAVITY_COMMAND` to a JSON argv string such as `["/absolute/path/to/agy","acp"]`.

Refresh the host connection and choose **Antigravity** in **New session**. Kite checks the launch command during discovery and lists Antigravity sessions when opening or restoring a session. Models, thinking levels and modes come from Antigravity. Kite stores the chat and tool output for sessions created through Kite and resumes the original Antigravity session when you return.

For Gemini API key authentication, configure Antigravity's `modelProvider` as `gemini` and supply `GEMINI_API_KEY` to the host service. For ADC, set `AGY_ADC_AUTH` after configuring the host's application default credentials. [Google authentication guide](https://antigravity.google/docs/install?tab=cli).

### Filter automatic Keyring prompts on Linux

Hosts using the systemd user bus can opt in to the Antigravity D-Bus filter. Install `xdg-dbus-proxy` and run these commands as the Kite Node user from the extracted Linux host archive.

```sh
install -Dm644 kite-antigravity-dbus.service "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/kite-antigravity-dbus.service"
systemctl --user daemon-reload
systemctl --user enable --now kite-antigravity-dbus.service
```

Set `KITE_ANTIGRAVITY_COMMAND` in the existing `environment` object in `~/.config/kite/node.json`. Use the host user's numeric UID and the absolute path to its Antigravity CLI.

```json
{
  "KITE_ANTIGRAVITY_COMMAND": "[\"/usr/bin/env\",\"DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/kite-antigravity-dbus/bus\",\"/home/kite/.local/bin/agy\",\"acp\"]"
}
```

The proxy allows Xfce settings and the Secret Service methods used to find, read, update, and clear accessible credentials (so refreshed OAuth tokens persist instead of triggering a refresh on every launch). It still rejects the prompt method that opens an unlock dialog. Tools that call the desktop bus directly need their services in the allowlist. Kite desktop tools use the host node's X11 connection.

The launch command applies when a Kite-managed Antigravity process starts, including for quota queries. An existing owner picks up the command the next time it is started. When authentication is needed, run `agy acp --login` directly in the host terminal.

## Pi

Kite drives the unmodified official Pi CLI (`@earendil-works/pi-coding-agent`) over `pi --mode rpc` (JSONL on stdin/stdout), so Pi's own subscriptions and API keys work directly on the host without copying credentials. See [RFC 0042](../rfcs/0042-pi-rpc.md) for protocol and lifecycle details.

### 1. Install Pi on the host

Install the official Pi CLI under the account that runs Kite Node using either the official installer or npm (Node.js 22.19+):

```bash
# Official installer (pins dependencies; updates via `pi update`)
curl -fsSL https://pi.dev/install.sh | sh

# Or install from npm
npm install -g --ignore-scripts @earendil-works/pi-coding-agent

# Verify installation
pi --version
```

### 2. Sign in to one or more Pi providers

Sign in on the host so Pi stores credentials in `~/.pi/agent/auth.json` (or `$PI_CODING_AGENT_DIR/auth.json`). Add `--no-browser` on headless/remote machines to complete sign-in from another browser:

```bash
# Google AI Ultra plan
pi auth login google-ai-ultra

# Other subscriptions (examples)
pi auth login openai          # ChatGPT plan
pi auth login openai-codex    # Codex on ChatGPT plan
pi auth login github-copilot  # GitHub Copilot

# Or store a provider API key
pi auth login google --api-key
```

Verify that Pi sees your configured provider and models with `pi auth check --provider google-ai-ultra` or `pi --list-models`.

### 3. Enable Pi in Kite Node

In the host's private `~/.config/kite/node.json`, add `"KITE_ENABLE_PI": "1"` to the existing `environment` object:

```json
{
  "environment": {
    "KITE_ENABLE_PI": "1"
  }
}
```

Optional environment variables supported in `node.json` `environment` (and host probe):

- `KITE_PI_COMMAND`: JSON argv override when `pi` is outside `PATH` and `~/.local/bin/pi` (default `["pi", "--mode", "rpc"]`), e.g. `["/absolute/path/to/pi","--mode","rpc"]`.
- `KITE_PI_PROVIDER`: optional default provider filter for new sessions (e.g. `"google-ai-ultra"`).
- `KITE_PI_MODEL`: optional default model for new sessions (accepts `"provider/id"` such as `"google-ai-ultra/gemini-4-neon"` or a bare model ID).
- `PI_CODING_AGENT_DIR`: optional custom Pi config/auth directory (defaults to `~/.pi/agent`).
- API keys such as `GEMINI_API_KEY`, `OPENAI_API_KEY`, and `ANTHROPIC_API_KEY` are also accepted in `node.json` `environment` if you authenticate via environment variables instead of `pi auth login`.

### 4. Start a Pi session

Refresh the host connection and choose **Pi** in **New session**. Models (`provider/id`), thinking levels, image attachments, skills (`/skill:<name>`), mid-turn steering (`steer`), and per-session `tool_permission` (`turbo` auto-approve by default, or `default` to prompt on mutating tools without restarting Pi) are served from Pi RPC. Kite injects its global system prompt (`--append-system-prompt`) and session-scoped Kite MCP servers (`--extension`) per session without modifying `~/.pi/agent/mcp.json` or `AGENTS.md`, and persists each Pi session under `~/.local/state/kite/harnesses/<thread>/pi-sessions` for resume across reconnects and restarts. Plan allowance (`usage`) monitoring is not currently provided by Pi RPC and is hidden for Pi sessions.

## Sessions and model questions

The navigation menu lists saved sessions for the selected host, with separate active and archived views. **New session** shows the harnesses available on that host and accepts an optional title and host project directory. Managed chat sessions connect automatically. A Claude session is saved as a pending connection. Use **Connect Claude** when its backend is configured.

Kite keeps an atomic, revisioned index in `~/.local/share/kite/sessions.json`. It retains each provider reference rather than copying a conversation into a new thread. The phone keeps complete synchronized conversations in independent private caches so they remain readable while disconnected. Opening a saved conversation can read history without starting a model turn; **Continue session** attaches a terminal when needed. Archive preserves running tasks and provider history. The host checks every 30 seconds and releases archived owners once their tasks finish and history is persisted. Unarchived idle owners expire after one hour; status polling and keepalive do not renew that timeout. Reclamation closes both the remote terminal client and its app-server process group, preserving messages and the original provider thread. Restoring a session keeps its provider identity. A per-session host lock prevents two phones from launching duplicate restores.

Model questions have their own answer card, with offered choices, free-form answers when supported and navigation through multiple questions. **Answer questions** beside the composer opens the same form while scrolling history or using desktop split. Blocking questions respond to the exact RPC. Async questions use correlated follow-up input on the same thread and do not pause the agent; a running turn receives a steer, and a finished turn can be continued. Old pending questions recover independently of the recent chat window through a private, rebuildable source-record index. Ordinary new messages supersede earlier queued questions. The matching helper updates with the APK, without restarting the host agent. Unknown terminal interactions remain available through **Terminal output**. Execution approvals retain their own confirmation card and are never silently accepted.

The composer immediately shows sending feedback, then animated thinking / tool / reply states from the live thread. Waiting for a question or approval stops the thinking indicator. Public progress notes and tool calls share a collapsed work group; expanding it preserves chronological details within a bounded panel.

## Desktop controls and older messages

In portrait split view the order is desktop → control row → optional trackpad → Chat → message composer. Open **触控板** to show the relative movement area and left / wheel / right buttons below the desktop. **收起触控板** returns its space to Chat. The desktop keeps its source resolution when this panel opens; its local preview fits the available space.

In Operate, a short tap clicks. After zooming, a one-finger slide pans the local view; long-press and move, or hold a mouse button while another finger moves, to drag a remote object. Fullscreen follows the mouse reference: a small icon expands into mouse-shaped left/right buttons and a center wheel, with a visible arrow on the desktop. Drag the lower grip to move the arrow; all buttons and scrolling act at its tip. Holding and dragging a mouse button moves the pointer with that button down. The pointer uses the desktop's source coordinates through zoom, pan and resizing. A right-hand rail provides operation mode, keyboard, show-desktop, window switching and Chat. The relative trackpad is available only below the desktop in split view. Watch disables remote input while retaining local zoom and pan.

The desktop keyboard button opens the system input method directly. Composing text stays local until committed; committed text is grouped for about 200 ms and flushed before keys, shortcuts and clicks. There is no separate text-entry dialog. Chat input still sends to the agent.

Codex history synchronizes independently when a conversation opens. Once synchronized, the complete record set remains available locally: scrolling does not request or discard pages. Only visible rows, one screen ahead and half a screen behind are rendered. New replies update affected messages without replacing the collection; browsing earlier messages stops automatic scrolling until **回到最新**. Initial synchronization shows progress, and failures keep saved content with an explicit retry action.

## 1. Prepare a desktop session

Tailscale SSH is served directly by `tailscaled` on port `22`, so you do **not** need `openssh-server` or `~/.ssh/authorized_keys` when connecting over Tailscale SSH. If you connect over LAN, `.local`, a mapped port, or standard SSH without Tailscale SSH, install `openssh-server` as well and authorize Kite's device public key in `~/.ssh/authorized_keys`. On Debian / Ubuntu, install the display-query utilities (and optionally `openssh-server`) if missing:

```bash
sudo apt install iproute2 x11-xserver-utils
```

Log into an X11 desktop, physical or virtual. Sunshine must capture an existing desktop; connecting Kite does not create one. From a terminal **inside that desktop**, check its environment and active output:

```bash
printf 'DISPLAY=%s\nXAUTHORITY=%s\n' "$DISPLAY" "$XAUTHORITY"
xrandr --query
```

Record the actual display and output name. Examples include `:0` with `DP-1`, or an xrdp session such as `:10` with `rdp0`. Use your values throughout this guide.

## 2. Verify Herdr Core

The Linux bootstrapper installs Herdr Core and configures a private launcher. Check the active host with `kite status --refresh`. Expect `terminalBackend=herdr_core` and `coreEventsConnected=true`. For an intentionally terminal-free host use `kite-setup host --terminal-backend none`.

See [terminal setup and migration](herdr-core.md) for the supported modes and startup checks.

## 3. Install and configure Sunshine

> **Recommended (`kite-setup`)**: Running `kite-setup host --enable-tailscale-ssh --setup-sunshine-input` (or `kite-setup sunshine setup --with-input-rules`) automatically downloads and SHA-256-verifies **Sunshine v2026.914.233613**, provisions `app-dev.lizardbyte.app.Sunshine.service` and `/dev/uinput` + `/dev/uhid` udev rules, detects your active X11 `DISPLAY`/`XAUTHORITY` and VA-API render node, seeds `sunshine.conf` + `apps.json` (`Desktop`), and initializes `0600` `~/.config/sunshine/admin-credentials.json` so Kite clients pair automatically without opening a browser. Follow the manual steps below only if you prefer managing Sunshine by hand.

Install the package for your distribution from [Sunshine's official releases](https://github.com/LizardByte/Sunshine/releases), following its [installation guide](https://docs.lizardbyte.dev/projects/sunshine/latest/md_docs_2getting__started.html). Kite's current pairing and input flow was verified against **Sunshine v2026.914.233613**.

Open Sunshine's local web UI at `https://localhost:47990` and create its management account. Keep an application named **Desktop** in its application list; Kite selects that application when opening a desktop stream.

Edit `~/.config/sunshine/sunshine.conf` or use the corresponding web UI settings. For the current Linux X11 path, set `capture` explicitly to `x11`. For example:

```ini
sunshine_name = My development desktop
capture = x11
output_name = DP-1
address_family = ipv4
bind_address = 0.0.0.0
port = 47989
upnp = disabled
origin_web_ui_allowed = lan
dd_configuration_option = disabled
```

Replace `DP-1` with the output shown by `xrandr`. `bind_address = 0.0.0.0` keeps IPv4 available on both LAN and Tailscale interfaces; binding a specific LAN address would exclude the Tailscale address. A numeric output index is also supported, but a connector name makes the selection clearer. See [Sunshine's configuration reference](https://docs.lizardbyte.dev/projects/sunshine/latest/md_docs_2configuration.html) for these options and GPU-specific encoders. On a VAAPI-capable AMD / Intel host, `encoder = vaapi` and a valid `adapter_name`, such as `/dev/dri/renderD128`, can select hardware encoding; use a device your desktop user can access.

Start Sunshine as that desktop user:

```bash
systemctl --user enable --now app-dev.lizardbyte.app.Sunshine
systemctl --user status app-dev.lizardbyte.app.Sunshine
```

Sunshine also provides the `sunshine.service` alias. Ensure the service has the desktop's actual `DISPLAY` and `XAUTHORITY`, especially when starting it over SSH. If necessary, use `systemctl --user edit app-dev.lizardbyte.app.Sunshine` to set them explicitly:

```ini
[Service]
Environment=DISPLAY=:0
Environment=XAUTHORITY=/home/alice/.Xauthority
```

Use your own display, user and authority path, then restart the user service. A successful service start alone does not prove capture: Sunshine's log must show the intended output, and Kite must actually present frames.

## 4. Configure SSH connectivity: Tailscale keyless priority & SSH key fallback (`kite-auth` & `@kite/auth`)

Kite separates authentication into pluggable modules (`crates/kite-auth` for native clients and `@kite/auth` for server/ACP gateways) with **Tailscale enabled by default**, while keeping full **SSH Ed25519 key + strict host-fingerprint fallback** for non-Tailscale networks and standard `sshd` hosts.

### Tailscale ACL policy (once per tailnet, for keyless Tailscale SSH)

In the [Tailscale Admin Console → Access controls](https://login.tailscale.com/admin/acls/file), ensure the `"ssh"` section uses **`"action": "accept"`** (do **not** use Tailscale's commented `"check"` example, which triggers interactive browser re-authentication and blocks headless/native client reconnects):

```json
"ssh": [
  {
    "action": "accept",
    "src": ["autogroup:member"],
    "dst": ["autogroup:self"],
    "users": ["autogroup:nonroot", "root"]
  }
]
```

### Enable Tailscale SSH on each host (recommended)

On each Linux or macOS host that Kite clients will connect to over Tailscale, enable Tailscale SSH once:

```bash
sudo tailscale set --ssh
# If running inside an existing OpenSSH session, confirm the handover explicitly:
# sudo tailscale set --ssh --accept-risk=lose-ssh
```

Enter the host's Tailscale IP (`100.x.y.z`) or MagicDNS name, SSH port (`22`), and username in any Kite client (Android, iOS, macOS, Windows) and connect directly:

- **Keyless priority on `kite-auth` peers**: When the resolved peer IP matches `kite-auth::AuthRegistry` (`TailscaleIdentityProvider` by default: `100.64.0.0/10` and `fd7a:115c:a1e0::/48`, including IPv4-mapped IPv6), `kite-ssh` attempts RFC 4252 `none` userauth first. If accepted (Tailscale SSH), the session opens immediately without copying public keys or prompting for host fingerprints.
- **Automatic tunnel fallback**: Tailscale SSH disables `direct-tcpip` port forwarding by design; `kite-ssh` (`open_tunnel`) automatically falls back to an authenticated `exec` loopback bridge (`python3` / `bun`) for Herdr Core and Sunshine control requests—no extra Tailscale or `sshd` configuration is required.

### Non-Tailscale or standard `sshd` fallback (LAN / `.local` / container / standard OpenSSH)

If a host is outside Tailscale (LAN IP, `.local`, public/mapped port, or Docker container `sshd`), or runs standard `sshd` on a Tailscale IP (rejecting RFC 4252 `none`), Kite automatically falls back to its device `ssh-ed25519` key stored in platform secure storage (Android Keystore / Apple Keychain / Windows DPAPI):

1. Copy the connecting client's public key from **Device key** in Kite settings or the host editor. Append it to the [authorization file for the SSH service and login](agent/host.md#ssh-device-authorization), preserving existing keys. OpenSSH normally reads `~/.ssh/authorized_keys`. A Dropbear instance configured with `-D DIR` reads `DIR/authorized_keys`.
2. Add the host address, SSH port, and username in Kite and connect.
3. Before sending any public-key signature or opening the session, `kite-ssh` strictly verifies the server's SSH host public key against `trusted_keys` in `hosts.json`: an unknown host key pauses in `AwaitingTrust` for manual fingerprint confirmation, and a changed host key blocks with `HostKeyChanged` until you explicitly reset trust.

### Cross-machine Agent Collaboration (`kite acp`)

When running multiple Kite hosts on the same tailnet, `kite acp serve` defaults to `--auth auto`: it binds both the local loopback token listener (`127.0.0.1`) and this host's Tailscale IP (default port `49940`), verifying peer callers via the local `tailscaled` Unix socket (`WhoIs`, same tailnet user by default, rejecting self-node loopback bypass).

```bash
systemd-run --user --unit kite-acp --collect \
  kite acp serve --workspace /absolute/workspace --port 49940
```

Calling hosts on the same tailnet can omit `--peer` for automatic online-host discovery via `@kite/auth`, pass `--peer <tailscale-hostname>` directly, or define optional secret-free short aliases in `~/.config/kite/acp/peers.json` (keeping local loopback token only for the machine's own self-alias):

```json
{
  "peers": {
    "mini": { "url": "ws://127.0.0.1:49940/acp", "tokenFile": "/home/alice/.config/kite/acp/token" },
    "workstation": { "auth": "tailscale", "host": "my-workstation" }
  }
}
```

## 5. Pair and open the desktop

After Core connects, choose an agent in the menu. Use the workspace header's **More** menu to open the remote desktop (打开远程桌面) or switch to split view. The desktop's own controls switch between floating, split and fullscreen layouts. The composer **Add attachment** button only offers images, files and audio. With the unified host configuration, Kite Node publishes the Herdr path and Sunshine endpoint from `~/.config/kite/node.json`. The phone uses its SSH host for streaming by default. A separate stream address belongs in the host file's `sunshine.address`; the base port belongs in `sunshine.settings.port`. Inspect these values and desktop health with `kite status --refresh`.

On first use, Kite shows a PIN and a unique client name. In Sunshine's management UI, choose the matching pending request and submit that PIN. Kite saves the client identity and server certificate, so reopening the desktop normally does not require pairing again.

The stream starts in **Watch** (只看). Choose **Operate** (操作) to send input. Both modes support local zoom / pan without changing the host desktop resolution. Fullscreen provides an explicit portrait / landscape button; entering fullscreen requests landscape even if system auto-rotation is off.

Direct canvas touch and mouse controls work together. In fullscreen, expanding the mouse shows a local arrow pointer. Moving its grip moves both the control and pointer; the control can stop at an edge while repeated swipes still move the pointer across the visible desktop. Left/right buttons and the wheel first synchronize the arrow's source-pixel position, so the position of the button or finger is never the click target. A button can be held while dragging it, or while a second finger moves the grip or canvas. Closing the mouse hides the arrow and releases held buttons. Moving the collapsed icon only repositions the launcher.

The fullscreen mouse body is 104×112 dp with a 20dp arrow. Tap the wheel's upper or lower half to scroll one notch; drag it for continuous scrolling. Press highlighting and direction cues accompany tactile presses and scroll detents. The system haptic API respects the phone's touch-feedback preferences; it does not add a vibration permission. Physical feedback strength varies by device. Cancelling a wheel gesture does not send an extra scroll. This follows the [Android haptics API guidance](https://developer.android.com/develop/ui/views/haptics/haptics-apis).

In portrait split view, the optional trackpad opens below the desktop and above Chat. It uses relative movement, a tap for left-click, a two-finger tap for right-click, and two-finger scrolling, with separate left/wheel/right controls. Closing it returns the space to Chat. Both layouts retain local pinch zoom and pan; letterbox touches do not click. Keyboard shortcuts and direct system IME input remain available without a text-entry dialog.

### Automatic text clipboard

Settings contains one **Sync clipboard** (同步剪贴板) switch, initially off and remembered on that device. When enabled, copy text normally on either device while Kite is focused and the connected desktop is in Operate. Kite synchronizes changes automatically; there are no send/fetch buttons. Copying only changes the clipboard, while Ctrl/Cmd+V pastes normally and waits for an outgoing phone copy to reach the host. Watch, background, picture-in-picture and host changes pause synchronization. The first sync sends the phone's existing text if present; later copies in either direction propagate without echoing back. A new local copy wins if both sides change at once.

The Linux X11 host needs `xclip` available in PATH or `~/.local/lib/kite/bin/xclip`; on Debian, install it with `sudo apt install xclip`. Kite locates the same user's Sunshine process by the configured base port and uses that capture session's display, rather than the SSH shell's display. Wayland clipboard commands (`wl-copy`/`wl-paste`) and macOS `pbcopy`/`pbpaste` adapters exist, but full host capture/discovery on those platforms is still pending. The SSH host and streaming host must be the same configured machine for this adapter. This Alpha shares UTF-8 text up to 256 KiB per copy; image/file clipboard formats are pending. Clipboard contents are not written to Kite logs.

The desktop initially floats above chat. Its controls switch to split view, fullscreen or an edge tab; the split divider is draggable. Leaving the app while video is playing enters Android system picture-in-picture when supported. Returning restores the same desktop session.

**Takeover does not pause the agent.** The More menu provides a separate pause / resume action for verified Linux Claude / Codex foreground processes. Kite stores their process identity before pausing so a restart can offer resume. This pauses execution, not an agent protocol or a model request: upstream requests may time out while stopped. Resume the tracked process before sending more chat or approval input.

### Optional automatic PIN confirmation

Manual pairing does not require credentials in Kite. For automatic confirmation, the SSH user can maintain a private file at `~/.config/sunshine/admin-credentials.json`:

```json
{"username": "your-sunshine-account", "password": "your-management-password"}
```

Use mode `600`. `kite-setup host` (or `kite-setup sunshine setup`) initializes both Sunshine's web credentials (`sunshine --creds`) and this `0600` file automatically when no existing credentials are present. This is a **Kite convenience file**, not Sunshine's hashed credential store, and its values must match the account created in the web UI. Kite reads it only over the verified SSH connection when you choose automatic confirmation; it is not copied into app snapshots or public host storage.

## Networking

Kite prefers keyless Tailscale SSH (`100.64.0.0/10` or `fd7a:115c:a1e0::/48`) when available, and automatically falls back to `ssh-ed25519` public-key authentication with strict host-fingerprint pinning for LAN IPs, `.local` names, mapped ports, or standard `sshd` hosts. Sunshine desktop media (`bind_address = 0.0.0.0`) can travel over the same Tailscale interface or an explicitly configured stream address. Both SSH control and the direct video path must be reachable from the client; a working SSH connection alone does not prove UDP video connectivity.

### Tailscale and short hostnames

Connect the phone's Tailscale client to the same tailnet, enable its Tailscale DNS settings and keep Kite included in the VPN. With [MagicDNS](https://tailscale.com/docs/features/magicdns) enabled, enter the device's machine name, such as `my-desktop`, in Kite's host field. The full form, such as `my-desktop.example-tail.ts.net`, also works. Use the name shown by Tailscale; an alias from a laptop's `~/.ssh/config` is not transferred to Android.

The SSH host field accepts the short name directly. Keep SSH port `22` separate from that name. Sunshine defaults to the same host; if a separate **stream host** was saved in advanced settings, change it to the reachable Tailscale name or address too. A previously saved LAN IP is not reachable from cellular data without a subnet route.

For simultaneous LAN and Tailscale access, retain the all-IPv4 bind in the example above, UPnP disabled and the intended private-network firewall policy. Do not change `origin_web_ui_allowed` to `wan` just to make video work. Short-name resolution and `/serverinfo` verify discovery/control only; also validate actual video and input from the phone before treating the VPN desktop path as accepted.

With the default Sunshine base port, the relevant services are:

| Port | Protocol | Purpose in Kite |
| --- | --- | --- |
| 22 | TCP | SSH authentication and tunneled control |
| 47984 / 47989 | TCP | Sunshine GameStream control through SSH |
| 47990 | TCP | Sunshine management UI / PIN confirmation |
| 48010 | TCP | Direct RTSP session setup |
| 47998 / 47999 / 48000 | UDP | Sunshine media and real-time control transport |

Changing the base port shifts the Sunshine port family. The current app does not play audio even though the protocol establishes its transport. Keep UPnP disabled and restrict host firewall access to the intended private network. A Tailscale-only bind excludes LAN clients; use the all-IPv4 bind when both paths are needed. A LAN-only bind does not also listen on the Tailscale address.

## Resolution and responsiveness

A 1920×1080 host desktop is a practical starting point. Kite preserves that source size and aspect-fits it on the phone; rotating the phone does not request a different desktop mode. It prefers a 60fps video request, permits a small proportional reduction to maintain decoder frame-rate support, and falls back to 30fps when needed. Requested FPS is separate from host refresh rate and measured presentation rate. Network-driven dynamic resolution switching is not implemented yet.

Alpha 23 caps the initial compressed-video budget at 6Mbps when the resolved streaming address is in Tailscale's IPv4 or IPv6 range, retaining the negotiated dimensions and FPS. Pointer and wheel input are coalesced in fixed 16ms windows; committed text retains a fixed 200ms buffer. Continuous input does not postpone delivery until a gesture stops. Click/key transitions preserve ordering.

For stutter, open connection diagnostics while video is active and record actual receive/submit/render FPS, decoder hardware selection, queue/render/callback P95, input timeouts and recovery counts. Compare this with Sunshine's active-session encoder logs and the phone's Tailscale direct/relay path. A working SSH session or an idle host is insufficient evidence. Host `tailscale status` / `tailscale ping <phone>` can identify the path only while that phone is online. The 6Mbps budget is conservative initial configuration, not automatic congestion control or a guarantee for DERP paths.

Set the host mode using its desktop settings, or an available mode from `xrandr`:

```bash
xrandr --output DP-1 --mode 1920x1080
```

xrdp may reject a normal `xrandr` resize; use the RDP client's display settings for that session. After changing the desktop mode, restart Sunshine and reconnect the stream. In the tested X11 version, reopening video alone retained the old XTEST coordinate mapping, while restarting Sunshine corrected it without restarting the desktop applications.

### Desktop sound

Alpha 24 adds Android system-sound playback for the Sunshine stereo Opus stream. The workspace menu can mute or enable it; the preference is local to the phone and system media volume controls loudness. Watch and Operate both support sound, and PiP keeps stream audio. Closing the stream releases audio resources. Audio diagnostic counters distinguish received packets, decoded PCM and actual AudioTrack playback.

Keep Sunshine audio capture enabled (`stream_audio = enabled`, or its default). Kite requests host-local playback as well as phone playback, so it does not switch and restore the host's default audio sink; the host can still be heard locally. This avoids the device-switch path observed immediately before a PulseAudio `cleanup_time_events()` abort. Repeated audio-enabled streams must be validated separately; this does not patch PulseAudio or prove every WAN disconnect is resolved. A temporary capture-disable workaround was used during diagnosis and must be reverted for sound. See [RFC 0016](../rfcs/0016-desktop-audio.md) and the installed [Sunshine capture source](https://github.com/LizardByte/Sunshine/blob/v2026.914.233613/src/audio.cpp#L146-L209).

## Troubleshooting

| Symptom | Check |
| --- | --- |
| Herdr Core missing | SSH user's PATH or the advanced absolute executable path |
| No agents listed | Check the configured Core launcher and the selected host user |
| Size discovery fails | Same-user Sunshine, explicit `capture = x11`, correct service display / authority, working `ss` and `xrandr` |
| Desktop application missing | Sunshine has an application named exactly `Desktop` |
| Pairing fails | Matching client name / PIN, current management account, SSH forwarding allowed |
| Video connects but no frames appear | Private TCP / UDP reachability, active X11 output and a working Sunshine encoder |
| Clicks are offset after resizing | Restart Sunshine so its input mapping matches the current mode |
| Keyboard / mouse fails | Takeover enabled, correct desktop focus, and Sunshine's distribution-specific input setup |

For developer-side fixtures and what counts as runtime acceptance, see [Testing](testing.md).
