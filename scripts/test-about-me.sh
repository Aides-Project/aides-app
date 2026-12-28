#!/bin/bash
# CPU-only evaluation. The harness reads synthetic JSONL and never calls a provider.
set -euo pipefail
if [[ $# -ne 2 || ! -f "$1" || -e "$2" ]]; then
    echo 'Usage: scripts/test-about-me.sh cases.jsonl new-receipts.jsonl' >&2
    exit 2
fi
export AIDES_ABOUT_ME_CASES="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
export AIDES_ABOUT_ME_RECEIPTS="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
export AIDES_ENABLE_MLX=0 AIDES_ENABLE_SPARKLE=0 GIT_ALLOW_PROTOCOL=file
umask 077
cd "$(dirname "$0")/.."
lock="${AIDES_LOCK:-/Users/yijiang/Desktop/aides/with-aides-lock}"
args=(test --skip-update --no-parallel --filter AboutMeGatewayTests.offlineRows -j 4)
if [[ -n "${AIDES_SWIFT_CACHE:-}" ]]; then args+=(--cache-path "$AIDES_SWIFT_CACHE"); fi
# Swift can still see a previous MLX build through canImport(MLX), even
# after the CPU manifest drops its Clang dependencies. Leave those products
# untouched and keep reusing the separate CPU build on subsequent runs.
cpu_build="$PWD/.build/about-me-cpu"
if [[ -d "$cpu_build" || -e .build/debug/MLX.swiftmodule || -e .build/debug/Modules/MLX.swiftmodule ]]; then
    args+=(--scratch-path "$cpu_build")
fi
# Use only the dependency graph selected by this CPU build. In particular
# do not try fetching optional MLX submodules. The lock wrapper restores
# the exact checkout and verifies its index before it returns.
"$lock" python3 -c '
import json, os, pathlib, sys
p = pathlib.Path("Package.resolved")
lock = json.loads(p.read_text())
lock["pins"] = [v for v in lock["pins"] if v["identity"] not in ("mlx-swift", "sparkle")]
p.write_text(json.dumps(lock))
os.execvp("swift", ["swift", *sys.argv[1:]])
' "${args[@]}"
test -s "$AIDES_ABOUT_ME_RECEIPTS"
