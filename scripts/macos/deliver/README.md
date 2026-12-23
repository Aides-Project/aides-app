# Stable macOS delivery

Run `node --test scripts/macos/deliver/*.test.mjs` at the repository root on Node.js 24. The transport fixtures are in memory, use ephemeral Ed25519 keys and never issue network requests. They exercise the two distinct update entry points, a second simulated build, interruptions and stale writes. The synthetic bytes cannot pass the production trust check.

## GitHub Releases for 0.8.1

The workflow selects `github` for 0.8.1 only. It requires the signed
0.8.0 (17) predecessor and uses the larger of 18 and the release run number. The app and its nested products
use ad hoc signatures. The workflow verifies the Sparkle feed and DMG against
the public key from 0.5.0, checks the three GitHub draft assets, and reads
them back again through the public latest URLs after promotion. Keep the
four-file workflow artifact for retries. Only the DMG, appcast and checksum
are public. Publishing the binaries needs no Apple credentials, R2 access or website deployment.

### Website changelog after a GitHub release

The site reads [bilingual notes](../../../distribution/notes.json) from the default
branch. Uploading a DMG or editing the GitHub release description alone does
not update the changelog. Prepare English and Simplified Chinese copy with
the release. Once the release is public, verify the final tag, the commit
it resolves to and the GitHub release's UTC `published_at`. Append one entry
with these values to the notes file and remove its matching upcoming
preview in the same follow-up commit. Keep the tag and
historical entries intact. Never publish a draft date or substitute a build
timestamp.

After the site reconciles, check both `/changelog/<version>` and
`/zh/changelog/<version>`, the version history on both download pages
and the original GitHub release link. Updating historical notes does not
enable a different download or component installation channel.

## Production channel

### Preparing the first transition

0.8.1 stays on GitHub. For a later transition, update both planning and
delivery checks for the actual signed GitHub predecessor and next build. Verify
the production signing and notarization configuration, the existing Sparkle
key pair, and the download domain and bucket before tagging. Missing
credentials or unavailable infrastructure stop the release. Keep 0.8.0
available while those checks are pending.

1. Prepare `distribution/upcoming/<version>.json` with `version`, `en` and `zh`.
   Follow the section names in [release history](../../../distribution/notes.json).
   Omit the tag, SHA and publication date until observed. Merge reviewed
   copy into the application default branch and reconcile the website's
   corresponding preview using its normal protected workflow.
2. Run this read-only check from the repository root. The workflow checks
   both languages before signing and again before writing any release
   objects. Each URL must serve HTML directly with the matching language,
   canonical URL and version in the title.

   ```sh
   node --input-type=module -e "import {checkNotes} from './scripts/macos/deliver/downloads.mjs'; await checkNotes('https://aides.dev/changelog/<version>')"
   ```

3. After a successful first promotion, verify the GitHub transition release
   and both public feeds. Verify the tags and UTC timestamp as above, move
   the copy into release history and remove the upcoming entry together.
   Check the English and Chinese pages again after reconciliation. The
   production download channel and website history have separate controls.

### Protected delivery

The protected macOS release workflow calls `node scripts/macos/deliver/publish.mjs dist "$GITHUB_REF_NAME"` after validation of the tag source, Apple signature, notarization, staple, packaged executables and Sparkle signatures. The dist directory must contain only the final DMG, SHA256SUMS.txt, release.json and appcast.xml. The script rechecks the signatures using the trusted legacy Sparkle public key. The version-specific notes must already be public.

Restrict R2_ACCESS_KEY_ID and R2_SECRET_ACCESS_KEY to object reads and writes in aides-downloads. Supply CLOUDFLARE_ACCOUNT_ID and the release repository token GH_TOKEN only during delivery. Optionally set CLOUDFLARE_ZONE_ID and a zone-scoped CACHE_PURGE_TOKEN for exact URL refreshes. The GitHub API uses GH_TOKEN. Public asset downloads and redirects receive no credentials.

## Order and recovery

1. Verify the current tag and both legacy public paths, including the signed feed, matching DMG and checksum. Compare version and build independently. Read the preceding stable metadata and feed from R2.
2. Publish each immutable object conditionally. Reuse existing identical bytes. Require full public read-back and a successful second-half DMG range request. Stop on any conflict.
3. For the first transition, create a marked GitHub draft and verify identical assets by downloading them. An unrelated draft, changed asset or duplicate tag blocks promotion. Subsequent releases check that the bridge still works without changing it.
4. Retain the previous pointers and digest inventory from the runner's aides-macos-recovery directory in the release evidence. Advance the signed appcast first, then latest.json. Each update requires the original ETag or a previously absent object. Verify the origin and public bytes after each change.
5. Only after both updates succeed, publish the draft and verify both legacy paths again. Reconcile the website from the public release record.

On failure, pause promotion and inspect origin objects, public caches and draft contents. Preserve the original signed four files and recovery evidence. If only a public cache is stale, purge the affected URL and recheck it. Resume from exactly the same signed bytes in a trusted release run. Rebuilding or stapling again can change those bytes. A lost response to a write requires read-back before a retry.

If a release must be withdrawn, confirm the previous signed feed and metadata still match a safe downloadable version. With publishing paused, compare the current ETags and restore those two verified pointers with conditional writes. Refresh only their public URLs and repeat the compatibility checks. If this was the first bridge, keep the previous GitHub assets available and repair the bridge before retiring them. Preserve immutable objects, audit history and existing user data. Restrict access to affected downloads separately and ship a corrected higher version and build for users already upgraded.
