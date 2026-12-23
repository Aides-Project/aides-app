#!/bin/bash
# Restore exactly the approved, stapled release from this workflow run. A
# delivery-only retry must preserve the previous archive and signature bytes.
set -euo pipefail
fail() { echo "$1" >&2; exit 1; }
umask 077
[[ "$GITHUB_REPOSITORY_ID" == 1467282281 && "$GITHUB_REPOSITORY" == Aides-Project/aides-app ]] || fail "Unexpected release repository."
stage="$(mktemp -d "$RUNNER_TEMP/aides-recover.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
name="macos-signed-$GITHUB_RUN_ID"
artifact="$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/artifacts?name=$name" |
    jq -er --arg name "$name" --arg sha "$GITHUB_SHA" --argjson repo "$GITHUB_REPOSITORY_ID" --argjson run "$GITHUB_RUN_ID" '
        [.artifacts[] | select(.name == $name and .expired == false and .workflow_run.id == $run and
          .workflow_run.head_sha == $sha and .workflow_run.repository_id == $repo)] |
        select(length == 1) | .[0] | [.id, .digest] | @tsv')"
IFS=$'\t' read -r id digest <<< "$artifact"
[[ "$id" =~ ^[0-9]+$ && "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || fail "Invalid release artifact identifier or digest."
gh api "repos/$GITHUB_REPOSITORY/actions/artifacts/$id/zip" > "$stage/approved.zip"
printf '%s  %s\n' "${digest#sha256:}" "$stage/approved.zip" | shasum -a 256 -c -
expected=("Aides-${GITHUB_REF_NAME#v}-arm64.dmg" "SHA256SUMS.txt" "appcast.xml" "release.json")
files="$(unzip -Z1 "$stage/approved.zip" | LC_ALL=C sort)"
[[ "$files" == "$(printf '%s\n' "${expected[@]}" | LC_ALL=C sort)" ]] || fail "Unexpected signed release archive contents."
mkdir dist
for name in "${expected[@]}"; do
    unzip -p "$stage/approved.zip" "$name" > "dist/$name"
done
(cd dist && shasum -a 256 -c SHA256SUMS.txt)
