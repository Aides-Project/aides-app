#!/bin/bash
set -euo pipefail
route() { echo "target=$1" >> "$GITHUB_OUTPUT"; exit 0; }
if [[ "$GITHUB_EVENT_NAME" != push || "$GITHUB_REF" != refs/heads/main || "$GITHUB_REPOSITORY_ID" != 1467282281 || "$GITHUB_ACTOR_ID" != 136544101 || "$GITHUB_RUN_ATTEMPT" != 1 || "${STUDIO_ENABLED:-}" != true ]]; then
  route hosted
fi
# The private controller acknowledges only owner pushes. No GitHub credential crosses repositories.
claimed=false
while (( SECONDS < 5700 )); do
  status=$(gh api "repos/$GITHUB_REPOSITORY/commits/$GITHUB_SHA/statuses?per_page=100" |
    jq -r --arg context "aides/studio-$GITHUB_RUN_ID" '[.[] | select(.context==$context and .creator.id==136544101)][0].state // "none"') || status=unknown
  case "$status" in
    success) route studio ;;
    pending) claimed=true ;;
    failure|error) echo 'Studio failed. Inspect the private build log or rerun on hosted macOS.' >&2; exit 1 ;;
  esac
  if [[ "$claimed" == false ]] && (( SECONDS >= 180 )); then route hosted; fi
  sleep 15
done
echo 'Studio did not complete in time.' >&2
exit 1
