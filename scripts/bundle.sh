#!/bin/bash
# Builds Satellite and wraps it into dist/Satellite.app (ad-hoc signed).
#
#   scripts/bundle.sh [release|debug]
#
# The version is stamped into the BUILT bundle only. CI passes VERSION from the release tag; local builds
# use Resources/next-version, else the newest git tag (or 0.1.0 before the first release). Info.plist keeps a
# placeholder.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
# The web engine (Chromium Embedded Framework): downloaded once, pinned by scripts/fetch-cef.sh.
scripts/fetch-cef.sh
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN="$BIN_DIR/Satellite"
BUNDLE_ID="com.kcontreras.satellite"

APP="dist/Satellite.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Satellite"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"   # SwiftTerm's MIT license must ship with the app
cp Vendor/cef/LICENSE.txt "$APP/Contents/Resources/CEF-LICENSE.txt"
cp Vendor/cef/CREDITS.html "$APP/Contents/Resources/Chromium-CREDITS.html"   # Chromium's third-party notices

# Chromium's framework, and the helper apps its subprocesses run as. CEF finds both by these exact names: the
# framework in Contents/Frameworks, and "<App> Helper", "<App> Helper (GPU)" and so on next to it, each with a
# bundle id of the main one plus ".helper", ".helper.gpu"...
ditto "Vendor/cef/Release/Chromium Embedded Framework.framework" "$APP/Contents/Frameworks/Chromium Embedded Framework.framework"
for variant in "::" " (Alerts):.alerts" " (GPU):.gpu" " (Plugin):.plugin" " (Renderer):.renderer"; do
    suffix="${variant%%:*}"
    idsuffix="${variant##*:}"
    HELPER="$APP/Contents/Frameworks/Satellite Helper$suffix.app"
    mkdir -p "$HELPER/Contents/MacOS"
    cp "$BIN_DIR/SatelliteHelper" "$HELPER/Contents/MacOS/Satellite Helper$suffix"
    cat > "$HELPER/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Satellite Helper$suffix</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID.helper$idsuffix</string>
    <key>CFBundleName</key><string>Satellite Helper$suffix</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><string>1</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PLIST
done

# Device management: with MANAGEMENT_PROFILE set to an enrollment profile (satellite-admin profile --out ...),
# bake it in so every copy of this build enrolls with that admin on first launch. See tools/satellite-admin.
if [[ -n "${MANAGEMENT_PROFILE:-}" ]]; then
    [[ -f "$MANAGEMENT_PROFILE" ]] || { echo "MANAGEMENT_PROFILE is set but $MANAGEMENT_PROFILE doesn't exist." >&2; exit 1; }
    head -1 "$MANAGEMENT_PROFILE" | grep -q '^satadm1\.' || { echo "$MANAGEMENT_PROFILE isn't a Satellite enrollment profile." >&2; exit 1; }
    cp "$MANAGEMENT_PROFILE" "$APP/Contents/Resources/management.profile"
    echo "Baked in the management profile; this build enrolls automatically."
fi
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Version: VERSION env (CI) > Resources/next-version (what this branch becomes, so extensions that need its features
# load in a local build) > newest tag > 0.1.0. Always plain major.minor.patch, which is what the updater compares.
VERSION="${VERSION:-}"
if [[ -z "$VERSION" && -f Resources/next-version ]]; then
    VERSION="$(tr -d '[:space:]' < Resources/next-version)"
fi
if [[ -z "$VERSION" ]]; then
    VERSION="$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)"
fi
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || VERSION="0.1.0"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$VERSION" "$APP/Contents/Info.plist"

# Build info shown in Settings > General.
COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo "no commit")"
if [[ "$COMMIT" != "no commit" ]] && ! git diff --quiet HEAD 2>/dev/null; then COMMIT="$COMMIT (modified)"; fi
plutil -insert SatelliteBuild -string "$COMMIT" "$APP/Contents/Info.plist"
echo "Stamped version $VERSION ($COMMIT)"

# App icon: Resources/Icon.png -> AppIcon.icns.
if [[ -f Resources/Icon.png ]]; then
    ICONSET="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$ICONSET"
    for size in 16 32 128 256 512; do
        sips -z "$size" "$size" Resources/Icon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
        sips -z $((size * 2)) $((size * 2)) Resources/Icon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

# Sign from the inside out (the framework, each helper, then the app), as the outer signature covers the inner ones.
SIGN_ID="${SIGN_IDENTITY:--}"
codesign --force --sign "$SIGN_ID" "$APP/Contents/Frameworks/Chromium Embedded Framework.framework/Libraries/"*.dylib
codesign --force --sign "$SIGN_ID" "$APP/Contents/Frameworks/Chromium Embedded Framework.framework"
for HELPER in "$APP/Contents/Frameworks/"*Helper*.app; do
    codesign --force --sign "$SIGN_ID" --entitlements Resources/Helper.entitlements "$HELPER"
done
codesign --force --sign "$SIGN_ID" --identifier "$BUNDLE_ID" --entitlements Resources/Satellite.entitlements "$APP"

# Nudge Finder/LaunchServices so the icon shows up (it caches aggressively when a bundle is recreated).
touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true

echo "Built $APP"
