#!/bin/sh
# Install CI-built application bytes using this Mac's existing fixed identity.
set -eu
PACKAGE_DIR=$(cd "$(dirname "$0")/.." && pwd)
CONFIG="$HOME/Library/Application Support/io.github.wenshiqi0.kite.mac/build/signing-identity"
KITE_INSTALL_IDENTITY=${KITE_MAC_SIGNING_IDENTITY:-}
if [ -z "$KITE_INSTALL_IDENTITY" ] && [ -f "$CONFIG" ]; then KITE_INSTALL_IDENTITY=$(cat "$CONFIG"); fi
case "$KITE_INSTALL_IDENTITY" in
    *[!0-9A-Fa-f]*|'')
        echo 'Kite requires a persistent local signing certificate to preserve Keychain access.' >&2
        echo 'Run scripts/configure-signing.sh with your existing certificate SHA-1, then retry installation. See README.txt.' >&2
        exit 1 ;;
esac
test "${#KITE_INSTALL_IDENTITY}" -eq 40
security find-identity -v -p codesigning | /usr/bin/grep -Fqi "$KITE_INSTALL_IDENTITY" || {
    echo 'The pinned signing identity is unavailable. Restore the existing certificate and its private key; do not replace the device identity.' >&2
    exit 1
}
export KITE_MAC_SIGNING_IDENTITY="$KITE_INSTALL_IDENTITY"
# A caller's build-only setting must never install an ad hoc signed app.
unset KITE_MAC_ADHOC
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/kite-release-install.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT HUP INT TERM
/usr/bin/ditto "$PACKAGE_DIR/Kite.app" "$STAGE/Kite.app"
printf '%s\n' 'Preparing Kite with the existing signing identity…'
"$PACKAGE_DIR/scripts/sign-app.sh" "$STAGE/Kite.app"
# Existing helpers are verified and retained byte-for-byte. Only first setup
# compiles the small native helper; no Rust, Bun or full app build is needed.
printf '%s\n' 'Preparing secure identity access…'
"$PACKAGE_DIR/scripts/install-keychain-helper.sh"
printf '%s\n' 'Installing Kite…'
"$PACKAGE_DIR/scripts/install.sh" "$STAGE/Kite.app"
if [ "${KITE_MAC_INSTALL_NO_OPEN:-0}" != 1 ]; then /usr/bin/open "$HOME/Applications/Kite.app"; fi
