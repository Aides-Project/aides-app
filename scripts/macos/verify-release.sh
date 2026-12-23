#!/bin/bash
set -euo pipefail
if [[ $# -lt 3 || $# -gt 4 || ! "$2" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ || ! "$3" =~ ^[1-9][0-9]*$ || ( $# == 4 && "$4" != --record ) ]]; then
    echo 'Usage: verify-release.sh <dmg> <tag> <build> [--record]' >&2
    exit 64
fi
script_dir="$(cd "$(dirname "$0")" && pwd -P)"
# macOS Bash 3.2 does not reliably apply errexit to standalone [[ ... ]].
fail() { echo "$1" >&2; exit 1; }
dmg="$1"
[[ -f "$dmg" && "${dmg##*/}" == "Aides-${2#v}-arm64.dmg" ]] || fail "Missing or misnamed release DMG."
stage="$(mktemp -d "${TMPDIR:-/tmp}/aides-verify-release.XXXXXXXX")"
mount="$stage/image"
mkdir "$mount"
cleanup() {
    hdiutil detach "$mount" >/dev/null 2>&1 || true
    rmdir "$mount"
    rmdir "$stage"
}
trap cleanup EXIT
channel="${AIDES_RELEASE_CHANNEL:-production}"
case "$channel" in
    github)
        [[ "${2#v}" == 0.8.0 && "$3" -gt 16 ]] || fail "GitHub requires 0.8.0 and build > 16."
        feed=https://github.com/Aides-Project/aides-app/releases/latest/download/appcast.xml
        ;;
    production)
        feed=https://download.aides.dev/macos/appcast.xml
        xcrun stapler validate "$dmg"
        codesign --verify --strict "$dmg"
        spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
        ;;
    *) exit 64 ;;
esac
hdiutil attach -nobrowse -readonly -mountpoint "$mount" "$dmg" >/dev/null
app="$mount/Aides.app"
contents="$app/Contents"
framework="$contents/Frameworks/Sparkle.framework"
require_plist() {
    local value
    value="$(plutil -extract "$1" raw "$contents/Info.plist")"
    [[ "$value" == "$2" ]] || fail "Unexpected Info.plist value for $1."
}
require_plist CFBundleIdentifier org.typogalaxy.aides
require_plist CFBundleExecutable AidesDesktop
require_plist CFBundleShortVersionString "${2#v}"
require_plist CFBundleVersion "$3"
minimum=15.0
require_plist LSMinimumSystemVersion "$minimum"
require_plist CFBundleURLTypes.0.CFBundleURLSchemes.0 aides
require_plist SUFeedURL "$feed"
bash "$script_dir/verify-sparkle-link.sh" "$contents/MacOS/AidesDesktop"
require_plist SUPublicEDKey coNeb5xea8czBpJQH8QKpH24RrR60wJlcLfPEjySKss=
for flag in SUVerifyUpdateBeforeExtraction SURequireSignedFeed SUEnableAutomaticChecks; do
    require_plist "$flag" true
done
require_plist SUAllowsAutomaticUpdates false
python3 -I "$(dirname "$0")/privacy.py" verify "$app"
if [[ "$channel" == production ]]; then
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose=2 "$app"
    team="$(codesign -dv --verbose=4 "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
    [[ "$team" =~ ^[A-Z0-9]{10}$ ]] || fail "Invalid signing team."
else
    team=adhoc
fi
for product in "$dmg" "$app" "$contents/Helpers/AidesServer" "$contents/Helpers/AidesComponentRunner" "$contents/Helpers/AidesFormatRunner" "$contents/Helpers/AidesOffice" \
               "$framework" "$framework/Versions/Current/Autoupdate" "$framework/Versions/Current/Updater.app" \
               "$framework/Versions/Current/XPCServices/"*.xpc; do
    # GitHub DMGs are authenticated by Sparkle. Check the ad hoc signature on every bundled product.
    if [[ "$channel" == github && "$product" == "$dmg" ]]; then continue; fi
    codesign --verify --strict "$product"
    info="$(codesign -dv --verbose=4 "$product" 2>&1)"
    if [[ "$channel" == github ]]; then
        grep -qx 'Signature=adhoc' <<< "$info"
        continue
    fi
    grep -q '^Authority=Developer ID Application:' <<< "$info"
    grep -qx "TeamIdentifier=$team" <<< "$info"
    grep -q '^Timestamp=' <<< "$info"
done
required_arch=arm64
for binary in "$contents/MacOS/AidesDesktop" "$contents/Helpers/AidesServer" "$contents/Helpers/AidesComponentRunner" "$contents/Helpers/AidesFormatRunner" "$contents/Helpers/AidesOffice"; do
    architecture="$(lipo -archs "$binary")"
    [[ "$architecture" == "$required_arch" ]] || fail "Unexpected architecture for $binary."
done
server_version="$("$contents/Helpers/AidesServer" --version)"
[[ "$server_version" == "${2#v}" ]] || fail "Unexpected App Server version."
[[ -s "$contents/Resources/mlx.metallib" && -d "$contents/Resources/swift-transformers_Hub.bundle" ]] || fail "Missing MLX resources."
# Check the actual packaged UI resources against the tagged checkout, including restored CI builds.
for resource in "$script_dir"/../../Sources/AidesDesktop/Resources/*.json; do
    cmp "$resource" "$contents/Resources/Aides_AidesDesktop.bundle/$(basename "$resource")"
done
for notice in Aides.txt AidesOffice/OpenXML-LICENSE.txt AidesOffice/LICENSE.TXT quickjs/LICENSE mlx-swift-lm/LICENSE Sparkle/LICENSE; do
    [[ -s "$contents/Resources/Licenses/$notice" ]] || fail "Missing license: $notice."
done
if [[ "${4:-}" == --record ]]; then
    node "$script_dir/deliver/record.mjs" "$dmg" "$2" "$3" "$minimum" "$required_arch"
else
    node "$script_dir/deliver/record.mjs" "$dmg" "$2" "$3"
fi
printf 'Verified signing %s, release %s, build %s and signed Sparkle inputs.\n' "$team" "${2#v}" "$3"
