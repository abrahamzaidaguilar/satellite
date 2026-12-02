#!/bin/bash
# Checks OwnerAuthentication (Touch ID or the Mac's password before something sensitive opens): it asks on every call,
# passes the reason on, and answers no when it isn't proven. No person or prompt is needed. It depends on nothing else
# in the app, so it is compiled alone (no Chromium bundle).
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/src"
cp Tests/OwnerAuth/main.swift "$WORK/src/main.swift"
swiftc -sdk "$(xcrun --sdk macosx --show-sdk-path)" -target arm64-apple-macos14 \
    Sources/Satellite/OwnerAuthentication.swift "$WORK/src/main.swift" -framework AppKit -framework LocalAuthentication \
    -o "$WORK/OwnerAuthChecks"
"$WORK/OwnerAuthChecks"
