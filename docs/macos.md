# macOS client

Kite's Mac app uses SwiftUI/AppKit and the same Rust Core as Android. Its client connects over SSH, shows sessions and Chat, and receives Sunshine desktop video and sound. The independent [local host role](macos-host.md) serves this Mac to phones and other computers. Pure client use does not require local Herdr, Sunshine or Kite Node.

## Build and run

GitHub Releases include an Apple Silicon Mac DMG built from the same immutable tag as the other platforms. Open the disk image, quit Kite, then open **Install Kite.command** from the mounted volume. The image is read-only; installation stages the app in a temporary writable directory, signs it with this Mac's pinned certificate, verifies the existing Keychain helper and installs into `~/Applications/Kite.app`. Updates reuse the helper without replacing it; neither streaming credentials nor signing private keys are uploaded.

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

## Menu bar and conversations

Kite lives in the macOS menu bar, without a Dock icon or a workspace window at launch. Click the diamond-shaped kite icon to open a compact conversation list with message previews, activity, host/provider labels and search. Use the window's close button or click the kite icon while the workspace is focused to hide it. Click a conversation to read and reply, then use the back arrow to return to the list. Archived sessions and sorting remain available. Creating a session opens its chat after creation succeeds.

The footer icons open machine management, account usage, remote desktop, Settings and a More menu for the local host panel and **Quit Kite**. New sessions use the host's reported harness catalog. Chat displays your messages on the right and replies on the left, with synchronized history, Markdown, tool output, attachments, approvals and questions. Use **+** to add attachments or skills and the sliders icon to open session options from the selected harness. Model, reasoning, speed and account usage show up according to provider support. Expand **Permissions** to see operation confirmation and file access settings when the harness provides them. Send with the up arrow or Command-Return once the session is ready.

The desktop button opens a separate, resizable window and starts the stream in Watch mode. Repeated clicks bring the same window forward. Its expand button toggles native full screen. Operate enables physical mouse, keyboard and committed IME text. Watch-mode dragging/scrolling pans a zoomed image without sending remote input. Video and pointer mapping share the same aspect-fit/zoom transform. Window deactivation or closure releases keys and buttons; Command-Option-W exits operation from the video surface. Agent pause is a separate control.

Text clipboard sharing is off by default and can be enabled in Settings. Synchronization requires the foreground desktop window and Operate mode. Hiding the menu bar panel preserves SSH and chat connections, and initialization/recovery continues while it is hidden. Closing the desktop window stops only its stream; Kite stays in the menu bar. Use **Quit Kite** to exit. Disconnecting/quitting the Mac client leaves remote agents and independently running host services alive.

The Finder icon is the existing four-panel orange Kite mark in native Mac icon sizes. Its editable generator is `macos/scripts/generate-icon.swift`.

## Validation boundaries

See the [macOS client developer guide](development/macos-client.md) for chat freezes and Local Network connection failures.

Desktop UI validation defaults to Codex Computer Use (`cua_repl`). Select the installed app by its full path rather than bundle ID when generated build copies exist. Use Tactero only when the user explicitly requests it. Record actual host SSH, Chat, visible desktop frames and controlled input separately from isolated media-fixture results.

The [real-host Computer Use run](product/2026-11-02/macos-client/computer-use-validation.md) verifies the installed app's SSH, new Codex conversation, reply, history reconnect and actual desktop picture. It records the built-in CUA coordinate-input limitation separately; physical keyboard/mouse acceptance is still outstanding.

Run `macos/scripts/test.sh` for offline native H.264 decoding/restart, Opus packet decoding, Annex B framing and display/input geometry. Live tests skip unless an explicit owned-host configuration is supplied. They require an isolated 1920×1080 QA Sunshine instance on port 48200 and a disposable project; never point them at an active user desktop. The test host uses a distinct bundle identifier.

See the dated [Mac client acceptance record](product/2026-11-02/macos-client/acceptance.md) for the actual local and cross-machine results. Intel Macs, Developer ID/notarized distribution, physical audio devices, WAN/Tailscale quality and macOS hosting require separate validation.
