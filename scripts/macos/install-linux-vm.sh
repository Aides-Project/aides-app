#!/bin/bash
# Only for a staging bundle. This script never fetches guest assets.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd -P)"
repo="$(cd "$here/../.." && pwd -P)"
contents="$1"
identity="$2"
[[ "$(uname -m)" == arm64 && "$(sw_vers -productVersion | cut -d. -f1)" -ge 26 ]] ||
    { echo "AidesLinuxVM requires an Apple silicon Mac with macOS 26 or later." >&2; exit 1; }

package="$repo/Helpers/LinuxVM"
scratch="${AIDES_LINUX_VM_SWIFTPM_DIR:-$package/.build}"
args=(--package-path "$package" --scratch-path "$scratch" --disable-automatic-resolution -c release)
swift build "${args[@]}" --product AidesLinuxVM
products="$(swift build "${args[@]}" --show-bin-path)"
vm="$contents/Helpers/AidesLinuxVM"
install -m 755 "$products/AidesLinuxVM" "$vm"
sign=(codesign --force --sign "$identity" --entitlements "$package/entitlements.plist")
if [[ "$identity" != - ]]; then
    sign+=(--options runtime --timestamp)
    if [[ -n "${AIDES_CODESIGN_KEYCHAIN:-}" ]]; then
        sign+=(--keychain "$AIDES_CODESIGN_KEYCHAIN")
    fi
fi
"${sign[@]}" "$vm"
for dependency in "$scratch"/checkouts/*; do
    for notice in "$dependency"/LICENSE* "$dependency"/COPYING* "$dependency"/NOTICE*; do
        [[ -f "$notice" ]] || continue
        target="$contents/Resources/Licenses/LinuxVM/$(basename "$dependency")"
        mkdir -p "$target"
        install -m 644 "$notice" "$target/$(basename "$notice")"
    done
done

# Optional offline assets must have been explicitly prepared for this installation.
# Verify the final copy, before signing the containing app.
if [[ -n "${AIDES_LINUX_VM_ASSETS:-}" ]]; then
    destination="$contents/Resources/LinuxVM"
    mkdir -p "$destination"
    for name in kernel init.tgz alpine.tgz; do
        [[ ! -L "$AIDES_LINUX_VM_ASSETS/$name" && -f "$AIDES_LINUX_VM_ASSETS/$name" ]] ||
            { echo "Missing or symlinked VM asset: $name." >&2; exit 1; }
        install -m 644 "$AIDES_LINUX_VM_ASSETS/$name" "$destination/$name"
    done
    python3 "$here/prepare-linux-vm.py" --verify "$destination"
fi
codesign --verify --strict "$vm"
