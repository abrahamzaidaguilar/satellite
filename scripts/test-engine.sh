#!/bin/bash
# Checks the web engine layer (WebEngine.swift over Chromium): pages, worlds, user scripts, message handlers, frames.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

source scripts/test-lib.sh
build_checks Tests/Engine/main.swift
SATELLITE_HOME="$WORK/home" "$CHECKS"
