#!/bin/bash
# Checks microphone and camera access from pages (the Service Cloud Voice softphone), with fake capture devices.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

source scripts/test-lib.sh
build_checks Tests/Media/main.swift
SATELLITE_FAKE_MEDIA=1 SATELLITE_HOME="$WORK/home" "$CHECKS"
