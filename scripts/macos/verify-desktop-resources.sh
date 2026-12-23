#!/bin/bash
# SwiftPM can produce a flat bundle or a macOS bundle with Contents/Resources.
# Select the layout once. Never fall back to a second copy for a missing file.
set -euo pipefail
script_dir="$(cd "$(dirname "$0")" && pwd -P)"
bundle="${1:?Expected the packaged Aides desktop resource bundle}"
resources="$bundle"
if [[ -d "$bundle/Contents" ]]; then
    resources="$bundle/Contents/Resources"
fi
for source in "$script_dir"/../../Sources/AidesDesktop/Resources/*.json; do
    name="${source##*/}"
    if [[ ! -f "$resources/$name" || -L "$resources/$name" ]] || ! cmp -s "$source" "$resources/$name"; then
        echo "Missing or mismatched desktop resource: $name" >&2
        exit 1
    fi
done
