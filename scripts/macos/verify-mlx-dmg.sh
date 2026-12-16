#!/bin/bash
set -euo pipefail

if [[ "$#" != 1 || ! -f "$1" ]]; then
    printf 'Usage: %s <Aides DMG>\n' "$0" >&2
    exit 64
fi

fixture="$(mktemp -d "${TMPDIR:-/tmp}/aides-verify-dmg.XXXXXXXX")"
mount_dir="$fixture/image"
mkdir "$mount_dir"
cleanup() {
    hdiutil detach "$mount_dir" >/dev/null 2>&1 || true
    rmdir "$mount_dir"
    rm -rf "$fixture"
}
trap cleanup EXIT
hdiutil attach -nobrowse -readonly -mountpoint "$mount_dir" "$1" >/dev/null

app="$fixture/Aides.app"
ditto "$mount_dir/Aides.app" "$app"
helper_dir="$app/Contents/Helpers"
codesign --verify --deep --strict "$app"
test -x "$helper_dir/AidesServer"
test -x "$helper_dir/AidesComponentRunner"
test -s "$helper_dir/../Resources/Licenses/quickjs/LICENSE"
if [[ -x "$helper_dir/AidesLinuxVM" || "${AIDES_ENABLE_LINUX_VM:-0}" == 1 ]]; then
    bash "$(dirname "$0")/verify-linux-vm.sh" "$app/Contents"
fi
test -s "$helper_dir/mlx.metallib"
test -d "$helper_dir/swift-transformers_Hub.bundle"

status=0
(cd "$fixture" && "$helper_dir/AidesServer" mlx-smoke) || status=$?
if [[ "$status" == 69 && "${GITHUB_ACTIONS:-false}" == true ]]; then
    printf 'DMG signature and MLX payload verified. This runner exposes no Metal GPU.\n'
    exit 0
elif [[ "$status" != 0 ]]; then
    exit "$status"
fi

if [[ -n "${AIDES_VERIFY_MODEL_CACHE:-}" ]]; then
    script_dir="$(cd "$(dirname "$0")" && pwd -P)"
    python3 -u "$script_dir/../test-mlx.py" "$helper_dir/AidesServer" --model-cache "$AIDES_VERIFY_MODEL_CACHE"
fi
