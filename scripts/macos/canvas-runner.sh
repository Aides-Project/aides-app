#!/bin/bash
# Bind the exact post-signing bytes to the signed outer app. This helper never
# receives the desktop entitlements, a component broker, or signing credentials.
set -euo pipefail
fail() { echo "$1" >&2; exit 1; }

mode="${1:?Expected sign or verify}"
contents="${2:?Expected an app Contents directory}"
identifier=org.typogalaxy.aides.canvas-runner
runner="$contents/Helpers/AidesCanvasRunner"
plist="$contents/Info.plist"
[[ -f "$plist" && ! -L "$plist" && ! -L "$contents/Helpers" ]] || fail "Invalid canvas host layout."
case "$mode" in
    sign)
        source="${3:?Expected a canvas runner build product}"
        shift 3
        [[ -f "$source" && ! -L "$source" && -x "$source" && ! -e "$runner" && ! -L "$runner" ]] ||
            fail "Missing or invalid canvas runner product."
        mkdir -p "$contents/Helpers"
        install -m 755 "$source" "$runner"
        codesign --force --identifier "$identifier" "$@" "$runner"
        ;;
    verify)
        [[ -f "$runner" && ! -L "$runner" && -x "$runner" ]] || fail "Missing or invalid canvas runner."
        ;;
    *) fail "Expected sign or verify." ;;
esac

codesign --verify --strict -R="identifier \"$identifier\"" "$runner"
grants="$(codesign -d --entitlements - --xml "$runner" 2>/dev/null)"
[[ -z "$grants" ]] || fail "The canvas runner must not have entitlements."
digest="$(shasum -a 256 < "$runner")"
digest="${digest%% *}"
[[ "$digest" =~ ^[0-9a-f]{64}$ ]] || fail "Invalid canvas runner hash."
# The server also checks the suspended guest's code directory before sending
# any input, independent of the earlier on-disk SHA-256 check.
cdhash="$(codesign -dv --verbose=4 "$runner" 2>&1 | sed -n 's/^CDHash=//p')"
[[ "$cdhash" =~ ^[0-9a-f]{40}$ ]] || fail "Invalid canvas runner CDHash."
if [[ "$mode" == sign ]]; then
    plutil -insert AidesCanvasRunnerCDHash -string "$cdhash" "$plist"
    plutil -insert AidesCanvasRunnerSHA256 -string "$digest" "$plist"
else
    expected="$(plutil -extract AidesCanvasRunnerCDHash raw "$plist")"
    [[ "$cdhash" == "$expected" ]] || fail "Canvas runner CDHash mismatch."
    expected="$(plutil -extract AidesCanvasRunnerSHA256 raw "$plist")"
    [[ "$digest" == "$expected" ]] || fail "Canvas runner hash mismatch."
    # Run only after signature and digest verification. Neither CI tokens nor
    # inherited terminal input may reach this process.
    python3 -I - "$runner" <<'PY'
import os
import subprocess
import sys

try:
    check = subprocess.run([os.path.abspath(sys.argv[1]), "--self-test"], cwd="/", env={},
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=8)
except (OSError, subprocess.TimeoutExpired):
    sys.exit("Could not run the canvas isolation check.")
if check.returncode != 0 or check.stdout != b"OK\n":
    sys.exit("Canvas isolation check failed.")
PY
fi
