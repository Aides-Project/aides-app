# macOS packaging

Run `scripts/macos/package.sh` from a macOS checkout to build an ad-hoc-signed
development disk image in `dist/`. Pull request builds upload the same kind of disk image
as a GitHub Actions artifact. Drag Aides into Applications and open it. Aides
opens the workspace, starts the bundled App Server, and pairs this Mac
automatically.

Build on Apple silicon with Swift 6.2 or later and the Xcode Metal Toolchain.
The DMG ships the MLX runtime, Metal library, and tokenizer resources for the
App Server. From the repository root, verify the built package with:

```sh
bash scripts/macos/verify-mlx-dmg.sh dist/Aides-0.1.0-arm64-development.dmg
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

Aides release builds check a signed Sparkle feed hosted on GitHub Releases.
Use **Settings → Application → Check for updates** to download and install an
update and reopen Aides. Existing installations through 0.1.1 need to install
the first Sparkle-enabled DMG once before in-app installation becomes available.

Builds without a Sparkle feed check the latest stable GitHub Release in
`Aides-Project/aides-app` at startup and every six hours. Publish a higher three-part
version tag and attach a matching `Aides-<version>-<architecture>.dmg` or
`Aides-<version>-<architecture>-development.dmg`. When Aides detects an update,
its sidebar button opens the Release page for downloading and installing the
DMG. **Settings → Application** also offers a manual check. This works with
ad-hoc-signed DMGs and requires no appcast or Developer ID.

The app includes `AidesServer` and a per-user launch agent helper. A local
server keeps running after the desktop window closes. On the first launch
after Sparkle installs an update or Finder replaces the app, Aides restarts the
local service if it is still running the previous executable. Use
**Settings → Server & Devices** to view the active server and switch this Mac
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
the server Mac:

```sh
tailscale serve --bg 8317
tailscale serve status
```

On the client Mac, go to **Settings → Server & Devices**, enter the printed
`https://…ts.net` address, and pair with a fresh code from the server. Moving
from an existing workspace on that Mac to the remote server requires confirming
permanent deletion of that Mac's workspace. Aides deletes local workspace data only
after the remote server is verified and retains the files in linked external
folders. Limit access with your tailnet
rules. Keep Aides private with Serve and use `tailscale serve --https=443 off`
to turn off this HTTPS proxy when done. A reverse proxy you already manage
also works if it exposes trusted HTTPS only on your private network and
forwards requests to the same loopback listener.

## Signed releases

For the shortest release time, tag the exact commit after **macOS CI** passes
on the default branch. MLX tests and the Apple silicon DMG build run in
parallel. For seven days, the release workflow can reuse the two Release
executables and their resource bundles from the verified development DMG.
It checks the push run, commit, artifact digest and app signature, then
resolves the pinned packaging dependencies and creates a fresh signed DMG.
Signing keys stay in the release environment.

If CI is incomplete, the artifact is unavailable or verification fails,
the tag workflow runs the tests and builds from source. Check the
**Look up verified Apple Silicon products** step for the selected CI run
or the fallback notice.

Configure a protected GitHub Actions environment named `macos-release` for
trusted release tags. Set `AIDES_UPDATE_PUBLIC_KEY` as an environment variable
and `AIDES_SPARKLE_PRIVATE_KEY` as an environment secret. Use Sparkle's
`generate_keys` with a dedicated account for Aides, and export its private key
with `-x`. Keep a secure backup and reuse this signing key for subsequent
releases so installed apps can verify them.

Push a stable tag such as `0.1.2` on a commit already merged into the default
branch. The workflow packages and verifies the Apple silicon DMG, signs the
DMG and appcast with Sparkle's EdDSA key, and publishes the DMG,
`appcast.xml`, and `SHA256SUMS.txt` together. Sparkle checks the signed
appcast at `https://github.com/Aides-Project/aides-app/releases/latest/download/appcast.xml`
and verifies the downloaded DMG before extraction. The workflow uses its run
number as the Sparkle build number. Publish stable releases in version order
through this workflow so the latest release always includes the signed feed.

The workflow defaults to ad hoc code signing. With an ad hoc signature,
macOS identifies each build separately and may prompt again for access to
existing device pairing credentials in Keychain.

To keep the app's signing identity stable across releases, sign every release
with a Developer ID Application certificate from the same Apple Developer
team. Set `AIDES_CODESIGN_IDENTITY` to the certificate name in the
`macos-release` environment, and set these environment secrets:

| Secret | Contents |
| --- | --- |
| `AIDES_DEVELOPER_ID_P12` | Base64-encoded Developer ID Application certificate and private key exported as a password-protected PKCS#12 file |
| `AIDES_DEVELOPER_ID_PASSWORD` | Password for that PKCS#12 export |

Keep the existing Sparkle key and bundle identifier when changing the code
signing identity. On the first Developer ID release, macOS may ask once more
for permission to use an existing Keychain item.

To opt into Apple notarization, also set the environment variable
`AIDES_NOTARIZE` to `1` and configure:

| Variable | Contents |
| --- | --- |
| `AIDES_NOTARY_P8` (secret) | Base64-encoded App Store Connect team API key file |
| `AIDES_NOTARY_KEY_ID` (variable) | App Store Connect team API key ID |
| `AIDES_NOTARY_ISSUER` (variable) | App Store Connect issuer ID |
