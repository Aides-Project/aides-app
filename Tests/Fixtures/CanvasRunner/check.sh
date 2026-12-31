#!/bin/bash
# Isolated arm64 macOS smoke test. Run outside nested sandboxes. No services,
# package downloads, personal files, or production signing identities needed.
set -euo pipefail
cd "$(dirname "$0")/../../.."
tmp="$(mktemp -d /private/tmp/aides-canvas.XXXXXXXX)"
trap 'rm -rf "$tmp"' EXIT
app="$tmp/Aides Preview.app"
contents="$app/Contents"
helpers="$contents/Helpers"
server="$helpers/AidesServer"
runner="$helpers/AidesCanvasRunner"
mkdir -p "$helpers" "$contents/MacOS"
swift=(swiftc -module-cache-path "$tmp/cache" -swift-version 6 -package-name Aides)
# Compile the runner contract and its validators only. Chat, artifacts and
# revision storage belong to the full server suite.
"${swift[@]}" -module-name AidesCore -emit-module -emit-library -static -o "$tmp/libAidesCore.a" \
    -emit-module-path "$tmp/AidesCore.swiftmodule" \
    Sources/AidesCore/FormatSupport/{ComponentJSON,ComponentJSONDocument,StorageError}.swift \
    Sources/AidesCore/{Storage,StoreTransaction,WorkspaceRows}.swift \
    Sources/AidesCore/Canvas{Work,Validation,Standard,Layout,Markup,Drawing,Scene}.swift
"${swift[@]}" -I "$tmp" -L "$tmp" -lAidesCore Sources/AidesServer/Canvas/CanvasRunner{,Identity}.swift \
    Tests/Fixtures/CanvasRunner/Isolation.swift -o "$server"
codesign --force --sign - "$server"
clang -O2 -fwrapv -DCONFIG_VERSION='"2026-06-04"' -I Vendor/quickjs/include \
    Vendor/quickjs/*.c Sources/AidesCanvasRunner/main.c -o "$tmp/AidesCanvasRunner"
printf 'int main(void){return 0;}\n' | clang -x c - -o "$contents/MacOS/AidesDesktop"
plutil -create xml1 "$contents/Info.plist"
plutil -insert CFBundleIdentifier -string org.typogalaxy.aides.preview "$contents/Info.plist"
plutil -insert CFBundleExecutable -string AidesDesktop "$contents/Info.plist"
plutil -insert CFBundlePackageType -string APPL "$contents/Info.plist"
bash scripts/macos/canvas-runner.sh sign "$contents" "$tmp/AidesCanvasRunner" --sign -
# Even a correctly pinned helper needs a signed outer app.
"$server" --deny
codesign --force --sign - "$app"
bash scripts/macos/canvas-runner.sh verify "$contents"
"$server"
mv "$runner" "$tmp/original"
"$server" --deny
ln -s "$tmp/original" "$runner"
"$server" --deny
unlink "$runner"
cp "$contents/MacOS/AidesDesktop" "$runner"
codesign --force --sign - --identifier org.typogalaxy.aides.canvas-runner "$runner"
"$server" --deny
mv -f "$tmp/original" "$runner"
plutil -insert Unexpected -bool YES "$contents/Info.plist"
"$server" --deny
plutil -replace AidesCanvasRunnerCDHash -string 0000000000000000000000000000000000000000 "$contents/Info.plist"
codesign --force --sign - "$app"
"$server" --deny
