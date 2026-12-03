#!/bin/bash
set -euo pipefail
kite_probe="$(mktemp -d)/kite-bounded-tail"
xcrun swiftc -target "$(uname -m)-apple-macos14.0" \
  macos/Kite/UI/ChatTranscriptViewport.swift \
  macos/Kite/UI/ChatMarkdown.swift \
  .github/validation/LastRowProbe.swift -o "$kite_probe"
"$kite_probe" native 6 plain
"$kite_probe" native 6 status
"$kite_probe" native 6 table
