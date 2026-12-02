#!/bin/sh
set -eu
MAC_DIR=$(cd "$(dirname "$0")/.." && pwd)
CONFIGURATION=${CONFIGURATION:-Debug}
export CONFIGURATION
"$MAC_DIR/scripts/build-rust.sh"
xcodegen generate --spec "$MAC_DIR/project.yml"
APP="$MAC_DIR/build/DerivedData/Build/Products/$CONFIGURATION/Kite.app"
# Xcode registers its output bundle on build. Keep the generated copy out of Launch Services.
trap '/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister -u "$APP" >/dev/null 2>&1 || :' EXIT
xcodebuild -project "$MAC_DIR/Kite.xcodeproj" -scheme Kite -configuration "$CONFIGURATION" \
    -derivedDataPath "$MAC_DIR/build/DerivedData" CODE_SIGNING_ALLOWED=NO build "$@"
"$MAC_DIR/scripts/sign-app.sh" "$APP"
