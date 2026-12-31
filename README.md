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

Settings → Devices manages pairing and aliases. Every paired Mac supports
system monitoring and file actions. Pairing alone starts no sampling, shares
no readings and selects no folder. Choose an online target in the monitoring
component and review its data sharing scope. In a chat, use + → Device files
to request a folder or choose it on the target Mac for this area and project.
**+ → Target device** sets a one-turn preference. All paired devices represent
one owner. You can approve a specific file plan from either device. Choosing
a folder, approving a file plan and sharing data with a model are separate
decisions. Report transfers support Markdown up to
64 KiB. Organizing moves matching files only within the selected folder
and skips existing destinations. Check uncertain results before retrying.

## Try rich chat in this checkout

Use a disposable workspace and a configured chat model. These examples describe
the source revision. Check the installed client and server before trying them
on another Mac.

- Ask “Plot a line chart of 3, 8 and 5 minutes in order.” Inspect the values
  and units before exporting. Try a table, an equation or a Mermaid flowchart
  in a separate turn. These requests work without installing a component.
  A model can also return plain text.
- Use **+** for attachments, **@** to reference a specific item and **/** to
  name a Skill. References include the chosen material. They leave other
  eligible tools in the Area available for the model to discover.
- Choose the chat model in the lower-right corner. From any paired device,
  the model can propose a web search, opening a public HTTPS page or a
  built-in terminal action. The App Server runs approved actions on the
  workspace host. Check the host, account, receiving model and exact request
  before approving. Shell commands can read files, make changes and use the
  network. Old component permissions grant no shell access.
- In a project bound to a trusted Mac, request a file change. If the
  model returns a compatible draft, choose **Suggest file changes**
  under the completed reply. Select the files on the workspace host and
  preview the diff. A paired device can review the proposal. Check the
  individual selections and the receipt before attempting another change.
- Ask “Build an interactive calculator with a slider for the number of
  tickets at $5 each.” Choose **Interact** to start, then **Expand canvas**.
  Open the version button to save a copy, request a change or restore an
  earlier example as a new version. A new canvas does not automatically
  include a previous private snapshot.

Chat can also show a result from an authorized component. A card can open
a View or offer a reviewed action when the current bindings allow it.
Reopening a message does not rerun the operation. A temporary result can
expire or disappear on a different device. See the [rich chat guide](scripts/macos/rich-chat.md)
for compatibility, test fixtures, helper checks and recovery.

## Try a component

The following steps describe this source revision. In version 0.7.3, the official catalog is in **Settings → Components**.

1. Choose **Components** above Settings in the sidebar. Search the **Official catalog**. Check the workspace, host, publisher, version and capabilities before confirming. Where available, **Open in Aides** on the [Marketplace](https://aides.dev/marketplace) opens a native review.
2. Choose an Area after installing, or choose **Set up later** and return through **Area Settings → Components → Add installed components to this Area**. Choose **Add** on each component you want. The picker stays open and marks successful additions **Added**. Installation alone grants no access. If a review opens, check the proposed sources and actions. New sources can start with all applicable operations selected, including sending or deleting. Turn off anything you do not need before confirming.
3. Open the new page in the Area. For example, Calendar can create an empty workspace calendar without access to Apple Calendar. Connect external accounts or choose a specific device and resource only when needed. Add widgets separately through **Dashboard → Edit widgets** and use **/** in chat to highlight a Skill. Enabling the component does not start an automation, approve an action or give a model new sharing rights.
4. Review pending and uncertain actions in **Operation receipts**. Check the destination independently before taking further action on an uncertain delivery. Uninstalling leaves workspace data available for export or explicit reassociation.

On an older host without **Add and enable**, add the component to the Area and configure its sources, operations and pages manually. Upgrade the workspace host to use the combined review. If a connection drops while saving, reconnect and check the saved result before trying again. When repairing an incomplete setup, verify the proposed changes and the original data source. New capabilities require a separate decision after an update.

Publish and verify the signed v2 catalog before rolling out this revision. This App Server uses only `https://registry.aides.dev/v2/index.json`. Earlier servers still need the separately signed v1 catalog. Each channel has its own revision history and cache. A v2 outage never switches this server to v1.

The App Server verifies the Ed25519 signature, lifetime and revision of the v2 catalog. It checks the exact ZIP size, SHA-256, manifest and declared capabilities, then rechecks the current signed entry before installing, updating or repairing. A cached catalog is read-only. Withdrawn entries and changed repository identities stop distribution while preserving local data. A matching installed version and digest keep their original installation ID, data and grants.

Under **Components → Installed**, select **Automatic**, **Notify** or **Manual** for each official installation. The workspace server checks on startup, when connectivity returns and periodically while running, even when the desktop is closed. Automatic is the default for an installation without a saved preference. It can apply verified version and translation changes while retaining the original grants. Changes to permissions, operations, destinations, schemas or UI definitions require review.

Choose **Check for Updates…** in the Aides menu or **About Aides** to check this Mac and all official installations on the connected workspace host, including manual ones. The two results are independent. A check never approves a manual installation.

In **Area Settings → Components**, open a card’s **Settings** to search and switch individual features on or off. Manage each automation separately under **Automations**. After upgrading a workspace that previously paused an Area or a component, affected features stay off and their automations stay paused until you explicitly change them.

To remove a member from one Area, choose **Remove** on its card and review the affected bindings and automations. The installation, data and other Areas are kept. Rejoining requires fresh configuration. Use **Components → Installed** to uninstall from the workspace.

New installations, updates and repairs require the official signed catalog. Previously installed local and community packages retain their own identities and data. You can turn off individual features or remove these packages. An official component with a matching name cannot adopt their access. Developers can validate and package their checkouts with the [component CLI](https://github.com/Aides-Project/components).

For activation, binding edits and automation inputs, see [Declare settings on a component entry](Tests/Fixtures/ComponentSettings.md).

See the [Writing template](https://github.com/Aides-Project/template-comp-repo) and the source projects for [Library](https://github.com/Aides-Project/comp-library), [GitHub](https://github.com/Aides-Project/comp-github), [Finance](https://github.com/Aides-Project/comp-finance) and [Calendar](https://github.com/Aides-Project/comp-calendar).

## Translate Aides

[Add a desktop language](scripts/localization/README.md) with one JSON file. The guide covers the translation template, key validation, language selection and checks on the packaged app.

## Build and test

Use Swift 6.2 or later on macOS 15 or later. Run the model-free tests in a
separate checkout since changing dependency flags can change `Package.resolved`.
Build all five SwiftPM products. The server uses separate QuickJS helpers
for component scripts and interactive canvases. Live canvas execution needs
a [signed app or context preview](scripts/macos/rich-chat.md#signed-preview).
On Apple silicon, build the Office helper for document tests as well.

```sh
export AIDES_ENABLE_MLX=0 AIDES_ENABLE_SPARKLE=0
swift build --product AidesDesktop
swift build --product AidesServer
swift build --product AidesComponentRunner
swift build --product AidesFormatRunner
swift build --product AidesCanvasRunner
if [ "$(uname -m)" = arm64 ]; then
    bash scripts/macos/build-office.sh "$(swift build --show-bin-path)"
fi
swift test --no-parallel
```

Set `AIDES_GITHUB_ZIP` to an absolute archive path to include the GitHub component tests. They use temporary folders and simulated service responses. The [built-in tool replay](scripts/continuity-eval/AgentTools.md) uses synthetic inputs and needs no terminal component archive.

The regular suite uses temporary databases and shared [legacy](Tests/Fixtures/Registry/vectors.json) and [channel](Tests/Fixtures/Registry/channels.json) signature vectors from the MIT-licensed [component project](https://github.com/Aides-Project/components/tree/main/conformance/registry). The v2 catalog can include existing packages. Packages using the host adapter require at least Aides 0.8.0 and matching host capabilities on the client and server.

To test a local signed mirror, use a directory containing `test-keyring.json`, `v2/index.json` and `packages/`. The installation test checks every listed package in a disposable workspace, verifies the installed files and enables no entries. The optional lifecycle test also needs `v2/published.json`, `v2/prior.json` and `v2/patch.json` signed with the same test key. Each stage must retain and upgrade earlier entries, with increasing revisions in published, prior, index and patch order.

```sh
AIDES_VERIFY_REGISTRY=/path/to/mirror swift test --filter verifyRegisteredOfficialPackages
AIDES_STAGED_CATALOGS=/path/to/mirror swift test --filter stagedOfficialLifecycle
```

After v2 is live, set `AIDES_VERIFY_REGISTRY=production` for an HTTPS readback of the public catalog and all listed archives with the built-in trust root. The verification test requires a nonempty catalog.

Before upgrading, stop the server and back up the entire workspace,
including the database and its files. This revision writes workspace
schema 5. Older clients can still receive text, but older servers cannot
open the upgraded database. Test rollback on a separate copy of the
pre-upgrade backup. Reconnect retained documents from quarantined prototype
components explicitly with a compatible package.

For new desktop icons, illustrations, banners, covers, previews and thumbnails, follow the [shared image guide](scripts/macos/desktop-images.md) and [contribution checklist](CONTRIBUTING.md). Use `ArtworkView` with an approved source. It checks decoded memory first, then permitted local files, then the authorized transport. Private and temporary images default to session memory only. Run `node --test scripts/macos/deliver/artwork-routing.test.mjs` to check the entry points.

See [macOS packaging](scripts/macos/README.md), [workspace compatibility tests](Tests/Fixtures/RunsV1/README.md) and the [optional offline Linux helper](Helpers/LinuxVM/README.md).
