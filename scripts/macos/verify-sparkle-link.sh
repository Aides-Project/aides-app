#!/bin/bash
# A restored desktop built without Sparkle would silently use manual metadata
# checks despite the presence of a framework and a signed feed in the DMG.
set -euo pipefail
if ! otool -L "${1:?Expected a desktop executable}" |
    awk '$1 ~ /^@rpath\/Sparkle\.framework\/Versions\/[A-Za-z0-9]+\/Sparkle$/ { found=1 } END { exit !found }'; then
    echo 'The update-enabled desktop must link Sparkle.' >&2
    exit 1
fi
