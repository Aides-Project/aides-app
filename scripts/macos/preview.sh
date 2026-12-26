#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd -P)"
repo="$(cd "$script_dir/../.." && pwd -P)"
cd "$repo"
node "$script_dir/artwork-seed.mjs" verify-full >&2

output="${AIDES_PREVIEW_DIR:-/private/tmp/aides-cloud-preview}"
mkdir -p "$output"
output="$(cd "$output" && pwd -P)"
stage="$(mktemp -d "$output/.preview.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

# Only the isolated context fixture includes a debug server. No preview installs a launch agent.
export AIDES_ENABLE_SPARKLE=0
products="${AIDES_BUILD_PRODUCTS_DIR:-}"
if [[ -z "$products" ]]; then
    args=(--scratch-path "${AIDES_PREVIEW_SWIFTPM_DIR:-$repo/.build}" -c debug)
    swift build "${args[@]}" --product AidesDesktop
    if [[ "${AIDES_CONTEXT_PREVIEW:-0}" == 1 ]]; then
        swift build "${args[@]}" --product AidesServer
        swift build "${args[@]}" --product AidesComponentRunner
        swift build "${args[@]}" --product AidesCanvasRunner
    fi
    products="$(swift build "${args[@]}" --show-bin-path)"
fi

app="$stage/Aides Preview.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleDisplayName</key><string>Aides Preview</string>
    <key>CFBundleExecutable</key><string>AidesDesktop</string>
    <key>CFBundleIdentifier</key><string>org.typogalaxy.aides.preview</string>
    <key>CFBundleName</key><string>Aides Preview</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleIconFile</key><string>AppIcon.icns</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
if [[ "${AIDES_PREVIEW_WORKSPACE:-0}" == 1 ]]; then
    plutil -insert AidesPreviewStartsInWorkspace -bool YES "$contents/Info.plist"
fi
if [[ "${AIDES_CONTEXT_PREVIEW:-0}" == 1 ]]; then
    [[ -f "$output/data/preview.json" ]] || { echo "Missing isolated host descriptor" >&2; exit 1; }
    mkdir -p "$contents/Helpers"
    install -m 755 "$products/AidesComponentRunner" "$contents/Helpers/AidesComponentRunner"
    codesign --force --sign - "$contents/Helpers/AidesComponentRunner"
    bash "$script_dir/canvas-runner.sh" sign "$contents" "$products/AidesCanvasRunner" --sign -
    install -d "$contents/Resources/Licenses/quickjs"
    install -m 644 "$repo/Vendor/quickjs/LICENSE" "$contents/Resources/Licenses/quickjs/LICENSE"
    install -m 755 "$products/AidesServer" "$contents/Helpers/AidesServer"
    codesign --force --sign - "$contents/Helpers/AidesServer"
    plutil -insert AidesContextPreview -bool YES "$contents/Info.plist"
fi
install -m 755 "$products/AidesDesktop" "$contents/MacOS/AidesDesktop"
install -m 644 "$script_dir/Resources/AppIcon.icns" "$contents/Resources/AppIcon.icns"
ditto "$products/Aides_AidesDesktop.bundle" "$contents/Resources/Aides_AidesDesktop.bundle"
bash "$script_dir/verify-desktop-resources.sh" "$contents/Resources/Aides_AidesDesktop.bundle" >&2
if [[ "${AIDES_ENABLE_LINUX_VM:-0}" == 1 && "${AIDES_CONTEXT_PREVIEW:-0}" == 1 ]]; then
    bash "$script_dir/install-linux-vm.sh" "$contents" -
fi
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
if [[ "${AIDES_CONTEXT_PREVIEW:-0}" == 1 ]]; then
    bash "$script_dir/canvas-runner.sh" verify "$contents"
fi
if [[ -x "$contents/Helpers/AidesLinuxVM" ]]; then
    bash "$script_dir/verify-linux-vm.sh" "$contents"
fi

destination="$output/Aides Preview.app"
if [[ -e "$destination" ]]; then
    case "$(plutil -extract CFBundleIdentifier raw "$destination/Contents/Info.plist")" in
        org.typogalaxy.aides.preview) ;;
        *) printf 'The output path contains another application.\n' >&2; exit 1 ;;
    esac
    mv "$destination" "$stage/Previous.app"
fi
if ! mv "$app" "$destination"; then
    if [[ -d "$stage/Previous.app" ]]; then mv "$stage/Previous.app" "$destination"; fi
    exit 1
fi
if [[ "${AIDES_PREVIEW_NO_OPEN:-0}" != 1 ]]; then
    if [[ "${AIDES_CONTEXT_PREVIEW:-0}" == 1 ]]; then open -n "$destination"; else open "$destination"; fi
fi
printf '%s\n' "$destination"
