#!/bin/bash
# Run after "swift build --build-tests" in an isolated checkout, using the
# same optional dependency flags. Never builds or updates a binary itself.
set -euo pipefail
umask 077
if [[ $# != 4 ]]; then
    echo "Usage: $0 SWIFT_SCRATCH COMPONENTS TEMPLATE_COMP_REPO NEW_OUTPUT" >&2
    exit 2
fi
scratch=$(cd "$1" && pwd -P)
tools=$(cd "$2" && pwd -P)
template=$(cd "$3" && pwd -P)
mkdir "$4"
out=$(cd "$4" && pwd -P)
cd "$(dirname "$0")/.."
hashes() {
    (cd "$scratch/debug" && shasum -a 256 AidesDesktop AidesServer AidesComponentRunner AidesFormatRunner \
        AidesPackageTests.xctest/Contents/MacOS/AidesPackageTests)
}
hashes | tee "$out/before.sha256"
git rev-parse HEAD > "$out/app.commit"
git -C "$tools" rev-parse HEAD > "$out/components.commit"
git -C "$template" rev-parse HEAD > "$out/template.commit"

cli="$tools/cli/index.mts"
payload="$tools/conformance/oauth/payload.json"
source="$tools/conformance/oauth/source.json"
zip="$out/dist/demo-1.0.0.zip"
node "$cli" package "$template/examples/oauth/component" "$out/dist" --json
node "$cli" verify "$zip" "$zip.sha256" --json
node "$cli" oauth "$payload" "$zip" "$source" --json
node "$tools/registry/oauth-mirror.mts" "$payload" "$source" "$zip" "$out/mirror" --series
(cd "$out/mirror" && shasum -a 256 keys.json v2/index.json packages/*/*/*.zip oauth/v1/snapshots/*.json) > "$out/mirror.sha256"
AIDES_SIGNED_OAUTH_MIRROR="$out/mirror" swift test --build-system native --scratch-path "$scratch" \
    --skip-build --no-parallel --filter 'SignedOAuthIntegrationTests|SignedOAuthMirrorTests' 2>&1 | tee "$out/test.log"
grep -q 'Signed OAuth service fixture events:' "$out/test.log"
grep -q 'Test run with 3 tests .*passed' "$out/test.log"
hashes > "$out/after.sha256"
diff -u "$out/before.sha256" "$out/after.sha256"
echo 'Verified signed service lifecycle on unchanged binaries.'
