# macOS client

Kite's Mac app uses SwiftUI/AppKit and the same Rust Core as Android. Its client connects over SSH, shows sessions and Chat, and receives Sunshine desktop video and sound. The independent [local host role](macos-host.md) serves this Mac to phones and other computers. Pure client use does not require local Herdr, Sunshine or Kite Node.

## Build and run

Choose the DMG for your Mac from GitHub Releases. For Apple Silicon, use `kite-<version>-macos-arm64.dmg`. For Intel, use `kite-<version>-macos-x86_64.dmg`. Both require macOS 14 or later and include the native Kite host.

Open the disk image, quit Kite, then open **Install Kite.command** from the mounted volume. The image is read-only. The installer stages the app in a temporary writable directory, signs it with this Mac's pinned certificate, verifies the existing Keychain helper and installs into `~/Applications/Kite.app`. Updates reuse the installed helper. Streaming credentials and signing private keys stay on the Mac.

The DMG is not Developer ID signed or notarized. It uses the existing local certificate model; use its installation command instead of dragging the ad hoc signed `Kite.app` to Applications. First setup requires a persistent Code Signing certificate, `scripts/configure-signing.sh <certificate-SHA-1>` and Apple's Command Line Tools for the one-time helper compilation. Certificate configuration writes only to the user's private application-support directory when run from the image. Existing configured Macs can install updates without rebuilding the client or helper. Follow macOS Privacy & Security authorization for the downloaded installer when requested.

Requires macOS 14+, Xcode 16+, Rust stable, Bun and XcodeGen. Initialize the native submodules and workspace dependencies first:

```sh
git submodule update --init --recursive
bun install --frozen-lockfile
security find-identity -v -p codesigning
macos/scripts/configure-signing.sh <certificate-SHA-1>
macos/scripts/install-keychain-helper.sh
macos/scripts/build.sh
# Quit any running Kite before replacing the installed bundle.
macos/scripts/install.sh
open "$HOME/Applications/Kite.app"
```

The build generates Swift bindings from the same Rust static library it links. Generated projects, bindings and build output stay outside version control. The build script serializes the Rust/binding stage across concurrent Xcode builds. Local installation pins a persistent code-signing certificate in the user's application-support directory. The certificate and bundle ID keep the app's designated requirement stable across updates. An unavailable identity fails the signing step; CI explicitly sets `KITE_MAC_ADHOC=1` for disposable compilation builds. Developer ID distribution and notarization are separate.

The native Keychain component installs once in the user's private Application Support directory. Normal builds leave it unchanged. It accepts reads/writes only from the certificate-signed Kite parent process, and stores the Mac's device SSH private key (`ssh-ed25519`) and private Sunshine streaming identity (`sunshine-identity`). Secret bytes travel through private pipes; normal operations disable authorization UI and return an error when access is unavailable. There is no daemon or network listener.

For identities created by an earlier ad hoc build, the explicit `install-keychain-helper.sh` setup checks existing authorization without UI, then requests access only for outstanding items. Enter the login Keychain password in the system dialog and choose **Always Allow** for the fixed component. Re-running setup after authorization is complete does not request it again. No identity data is rotated or exported. This also addresses the Keychain partition check, which can retain a per-build hash for non-Apple signing identities even when the app's designated requirement is stable. [Design and limits](../rfcs/0028-macos-keychain-access.md).

## Connect a machine

Kite supports two SSH connection modes automatically:

- **Tailscale SSH (keyless, recommended)**: When both this Mac and the remote host are signed in to the same Tailscale network with Tailscale SSH enabled (`sudo tailscale set --ssh`) and `"action": "accept"` in tailnet ACL `ssh` rules, enter the host's Tailscale IP or MagicDNS name, SSH username, and port (`22`) and connect directly. Kite authenticates keylessly via `kite-auth` and automatically bridges loopback control tunnels—no `~/.ssh/authorized_keys` edit or manual host-fingerprint prompt is required.
- **Non-Tailscale or standard `sshd` fallback**: For LAN IPs, `.local` hostnames, public/mapped ports, Docker containers, or hosts running standard `sshd` without Tailscale SSH (even on a Tailscale IP), copy this Mac's device SSH public key from Kite's host editor or Settings into the [authorization file used by that SSH service](agent/host.md#ssh-device-authorization), then connect and verify the server's SSH host fingerprint on first connection. Changed host keys are blocked automatically until explicitly reset.

The editor's advanced settings accept an explicit Herdr path, separate stream address and Sunshine base port.

The machine editor has an optional alias stored on this Mac. Clear the alias to display the SSH address. Conversation search matches both the alias and the address.

This Mac stores its device SSH private key (`ssh-ed25519`) and local Sunshine streaming identity (`sunshine-identity`) in Keychain, and saves host profiles, pinned SSH host keys (`trusted_keys`), pairing metadata, `device_id`, and conversation caches in `~/Library/Application Support/io.github.wenshiqi0.kite.mac/core`. It never imports another device's private credentials. Editing a machine and connecting it are separate actions.

Use the host's Tailscale IP or MagicDNS name for keyless Tailscale SSH, or a directly reachable LAN IP / mDNS `.local` address for standard `sshd` key fallback. If you connect over LAN or route Sunshine media locally alongside Surge, ensure the Mac can resolve and reach the configured host address directly (for example via Tailscale MagicDNS or an mDNS `.local` name when configuring Surge exceptions).

For Surge Mac users who want all Kite traffic to connect directly, place this before broader rules:

```ini
[Rule]
PROCESS-NAME,Kite,DIRECT
DOMAIN,my-linux.local,DIRECT

[Host]
my-linux.local = server:force-syslib
```

Also include the specific local name in `[General]`'s `always-real-ip` list to avoid a fake address on the media path. Merge these entries into an existing profile rather than replacing it. Validate and reload the profile, then check TCP and UDP with `surge-cli rule explain ... process-path=/path/to/Kite.app/Contents/MacOS/Kite`. See Surge's [process rules](https://manual.nssurge.com/rules/process.html) and [local DNS mapping](https://manual.nssurge.com/dns/local-dns-mapping.html).

## Kite workspace and conversations

Click the Kite mark beside the display notch to open the workspace. On displays without a notch, click the capsule at the top of the screen. Hover to preview the workspace and use the up chevron to collapse it.

**Recent** is the first filter. Press **⌘F** or click the magnifying glass to search conversations. Press **↓** to move from search into the results, then use the arrow keys and **Return** to open one. The list options menu includes harness filters, sorting, project grouping and archived sessions. The Inbox opens on **Unread**, with pending actions and all notices available separately.

Click a chat title to read or copy its full text. Wide or long Markdown tables offer **View Full Table**, where you can scroll and copy the full table in the workspace. Use the back arrow or **Esc** to return from an inline detail. Click the pixel bee in the chat toolbar to open the read-only Swarm view for Codex and Antigravity sessions. When the display has enough room, Kite expands the workspace to show chat on the left and the Swarm overview on the right. On narrower displays, Swarm fills the workspace.

The chat's **…** menu holds session actions. **Terminal Output** appears for harnesses that support it. With an active agent, selecting a special key in that panel sends it to the current session. Archive, restore and delete are available from the chat menu and from the context menu on a session row. Deletion asks for confirmation and names the host and session.

Open **Control Room** from the workspace footer's **…** menu or press **⌘⇧R**. Kite expands the same workspace. The page initially shows **Aggregate Usage**. Switch to **Hosts** for individual host details and use **⌘R** to refresh. You can open **Host Resources** from a host in Control Room and use the back arrow or **Esc** to return.

Open the server icon in the workspace footer and choose a host for its settings, resource usage or remote desktop. **Host Resources** shows CPU, memory and Agent memory usage and lets you refresh the sample or change the Agent memory limit. New sessions require a connected host that reports resources are available for startup. On hosts that support it, **Release Archived Processes** asks for confirmation, then reports how many processes were released, retained or failed. Conversation records stay available.

Chat synchronizes conversation history, Markdown, tool output, attachments, approvals and questions. Use **+** to add attachments or skills. Use the sliders icon for the settings your harness provides, including model, reasoning, speed and permissions. Send with the up arrow or **⌘Return** when the session is ready.

The desktop button or **⌘⇧D** opens a separate resizable window in Watch mode. Reopening the desktop brings the same window forward. The expand button toggles native full screen. Switch to Operate to send mouse, keyboard and committed IME input, or stay in Watch to pan a zoomed image without sending input. Deactivating or closing the window releases keys and buttons. Press **⌘⌥W** from the desktop to return to Watch. Pause or resume the Agent independently in the chat's **…** menu.

Text clipboard sharing is off by default and can be enabled in Settings. Synchronization requires the foreground desktop window and Operate mode. Collapsing the workspace preserves SSH and chat connections, and initialization and recovery continue while it is collapsed. Closing the desktop window stops its stream. Use **Quit Kite** to exit. Quitting Kite preserves your connected machines so relaunching Kite automatically reconnects them, while explicitly disconnecting a machine clears its auto-reconnect intent. Disconnecting or quitting the Mac client leaves remote agents and independently running host services alive.

The Finder icon is the existing four-panel orange Kite mark in native Mac icon sizes. Its editable generator is `macos/scripts/generate-icon.swift`.

## Validation boundaries

See the [macOS client developer guide](development/macos-client.md) for chat freezes and Local Network connection failures.

Desktop UI validation defaults to Codex Computer Use (`cua_repl`). Select the installed app by its full path rather than bundle ID when generated build copies exist. Use Tactero only when the user explicitly requests it. Record actual host SSH, Chat, visible desktop frames and controlled input separately from isolated media-fixture results.

The [real-host Computer Use run](product/2026-11-02/macos-client/computer-use-validation.md) verifies the installed app's SSH, new Codex conversation, reply, history reconnect and actual desktop picture. It records the built-in CUA coordinate-input limitation separately; physical keyboard/mouse acceptance is still outstanding.

Run `macos/scripts/test.sh` for offline native H.264 decoding/restart, Opus packet decoding, Annex B framing and display/input geometry. Live tests skip unless an explicit owned-host configuration is supplied. They require an isolated 1920×1080 QA Sunshine instance on port 48200 and a disposable project; never point them at an active user desktop. The test host uses a distinct bundle identifier.

See the dated [Mac client acceptance record](product/2026-11-02/macos-client/acceptance.md) for the actual local and cross-machine results. Live sessions on Intel Macs, Developer ID/notarized distribution, physical audio devices, WAN/Tailscale quality and macOS hosting require separate validation.
