#!/bin/bash
set -euo pipefail
kite_probe="$(mktemp -d)/kite-table-scroll"
xcrun swiftc -target "$(uname -m)-apple-macos14.0" \
  macos/Kite/UI/ChatMarkdown.swift \
  .github/validation/ViewportStreamingTrace.swift \
  .github/validation/LastRowProbe.swift -o "$kite_probe"
"$kite_probe" 3 exact
"$kite_probe" 3 committed
