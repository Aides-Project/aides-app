#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd -P)"
repo="$(cd "$script_dir/../.." && pwd -P)"
cd "$repo"

version="${1:-}"
build_number="${2:-26}"
output_dir="${AIDES_DIST_DIR:-$repo/dist}"
swiftpm_dir="${AIDES_PACKAGE_SWIFTPM_DIR:-$repo/.build}"
identity="${AIDES_CODESIGN_IDENTITY:--}"
notarize="${AIDES_NOTARIZE:-0}"
feed_url="${AIDES_UPDATE_FEED_URL:-}"
update_key="${AIDES_UPDATE_PUBLIC_KEY:-}"

if [[ -n "$version" && ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$build_number" =~ ^[1-9][0-9]*$ ]]; then
    printf 'Usage: package.sh [major.minor.patch] [positive build number]\n' >&2
    exit 64
fi
check_build() {
    if [[ "$1" == 0.9.1 && "$build_number" -le 25 ]]; then
        printf 'Aides 0.9.1 requires a build newer than 0.9.0 (25).\n' >&2
        exit 64
    fi
}
check_build "$version"
case "$notarize" in
    0) ;;
    1)
        if [[ "$identity" == - || -z "${AIDES_NOTARY_KEY_FILE:-}" || -z "${AIDES_NOTARY_KEY_ID:-}" || -z "${AIDES_NOTARY_ISSUER:-}" ]]; then
            printf 'Notarization requires Developer ID signing and App Store Connect notarization credentials.\n' >&2
            exit 64
        fi
        ;;
    *)
        printf 'AIDES_NOTARIZE must be 0 or 1.\n' >&2
        exit 64
        ;;
esac
if [[ "$(uname -m)" != arm64 || "${AIDES_ENABLE_MLX:-1}" == 0 ]]; then
    printf 'The Aides DMG requires a native Apple-silicon build with MLX enabled.\n' >&2
    exit 1
fi
if [[ -n "$feed_url" || -n "$update_key" ]]; then
    if [[ "${AIDES_RELEASE_CHANNEL:-production}" == github ]]; then
        if [[ "$version" != 0.9.1 || "$build_number" -le 25 || "$identity" != - || "$notarize" != 0 ||
              "$feed_url" != https://github.com/Aides-Project/aides-app/releases/latest/download/appcast.xml ||
              "$update_key" != coNeb5xea8czBpJQH8QKpH24RrR60wJlcLfPEjySKss= ]]; then
            echo 'Invalid GitHub update configuration.' >&2
            exit 64
        fi
    elif [[ "$feed_url" != https://download.aides.dev/macos/appcast.xml || "$update_key" != coNeb5xea8czBpJQH8QKpH24RrR60wJlcLfPEjySKss= || "$notarize" != 1 || "$identity" != "Developer ID Application: "* ]]; then
        printf 'Update-enabled packages require the stable feed, original Sparkle key, Developer ID and notarization.\n' >&2
        exit 64
    fi
    export AIDES_ENABLE_SPARKLE=1
fi

python3 -I "$script_dir/privacy.py" check
bash "$repo/scripts/check-oauth-registrations.sh"
node "$script_dir/artwork-seed.mjs" verify-full
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd -P)"
stage="$(mktemp -d "$output_dir/.package.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
build_args=(--scratch-path "$swiftpm_dir" -c release -Xlinker -rpath -Xlinker '@executable_path/../Frameworks')
bin_dir="${AIDES_BUILD_PRODUCTS_DIR:-}"
if [[ -z "$bin_dir" ]]; then
    swift build "${build_args[@]}" --product AidesDesktop
    swift build "${build_args[@]}" --product AidesServer
    swift build "${build_args[@]}" --product AidesComponentRunner
    swift build "${build_args[@]}" --product AidesCanvasRunner
    swift build "${build_args[@]}" --product AidesFormatRunner
    bin_dir="$(swift build "${build_args[@]}" --show-bin-path)"
fi
# Do not trust the label on a restored CI artifact or the invoking client.
compiled_version="$("$bin_dir/AidesServer" --version)"
if [[ ! "$compiled_version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ || ( -n "$version" && "$compiled_version" != "$version" ) ]]; then
    echo 'The built App Server version does not match the requested version.' >&2
    exit 1
fi
version="$compiled_version"
check_build "$version"
bash "$script_dir/stage-executables.sh" "$bin_dir" "$stage/executables"
app="$stage/image/Aides.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Helpers" "$contents/Resources" "$contents/Frameworks"
cp "$script_dir/Info.plist" "$contents/Info.plist"
plutil -insert CFBundleShortVersionString -string "$version" "$contents/Info.plist"
plutil -insert CFBundleVersion -string "$build_number" "$contents/Info.plist"
install -m 755 "$stage/executables/AidesDesktop" "$contents/MacOS/AidesDesktop"
install -m 755 "$stage/executables/AidesComponentRunner" "$contents/Helpers/AidesComponentRunner"
install -m 755 "$stage/executables/AidesFormatRunner" "$contents/Helpers/AidesFormatRunner"
bash "$script_dir/build-office.sh" "$stage/office"
install -m 755 "$stage/office/AidesOffice" "$contents/Helpers/AidesOffice"
ditto "$stage/office/AidesOffice-Licenses" "$contents/Resources/Licenses/AidesOffice"
install -m 755 "$stage/executables/AidesServer" "$contents/Helpers/AidesServer"
ditto "$bin_dir/swift-transformers_Hub.bundle" "$contents/Resources/swift-transformers_Hub.bundle"
bash "$script_dir/prepare-mlx-metal.sh" "$swiftpm_dir/checkouts/mlx-swift" "$contents/Resources/mlx.metallib"
# The helper loader looks next to its executable. Keep signed data in Resources.
ln -s ../Resources/swift-transformers_Hub.bundle "$contents/Helpers/swift-transformers_Hub.bundle"
ln -s ../Resources/mlx.metallib "$contents/Helpers/mlx.metallib"
ditto "$bin_dir/Aides_AidesDesktop.bundle" "$contents/Resources/Aides_AidesDesktop.bundle"
bash "$script_dir/verify-desktop-resources.sh" "$contents/Resources/Aides_AidesDesktop.bundle"
install -m 644 "$script_dir/Resources/AppIcon.icns" "$contents/Resources/AppIcon.icns"
install -m 755 "$script_dir/aides-service" "$contents/Resources/aides-service"
for executable in "$contents/MacOS/AidesDesktop" "$contents/Helpers/AidesServer"; do
    if ! otool -l "$executable" | awk '$1 == "path" && $2 == "@executable_path/../Frameworks" { found=1 } END { exit !found }'; then
        install_name_tool -add_rpath '@executable_path/../Frameworks' "$executable"
    fi
done
ln -s /Applications "$stage/image/Applications"
xcrun swift-stdlib-tool --copy --platform macosx --destination "$contents/Frameworks" \
    --scan-executable "$contents/MacOS/AidesDesktop" --scan-executable "$contents/Helpers/AidesServer"

framework=""
if [[ "${AIDES_ENABLE_SPARKLE:-0}" == 1 ]]; then
    bash "$script_dir/verify-sparkle-link.sh" "$contents/MacOS/AidesDesktop"
    framework_source="$(find "$swiftpm_dir/artifacts/sparkle" -type d -name Sparkle.framework -print -quit)"
    [[ -n "$framework_source" ]] || { printf 'Unable to find the built Sparkle framework.\n' >&2; exit 1; }
    framework="$contents/Frameworks/Sparkle.framework"
    ditto "$framework_source" "$framework"
fi

notices="$contents/Resources/Licenses"
mkdir -p "$notices"
install -m 644 "$repo/LICENSE" "$notices/Aides.txt"
dependencies=("$swiftpm_dir"/checkouts/* "$repo/Vendor/quickjs")
if [[ -f "$repo/Vendor/mlx-swift-lm/LICENSE" ]]; then
    dependencies+=("$repo/Vendor/mlx-swift-lm")
fi
if [[ -n "$framework" ]]; then
    dependencies+=("$swiftpm_dir/artifacts/sparkle/Sparkle")
fi
for dependency in "${dependencies[@]}"; do
    for notice in "$dependency"/LICENSE* "$dependency"/COPYING* "$dependency"/NOTICE*; do
        [[ -f "$notice" ]] || continue
        folder="$notices/$(basename "$dependency")"
        mkdir -p "$folder"
        install -m 644 "$notice" "$folder/$(basename "$notice")"
    done
done

if [[ -n "$feed_url" ]]; then
    plutil -insert SUFeedURL -string "$feed_url" "$contents/Info.plist"
    plutil -insert SUPublicEDKey -string "$update_key" "$contents/Info.plist"
    plutil -insert SUVerifyUpdateBeforeExtraction -bool YES "$contents/Info.plist"
    plutil -insert SURequireSignedFeed -bool YES "$contents/Info.plist"
    plutil -insert SUEnableAutomaticChecks -bool YES "$contents/Info.plist"
    plutil -insert SUAllowsAutomaticUpdates -bool NO "$contents/Info.plist"
fi

python3 -I "$script_dir/privacy.py" prepare "$app" "$stage/desktop.plist"
sign=(codesign --force --sign "$identity")
if [[ "$identity" != - ]]; then
    sign+=(--options runtime --timestamp)
    if [[ -n "${AIDES_CODESIGN_KEYCHAIN:-}" ]]; then
        sign+=(--keychain "$AIDES_CODESIGN_KEYCHAIN")
    fi
fi
while IFS= read -r -d '' library; do
    "${sign[@]}" "$library"
done < <(find "$contents/Frameworks" -maxdepth 1 -type f -name '*.dylib' -print0)
"${sign[@]}" "$contents/Helpers/AidesComponentRunner"
bash "$script_dir/canvas-runner.sh" sign "$contents" "$stage/executables/AidesCanvasRunner" "${sign[@]:2}"
"${sign[@]}" "$contents/Helpers/AidesFormatRunner"
"${sign[@]}" --entitlements "$repo/Helpers/AidesOffice/entitlements.plist" "$contents/Helpers/AidesOffice"
"${sign[@]}" "$contents/Helpers/AidesServer"
if [[ "${AIDES_ENABLE_LINUX_VM:-0}" == 1 ]]; then
    bash "$script_dir/install-linux-vm.sh" "$contents" "$identity"
fi
if [[ -n "$framework" ]]; then
    framework_version="$framework/Versions/Current"
    "${sign[@]}" "$framework_version/Autoupdate"
    "${sign[@]}" "$framework_version/Updater.app"
    if [[ -d "$framework_version/XPCServices" ]]; then
        while IFS= read -r -d '' service; do
            "${sign[@]}" --preserve-metadata=entitlements "$service"
        done < <(find "$framework_version/XPCServices/" -type d -name '*.xpc' -print0)
    fi
    "${sign[@]}" "$framework"
fi
"${sign[@]}" --entitlements "$stage/desktop.plist" "$app"
python3 -I "$script_dir/privacy.py" verify-configured "$app"
bash "$script_dir/canvas-runner.sh" verify "$contents"
if [[ -x "$contents/Helpers/AidesLinuxVM" ]]; then
    bash "$script_dir/verify-linux-vm.sh" "$contents"
fi

notarize_file() {
    local target="$1" result="$stage/notary.json"
    xcrun notarytool submit "$target" --wait --key "$AIDES_NOTARY_KEY_FILE" \
        --key-id "$AIDES_NOTARY_KEY_ID" --issuer "$AIDES_NOTARY_ISSUER" --output-format json > "$result"
    if [[ "$(plutil -extract status raw "$result")" != Accepted ]]; then
        printf 'Notarization failed. Review submission %s in the notary log.\n' "$(plutil -extract id raw "$result")" >&2
        exit 1
    fi
}

if [[ "$notarize" == 1 ]]; then
    # Staple the app before producing the one and only release disk image.
    codesign -dv --verbose=4 "$app" 2>&1 | grep '^Authority=Developer ID Application:' >&2
    ditto -c -k --keepParent "$app" "$stage/notary-app.zip"
    notarize_file "$stage/notary-app.zip"
    xcrun stapler staple "$app" >&2
    xcrun stapler validate "$app" >&2
    codesign --verify --deep --strict "$app"
fi

architecture="$(uname -m)"
file_name="Aides-$version-$architecture.dmg"
if [[ -z "$feed_url" ]]; then
    file_name="Aides-$version-$architecture-development.dmg"
fi
if [[ "$identity" == - ]]; then
    printf 'This DMG uses ad hoc signing and has no Apple notarization.\n' >&2
fi
dmg="$stage/$file_name"
# Leave space for filesystem metadata when the updater adds nested signed bundles.
image_kib="$(du -sk "$stage/image" | cut -f 1)"
hdiutil create -volname Aides -srcfolder "$stage/image" -size "$((image_kib * 2 + 32768))k" -format UDZO "$dmg" >/dev/null
if [[ "$identity" != - ]]; then
    "${sign[@]}" "$dmg"
fi
if [[ "$notarize" == 1 ]]; then
    notarize_file "$dmg"
    xcrun stapler staple "$dmg" >&2
    xcrun stapler validate "$dmg" >&2
elif [[ "$identity" == "Apple Development: "* ]]; then
    printf 'This DMG is for local testing with Apple Development signing only.\n' >&2
elif [[ "$identity" != - ]]; then
    printf 'This DMG is signed with Developer ID and has no Apple notarization.\n' >&2
fi
if [[ -n "$feed_url" && -e "$output_dir/$file_name" ]]; then
    echo 'A release DMG already exists. Reuse the verified output.' >&2
    exit 1
fi
mv -f "$dmg" "$output_dir/$file_name"
printf '%s\n' "$output_dir/$file_name"
