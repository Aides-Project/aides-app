# Offline operation directory replay

Use a detached CPU DEBUG test bundle in a private directory (0700). Set `BUNDLE` to its absolute, canonical `AidesServerTests.xctest` path and `SHA` to the SHA-256 of its `Contents/MacOS/AidesServerTests` executable. Run from the package root on macOS. The driver verifies the executable, runs the Swift test helper under the workspace lock and a deny-network sandbox, and uses an empty disposable home. Supply only synthetic questions and replies.

## Run the deterministic controls

```sh
python3 -B scripts/continuity-eval/operation_directory.py demo --bundle "$BUNDLE" --sha256 "$SHA" --scenario discover --show-bodies
```

The discovery control asks for the first title from Catalog 9, Item 0999. It uses a batch of two searches, describes the advertised operation, requests its first title, then checks that the actual reply input contains `Badge-9-1`. It expects three planning requests, one final request, one temporary read receipt and `read0999` in the final source trace.

Repeat with `--scenario direct` to read the first advertised operation of Catalog 0, `none` to disable lookups and select nothing, `wrong` to try a nonexistent handle, `stop` to decline discovery and `withheld` to look for an unapproved catalog. The last four require zero read receipts and zero delivered operations. These are scripted planner responses, so they test host behavior only.

## Supply each reply manually

```sh
python3 -B scripts/continuity-eval/operation_directory.py run --bundle "$BUNDLE" --sha256 "$SHA" --catalogs all --question '请读出课表0999的第一行标题。' --show-bodies
```

Select `all`, `none` or distinct catalog numbers such as `0,9`. The fixture installs ten synthetic connectors, each with 100 different read operations over **one shared three-row dataset per catalog**. Selecting one catalog grants its 100 operations. The model initially sees a short menu. No business dataset, command runner, terminal, web access or delegated worker is installed by this fixture.

In another terminal, pass the complete planner response on stdin to the current STEP. Use a new STEP path every time.

```sh
python3 -B scripts/continuity-eval/operation_directory.py answer "$STEP" <<'JSON'
{"requests":[{"op":"search_operations","query":"课表0999"},{"op":"search_components","query":"keyword0999"}]}
JSON
```

On the next STEP copy the exact `read_operation` handle for `Catalog 9 · Item 0999`. To describe it, send `{"requests":[{"op":"describe_operation","handle":"<copy>"}]}`. For the third STEP verify the current handle and schema, then send `{"requests":[{"op":"read_operation","handle":"<copy>","column":"title","input":{"limit":1}}]}`. Supply a plain answer to the final STEP based on the actual evidence. The planning stop action is `{"action":"answer"}`. A component handle is only for `search_operations`; `query:"*"` and `offset` page through the catalog. No handle substitution or repair occurs in manual mode.

Use `answer "$STEP" --raw` for one whole Responses JSON body including status and output, or `fail "$STEP"` to simulate a failed provider. The shared mailbox verifies each body and response digest. Operator wait time is excluded from the host lookup clock by default. Use `--realtime` to retain it. The three-call planning limit, batch size of one to three, and six-read ceiling are the host's own. Only `--show-bodies` prints the original API request bodies. No provider is contacted. Retain stdout for verification, as the mailbox is deleted when the command exits.

`SUMMARY.directory.available` counts eligible operations, `receipts` counts actual storage results, and `directory.deliveredOperations` lists operation IDs represented in the final trace. Discovery and schema information alone do not prove a row was read. A failed admission or timeout is a diagnostic, not a successful reply.
