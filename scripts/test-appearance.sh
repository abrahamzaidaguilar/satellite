#!/bin/bash
# Checks dark mode (Settings > General > Appearance) and satellite.appearance, in pages and through an installed extension.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

source scripts/test-lib.sh
build_checks Tests/Appearance/main.swift
SATELLITE_HOME="$WORK/home" "$CHECKS"
