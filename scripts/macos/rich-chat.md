# Rich chat on macOS

Run commands at the repository root, after the [debug build](../../README.md#build-and-test)
and with the same dependency flags. Use synthetic files, a disposable workspace
and test credentials. Keep workspace copies, pairing data and private replies
out of logs, screenshots and source control.

## Signed preview

A standalone debug server can run protocol tests. Live canvas scripts require
the server inside a verified application bundle. Prepare a local paired fixture
without installing a launch agent or replacing the installed app.

```sh
products="$(swift build --show-bin-path)"
scratch="$(mktemp -d)"
install -m 755 "$products/AidesServer" "$scratch/AidesServer"
codesign --force --sign - "$scratch/AidesServer"
python3 -u scripts/test-context.py "$scratch/AidesServer" --preview
```

Copy the directory printed after `Preview ready` into the variable below.
The directory contains a test bearer credential. Keep it private.

```sh
export AIDES_PREVIEW_DIR="<printed directory>"
AIDES_CONTEXT_PREVIEW=1 AIDES_PREVIEW_WORKSPACE=1 bash scripts/macos/preview.sh
```

This preview uses fixture replies. Use a configured chat model in an isolated
test installation for open-ended generation. The default Cloud Models preview
has no local server. Neither preview includes the PDF and Office helpers.
Use a full [development DMG](README.md#macos-packaging) for those UI checks.
The Office build targets Apple silicon and may download the pinned .NET SDK
and locked NuGet dependencies.

## Focused checks

```sh
products="$(swift build --show-bin-path)"
python3 scripts/macos/test-chat-pdf.py "$products/AidesFormatRunner"
if [ "$(uname -m)" = arm64 ]; then
    python3 scripts/macos/test-office.py "$products/AidesOffice"
fi
swift test --no-parallel --filter 'PresentationMigrationTests|ProjectEditServiceTests|ChatChartAttachmentTests|ChatCardTests|ChatCanvasScenarioTests'
AIDES_CHAT_TIMELINE_NATIVE=1 AIDES_CHAT_TIMELINE_EVIDENCE="$(mktemp -d)" \
    swift test --no-parallel --filter ChatTimelineNativeTests
swift test --no-parallel --filter ServerPresentationModeTests
AIDES_DISABLE_PRESENTATION=1 swift test --no-parallel --filter 'ChatPresentationModeTests|ServerPresentationModeTests'
```

The document scripts test the helper protocols. The timeline test renders
a synthetic chat at two widths, selects a row, expands the reply and returns
to it. It simulates window visibility by default. Set
`AIDES_CHAT_TIMELINE_LIVE=1` in a visible desktop session to use real
WindowServer visibility. The scenario suite feeds fixture responses into
the server. Test model output, a second physical Mac and the signed helper
separately.

For component fixtures, set `AIDES_CHAT_TEMPLATE_ZIP` to the absolute path
of the template's packaged reading list and `AIDES_SKILL_TEMPLATE_ZIP` to
the plain Skill archive. Run `swift test --no-parallel --filter TemplateChatTests`.
Unset archive variables skip their respective cases. A fixture archive
does not qualify for installation through the production catalog.

## Diagnose a missing result

1. Check the selected model, input and source. The server offers presentation
   guidance only for eligible turns within the context budget. A pasted
   example, a request for source code or an incomplete model response does
   not authorize execution. For real data, select the complete authorized
   source. For a canvas summary, use one CSV with two columns such as
   `category,total`. The server aggregates the rows. The model gets the input
   schema and the question. The source values are withheld from the model.
2. Check negotiation on that request and response. Both need
   `X-Aides-Message-Presentation: 1` for rich content. Capture only the
   version and status. The [message envelope](../../Sources/AidesCore/MessagePresentation.swift)
   allows 64 blocks and 128 KiB. Each renderer checks its payload. An unknown
   kind uses its block's fallback. An invalid envelope leaves the durable
   message text. Artifact bytes require a separate, authorized request for
   the referenced revision.
3. For a card, check the installed version, Area membership, active binding,
   account, caller, receipt and expiry. The optional View or Widget `chat`
   declaration requires `minAidesVersion` of at least 0.8.3 and
   `chatSummary:1` support on both ends. Debug builds can advertise this
   upcoming capability early. Release builds check the compiled product
   version. Keep a compatible package on older hosts. An entry can open a
   View, a summary can expose approved fields and a temporary result stays
   with the originating device and task. Only a View summary can request
   a declared action through its independent binding.
4. For a project change, inspect the actual plan, selected files, host
   and receipt. Previews cover up to 16 direct children of the bound folder,
   64 KiB each and 256 KiB total. Preview and writing require separate
   decisions. Check uncertain writes on the target before retrying. Undo
   requires another review and a matching current file state. Importing
   a JUnit report does not execute a test command.

## Canvas isolation and recovery

Choose **Interact** on an example canvas. Change a control, stop the
session and reopen the original version. Compare a new version with the
original on a paired client. Only independent examples can be exported as
editable works. A restored revision creates a new version. Check the export
scope again for pictures and filtered CSVs. Reauthorize the source for a
new private canvas.

Each script invocation runs in a fresh, sandboxed QuickJS process on the
workspace host. The server verifies the helper and the isolation handshake
before sending input. A paired client sends typed events and renders
validated frames. Layout, SVG and drawing use restricted declarations.
The WebGL view uses pinned renderer code and a bundled Three.js subset.
Generated scripts have no component API, file, network or clipboard access.
Ordinary messages and component cards never execute generated scripts.

If interaction fails, check the [bundle and helper signatures](README.md#canvas-packaging-checks)
and resource hashes against the exact build checkout. A host must allow
the child to establish its sandbox. A missing helper, failed isolation check
or timeout must stop evaluation. Keep the preview or safe text. Never launch
the script in the desktop, a browser or the component runner. Preserve the
[QuickJS license](../../Vendor/quickjs/LICENSE), [Three.js license](../../Sources/AidesDesktop/Resources/Canvas/Three-License.txt)
and Office redistribution notices. See the [engine](../../Vendor/quickjs/README.md)
and [renderer](../../Vendor/three/README.md) update procedures before
changing pinned inputs.

For emergency text-only operation, restart the affected process with
`AIDES_DISABLE_PRESENTATION=1` in its own environment. On the desktop this
suppresses rich negotiation and display. On the server it suppresses rich
projection for all clients. A separately running service does not inherit
the desktop's environment. Remove the setting and restart to restore
normal negotiation. This does not delete saved messages, reverse file
changes or replay operations.

For a server downgrade, stop the server and restore a full pre-upgrade
backup to a separate directory. The SQLite `migration_backup` table alone
omits private rows and external files. Never change the schema number to
force an older writer to open schema 5. Rehearse with the [frozen workspace
fixtures](../../Tests/Fixtures/RunsV1/README.md).
