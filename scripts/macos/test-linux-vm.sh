#!/bin/bash
# CPU, files, Ethernet and exit status are checked in the guest, never by a host shell fallback.
set -euo pipefail
cd "$(dirname "$0")/../.."
: "${AIDES_LINUX_VM_ASSETS:?Run prepare-linux-vm.py with approval first}"
stage="$(mktemp -d /private/tmp/aides-vm-test.XXXXXXXX)"
trap 'rm -rf "$stage"' EXIT
app="$stage/Aides Preview.app"
contents="$app/Contents"
host="$contents/Helpers/AidesServer"
vm="$contents/Helpers/AidesLinuxVM"
mkdir -p "$contents/Helpers" "$contents/MacOS" "$contents/Resources"
cp scripts/macos/Info.plist "$contents/Info.plist"
plutil -replace CFBundleIdentifier -string org.typogalaxy.aides.preview "$contents/Info.plist"
swiftc -swift-version 6 -parse-as-library -O -target arm64-apple-macosx15 -module-cache-path "$stage/modules" \
    Sources/AidesServer/Sandbox/*.swift Tests/Fixtures/Sandbox/LinuxProbe.swift -o "$host"
codesign --force --sign - "$host"
install -m 755 "$host" "$contents/MacOS/AidesDesktop"
codesign --force --sign - "$app"
"$host" --missing

bash scripts/macos/install-linux-vm.sh "$contents" -
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
bash scripts/macos/verify-linux-vm.sh "$contents"
status=0
"$vm" || status=$?
[[ "$status" == 77 ]] || { echo "Direct invocation unexpectedly allowed" >&2; exit 1; }
AIDES_PROBE_SECRET=test-only "$host" --accept

# Simulate losing the isolated server while its own VM helper is running.
"$host" --busy &
parent=$!
child=""
for ((i=0; i<60; i++)); do
    child="$(pgrep -P "$parent" -x AidesLinuxVM || true)"
    [[ -z "$child" ]] || break
    sleep 0.05
done
[[ "$child" =~ ^[1-9][0-9]*$ ]] || { echo "Expected one VM helper" >&2; exit 1; }
sleep 1
[[ "$(pgrep -P "$parent" -x AidesLinuxVM)" == "$child" ]] ||
    { echo "VM helper changed before parent loss" >&2; exit 1; }
kill -KILL "$parent"
wait "$parent" 2>/dev/null || true
for ((i=0; i<60; i++)); do
    if ! kill -0 "$child" 2>/dev/null; then break; fi
    sleep 0.05
done
if kill -0 "$child" 2>/dev/null; then echo "Orphaned VM helper" >&2; exit 1; fi
echo "PASS VM helper exited after parent loss"

# Negative checks mutate only the nested test copy.
mv "$contents/Resources/LinuxVM/kernel" "$stage/kernel"
codesign --force --sign - "$app"
"$host" --missing
printf broken > "$contents/Resources/LinuxVM/kernel"
codesign --force --sign - "$app"
"$host" --corrupt
mv -f "$stage/kernel" "$contents/Resources/LinuxVM/kernel"
cp "$vm" "$stage/vm-sealed"
codesign --force --sign - "$vm"
codesign --force --sign - "$app"
"$host" --missing
mv -f "$stage/vm-sealed" "$vm"
codesign --force --sign - "$app"
printf tampered >> "$vm"
"$host" --missing
