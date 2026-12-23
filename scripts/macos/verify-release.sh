#!/bin/bash
set -euo pipefail
if [[ $# -lt 3 || $# -gt 4 || ! "$2" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ || ! "$3" =~ ^[1-9][0-9]*$ || ( $# == 4 && "$4" != --record ) ]]; then
    echo 'Usage: verify-release.sh <dmg> <tag> <build> [--record]' >&2
    exit 64
fi
script_dir="$(cd "$(dirname "$0")" && pwd -P)"
dmg="$1"
[[ -f "$dmg" && "${dmg##*/}" == "Aides-${2#v}-arm64.dmg" ]]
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
        [[ "${2#v}" == 0.8.0 && "$3" -gt 16 ]]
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
plist() { plutil -extract "$1" raw "$contents/Info.plist"; }
[[ "$(plist CFBundleIdentifier)" == org.typogalaxy.aides ]]
[[ "$(plist CFBundleExecutable)" == AidesDesktop ]]
[[ "$(plist CFBundleShortVersionString)" == "${2#v}" && "$(plist CFBundleVersion)" == "$3" ]]
[[ "$(plist LSMinimumSystemVersion)" == 15.0 && "$(plist CFBundleURLTypes.0.CFBundleURLSchemes.0)" == aides ]]
[[ "$(plist SUFeedURL)" == "$feed" ]]
bash "$script_dir/verify-sparkle-link.sh" "$contents/MacOS/AidesDesktop"
[[ "$(plist SUPublicEDKey)" == coNeb5xea8czBpJQH8QKpH24RrR60wJlcLfPEjySKss= ]]
for flag in SUVerifyUpdateBeforeExtraction SURequireSignedFeed SUEnableAutomaticChecks; do
    [[ "$(plist "$flag")" == true ]]
done
[[ "$(plist SUAllowsAutomaticUpdates)" == false ]]
python3 -I "$(dirname "$0")/privacy.py" verify "$app"
if [[ "$channel" == production ]]; then
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose=2 "$app"
    team="$(codesign -dv --verbose=4 "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
    [[ "$team" =~ ^[A-Z0-9]{10}$ ]]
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
for binary in "$contents/MacOS/AidesDesktop" "$contents/Helpers/AidesServer" "$contents/Helpers/AidesComponentRunner" "$contents/Helpers/AidesFormatRunner" "$contents/Helpers/AidesOffice"; do
    [[ "$(lipo -archs "$binary")" == arm64 ]]
done
[[ "$("$contents/Helpers/AidesServer" --version)" == "${2#v}" ]]
[[ -s "$contents/Resources/mlx.metallib" && -d "$contents/Resources/swift-transformers_Hub.bundle" ]]
# Check the actual packaged UI resources against the tagged checkout, including restored CI builds.
for resource in "$script_dir"/../../Sources/AidesDesktop/Resources/*.json; do
    cmp "$resource" "$contents/Resources/Aides_AidesDesktop.bundle/$(basename "$resource")"
done
for notice in Aides.txt AidesOffice/OpenXML-LICENSE.txt AidesOffice/LICENSE.TXT quickjs/LICENSE mlx-swift-lm/LICENSE Sparkle/LICENSE; do
    [[ -s "$contents/Resources/Licenses/$notice" ]]
done
if [[ "${4:-}" == --record ]]; then
    node "$script_dir/deliver/record.mjs" "$dmg" "$2" "$3" "$(plist LSMinimumSystemVersion)" "$(lipo -archs "$contents/MacOS/AidesDesktop")"
else
    node "$script_dir/deliver/record.mjs" "$dmg" "$2" "$3"
fi
printf 'Verified signing %s, release %s, build %s and signed Sparkle inputs.\n' "$team" "${2#v}" "$3"
