#!/bin/bash
set -euo pipefail
contents="$1"
vm="$contents/Helpers/AidesLinuxVM"
codesign --verify --strict "$vm"
otool -L "$vm" | grep '/Virtualization.framework/' >/dev/null
python3 - "$contents" <<'PY'
import pathlib, plistlib, subprocess, sys
contents = pathlib.Path(sys.argv[1])
key = "com.apple.security.virtualization"
for rel in ("Helpers/AidesLinuxVM", "Helpers/AidesServer", "MacOS/AidesDesktop"):
    data = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", str(contents / rel)],
                                   stderr=subprocess.DEVNULL)
    grants = plistlib.loads(data) if data else {}
    if (rel == "Helpers/AidesLinuxVM" and grants != {key: True}) or (rel != "Helpers/AidesLinuxVM" and key in grants):
        raise SystemExit("Unexpected virtualization entitlement in " + rel)
PY
