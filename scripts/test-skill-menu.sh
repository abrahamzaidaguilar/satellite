#!/bin/bash
# Checks the right-click "Run Claude Skill on This" menu: which skills are listed, the line sent to the terminal and where
# the submenu goes.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"; export WORK
trap 'rm -rf "$WORK"' EXIT
source scripts/test-lib.sh
build_checks Tests/SkillMenu/main.swift
SATELLITE_HOME="$WORK/home" "$CHECKS"
