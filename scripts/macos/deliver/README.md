# Stable macOS delivery

Run `node --test scripts/macos/deliver/*.test.mjs` at the repository root on Node.js 24. The transport fixtures are in memory, use ephemeral Ed25519 keys and never issue network requests. They exercise the two distinct update entry points, a second simulated build, interruptions and stale writes. The synthetic bytes cannot pass the production trust check.

## GitHub Releases for 0.9.4

The workflow selects `github` for 0.9.4 only. It requires the signed
0.9.3 (28) predecessor and uses the larger of 29 and the release run number. The app and its nested products
use ad hoc signatures. The workflow verifies the Sparkle feed and DMG against
the public key from 0.5.0, checks the three GitHub draft assets, and reads
them back again through the public latest URLs after promotion. Keep the
four-file workflow artifact for retries. Only the DMG, appcast and checksum
are public. Publishing the binaries needs no Apple credentials, R2 access or website deployment.

## Write the release notes once

Prepare English and Simplified Chinese together in the application repository
before tagging. Use **one** source for each version.

- For a release authorized for the GitHub channel, append one object to
  [distribution/notes.json](../../../distribution/notes.json).
- For production delivery, commit the same object as
  `distribution/upcoming/<version>.json` and retain it there after release.
  The public preview must be reviewed and live in both languages before signing.

An example for an illustrative version follows.

```json
{
  "version": "1.2.3",
  "en": {
    "added": ["Pin a project folder."],
    "improved": ["Find folders by name as you type."],
    "fixed": ["Keep the selected folder when reopening a project."]
  },
  "zh": {
    "added": ["可置顶项目文件夹。"],
    "improved": ["输入名称时即可查找文件夹。"],
    "fixed": ["重新打开项目时保留已选文件夹。"]
  }
}
```

Use unprefixed versions. Write all user-visible changes since the previous
tag under **Added**, **Improved** and **Fixed**, in that order. Each section
requires at least one entry. State explicitly when no changes are recorded
in a category. Use one plain-text bullet per change with a matching Chinese
translation in the same order. There is no target number of bullets.
Do not add an Update or Upgrade section or generic installation reminders.
Keep existing historical records with their verified tag, commit and UTC date.
Omit those fields from new copy. Do not maintain a separate Markdown file.

Run these checks at the repository root. The second command previews the
GitHub body for an existing version. Substitute the proposed tag and the
configured channel (`github` or `production`) to review new copy.

```sh
node scripts/macos/deliver/notes.mjs
node scripts/macos/deliver/notes.mjs 0.9.4 github
node --test scripts/macos/deliver/notes.test.mjs scripts/macos/deliver/publish.test.mjs
```

CI checks both sources, including notes-only changes. Planning and delivery
select copy from the tagged checkout. GitHub receives the English text and a draft recovery marker.
The website uses the published GitHub body for English and the matching Chinese translation for localization. The first production transition
also links to the two website pages. Subsequent production releases keep the
original GitHub bridge intact. Writing copy never changes the permitted
channel, version or build number.

### Website reconciliation

After either delivery succeeds, a separate job sends only the
`macos-published` event to `Aides-Project/website`. Keep the optional
`WEBSITE_DISPATCH_TOKEN` scoped to that repository in the protected
`macos-release` environment. The notification job checks out no code and
has no repository token permissions. If dispatch fails or is unconfigured,
wait for the twice-hourly scan or run the website workflow manually.
Do not repeat the release for a missed notification.

The website checks public stable releases and resolves tags to commits.
GitHub supplies the publication timestamp. The website also checks
production releases against the verified download channel after transition.
An unpublished note, draft or prerelease does not establish publication.
No post-release edit is required. Verify both `/changelog/<version>` and
`/zh/changelog/<version>`, the download history and the original GitHub
link where applicable. A mismatch needs investigation before editing history.
Keep old tags and signed assets intact.

## Production channel

### Preparing the first transition

0.9.4 stays on GitHub. For a later transition, update both planning and
delivery checks for the actual signed GitHub predecessor and next build. Verify
the production signing and notarization configuration, the existing Sparkle
key pair, and the download domain and bucket before tagging. Missing
credentials or unavailable infrastructure stop the release. Keep 0.9.4
available while those checks are pending.

1. Prepare the [single production preview](#write-the-release-notes-once).
   Merge reviewed copy into the application default branch and reconcile
   the corresponding preview through the website's protected workflow.
2. Run this read-only check from the repository root. The workflow checks
   both languages before signing and again before writing any release
   objects. Each URL must serve HTML directly with the matching language,
   canonical URL and version in the title.

   ```sh
   node --input-type=module -e "import {checkNotes} from './scripts/macos/deliver/downloads.mjs'; await checkNotes('https://aides.dev/changelog/<version>')"
   ```

3. After a successful first promotion, verify the GitHub transition release
   and both public feeds. Retain the versioned source as the copy for the
   verified history. Check both languages again after reconciliation. The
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
