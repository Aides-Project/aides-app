#!/bin/bash
set -euo pipefail
umask 077

script_dir="$(cd "$(dirname "$0")" && pwd -P)"
if [[ $# -ne 4 || "$1" != Aides-Project/aides-app || ! "$2" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ || ! "$3" =~ ^[1-9][0-9]*$ ]]; then
    printf 'Usage: release.sh Aides-Project/aides-app <version-tag> <build-number> <products-dir>\n' >&2
    exit 64
fi
required=(AIDES_UPDATE_PUBLIC_KEY AIDES_SPARKLE_PRIVATE_KEY)
case "${AIDES_RELEASE_CHANNEL:-production}" in
    github)
        [[ "${2#v}" == 0.8.2 && "$3" -gt 19 ]] || { echo 'GitHub requires 0.8.2 and build > 19.' >&2; exit 1; }
        export AIDES_CODESIGN_IDENTITY=- AIDES_NOTARIZE=0
        export AIDES_UPDATE_FEED_URL=https://github.com/Aides-Project/aides-app/releases/latest/download/appcast.xml
        ;;
    production)
        if [[ "${2#v}" == 0.8.2 && "$3" -le 19 ]]; then
            echo 'Aides 0.8.2 requires a build newer than 0.8.1 (19).' >&2
            exit 64
        fi
        required+=(AIDES_DEVELOPER_ID_P12 AIDES_DEVELOPER_ID_PASSWORD AIDES_CODESIGN_IDENTITY
                   AIDES_NOTARY_P8 AIDES_NOTARY_KEY_ID AIDES_NOTARY_ISSUER)
        ;;
    *) echo 'Unknown macOS release channel.' >&2; exit 1 ;;
esac
for name in "${required[@]}"; do
    if [[ -z "${!name:-}" ]]; then
        printf 'Release configuration is missing %s.\n' "$name" >&2
        exit 1
    fi
done
if [[ "$AIDES_UPDATE_PUBLIC_KEY" != coNeb5xea8czBpJQH8QKpH24RrR60wJlcLfPEjySKss= ||
      ( "${AIDES_RELEASE_CHANNEL:-production}" == production && ( "$AIDES_CODESIGN_IDENTITY" != "Developer ID Application: "* || "${AIDES_NOTARIZE:-0}" != 1 ) ) ]]; then
    echo 'Production requires Developer ID and notarization. All releases require the original Sparkle public key.' >&2
    exit 1
fi
if [[ ! -d "$4" || ! -x "$4/AidesServer" || ! -x "$4/AidesCanvasRunner" || -L "$4/AidesCanvasRunner" ]]; then
    echo 'Missing tested release products.' >&2
    exit 1
fi
export AIDES_DIST_DIR="$script_dir/../../dist"
if [[ -e "$AIDES_DIST_DIR" ]]; then
    echo 'Start a fresh release job or retry delivery from its existing verified artifact.' >&2
    exit 1
fi

# A release must never pick up a developer's local provisioning profile.
if [[ -n "${AIDES_WEATHERKIT_PROFILE:-}" ||
      ( "${AIDES_ENABLE_WEATHERKIT:-0}" != 1 && -n "${AIDES_WEATHERKIT_PROFILE_BASE64:-}" ) ]]; then
    echo 'Unexpected release provisioning profile.' >&2
    exit 1
fi
weather_profile="${AIDES_WEATHERKIT_PROFILE_BASE64:-}"
unset AIDES_WEATHERKIT_PROFILE_BASE64
sparkle_private="$AIDES_SPARKLE_PRIVATE_KEY"
unset AIDES_SPARKLE_PRIVATE_KEY
if [[ "${AIDES_RELEASE_CHANNEL:-production}" == production ]]; then
    stage="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/aides-sign.XXXXXX")"
    keychain="$stage/release.keychain-db"
    cleanup() {
        security delete-keychain "$keychain" >/dev/null 2>&1 || true
        rm -rf "$stage"
    }
    trap cleanup EXIT
    if [[ "${AIDES_ENABLE_WEATHERKIT:-0}" == 1 ]]; then
        [[ -n "$weather_profile" ]] || { echo 'Missing WeatherKit release profile.' >&2; exit 1; }
        export AIDES_WEATHERKIT_PROFILE="$stage/weather.provisionprofile"
        printf '%s' "$weather_profile" | base64 -D > "$AIDES_WEATHERKIT_PROFILE"
    fi
    unset weather_profile
    (
        unset AIDES_DEVELOPER_ID_P12 AIDES_DEVELOPER_ID_PASSWORD AIDES_NOTARY_P8
        python3 -I "$script_dir/privacy.py" check
    )
    printf '%s' "$AIDES_DEVELOPER_ID_P12" | base64 -D > "$stage/developer-id.p12"
    printf '%s' "$AIDES_NOTARY_P8" | base64 -D > "$stage/notary.p8"
    unset AIDES_DEVELOPER_ID_P12 AIDES_NOTARY_P8
    password="$(openssl rand -hex 24)"
    security create-keychain -p "$password" "$keychain"
    security set-keychain-settings -lut 3600 "$keychain"
    security unlock-keychain -p "$password" "$keychain"
    security import "$stage/developer-id.p12" -k "$keychain" -P "$AIDES_DEVELOPER_ID_PASSWORD" -T /usr/bin/codesign
    unset AIDES_DEVELOPER_ID_PASSWORD
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain"
    unset password
    export AIDES_CODESIGN_KEYCHAIN="$keychain"
    export AIDES_NOTARY_KEY_FILE="$stage/notary.p8"
    export AIDES_UPDATE_FEED_URL="https://download.aides.dev/macos/appcast.xml"
fi
export AIDES_BUILD_PRODUCTS_DIR="$4"
"$script_dir/package.sh" "${2#v}" "$3"
dmg="$AIDES_DIST_DIR/Aides-${2#v}-arm64.dmg"
AIDES_SPARKLE_PRIVATE_KEY="$sparkle_private" "$script_dir/appcast.sh" "$dmg" "$1" "$2"
unset sparkle_private
bash "$script_dir/verify-release.sh" "$dmg" "$2" "$3" --record
