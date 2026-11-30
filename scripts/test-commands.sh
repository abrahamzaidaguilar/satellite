#!/bin/bash
# Checks commands extensions expose (satellite.commands): running them with arguments, results, the palette, agents.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

source scripts/test-lib.sh
build_checks Tests/Commands/main.swift
SATELLITE_HOME="$WORK/home" "$CHECKS"
