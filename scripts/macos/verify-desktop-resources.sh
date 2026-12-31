#!/bin/bash
# SwiftPM can produce a flat bundle or a macOS bundle with Contents/Resources.
# Select the layout once. Never fall back to a second copy for a missing file.
set -euo pipefail
script_dir="$(cd "$(dirname "$0")" && pwd -P)"
bundle="${1:?Expected the packaged Aides desktop resource bundle}"
resources="$bundle"
if [[ -e "$bundle/Contents" || -L "$bundle/Contents" ]]; then
    resources="$bundle/Contents/Resources"
    if [[ -e "$bundle/ComponentArtworkSeed" || -L "$bundle/ComponentArtworkSeed" ]]; then
        echo "Duplicate desktop seed." >&2
        exit 1
    fi
fi
source_resources="$script_dir/../../Sources/AidesDesktop/Resources"
python3 -I "$script_dir/../localization/validate.py" "$source_resources"
python3 -I - "$source_resources" "$bundle" "$resources" <<'PY'
from pathlib import Path
import sys

source, bundle, resources = map(Path, sys.argv[1:])
contents = bundle / "Contents"
if (not resources.is_dir() or not source.is_dir()
        or any(p.is_symlink() for p in (bundle, contents, resources))):
    sys.exit("Invalid desktop resource bundle layout.")

# SwiftPM .process flattens source directories. Compare untransformed assets
# byte-for-byte with this checkout, including runtime scripts and their notices.
active = {".js", ".mjs", ".html", ".css", ".wasm"}
expected = set()
for path in source.rglob("*"):
    if path.is_symlink():
        sys.exit("Linked desktop source resource: " + path.name)
    if path.suffix.lower() not in active | {".json", ".txt"}:
        continue
    target = resources / path.name
    if (target in expected or not target.is_file() or target.is_symlink()
            or target.read_bytes() != path.read_bytes()):
        sys.exit("Missing or mismatched desktop resource: " + path.name)
    expected.add(target)
if not expected:
    sys.exit("Missing desktop source resources.")
for path in bundle.rglob("*"):
    language = path.name.casefold().startswith("language.")
    if path.is_symlink() or ((language or path.suffix.lower() in active) and path not in expected):
        sys.exit("Unexpected desktop resource: " + path.name)
PY
node "$script_dir/artwork-seed.mjs" verify "$resources/ComponentArtworkSeed"
