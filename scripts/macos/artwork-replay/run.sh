#!/bin/bash
# Replay against an existing native Debug SwiftPM build. No rebuild, live
# network, screen access, account, commissioning or installed app required.
set -euo pipefail
: "${SIGNED:?absolute path to signed registry v2}" "${FEED:?static root}" "${OUT:?new output directory}"
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
b="${BUILD:-$root/.build}"
s="$b/out/Intermediates.noindex"
p="$(xcrun --show-sdk-platform-path)/Developer"
g="$s/GeneratedModuleMaps"
products="$b/out/Products/Debug"
test -f "$SIGNED"
test -f "$FEED/component-center/v1/zh/index.json"
test -f "$FEED/component-artwork/v1/index.json"
mkdir -m 700 "$OUT"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
arch=$(uname -m)
links="$s/Aides.build/Debug/AidesDesktopTests-p.build/Objects-normal/$arch/AidesDesktopTests.LinkFileList"
tr ' ' '\n' < "$links" | grep -v 'AidesDesktopTests-p.build' > "$scratch/links.txt"
maps=()
for f in "$g"/CNIO*.modulemap "$b"/checkouts/swift-atomics/Sources/_AtomicsShims/include/module.modulemap "$b"/checkouts/swift-nio/Sources/CNIOWindows/include/module.modulemap; do
    test -e "$f" && maps+=(-Xcc "-fmodule-map-file=$f")
done
swiftc -module-cache-path "$scratch/modules" -DDEBUG -parse-as-library -swift-version 6 \
    -target "$arch-apple-macosx15.0" -I "$products" -F "$p/Library/Frameworks" -L "$p/usr/lib" \
    -plugin-path "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing" \
    -Xlinker -rpath -Xlinker "$p/Library/Frameworks" -Xlinker -rpath -Xlinker "$p/usr/lib" \
    -Xlinker -filelist -Xlinker "$scratch/links.txt" "${maps[@]}" \
    "$root/Tests/AidesDesktopTests/CenterEvidenceHost.swift" "$root/scripts/macos/artwork-replay/Recorder.swift" \
    -o "$scratch/recorder"
# A symlink is intentionally not accepted by the production resource reader.
cp -R "$products/Aides_AidesDesktop.bundle" "$scratch/"
for (( i=1; i<=${TRIALS:-3}; i++ )); do
    "$scratch/recorder" "$SIGNED" "$FEED/component-center/v1" "$OUT/frames-$i" "$scratch/cache" > "$OUT/timeline-$i.csv"
done
