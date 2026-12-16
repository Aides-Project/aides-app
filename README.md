# Aides

A personal AI agent for macOS. The desktop app pairs with an App Server that owns the workspace, model access, component permissions and operation receipts. A new workspace starts with no components installed.

## Try a component

1. Open **Settings → Components**. Import a verified component ZIP or folder, select an official release, or enter a GitHub repository with a compatible release. A source checkout can be packaged using the [component CLI](https://github.com/Aides-Project/components). The official catalog lists published packages only.
2. Open **Area Settings → Add Components**. Choose an installation, enable the entries you need and bind the account, dataset or folder. Review the allowed operations. Installation alone grants no access.
3. Open the Area dashboard to view widgets and switch pages. Choose a manual Skill under **Skills and references** in chat. After a connector changes, review the dependent page binding before using it again.
4. Review pending and uncertain actions in **Operation receipts**. Check the destination independently before taking further action on an uncertain delivery. Uninstalling leaves workspace data available for export or explicit reassociation.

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

Before upgrading, back up the entire stopped workspace, including the database and its files. Test rollback on a separate copy. The new storage format quarantines prototype components. Reconnect retained documents explicitly with a compatible package.

See [macOS packaging](scripts/macos/README.md), [workspace compatibility tests](Tests/Fixtures/RunsV1/README.md) and the [optional offline Linux helper](Helpers/LinuxVM/README.md).
