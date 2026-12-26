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
