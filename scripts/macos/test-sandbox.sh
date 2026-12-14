#!/bin/bash
# Use a throwaway signed executable and the actual macOS Seatbelt backend.
set -euo pipefail
cd "$(dirname "$0")/../.."
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15" -O -parse-as-library \
    -module-cache-path "$stage/modules" -o "$stage/Probe" \
    Sources/AidesServer/Sandbox/*.swift Tests/Fixtures/Sandbox/Probe.swift
codesign --force --sign - "$stage/Probe"
codesign --verify --strict "$stage/Probe"
AIDES_PROBE_SECRET=test-only "$stage/Probe" 9</dev/null
