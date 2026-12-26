# Desktop component artwork

Use Node.js 22 or later and the macOS Swift toolchain. The generator is offline.
It never reads a sibling checkout, follows a remote branch, changes keys, signs
a catalog, installs a component or publishes anything.

## Refresh the reviewed snapshot

Use the **complete** static output of the protected website build at a reviewed
commit. Supply the SHA-256 of the exact `publication.json` file from that trusted
build record separately. The digest inside the record covers its other members.
Also supply the original signed bytes from `https://registry.aides.dev/v2/index.json`.
Keep both inputs outside the app tree. A digest calculated from an arbitrary
incoming directory confers no provenance.

```sh
node --test scripts/macos/artwork-seed.test.mjs
node scripts/macos/artwork-seed.mjs sync \
  --public "$STATIC_OUTPUT" --registry "$SIGNED_V2" \
  --publication-sha256 "$REVIEWED_PUBLICATION_SHA256"
node scripts/macos/artwork-seed.mjs check \
  --public "$STATIC_OUTPUT" --registry "$SIGNED_V2" \
  --publication-sha256 "$REVIEWED_PUBLICATION_SHA256"
```

Both commands build a fresh candidate in an isolated directory. They require a
current signed v2 catalog, match the exact revision and payload digest, reject
rollback against the prior lock, and compare each official identity to active
publication history and both indexes. They verify details, original PNGs,
the optional [artwork projection](../component-artwork-v1.md) and all declared
outputs, including full ImageIO decoding with the app validators. An undeclared
or damaged projection fails. An older publication with no projection selects
only v1 PNGs. Missing rows or scales fail closed. Review the component and asset
diff printed as JSON and inspect all artwork changes in both themes before
accepting a new lock. A withdrawal requires a fresh projection from the current
catalog.

`sync` replaces a verified seed and its lock only after all input and candidate
checks pass. `check` fails on any difference and leaves the tree unchanged. Use
`--output "$TEMP/ComponentArtworkSeed" --lock "$TEMP/artwork-seed-lock.json"`
together on either command to target a disposable pair with an existing writable
parent. For rollback testing, start from a copy of the reviewed pair. Never ship
fixtures or a local proof. If interrupted, restore the last matching pair from
version control and refresh against the latest authorized catalog.

Commit the generated `Sources/AidesDesktop/ComponentArtworkSeed/` and
`scripts/macos/artwork-seed-lock.json` together in a separate change. The lock
pins the publication, registry stamp, bilingual source digests, ordered IDs and
every seed index. Each index pins its assets by digest, byte count and dimensions.
The two slim indexes retain the seven identity fields, display labels, original
six-field PNG references and discovery layout. The artwork map selects one
file per slot and deduplicates by digest. No ZIP, signed catalog, history,
README or credentials belong in the bundle.

## Verify a build

```sh
node scripts/macos/artwork-seed.mjs verify-full
node scripts/macos/artwork-seed.mjs verify "$RESOURCE_ROOT/ComponentArtworkSeed"
```

Preparation uses `verify-full` for offline verification and complete decoding.
Set `SWIFT_MODULECACHE_PATH` to a private writable directory to reuse compiled
modules. The fast package check uses the same external lock, exact inventory,
digests and image header sizes. A second positional argument can point to an
isolated test lock. Rebuild after any mismatch. Never patch a signed application.

Offline verification proves reproducibility only. For a protected refresh,
repeat `check` with trusted build inputs before packaging. At runtime the host
must authorize each current catalog identity again. Newer verified presentation
data supersedes seed data. A removed or unauthorized entry cannot reappear
through a local cache hit.

## Compare the current official publication

The release workflow first runs the required offline verification. A separate,
read-only step then runs this comparison with no credentials or source options.

```sh
node scripts/macos/artwork-audit.mjs
```

It reads only `https://aides.dev/publication.json`, the official v2 catalog
and the matching static content on `https://aides.dev`. The first record pins
the candidate for that run. It is not approval to distribute it. Redirects
are rejected. The catalog must be signed and current. Both heads must stay
byte-identical through download. Six workers fetch at most 4096 distinct
detail and image files within a 256 MiB budget. Timeouts, missing objects,
mixed revisions, invalid signatures, rollback and image errors fail the
comparison. The candidate is rebuilt with the offline verifier in a private
temporary directory and discarded after comparison.

The log lists reviewed and observed publication stamps, changed component
IDs and added or removed files. A change to the publication alone can leave
all three shipped indexes identical. Check `sameIndexes` as well as the
component lists for layout-only changes. A failed comparison or a difference
is advisory. Neither replaces reviewed files, uploads a candidate nor skips
the mandatory offline checks. Investigate removals promptly. Refresh only
from an independently approved snapshot using the procedure above. When an
older site omits the artwork manifest, its PNG projection cannot demonstrate
that a new WebP deployment is live.

Replay the same transport and decoding path without contacting either host.
Use a complete static output matching the reviewed pair and a currently
valid v2 envelope. The test checks both mutable records again, injects
changes at the end of the download and corrupts image bytes. These test-only
variables have no effect on the release comparison. For a private test
snapshot, set `ARTWORK_REPLAY_PAIR` to the directory containing both
`ComponentArtworkSeed/` and `artwork-seed-lock.json`.

```sh
ARTWORK_REPLAY_PUBLIC="$STATIC_OUTPUT" ARTWORK_REPLAY_V2="$SIGNED_V2" \
  node --test scripts/macos/artwork-{seed,audit}.test.mjs
```
