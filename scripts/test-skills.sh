#!/bin/bash
# Checks the Claude Code skills store: list, install (verified, with origin), update and remove, using the local
# source and throwaway folders.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

source scripts/test-lib.sh
build_checks Tests/Skills/main.swift

export SATELLITE_HOME="$WORK/home"
export SATELLITE_SKILLS_STORE_DIR="$WORK/repo"
export SATELLITE_SKILLS_DIR="$WORK/installed"
mkdir -p "$SATELLITE_SKILLS_STORE_DIR" "$SATELLITE_SKILLS_DIR"
"$CHECKS"
