#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc RecoverySupport.swift PlaybackProbe.swift tests/RecoveryTests.swift -o "$tmp/recovery-tests"
"$tmp/recovery-tests"
# Compile only: never launch the menu app or hardware helpers.
swiftc -typecheck RecoverySupport.swift PlaybackProbe.swift main.swift
swiftc -typecheck setrate.swift
swiftc -typecheck displayretime.swift
bash -n build-app.sh
plutil -lint Info.plist
