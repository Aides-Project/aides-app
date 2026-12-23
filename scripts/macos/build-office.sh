#!/bin/bash
# Outputs the standalone arm64 helper and redistribution notices. No SDK on user machines.
set -euo pipefail
repo="$(cd "$(dirname "$0")/../.." && pwd -P)"
output="${1:?Usage: build-office.sh <Swift products directory>}"
mkdir -p "$output"
output="$(cd "$output" && pwd -P)"
cd "$repo/Helpers/AidesOffice"
[[ "$(uname -m)" == arm64 ]] || { echo 'AidesOffice requires an arm64 host.' >&2; exit 1; }
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
export DOTNET_GENERATE_ASPNET_CERTIFICATE=false DOTNET_ADD_GLOBAL_TOOLS_TO_PATH=false
sdk=10.0.405
runtime=10.0.16
scratch="$(mktemp -d "${TMPDIR:-/tmp}/aides-office.XXXXXXXX")"
export DOTNET_CLI_HOME="$scratch/home"
trap 'rm -rf "$scratch"' EXIT
if [[ "$(dotnet --version 2>/dev/null || true)" != "$sdk" ]]; then
    export DOTNET_ROOT="$scratch/sdk"
    mkdir -p "$DOTNET_ROOT"
    curl --fail --silent --show-error --location --retry 3 --proto '=https' --proto-redir '=https' \
        "https://builds.dotnet.microsoft.com/dotnet/Sdk/$sdk/dotnet-sdk-$sdk-osx-arm64.tar.gz" -o "$scratch/sdk.tar.gz"
    echo "4930fde3d05c805ea811953d18fdad639dc5b06d865a24a5cbfa19552ec136b5cd30795d73c9cac5df4ec7e3f8c9236df154d2edb3ee3adbee0156f674cf4543  $scratch/sdk.tar.gz" | shasum -a 512 -c -
    tar xzf "$scratch/sdk.tar.gz" -C "$DOTNET_ROOT"
    export PATH="$DOTNET_ROOT:$PATH"
fi
installed_sdk="$(dotnet --version)"
[[ "$installed_sdk" == "$sdk" ]] || { echo "AidesOffice requires .NET SDK $sdk." >&2; exit 1; }
export NUGET_PACKAGES="${NUGET_PACKAGES:-$HOME/.nuget/packages}"
dotnet restore --locked-mode --source https://api.nuget.org/v3/index.json
dotnet publish -c Release --no-restore -o "$scratch/out"
install -m 755 "$scratch/out/AidesOffice" "$output/AidesOffice"
codesign --force --sign - --options runtime --entitlements entitlements.plist "$output/AidesOffice"
codesign --verify --strict "$output/AidesOffice"
lipo "$output/AidesOffice" -verify_arch arm64
notices="$output/AidesOffice-Licenses"
mkdir -p "$notices"
install -m 644 OpenXML-LICENSE.txt "$notices/"
for notice in LICENSE.TXT THIRD-PARTY-NOTICES.TXT; do
    install -m 644 "$NUGET_PACKAGES/microsoft.netcore.app.runtime.osx-arm64/$runtime/$notice" "$notices/"
done
install -m 644 "$NUGET_PACKAGES/system.io.packaging/10.0.2/THIRD-PARTY-NOTICES.TXT" "$notices/System.IO.Packaging-NOTICES.txt"
