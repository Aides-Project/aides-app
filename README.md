# Aides

A personal AI agent for macOS. The desktop app pairs with an App Server that owns the workspace, model access, component permissions and operation receipts. A new workspace starts with no components installed.

## Install Aides

[Download Aides 0.5.0 for macOS from GitHub](https://github.com/Aides-Project/aides-app/releases/tag/0.5.0). This checkout is the 0.7.0 development line. The signed component catalog and native Marketplace confirmation described below require the updated desktop app and App Server. Existing releases keep their original update channel.

## Switching workspaces and using device files

In development builds from 0.7.0, Settings → Server keeps the original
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

1. Open **Settings → Components**. Choose **Official catalog**, import a trusted ZIP or folder, or enter a community GitHub repository with a compatible release. The [Marketplace](https://aides.dev/marketplace) can open the same native confirmation sheet with an `aides://install/<id>` link. Check the target server, source, version and permissions before confirming.
2. Open **Area Settings → Add Components**. Choose an installation, enable the entries you need and bind the account, dataset or folder. Review the allowed operations. Installation alone grants no access.
3. Open the Area dashboard to view widgets and switch pages. Choose a manual Skill under **Skills and references** in chat. After a connector changes, review the dependent page binding before using it again.
4. Review pending and uncertain actions in **Operation receipts**. Check the destination independently before taking further action on an uncertain delivery. Uninstalling leaves workspace data available for export or explicit reassociation.

The App Server verifies the Ed25519 signature, lifetime and revision of `https://registry.aides.dev/v1/index.json`. It checks the exact ZIP size, SHA-256, manifest and declared capabilities, then rechecks the current signed entry before installing, updating or repairing. A cached catalog is read-only. Withdrawn entries and changed repository identities stop distribution while preserving local data. A matching installed version and digest keep their original installation ID, data and grants.

Community releases keep their own GitHub distribution path. A Fork with the same component ID and a local ZIP are independent installations with separate permissions. Package your own checkout using the [component CLI](https://github.com/Aides-Project/components).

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

The regular suite includes shared [registry test vectors](Tests/Fixtures/Registry/vectors.json) from the MIT-licensed [component project](https://github.com/Aides-Project/components/tree/main/conformance/registry). It uses synthetic signatures and temporary databases. For a separate five-package installation test, set `AIDES_VERIFY_REGISTRY` to a local signed mirror containing `test-keyring.json`, `v1/index.json` and `packages/`. Set it to `production` to check the published catalog and five packages over HTTPS after they are listed. Run `swift test --filter verifyFiveOfficialPackages`. The test only installs into a disposable workspace and enables no entries.

Before upgrading, back up the entire stopped workspace, including the database and its files. Test rollback on a separate copy. The new storage format quarantines prototype components. Reconnect retained documents explicitly with a compatible package.

See [macOS packaging](scripts/macos/README.md), [workspace compatibility tests](Tests/Fixtures/RunsV1/README.md) and the [optional offline Linux helper](Helpers/LinuxVM/README.md).
