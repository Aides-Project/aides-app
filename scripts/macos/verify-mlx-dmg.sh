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
python3 -I "$(dirname "$0")/privacy.py" verify "$app"
bash "$(dirname "$0")/verify-desktop-resources.sh" "$app/Contents/Resources/Aides_AidesDesktop.bundle"
test -x "$helper_dir/AidesServer"
test -x "$helper_dir/AidesComponentRunner"
test -s "$helper_dir/../Resources/Licenses/quickjs/LICENSE"
test -s "$helper_dir/../Resources/Licenses/mlx-swift-lm/LICENSE"
test "$("$helper_dir/AidesServer" --version)" = "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
test "$(plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes.0 raw "$app/Contents/Info.plist")" = aides
test -s "$helper_dir/../Resources/Licenses/AidesOffice/OpenXML-LICENSE.txt"
test -s "$helper_dir/../Resources/Licenses/AidesOffice/LICENSE.TXT"
for helper in AidesServer AidesComponentRunner AidesCanvasRunner AidesFormatRunner AidesOffice; do
    codesign --verify --strict "$helper_dir/$helper"
    test "$(lipo -archs "$helper_dir/$helper")" = arm64
done
bash "$(dirname "$0")/canvas-runner.sh" verify "$app/Contents"
codesign --verify --deep --strict "$app"
python3 -I "$(dirname "$0")/test-data.py" "$helper_dir/AidesFormatRunner"
python3 -I "$(dirname "$0")/test-chat-pdf.py" "$helper_dir/AidesFormatRunner"
# Exercise the packaged JS runtime without giving the helper a broker or any credentials.
component_result="$(env -i "$helper_dir/AidesComponentRunner" <<'JSON'
{"source":"function main(input, sdk) { return input.value + sdk.runtime.version; }","input":{"value":41}}
JSON
)"
[[ "$component_result" == '=42' ]] || { echo 'Component runner smoke test failed.' >&2; exit 1; }
python3 "$(dirname "$0")/test-office.py" "$helper_dir/AidesOffice"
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
