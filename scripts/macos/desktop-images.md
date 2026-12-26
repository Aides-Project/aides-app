# Adding desktop images

Use one path for icons, illustrations, banners, covers, previews and thumbnails in local and paired workspaces. The three layers are decoded memory, validated disk or packaged resources, and authorized fetching. A source can disable layers. Authorization and expiry apply even on a memory hit.

## Choose the view

For a verified component, use [CenterArt](../../Sources/AidesDesktop/CenterArt.swift) inside the component media environment.

```swift
CenterArt(entry: entry, kind: "color", size: 38)
InstalledComponentIcon(item: installation, size: 16, kind: "mono")
```

Use `InstalledComponentIcon` for installation records. A short component ID cannot prove identity. A management surface outside the center can apply `.componentArtwork(client: client, workspace: workspace)` to its container. Keep this scope off ordinary chat and background language sync.

For other images, pass authorized candidates for one composition to [ArtworkView](../../Sources/AidesDesktop/ArtworkView.swift). This bundle-only example uses the [provider logo adapter](../../Sources/AidesDesktop/CloudProviderLogos.swift).

```swift
let source = CloudProviderLogos.shared
ArtworkView(
    references: source.reference(for: provider).map { [$0] } ?? [],
    source: source, size: CGSize(width: 22, height: 22),
    priority: .userInitiated, mode: .fit,
    template: provider == .openAI || provider == .xAI, interpolation: nil
) {
    Image(systemName: "cpu")
}
```

Give the enclosing control or caption a meaningful accessible name. The image is decorative. Reserve a fixed slot, or a bounded parent with the correct aspect ratio when omitting `size`. Supply the preferred scale first and group interchangeable encodings together. Use the same composition for a preview. The view checks permitted pixels synchronously with `peek`, then calls `load` on a miss. It keeps the slot while loading and uses the fallback for absent candidates or final failure. Avoid forced transitions on hits.

## Add a source

1. Implement [ImageSource](../../Sources/AidesDesktop/ImageReference.swift) on the main actor. Establish the user's access and resolve trusted metadata before constructing failable `ImageReference` values. Include a stable source namespace, opaque resource key, current scope UUID, kind, original and delivered SHA-256, format, byte count, pixel dimensions, scale, variant, policy and expiry. Keep URLs, credentials and private paths out of references.
2. In `allows`, compare the **entire** candidate with the current authorized set. Use `permits` to include expiry. On a change of host, device, account, workspace, installation generation or permission, withdraw old candidates from observable state, rotate the scope and call `pipeline.invalidate(scope: oldScope)` on the pipeline in use. Recheck authority after suspension. An expired or revoked image cannot serve as a preview.
3. Return a trusted path inside app resources from `bundledImage(for:)` when applicable. Implement `fetch` only for approved content via the existing authenticated transport. Bound responses before allocation. Keep private transfers ephemeral and free of persistent URL caches or telemetry. Reject arbitrary URL and path inputs.
4. Implement `nonisolated decode(_:for:)` with strict format, single-frame, size and pixel checks. Fully decode off the main actor. [ImagePipeline](../../Sources/AidesDesktop/ImagePipeline.swift) verifies byte count and digest, checks decoded dimensions, merges matching requests within a scope, handles cancellation and limits memory. [ImageStore](../../Sources/AidesDesktop/ImageStore.swift) owns local reads and public cache writes. Never key a second cache by URL, business ID or filename.

| Policy | Allowed layers | Example |
| --- | --- | --- |
| `.memoryOnly` (default) | Scoped decoded memory and authorized fetch. No disk or bundle reads or writes. | Temporary thumbnail |
| `.bundleOnly` | Memory and verified read-only bundle. No fetch or disk cache. | Provider mark |
| `.publicCache` | Memory, verified disk, bundle, then authorized fetch. Only verified public bytes may persist. | Approved official artwork |

Keep Weather attribution's no-cache transport, photo access, file previews and temporary chat artifacts within their existing limits. Do not move private attachments into the public store. Use a synthetic thumbnail source for isolation tests.

## Official components

[CenterMedia](../../Sources/AidesDesktop/CenterMedia.swift) owns session and catalog matching. Local and paired clients request missing content through their App Server. Preserve v1 PNG for older hosts. Use the [optional derived index](../component-artwork-v1.md) only for matching approved originals. Fall back to the same scale PNG, another authorized scale, then a stable placeholder. An image change alone requires no new component ZIP. The [generated seed](artwork-seed.md) supplies display data only. It cannot authorize installation or revive a withdrawal.

## Verify a change

From the repository root with Node.js 24 and the macOS Swift toolchain, run

```sh
node --test scripts/macos/deliver/artwork-routing.test.mjs
AIDES_ENABLE_MLX=0 swift test --no-parallel --filter 'ImageReferenceTests|ImagePipelineTests|ImageStoreTests|ArtworkViewTests|CloudProviderLogoTests|CenterMediaTests|CenterBrowseLayoutTests'
```

The [routing check](check-artwork-routing.mjs) flags common direct loads and hand-built caches by file and line. It is a source check. Extend the [pipeline tests](../../Tests/AidesDesktopTests/ImagePipelineTests.swift) with a synthetic source to prove scope isolation, zero private file access, zero bundle-only network calls, cancellation and expiry. Exercise malformed and changed data, a cold start, return to a warm list, process restart and disconnection. Check first-frame captures and request counts against the [review checklist](../../CONTRIBUTING.md#desktop-images).
