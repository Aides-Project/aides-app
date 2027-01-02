# macOS packaging

Run `scripts/macos/package.sh` from a macOS checkout to build an ad-hoc-signed
development disk image in `dist/`. Pull request builds upload the same kind of disk image
as a GitHub Actions artifact. Drag Aides into Applications and open it. Aides
opens the workspace, starts the bundled App Server, and pairs this Mac
automatically.

Build on Apple silicon with Swift 6.2 or later, the Xcode Metal Toolchain and
Node.js 22 or later (CI uses 24). Preview and distribution builds verify the
[component artwork](artwork-seed.md) offline before building and check the
copied bundle against the same lock before signing. Restore the matching
tracked seed and lock from the checkout if either is missing. Rebuild stale
products from source. Never patch a signed application.
The DMG ships the MLX runtime, Metal library, and tokenizer resources for the
App Server. From the repository root, run the package checks.

```sh
bash scripts/macos/verify-mlx-dmg.sh dist/*-development.dmg
```

This copies the signed app into a temporary directory, verifies its signature
and bundled MLX resources, and runs a model-free Metal check. GitHub Actions
runs these checks without downloading model weights. On a GitHub-hosted runner
without a Metal device, the package signature and MLX resources are still verified.

For a local offline acceptance run, point `AIDES_VERIFY_MODEL_CACHE` at an
existing App Server cache containing the verified `qwen2.5-0.5b-instruct-4bit`
and `qwen2.5-vl-3b-instruct-4bit` snapshots. The script copies those snapshots
into its own workspace and tests text, vision, streaming, cancellation, and
workspace upgrade with external networking denied.

The development and release scripts create lossless ULMO disk images. This
takes longer to compress than the previous UDZO format. Both formats are
covered by the offline Sparkle rehearsal.

### Build products and symbols

The release build optimizes the application's Swift code for size. MLX,
the inference runtime, and the third-party libraries keep their existing
compiler settings. The format helper links just the shared data types and
document validators in `Sources/AidesCore/FormatSupport`. The self-contained
Office helper compresses its managed code and trims the runtime while keeping
the three document library assemblies intact.

`stage-executables.sh` strips debug and local symbols from temporary copies
of the five native products before signing. This step leaves the SwiftPM
products and dSYMs in the Release build directory. Retain the matching
dSYMs privately with the source revision for crash analysis. Use
`xcrun dwarfdump --uuid` on each executable and dSYM to verify the match.
For a release assembled from a CI image, the matching symbols come from
the original CI build. A new compilation can have different UUIDs.

The disk image contains the signed application and an Applications link.
The package checks also run an isolated component, transform sample data,
render PDF crops, and exercise all three Office formats.

## Canvas packaging checks

Follow the [rich chat guide](rich-chat.md) to prepare a signed preview,
check the document helpers and diagnose a text-only reply. For a full
development DMG, start a fresh shell with MLX enabled after model-free
tests. The build needs the Metal Toolchain and access to the pinned
Office build dependencies.

The workspace host uses `Contents/Helpers/AidesCanvasRunner`, a separate
SwiftPM product that links only the vendored QuickJS target. The component
runner has a different protocol and cannot substitute for it. The QuickJS
[source notice](../../Vendor/quickjs/README.md) identifies the pinned archive.
The app includes its license in `Contents/Resources/Licenses/quickjs`.

Signing the runner before the app binds its SHA-256 and CDHash to the
outer Info.plist. The app's signing identity applies to the runner without
any desktop entitlements. Packaging, CI restoration and mounted-image checks
require the signed runner to pass its own isolation check with an empty
environment. Run these checks from a macOS environment that permits a child
to establish its own sandbox. A failed CI restoration forces a source build.

```sh
codesign --verify --deep --strict "$APP"
bash scripts/macos/canvas-runner.sh verify "$APP/Contents"
bash scripts/macos/verify-desktop-resources.sh "$APP/Contents/Resources/Aides_AidesDesktop.bundle"
```

Use the source revision corresponding to the build. SwiftPM flattens
`Sources/AidesDesktop/Resources` into the resource bundle. Keep trusted
renderer scripts and their license notices there under unique filenames.
The verifier compares these assets with the checkout, rejecting linked,
changed or additional executable assets. The isolated context preview
(`AIDES_CONTEXT_PREVIEW=1`) includes the signed host helper. The default
cloud-only preview includes the resource bundle and runs no local server.

## Updating an installation

Use **Aides → Check for Updates…** or the same button in **About Aides**.
Version 0.5.0 build 9 checks GitHub for a signed Sparkle appcast. Installation still
requires confirmation. Older clients without Sparkle use the latest stable
[GitHub Release](https://github.com/Aides-Project/aides-app/releases/latest)
to download a matching DMG manually.

Versions 0.6.0 through 0.9.4 keep the same GitHub feed and check the GitHub Releases API
when Sparkle is unavailable. They use ad hoc signing without Apple notarization.
The first notarized transition release must keep both GitHub entry points
working. Its signed appcast points to the same DMG on the download domain.
Once installed, the transition build and later Sparkle builds check
`https://download.aides.dev/macos/appcast.xml` directly. A signature failure
stops the update.

Later production builds with a valid product version and no configured Sparkle feed
read `https://download.aides.dev/macos/latest.json` at startup, every six
hours and on request. A compatible newer build opens the
[download page](https://aides.dev/download) when selected. This metadata
cannot authorize installation. Unversioned source builds skip checks.

The app includes `AidesServer` and a per-user launch agent helper. A local
server keeps running after the desktop window closes. On the first launch
after Sparkle installs an update or Finder replaces the app, Aides restarts the
local service if it is still running the previous executable. Use
**Settings → Server** to view the active server and switch this Mac
to client mode. A Mac in client mode
keeps its local App Server disabled across restarts.

## Cloud Models preview

Run `scripts/macos/preview.sh` from a macOS checkout to build and open the
`Aides Preview` window at Settings → Models → Cloud Providers. Once built,
reopen it with `open "/private/tmp/aides-cloud-preview/Aides Preview.app"`.
The temporary bundle has a different application ID and includes no server
binary or launcher. Its sample connections and models are in memory. Any
non-secret text of at least four characters serves as a preview key.

In the production app, add or replace a connection in Cloud Providers, then
enable the desired billing method for each provider. Aides keeps existing
model selections so a route change can prompt for a new selection. Qwen Token
Plan uses the documented Singapore endpoint and is restricted to direct,
interactive conversations. The ordinary Qwen API key uses the international
Model Studio endpoint. The current MiniMax integration uses the international
API and the official M Plan text model catalogue.

## App icon

The editable artwork is `Resources/AppIcon.svg` and the multi-size macOS
asset is `Resources/AppIcon.icns`. Packaging copies the ICNS into
`Aides.app/Contents/Resources`. macOS locates it through the
`CFBundleIconFile` key in the app bundle's `Info.plist`.

Existing Codex CLI and Claude Code model records are retained for historical
work. Connect OpenAI or Anthropic directly in Cloud Providers for new work.

## Connect another Mac privately

Aides listens on `127.0.0.1:8317` by default. On the server Mac itself, connect
using `http://127.0.0.1:8317`. For a second Mac, keep that listener on loopback
and put an HTTPS reverse proxy on a private network. Both Macs must be on that
network, and the second Mac needs its own Aides pairing code.

If you already use Tailscale, enable its HTTPS certificates and use
[Tailscale Serve](https://tailscale.com/docs/reference/tailscale-cli/serve) on
the server Mac.

```sh
tailscale serve --bg 8317
tailscale serve status
```

On the client Mac, go to **Settings → Server**, enter the printed
`https://…ts.net` address, and pair with a fresh code from the server. Starting with 0.7.0, choose **Keep on this Mac** to stop
the local service and retain the workspace. Restore a saved workspace
under Server. Deleting the selected local workspace requires separate
confirmation. Settings → Devices manages pairing and folder access.
On 0.6.1 and earlier, switching in Server & Devices can permanently
delete the original workspace. Back it up before switching. Limit access with your tailnet
rules. Keep Aides private with Serve and use `tailscale serve --https=443 off`
to turn off this HTTPS proxy when done. A reverse proxy you already manage
also works if it exposes trusted HTTPS only on your private network and
forwards requests to the same loopback listener.

## Apple silicon CI

The public workflow uses GitHub-hosted ARM64 macOS for pull requests, full
reruns and pushes without a Studio acknowledgement within three minutes.
Only a first-attempt owner push to this repository's `main` can request a
Studio build. Set the repository variable `STUDIO_ENABLED` to `false` to use
hosted macOS for future runs. A failed Studio build fails CI. After resolving
the cause, use **Re-run all jobs** to run the hosted suites on the same commit.

The private controller checks the exact commit and runs both Swift test
configurations, server fixtures, development packaging, MLX Metal checks and
Sparkle fixtures. A Linux job in the main-only `studio-import` environment
accepts a short-lived read URL for one archive. It checks the request ID,
source SHA, archive digest, size and single development DMG before uploading
`macOS-development`. The release workflow can reuse that artifact only after
the complete push workflow succeeds. Neither Studio nor the import job needs
a release key. Final signing and mounted image checks run on hosted macOS.
Linux restores those exact bytes, validates metadata, checksums and Sparkle
signatures again, and publishes them.

Only a change to `distribution/notes.json`, optionally accompanied by deletion
of a single versioned preview in `distribution/upcoming/`, skips macOS jobs. This
still checks release history on Linux and produces no reusable DMG.

## Isolated delivery tests

Run the transport, release record, credential guard and artifact recovery
tests on macOS with Node.js 24. They use in-memory HTTP fixtures, a local
GitHub CLI stub and disposable signing keys. They need no release secrets.

```sh
node --test scripts/macos/deliver/*.test.mjs
```

On Apple silicon, CI builds inert test applications in a temporary directory.
They exercise the GitHub feeds for 0.7.4 (16), 0.8.0 (17), 0.8.1 (19), 0.8.2 (20), 0.8.3 (21), 0.8.4 (22), 0.8.5 (23), 0.8.6 (24), 0.9.0 (25), 0.9.1 (26), 0.9.2 (27), 0.9.3 (28) and 0.9.4 (29).
Separate fixtures simulate a production transition and a later release. Sparkle signs and verifies
the test disk images and feeds. An independent Ed25519 check rejects the test releases under the production
public key. The test never installs a package or writes to Keychain.

```sh
AIDES_ENABLE_SPARKLE=1 swift package --force-resolved-versions resolve
node scripts/macos/deliver/sparkle-check.mjs
```

## GitHub release for 0.9.4

Only `0.9.4` and `v0.9.4` select `AIDES_RELEASE_CHANNEL=github`. Push one tag
after the exact default-branch commit passes CI. The workflow checks the
signed 0.9.3 (28) predecessor, assigns a build of at least 29 and uses
the existing Sparkle key pair in `macos-release`. The app uses ad hoc signing.
Keep the release record in the workflow artifact for delivery retries.
The original [0.8.1 English notes](deliver/0.8.1.md) are archival. For new
releases, [write bilingual copy once](deliver/README.md#write-the-release-notes-once).
The publisher generates the English GitHub body and requests a
[website rescan](deliver/README.md#website-reconciliation) after delivery.

## Future production releases

Keep the GitHub feed available. Before tagging the first notarized release,
verify the signed predecessor and update the [transition checks](deliver/README.md)
for the chosen version and build. Configure and verify the protected
credentials and download infrastructure first.
A local development image, including one with Sparkle linked for testing,
does not qualify for publication.

Only trusted tags from the default branch of `Aides-Project/aides-app` can
run the production workflow. Protect release tags and release jobs with the
`macos-release` environment. Keep default-branch builds and pull requests
free of release credentials. Preserve the installed Sparkle key pair and
the bundle identifier `org.typogalaxy.aides`.

| Protected configuration | Kind | Purpose |
| --- | --- | --- |
| `AIDES_UPDATE_PUBLIC_KEY` | Variable | The public key already embedded in 0.5.0 |
| `AIDES_SPARKLE_PRIVATE_KEY` | Secret | Matching Sparkle EdDSA private key |
| `AIDES_CODESIGN_IDENTITY` | Variable | Full Developer ID Application certificate name |
| `AIDES_ENABLE_MUSICKIT`, `AIDES_ENABLE_WEATHERKIT` | Optional variables | Default `0`. Set `1` only after independent [service review](privacy.md). |
| `AIDES_WEATHERKIT_PROFILE_BASE64` | Conditional secret | Only for authorized Developer ID WeatherKit distribution with a matching reviewed profile |
| `AIDES_DEVELOPER_ID_P12` | Secret | Base64 PKCS#12 export of the certificate and private key |
| `AIDES_DEVELOPER_ID_PASSWORD` | Secret | Password for that export |
| `AIDES_NOTARIZE` | Variable | Required value `1` |
| `AIDES_NOTARY_P8` | Secret | Base64 App Store Connect team API key file |
| `AIDES_NOTARY_KEY_ID`, `AIDES_NOTARY_ISSUER` | Variables | App Store Connect key ID and issuer ID |
| `CLOUDFLARE_ACCOUNT_ID` | Variable | Account hosting the download bucket |
| `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY` | Secrets | Object read and write access restricted to `aides-downloads` |
| `CLOUDFLARE_ZONE_ID`, `CACHE_PURGE_TOKEN` | Optional variable and secret | Refresh only the published URLs |
| `WEBSITE_DISPATCH_TOKEN` | Optional secret | Notify the website with `macos-published` after successful delivery |

1. Set the compiled product version in
   [AidesVersion.swift](../../Sources/AidesCore/AidesVersion.swift).
   Prepare the [bilingual preview](deliver/README.md) and confirm both
   public changelog pages before tagging. Keep the same source for
   automatic reconciliation after publication.
   Wait for **macOS CI** to pass on the exact commit.
2. Push one stable tag, either `X.Y.Z` or `vX.Y.Z`. Both names identify
   the same version. The serialized workflow verifies the tag, both old
   GitHub clients' download paths and the signed stable channel when active.
   The build number is the larger of the workflow number and the highest
   verified build plus one.
3. For seven days the workflow can reuse CI products from the same successful
   default-branch push. It verifies the run, commit, artifact digest, app
   signature, desktop Sparkle linkage, bundled resources and server version.
   Otherwise it runs the tests and builds the executables from the tagged source.
4. The signing job imports the certificate into a temporary keychain, signs
   dependencies and the app with hardened runtime, notarizes and staples
   the app, then creates one final DMG and signs, notarizes and staples it.
   The job verifies Gatekeeper, the signing team, nested helpers, licenses,
   version, architecture, URL scheme, minimum macOS and Sparkle settings.
   The first switch from ad hoc signing may prompt once for Keychain access.
5. The final DMG bytes determine the Sparkle signature, checksum and release
   record. The job retains exactly the DMG, `appcast.xml`, `SHA256SUMS.txt`
   and `release.json` for seven days. The delivery job verifies the archive
   from that same workflow run before receiving upload credentials.
6. Delivery checks the published notes, immutable objects, public read-back
   and range requests. It advances the signed appcast and stable metadata
   before promoting the first GitHub transition release. Later releases
   preserve that GitHub release for existing clients. Confirm both languages
   on the website, both legacy paths and the new download after promotion.

If delivery fails, pause promotion and follow the
[recovery procedure](deliver/README.md). Use **Re-run failed jobs** while
the exact verified artifact is still available. A fresh build can produce
different bytes. Keep the previous feed, metadata and digest inventory
from the recovery artifact. Preserve old downloads and workspaces.
