#!/bin/bash
# Checks copying links: File > Copy Link (and with title), and the right-click menus of tabs and of apps in the rail.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

source scripts/test-lib.sh
build_checks Tests/Links/main.swift
SATELLITE_HOME="$WORK/home" "$CHECKS"
