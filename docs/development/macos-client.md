# macOS client developer guide

Use Codex Computer Use to observe the installed app at its full path, `~/Applications/Kite.app`. Record the observed window and host connections separately from isolated fixture results. [macOS build and installation](../macos.md#build-and-run).

## Chat stops responding

In one installed-app run, unresponsive Chat occupied about one CPU core and 1.7 GB of memory. The main-thread sample showed `GraphHost` → SwiftUI `SelectionOverlay.updateNSView` → `NSTextField` intrinsic-size invalidation. The prose rendering fix still left inline selection overlays in answered questions, errors, skill-source labels and approval details. [Transcript rows](../../macos/Kite/UI/ChatTranscript.swift) and [approval details](../../macos/Kite/UI/ChatPane.swift).

Before restarting, verify that the sampled PID runs the installed `Kite.app/Contents/MacOS/Kite` executable with `ps -p "$kite_pid" -o pid=,command=`. Take a brief sample while the window is stuck and record whether it was streaming, scrolling or idle. Keep raw samples outside Git.

```sh
kite_report_dir=$(mktemp -d "${TMPDIR:-/tmp}/kite-diagnostics.XXXXXX")
sample "$kite_pid" 5 -file "$kite_report_dir/chat.sample.txt"
```

- Keep display text in virtualized rows as SwiftUI `Text`. Use `chatTextActions` for **Copy** and **Select Text…**. Pass a closure that builds the full selection text when the action runs. `ChatTextSelectionSheet` mounts one read-only, selectable `NSTextView` on demand. [Markdown and text actions](../../macos/Kite/UI/ChatMarkdown.swift).
- Preserve rich Markdown blocks and horizontal scrolling for code and tables. Measure table column widths deterministically so long cells wrap at a usable reading width and narrower windows can scroll to the clipped columns. Keep horizontal gestures and layout-induced clamping from changing vertical follow intent. Defer automatic scrolling during a live gesture. [Table layout test](../../macos/Tests/ChatMarkdownTableTests.swift) and [native viewport tests](../../macos/Tests/ChatTranscriptViewportTests.swift).
- Exercise mixed typed rows with prose, tool runs, answered questions, errors, expanded skill sources and approvals. Check a long transcript while it is active and after it goes idle. Verify that existing rows stay readable, offscreen rows stay lazy, and both text actions work when invoked. The transcript tests cover lazy rendering, answered questions and errors, and the on-demand native selection view. Run the native suite, then verify the installed window with a representative conversation. [Transcript tests](../../macos/Tests/ChatTranscriptTests.swift) and [native test script](../../macos/scripts/test.sh).

## Kite reports “No route to host” on the LAN

In one incident, the same Mac reached all three saved SSH endpoints over `en0`. Kite returned `EHOSTUNREACH` (`No route to host`) with its Local Network switch enabled and `nehelper` logging allow decisions. Launch Services listed 15 app bundles with Kite's production bundle ID, including 14 old `.app` backups in Trash. At least one shared the installed executable's Mach-O UUID. After unregistering those duplicates and archiving the backups under non-app names, the installed app still connected to zero of three hosts on relaunch. Turning Kite's existing Local Network switch off and back on restored three SSH connections and live Chat. The duplicate registrations were a concrete conflict to remove. The failure's exact kernel cause remains unconfirmed.

1. Check the address and saved SSH port for each affected host with `route -n get "$kite_host"` and `nc -G 3 -vz "$kite_host" "$kite_ssh_port"`. macOS allows command-line tools launched from Terminal to reach the local network independently of the GUI app's permission. Apple also documents the role of the responsible application's signature and the main-executable UUID, and notes unexpected behavior with multiple versions installed. [Apple TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy).
2. Check the running bundle's path, `CFBundleIdentifier`, main Mach-O UUID and pinned leaf certificate. Launch Services' registration dump can expose other paths under the production ID, including stale build and Trash copies. Verify duplicate paths individually. [Bundle configuration](../../macos/project.yml) and [signing setup](../../macos/scripts/configure-signing.sh).

   ```sh
   kite_app="$HOME/Applications/Kite.app"
   kite_certificate=$(cat "$HOME/Library/Application Support/io.github.wenshiqi0.kite.mac/build/signing-identity")
   kite_lsregister=/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister
   /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$kite_app/Contents/Info.plist"
   dwarfdump --uuid "$kite_app/Contents/MacOS/Kite"
   codesign --verify --deep --strict "$kite_app"
   codesign --verify --strict \
     -R="identifier \"io.github.wenshiqi0.kite.mac\" and certificate leaf = H\"$kite_certificate\"" "$kite_app"
   "$kite_lsregister" -dump
   ```

3. Keep one canonical production installation and use distinct bundle IDs for fixtures. Quit Kite before targeted cleanup. Unregister only confirmed duplicates with `"$kite_lsregister" -u "$kite_duplicate_app"`, keep any needed backups under a non-app extension, and relaunch the canonical app by its full path. If the same failure persists with Kite's permission already granted, refresh only Kite's existing switch in **System Settings → Privacy & Security → Local Network**. Leave other apps' registrations and privacy settings alone. [Installer](../../macos/scripts/install.sh) and [test-host isolation](../../macos/scripts/test.sh).
4. After each change, compare the installed app's established TCP peers from `lsof -nP -a -p "$kite_pid" -iTCP -sTCP:ESTABLISHED` to the affected hosts' exact addresses and SSH ports. Recheck host connection status and open a live conversation in the installed UI. Keep endpoint listings, network logs and Launch Services dumps outside Git.

Normal installation uses this Mac's fixed signing certificate at `~/Applications/Kite.app`. The GitHub DMG is unnotarized and its installer applies the local signature. Use that installer for the installed-app check. [Mac installation and signing](../macos.md#build-and-run).
