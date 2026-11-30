#!/bin/bash
# Checks terminal panes against your real login shell: launching, PATH, bracketed (safe) paste, refusing an unsafe
# paste, restarting an ended session, the assistants panel, and Send to Assistant into a terminal. Runs as a
# background process with an off-screen window and a throwaway SATELLITE_HOME; your clipboard isn't touched.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

source scripts/test-lib.sh
build_checks Tests/Terminal/main.swift
SATELLITE_HOME="$WORK/home" "$CHECKS"
