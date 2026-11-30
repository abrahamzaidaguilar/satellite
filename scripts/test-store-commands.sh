#!/bin/bash
# Checks that the extensions of a satellite-extensions checkout (and, if given, orgcs-remote) expose their commands.
#
#   scripts/test-store-commands.sh [path/to/satellite-extensions] [path/to/orgcs-remote]
#
# Defaults: ../satellite-extensions, and orgcs-remote in Satellite's own extensions folder if it is there.
set -euo pipefail
cd "$(dirname "$0")/.."
STORE="${1:-../satellite-extensions}"
REMOTE="${2:-$HOME/Library/Application Support/Satellite/Extensions/orgcs-remote}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/home/Extensions"
for manifest in "$STORE"/*/manifest.json; do
    folder="$(dirname "$manifest")"
    cp -R "$folder" "$WORK/home/Extensions/$(basename "$folder")"
done
if [[ -f "$REMOTE/manifest.json" ]]; then
    rsync -a --exclude .git --exclude client "$REMOTE/" "$WORK/home/Extensions/orgcs-remote/"
fi

source scripts/test-lib.sh
build_checks Tests/StoreCommands/main.swift
SATELLITE_HOME="$WORK/home" "$CHECKS"
