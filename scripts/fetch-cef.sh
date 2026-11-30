#!/bin/bash
# Downloads the Chromium Embedded Framework (CEF) binary distribution Satellite builds against into Vendor/cef.
# The version is pinned here, and the archive is checked against the SHA-1 the CEF build server publishes, so
# the engine only changes when these lines do. Vendor/ is ignored by git (the framework is ~250 MB).
#
#   scripts/fetch-cef.sh          # for this Mac's architecture
#   ARCH=macosx64 scripts/fetch-cef.sh
set -euo pipefail
command -v cmake >/dev/null || { echo "CEF needs cmake to build its wrapper library (brew install cmake)." >&2; exit 1; }
cd "$(dirname "$0")/.."

CEF_VERSION="158.0.6+g23f1736+chromium-158.0.8127.89"
ARCH="${ARCH:-$([[ "$(uname -m)" == arm64 ]] && echo macosarm64 || echo macosx64)}"
case "$ARCH" in
    macosarm64) SHA1="63faae7ccd6a497430c06d26b17c4cac20dca387" ;;
    macosx64)   SHA1="49f270a76788af4ff8d5d6de05b1adf22377108c" ;;
    *) echo "Unknown ARCH $ARCH" >&2; exit 1 ;;
esac

DEST="Vendor/cef"
STAMP="$DEST/.version"
WRAPPER="$DEST/build/libcef_dll_wrapper/libcef_dll_wrapper.a"
build_wrapper() {
    # The C++ wrapper (libcef_dll_wrapper) is shipped as source; it's built with CEF's own CMake so its flags match.
    local arch; arch="$([[ "$ARCH" == macosarm64 ]] && echo arm64 || echo x86_64)"
    mkdir -p "$DEST/build"
    (cd "$DEST/build" && cmake -G "Unix Makefiles" -DPROJECT_ARCH="$arch" -DCMAKE_BUILD_TYPE=Release .. >/dev/null \
        && make -j"$(sysctl -n hw.ncpu)" libcef_dll_wrapper >/dev/null)
    echo "Built $WRAPPER"
}

if [[ -f "$STAMP" && "$(cat "$STAMP")" == "$CEF_VERSION $ARCH" ]]; then
    [[ -f "$WRAPPER" ]] || build_wrapper
    echo "CEF $CEF_VERSION ($ARCH) is in $DEST"
    exit 0
fi

NAME="cef_binary_${CEF_VERSION}_${ARCH}_minimal"
URL="https://cef-builds.spotifycdn.com/$(python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$NAME.tar.bz2")"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "Downloading $NAME..."
curl -fL --progress-bar "$URL" -o "$WORK/cef.tar.bz2"
echo "$SHA1  $WORK/cef.tar.bz2" | shasum -a 1 -c -
mkdir -p "$WORK/x"
tar -xjf "$WORK/cef.tar.bz2" -C "$WORK/x"

rm -rf "$DEST"
mkdir -p "$(dirname "$DEST")"
mv "$WORK/x/$NAME" "$DEST"
build_wrapper
echo "$CEF_VERSION $ARCH" > "$STAMP"
echo "CEF is in $DEST"
