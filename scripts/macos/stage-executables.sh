#!/bin/bash
# Keep build outputs and their dSYMs intact. Only stage app-owned executables.
# package.sh signs these copies later, including a separate Canvas identity.
set -euo pipefail

if [[ $# != 2 || ! -d "$1" || -e "$2" || -L "$2" ]]; then
    echo 'Expected a products directory and a new staging directory.' >&2
    exit 64
fi

uuid() {
    otool -l "$1" | awk '$1 == "uuid" { print $2 }'
}

mkdir "$2"
for name in AidesDesktop AidesServer AidesComponentRunner AidesCanvasRunner AidesFormatRunner; do
    source="$1/$name"
    copy="$2/$name"
    if [[ ! -f "$source" || ! -x "$source" || -L "$source" || "$(lipo -archs "$source")" != arm64 ]]; then
        echo "Invalid arm64 product: $name" >&2
        exit 1
    fi
    # Preserve exported symbols, unwind data and reflection metadata. Restored
    # CI inputs can already be signed and stripped. Never strip in place.
    xcrun strip -S -x -o "$copy" "$source"
    chmod 755 "$copy"
    original="$(uuid "$source")"
    if [[ -z "$original" || "$(uuid "$copy")" != "$original" ]]; then
        echo "Missing or changed UUID for $name" >&2
        exit 1
    fi
done
