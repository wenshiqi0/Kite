#!/bin/bash
set -euo pipefail
kite_probe="$(mktemp -d)/kite-last-row-probe"
xcrun swiftc -target "$(uname -m)-apple-macos14.0" \
  macos/Kite/UI/ChatTranscriptViewport.swift \
  .github/validation/LastRowProbe.swift -o "$kite_probe"
"$kite_probe" native 6
"$kite_probe" row 6
"$kite_probe" late-row 6
