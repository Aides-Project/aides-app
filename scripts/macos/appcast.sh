#!/bin/bash
set -euo pipefail

if [[ $# -ne 3 || "$2" != Aides-Project/aides-app || ! "$3" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf 'Usage: appcast.sh <release-dmg> <github-owner/repository> <version-tag>\n' >&2
    exit 64
fi
if [[ ! -f "$1" || "${1##*/}" != "Aides-${3#v}-arm64.dmg" || -z "${AIDES_SPARKLE_PRIVATE_KEY:-}" ]]; then
    printf 'The versioned release DMG and the Sparkle private key are required.\n' >&2
    exit 64
fi

key="$AIDES_SPARKLE_PRIVATE_KEY"
unset AIDES_SPARKLE_PRIVATE_KEY
repo="$(cd "$(dirname "$0")/../.." && pwd -P)"
swiftpm_dir="${AIDES_PACKAGE_SWIFTPM_DIR:-$repo/.build}"
archive="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
generate="$swiftpm_dir/artifacts/sparkle/Sparkle/bin/generate_appcast"
signer="$swiftpm_dir/artifacts/sparkle/Sparkle/bin/sign_update"
[[ -f "$signer" && -x "$signer" ]] || { printf 'Sparkle sign_update was not built.\n' >&2; exit 1; }
[[ -f "$generate" && -x "$generate" ]] || { printf 'Sparkle generate_appcast was not built.\n' >&2; exit 1; }
stage="$(mktemp -d "${TMPDIR:-/tmp}/aides-appcast.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto "$archive" "$stage/$(basename "$archive")"
case "${AIDES_RELEASE_CHANNEL:-production}" in
    github)
        url="https://github.com/$2/releases/download/$3"
        notes="https://github.com/$2/releases/tag/$3"
        ;;
    production)
        url="https://download.aides.dev/macos/${3#v}"
        notes="https://aides.dev/changelog/${3#v}"
        ;;
    *) exit 64 ;;
esac

printf '%s\n' "$key" | "$generate" --ed-key-file - \
    --download-url-prefix "$url/" --full-release-notes-url "$notes" \
    --maximum-deltas 0 "$stage"
[[ -s "$stage/appcast.xml" ]] || { printf 'Missing generated appcast.xml.\n' >&2; exit 1; }
enclosure="/rss/channel/item/enclosure[@url='$url/$(basename "$archive")']"
signature="$(xmllint --xpath "string($enclosure/@*[local-name()='edSignature' and namespace-uri()='http://www.andymatuschak.org/xml-namespaces/sparkle'])" "$stage/appcast.xml")"
[[ -n "$signature" ]] || { printf 'The release archive is missing an EdDSA signature. Check that the signing key matches the bundled public key.\n' >&2; exit 1; }
printf '%s\n' "$key" | "$signer" --ed-key-file - --verify "$stage/appcast.xml"
printf '%s\n' "$key" | "$signer" --ed-key-file - --verify "$archive" "$signature"
install -m 644 "$stage/appcast.xml" "$(dirname "$archive")/appcast.xml"
