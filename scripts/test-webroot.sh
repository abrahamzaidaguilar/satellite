#!/bin/bash
# Checks extension pages: web_root served at satellite-ext://<id>/, its limits, and sidebar items that open it.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

source scripts/test-lib.sh
build_checks Tests/WebRoot/main.swift
SATELLITE_HOME="$WORK/home" "$CHECKS"
