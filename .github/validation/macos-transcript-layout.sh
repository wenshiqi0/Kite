#!/bin/bash
set -euo pipefail
kite_probe="$(mktemp -d)/kite-last-row-identity"
xcrun swiftc -target "$(uname -m)-apple-macos14.0" \
  macos/Kite/UI/ChatTranscriptViewport.swift \
  macos/Kite/UI/ChatMarkdown.swift \
  .github/validation/LastRowProbe.swift -o "$kite_probe"
"$kite_probe" native 6 range plain
"$kite_probe" native 6 identified plain
"$kite_probe" late-row 6 range plain
"$kite_probe" late-row 6 identified plain
"$kite_probe" native 6 range table
"$kite_probe" native 6 identified table
