#!/bin/bash
# A nonzero exit requests a clean source build in the release workflow.
set -euo pipefail
fail() { echo "$1" >&2; exit 1; }

destination="${1:?Expected a new products directory}"
actions="repos/$GITHUB_REPOSITORY/actions"
branch="$(jq -rn --arg branch "$DEFAULT_BRANCH" '$branch | @uri')"
# Only the latest push run of this repository's CI for the tagged commit qualifies.
# A PR build or a successful DMG job alongside failing tests is insufficient.
run_id="$(gh api "$actions/workflows/ci.yml/runs?event=push&branch=$branch&head_sha=$GITHUB_SHA&per_page=1" |
    jq -er --arg sha "$GITHUB_SHA" --arg branch "$DEFAULT_BRANCH" --argjson repo "$GITHUB_REPOSITORY_ID" '
        .workflow_runs[0] |
        select(.path == ".github/workflows/ci.yml" and .event == "push" and
               .repository.id == $repo and .head_repository.id == $repo and
               .head_branch == $branch and .head_sha == $sha and
               .status == "completed" and .conclusion == "success") | .id')"

artifact="$(gh api "$actions/runs/$run_id/artifacts?name=macOS-development" |
    jq -er --arg sha "$GITHUB_SHA" --argjson run "$run_id" '
        [.artifacts[] | select(.name == "macOS-development" and .expired == false and
              .workflow_run.id == $run and .workflow_run.head_sha == $sha)] |
        select(length == 1) | .[0] | [.id, .digest] | @tsv')"
IFS=$'\t' read -r artifact_id digest <<< "$artifact"
[[ "$artifact_id" =~ ^[0-9]+$ && "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || fail "Invalid CI artifact identifier or digest."

stage="$(mktemp -d "$RUNNER_TEMP/aides-restore.XXXXXXXX")"
mount="$stage/image"
cleanup() {
    if [[ -d "$mount" ]]; then
        hdiutil detach "$mount" >/dev/null 2>&1 || rmdir "$mount" || return
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
gh api "$actions/artifacts/$artifact_id/zip" > "$stage/ci.zip"
printf '%s  %s\n' "${digest#sha256:}" "$stage/ci.zip" | shasum -a 256 -c -
image="$(unzip -Z1 "$stage/ci.zip")"
[[ "$image" =~ ^Aides-[0-9]+\.[0-9]+\.[0-9]+-arm64-development\.dmg$ ]] || fail "Unexpected development archive contents."
unzip -p "$stage/ci.zip" "$image" > "$stage/ci.dmg"
mkdir "$mount"
hdiutil attach -nobrowse -readonly -mountpoint "$mount" "$stage/ci.dmg" >/dev/null
app="$mount/Aides.app"
codesign --verify --deep --strict "$app"
contents="$app/Contents"
[[ -d "$contents/Frameworks/Sparkle.framework" && -s "$contents/Resources/mlx.metallib" ]] || fail "Missing Sparkle framework or Metal library."
bash "$(dirname "$0")/verify-sparkle-link.sh" "$contents/MacOS/AidesDesktop"
bash "$(dirname "$0")/verify-desktop-resources.sh" "$contents/Resources/Aides_AidesDesktop.bundle"
bash "$(dirname "$0")/canvas-runner.sh" verify "$contents"
# Repackage only the SwiftPM outputs. Signing tools and frameworks come from the lockfile.
mkdir "$stage/products"
for executable in "$contents/MacOS/AidesDesktop" "$contents/Helpers/AidesServer" "$contents/Helpers/AidesComponentRunner" "$contents/Helpers/AidesCanvasRunner" "$contents/Helpers/AidesFormatRunner"; do
    lipo "$executable" -verify_arch arm64
    install -m 755 "$executable" "$stage/products/"
done
version="${GITHUB_REF_NAME#v}"
app_version="$(plutil -extract CFBundleShortVersionString raw "$contents/Info.plist")"
[[ "$app_version" == "$version" ]] || fail "Unexpected development application version."
server_version="$("$stage/products/AidesServer" --version)"
[[ "$server_version" == "$version" ]] || fail "Unexpected development server version."
for bundle in Aides_AidesDesktop.bundle swift-transformers_Hub.bundle; do
    [[ -d "$contents/Resources/$bundle" ]] || fail "Missing development resource bundle: $bundle."
    ditto "$contents/Resources/$bundle" "$stage/products/$bundle"
done
[[ ! -e "$destination" && ! -L "$destination" ]] || fail "CI products destination already exists."
mv "$stage/products" "$destination"
echo "Reusing verified products from CI run $run_id, artifact $artifact_id ($GITHUB_SHA)."
