#!/bin/bash
# Create one unsigned disk image in the caller's private staging directory.
# Both package.sh and the Sparkle update rehearsal use this exact format.
set -euo pipefail

if [[ $# -ne 2 || ! -d "$1" || -L "$1" || "$2" != *.dmg || -e "$2" || -L "$2" ]]; then
    echo 'Expected an image directory and a new .dmg path.' >&2
    exit 64
fi

# Leave room for filesystem metadata and nested signed bundles. ULMO uses
# lossless LZMA and supports normal user-space mounts since macOS 10.15.
image_kib="$(du -sk "$1" | cut -f 1)"
exec hdiutil create -volname Aides -srcfolder "$1" -format ULMO \
    -size "$((image_kib * 2 + 32768))k" "$2" >/dev/null
