# Mac client checks

The native installation fixture creates a UDZO DMG, verifies it with `hdiutil`, mounts it read-only and installs directly from the mounted volume. It also checks first-time certificate configuration writes outside the image. The independent Intel probe builds a native fixture with the nested Kite Host bundle and never launches it. The full workflow builds and tests the client on both Apple Silicon and Intel runners. Packaging checks the Mach-O architecture of Kite, kite-node, Bun and host-platform. Linux publisher fixtures verify the image hash, native validation receipt, internal payload and source/version binding. Native CI checks mounting and installation separately.

Mac CI also packages the actual app and runs `scripts/test-install-release.py` with an owned temporary certificate/keychain. It installs twice, verifies real certificate signatures, checks the helper's bytes/inode and a synthetic data sentinel survive the update, and rejects an unavailable identity. It refuses existing Kite application/support data and confines Keychain queries to its owned unlocked fixture, restoring the original default/search list afterward. It never launches the app or a host service and removes only its owned fixture certificate and files. Fixture commands have bounded timeouts and phase diagnostics.

`macos/scripts/test.sh` runs the offline checks and skips live integration. H.264 and Opus fixtures are synthetic data generated with FFmpeg; no recorded user media is included.

The macOS panel checks cover the session list, workspace and Inbox. They also open and close an offline native desktop window, verify that closing releases input without ending the app, and reopen the same window. Synthetic conversation-list and long-composer fixtures render through SwiftUI/AppKit into `macos/build/presentation/`. macOS CI uploads the PNGs as `macos-presentation-arm64` and `macos-presentation-x86_64`. These checks use no Keychain identity, SSH connection, real conversation or remote desktop, and do not replace installed-app Computer Use or live-host acceptance.

Live integration is explicit and uses a different bundle identifier from the installed client. Supply an absolute JSON path through the `KITE_MAC_LIVE_CONFIG` Xcode build setting:

```sh
macos/scripts/test.sh KITE_MAC_LIVE_CONFIG="$PWD/macos/build/live-qa.json"
```

The configuration contains `host` (a resolvable Tailscale SSH host or a LAN / `.local` / standard `sshd` host), `username`, optional `fingerprint` (verified independently over an already trusted connection when testing standard `sshd` key fallback), `project` (the remote disposable path ending in `/.cache/kite-macos-client-20261102/project`), `output` (a local private evidence directory) and `secrets` (a local private test-secret directory).

Keep `<secrets>` mode 700 so disposable test secrets—both `sunshine-identity` and, for standard `sshd` fallback runs, a disposable OpenSSH ed25519 key at `<secrets>/ssh-ed25519` (mode 600, with only its public key temporarily authorized on the owned host)—stay separate from the installed client's Keychain items. Other pairing secrets and the test's stable host/device records remain under these ignored build directories. Reuse this state across repetitions; a new device ID combined with an already paired certificate is a different Sunshine identity.

The host must provide an isolated 1920×1080 X11 display and the input-counter fixture from `crates/kite-app/examples/desktop_fixture.py`, with its own Sunshine config/state on base port 48200. Keep the host's real display, services, credentials and pairing state independent. The QA Sunshine may use the host's existing management credentials, with a separate credentials/state file; do not print them. Disable its system tray for headless operation. Run only the owned processes and remove their authorization/resources afterward.

The test opens or resumes its own Codex session, verifies an actual tool-free response, presents actual H.264 frames through VideoToolbox/Metal, sends controlled input through `RemoteInput`, reconnects history and archives only sessions in its disposable project. Check the remote `input.json` separately for the expected event-count increments, F8 and exact Chinese-text match. Native sound stays muted; the offline Opus test verifies decoding independently.
