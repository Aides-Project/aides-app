# Aides

A personal AI agent for macOS. The desktop app pairs with an App Server that owns the workspace, model access, component permissions and operation receipts. A new workspace starts with no components installed.

## Install Aides

[Download the latest Aides for macOS from GitHub](https://github.com/Aides-Project/aides-app/releases/latest). The signed component catalog and native Marketplace confirmation described below require the updated desktop app and App Server. Existing releases keep their original update channel.

## Switching workspaces and using device files

Starting with 0.7.0, Settings → Server keeps the original
workspace on this Mac by default. Its server stops until you restore it.
A saved workspace remains in its original location and is not a backup.
On 0.6.1 and older builds, switching can permanently delete local data.
Back up the stopped workspace first.

Settings → Devices manages pairing, aliases and file execution. In a chat,
use + → Device files on the target Mac to select a private folder for this
area and project. + → Target device sets a one-turn preference. All paired
devices represent one owner. A specific file plan can be approved from
either device. Device access, operation approval and sending data to a
model are separate decisions. Report transfers support Markdown up to
64 KiB. Organizing moves matching files only within the selected folder
and skips existing destinations. Check uncertain results before retrying.

## Try a component

The following steps describe this source revision. In version 0.7.3, the official catalog is in **Settings → Components**.

1. Choose **Components** above Settings in the sidebar. Search the **Official catalog**. Check the workspace, host, publisher, version and capabilities before confirming. Where available, **Open in Aides** on the [Marketplace](https://aides.dev/marketplace) opens a native review.
2. Choose **Area Settings → Manage components** to add an installation to an Area. Use **Components → Installed** to configure its entries for that Area. Choose only the accounts, datasets, folders and operations needed. Neither installation nor membership grants access.
3. Open the Area dashboard to view widgets and switch pages. Choose a manual Skill under **Skills and references** in chat. After a connector changes, review the dependent page binding before using it again.
4. Review pending and uncertain actions in **Operation receipts**. Check the destination independently before taking further action on an uncertain delivery. Uninstalling leaves workspace data available for export or explicit reassociation.

Publish and verify the signed v2 catalog before rolling out this revision. This App Server uses only `https://registry.aides.dev/v2/index.json`. Earlier servers still need the separately signed v1 catalog. Each channel has its own revision history and cache. A v2 outage never switches this server to v1.

The App Server verifies the Ed25519 signature, lifetime and revision of the v2 catalog. It checks the exact ZIP size, SHA-256, manifest and declared capabilities, then rechecks the current signed entry before installing, updating or repairing. A cached catalog is read-only. Withdrawn entries and changed repository identities stop distribution while preserving local data. A matching installed version and digest keep their original installation ID, data and grants.

Under **Components → Installed**, select **Automatic**, **Notify** or **Manual** for each official installation. The workspace server checks on startup, when connectivity returns and periodically while running, even when the desktop is closed. Automatic is the default for an installation without a saved preference. It can apply verified version and translation changes while retaining the original grants. Changes to permissions, operations, destinations, schemas or UI definitions require review.

Choose **Check for Updates…** in the Aides menu or **About Aides** to check this Mac and all official installations on the connected workspace host, including manual ones. The two results are independent. A check never approves a manual installation.

Turn off **Enable components in this Area** to pause components and their automations together. The Area keeps its membership, entry settings, layout and data. Turning them back on checks current access and does not replay missed actions. Removing a member removes its bindings in this Area. Rejoining requires fresh configuration.

New installations, updates and repairs require the official signed catalog. Previously installed local and community packages retain their own identities and data. They can be disabled or removed. An official component with a matching name cannot adopt their access. Developers can validate and package their checkouts with the [component CLI](https://github.com/Aides-Project/components).

See the [Writing template](https://github.com/Aides-Project/template-comp-repo) and the source projects for [Library](https://github.com/Aides-Project/comp-library), [GitHub](https://github.com/Aides-Project/comp-github), [Finance](https://github.com/Aides-Project/comp-finance), [Terminal](https://github.com/Aides-Project/comp-terminal) and [Calendar](https://github.com/Aides-Project/comp-calendar).

## Build and test

The app builds from this checkout alone. The server launches a separate, sandboxed QuickJS helper for script operations. Keep it beside the server in a debug installation. The paired desktop renders declarative pages natively.

```sh
export AIDES_ENABLE_MLX=0 AIDES_ENABLE_SPARKLE=0
swift build --product AidesDesktop
swift build --product AidesServer
swift build --product AidesComponentRunner
swift test
```

Set `AIDES_TERMINAL_ZIP` and `AIDES_GITHUB_ZIP` to absolute paths to include the two archive-specific tests. They use temporary folders and simulated service responses. For a paired context preview, run `scripts/test-context.py` with the signed debug server and `--preview`. Set `AIDES_PREVIEW_DIR` to the printed folder, then run `AIDES_CONTEXT_PREVIEW=1 AIDES_PREVIEW_WORKSPACE=1 scripts/macos/preview.sh`. Keep that folder private.

The regular suite uses temporary databases and shared [legacy](Tests/Fixtures/Registry/vectors.json) and [channel](Tests/Fixtures/Registry/channels.json) signature vectors from the MIT-licensed [component project](https://github.com/Aides-Project/components/tree/main/conformance/registry). The v2 catalog can include existing packages. Packages using the host adapter require at least Aides 0.8.0 and matching host capabilities on the client and server.

To test a local signed mirror, use a directory containing `test-keyring.json`, `v2/index.json` and `packages/`. The installation test checks every listed package in a disposable workspace, verifies the installed files and enables no entries. The optional lifecycle test also needs `v2/published.json`, `v2/prior.json` and `v2/patch.json` signed with the same test key. Each stage must retain and upgrade earlier entries, with increasing revisions in published, prior, index and patch order.

```sh
AIDES_VERIFY_REGISTRY=/path/to/mirror swift test --filter verifyRegisteredOfficialPackages
AIDES_STAGED_CATALOGS=/path/to/mirror swift test --filter stagedOfficialLifecycle
```

After v2 is live, set `AIDES_VERIFY_REGISTRY=production` for an HTTPS readback of the public catalog and all listed archives with the built-in trust root. The verification test requires a nonempty catalog.

Before upgrading, back up the entire stopped workspace, including the database and its files. Test rollback on a separate copy. The new storage format quarantines prototype components. Reconnect retained documents explicitly with a compatible package.

For new desktop icons, illustrations, banners, covers, previews and thumbnails, follow the [shared image guide](scripts/macos/desktop-images.md) and [contribution checklist](CONTRIBUTING.md). Use `ArtworkView` with an approved source. It checks decoded memory first, then permitted local files, then the authorized transport. Private and temporary images default to session memory only. Run `node --test scripts/macos/deliver/artwork-routing.test.mjs` to check the entry points.

See [macOS packaging](scripts/macos/README.md), [workspace compatibility tests](Tests/Fixtures/RunsV1/README.md) and the [optional offline Linux helper](Helpers/LinuxVM/README.md).
