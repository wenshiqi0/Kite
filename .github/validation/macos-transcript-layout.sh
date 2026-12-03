#!/bin/bash
set -euo pipefail
kite_probe="$(mktemp -d)/kite-question-position"
xcrun swiftc -target "$(uname -m)-apple-macos14.0" \
  macos/Kite/UI/ChatTranscriptViewport.swift \
  .github/validation/LastRowProbe.swift -o "$kite_probe"
"$kite_probe" 6 workspace
"$kite_probe" 6 borderless
