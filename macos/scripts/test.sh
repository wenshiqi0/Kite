#!/bin/sh
set -eu
MAC_DIR=$(cd "$(dirname "$0")/.." && pwd)
"$MAC_DIR/scripts/build-rust.sh"
xcodegen generate --spec "$MAC_DIR/project.yml"
APP="$MAC_DIR/build/TestDerivedData/Build/Products/Debug/Kite.app"
# Xcode registers its output bundle while building the test host.
trap '/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister -u "$APP" >/dev/null 2>&1 || :' EXIT
xcodebuild -project "$MAC_DIR/Kite.xcodeproj" -scheme Kite -configuration Debug \
    -derivedDataPath "$MAC_DIR/build/TestDerivedData" -destination "platform=macOS,arch=$(uname -m)" \
    KITE_APP_BUNDLE_IDENTIFIER=io.github.wenshiqi0.kite.mac.test-host CODE_SIGNING_ALLOWED=NO test "$@"
