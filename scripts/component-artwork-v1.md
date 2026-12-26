# Component artwork v1

A display optimization for the current, verified Component Center. The signed catalog, installation provenance, workspace and pairing permissions remain authoritative. Match the official repository and all seven fields before selecting any image, including a local hit. The fields are `id`, `repositoryID`, `ownerID`, `version`, `commit`, `digest` and `minAidesVersion`. Recheck access on delivery and discard late results after a change of scope, identity or revision.

## Static projection

Keep the existing bilingual `/component-center/v1/{en,zh}/index.json` and six-field PNG descriptors unchanged. The optional `artwork` in `/publication.json` is the SHA-256 of the exact bytes of `/component-artwork/v1/index.json`. Only use the fixed HTTPS origin `aides.dev` and derived paths. Reject redirects. Revalidate mutable indexes. Content addresses identify immutable bytes.

- The top-level members are `schemaVersion` (1), `center` (exactly `en` and `zh`, each the digest of the respective v1 index bytes), and `entries` (array). A publication must match both locale digests and their verified PNG references. The host binds the selected locale to the original index bytes before filtering.
- Each entry contains exactly `png`, `kind`, `scale`, `role`, `format`, `sha256`, `bytes`, `width`, `height`. The first four identify a v1 PNG digest, image kind, scale (1 or 2) and role (`final`). Sort strictly by these four values in sequence, strings in ASCII order. Reject duplicate keys even if the values agree. No URLs, paths, preview roles or icon substitutions are accepted.
- `format` is `webp`. Derive `/component-artwork/v1/assets/<sha256>.webp` from the **output** digest. Every digest uses 64 lowercase hexadecimal SHA-256 digits. Require a matching positive byte count, digest, static WebP (single VP8L or VP8 chunk), complete decode and exact scaled pixel dimensions. Reject animation, extra chunks, trailing data and conflicting descriptions of the same output. The current transparent illustrations require approved lossless encoding.
- For `illustration`, multiply 128 × 128 by the scale and cap the file at 384 KiB. For `banner`, multiply 896 × 256 by the scale and cap the file at 3 MiB. The original `color` and `mono` PNG icons remain 72 × 72 and 24 × 24 times the scale, each at most 128 KiB.
- Write compact UTF-8 JSON in the member order above followed by one LF. No BOM, duplicate JSON members (including escaped names), signed, fractional or exponential numeric tokens. Limit the manifest to 1 MiB and 4096 entries. The schema needs only three nested containers. Bound depth before materializing arbitrary JSON.

A missing optional projection is valid for older releases. If no substitutions are selected, publish just v1. An empty list is also meaningful after filtering. If a declared projection fails checks, stop activation. Rebuild without the optional output when necessary. Preserve current withdrawals.

## Native negotiation and fallback

Use the authenticated `components/manage` connection. Only send new requests if `officialIndex` advertises both `centerVersion: 1` and `artworkVersion: 1`. Read `action=center`, `kind=index` first. Continue drawing usable v1 content while looking up optional substitutions.

1. `kind=artworkIndex` takes the same workspace and locale. Its content has the manifest shape with entries restricted to visible, matching PNGs.
2. `kind=artworkAsset` additionally supplies `component`, `asset` (kind), `scale`, `png`, `sha256`. The role is implicit. The host resolves the entry itself. The response carries base64 bytes in `content` with the existing workspace and catalog revision envelope.
3. On an unsupported host, missing mapping, stale manifest, transfer or validation failure, use the current authorized PNG at the same scale via `kind=asset`. Do not mix new and stale PNG references on an artwork-only update. A stale v1 identity or revoked permission precludes using either file. Old clients continue to request PNGs.

## Shared tests

Keep `website/tests/artwork-vectors.json` byte-identical to `aides-app/Tests/Fixtures/ComponentArtwork/vectors.json`. Both are isolated test inputs. Never deploy or seed them.

- `fact` is a synthetic identity. `center.en`, `center.zh`, `valid` and `empty` hold exact index strings including the final LF. `files` maps SHA-256 to base64 for the PNGs, details and WebPs.
- Reject each raw `invalid[].json` before binding. Parsing and reserializing those strings first would erase evidence of duplicate members and number spelling. `mismatch[].json` is structurally valid but fails the center digest or PNG membership check. A filtered host must never offer the unmatched image.
- Each `broken[].base64` is a damaged 128 × 128 illustration. Check the file itself even if given a matching digest. For oversized manifest tests, generate the excess bytes and rows in memory.
- `scenarios` lists cold network outcomes for each client/host version pair, mapping and access state. Zero means no advertised support. `new-png` means the original changed without a package update. `none` denies the old image entirely.
