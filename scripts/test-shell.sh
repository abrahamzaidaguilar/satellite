#!/bin/bash
# Checks the Satellite shell (Ctrl+`, View > Satellite Shell): its prompt, `sat`, and what pages can't reach.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

source scripts/test-lib.sh
build_checks Tests/Shell/main.swift
SATELLITE_HOME="$WORK/home" "$CHECKS"
