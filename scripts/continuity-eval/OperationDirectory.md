# Offline operation directory replay

Use a detached CPU DEBUG test bundle in a private directory (0700). Set `BUNDLE` to its absolute, canonical `AidesServerTests.xctest` path and `SHA` to the SHA-256 of its `Contents/MacOS/AidesServerTests` executable. Run from the package root on macOS. The driver verifies the executable, runs the Swift test helper under the workspace lock and a deny-network sandbox, and uses an empty disposable home. Supply only synthetic questions and replies.

## Ordinary v4 chat

The host installs ten cloud-eligible storage connectors in one Area, each with 100 read operations over **one shared three-row dataset per catalog**. The paired peer uses ordinary chat with a simulated OpenAI connection. This fixture has no account data, writable tools, terminal, web access or delegated worker. No tool approval panel or connector selection is needed. The legacy lookup flag stays off. Eligible workspace searches can still appear on the menu.

```sh
for scenario in nil hint continue message-only revoke disable; do
    python3 -B scripts/continuity-eval/operation_directory.py demo --bundle "$BUNDLE" --sha256 "$SHA" --scenario "$scenario" --show-bodies || break
done
```

The controls ask for the first title of Catalog 7, Item 0764. They use scripted planner replies and verify the host's actual dispatches.

| Scenario | Input and expected evidence |
| --- | --- |
| `nil` (default) | No selection. The initial menu covers a subset of 1,000 eligible operations and omits 0764. The planner searches for its operation and component, describes it, reads its first title, then chooses to answer. Expect four planning frames, one final frame with `Badge-7-1`, one receipt and `read0764` in the final trace. |
| `hint` | The same read with only Catalog 0 hinted. The 0764 handle must come from discovery and must have no selected flag. |
| `continue` | Also check Catalog 9, Item 0999. The fourth planning frame starts a second search. Expect seven planning frames, a final frame with both titles, two storage reads and two receipts. The eight lookup operations include four directory searches, two descriptions and the two reads. |
| `message-only` | Explicitly exclude all Area tools. Expect one ordinary reply frame, no handles and zero reads. |
| `revoke` | Withdraw Catalog 7 cloud eligibility after the valid read proposal on frame three, before returning it to the host. Expect invalidation of the old binding, zero invocations and no further frame. |
| `disable` | Disable Catalog 7 at the same point. Expect the same denial. |

## Supply each reply manually

```sh
python3 -B scripts/continuity-eval/operation_directory.py run --bundle "$BUNDLE" --sha256 "$SHA" --question '请读出课表0764的第一行标题。' --show-bodies
```

Omitting `--catalogs` sends no selection. With v3 and v4, `--catalogs 0`, `--catalogs 0,9` and `--catalogs all` supply optional hints. `--catalogs none` sends an explicit selection with empty hints. All still use the authorized Area directory. Use `--message-only` alone to exclude the directory.

In another terminal, pass the complete planner response on stdin to the current STEP. Use a new STEP path every time.

```sh
python3 -B scripts/continuity-eval/operation_directory.py answer "$STEP" <<'JSON'
{"requests":[{"op":"search_operations","query":"课表0764"},{"op":"search_components","query":"keyword0764"}]}
JSON
```

On the next STEP copy the exact `read_operation` handle for `Catalog 7 · Item 0764`. To describe it, send `{"requests":[{"op":"describe_operation","handle":"<copy>"}]}`. For the third STEP verify the current handle and schema, then send `{"requests":[{"op":"read_operation","handle":"<copy>","column":"title","input":{"limit":1}}]}`. On the next planning STEP choose another operation or send `{"action":"answer"}`. Supply a plain answer to the final STEP based on the actual evidence. A component handle is only for `search_operations`. Use `query:"*"` and `offset` to page through the catalog. No handle substitution or repair occurs in manual mode.

Use `answer "$STEP" --raw` for one whole Responses JSON body including status and output, or `fail "$STEP"` to simulate a failed provider. The shared mailbox verifies each body and response digest. Operator wait time is excluded from the host lookup clock by default. Use `--realtime` to retain it. The ordinary v4 planner accepts one to three reads per batch, checks the deadline of each request and can stop on repeated requests without progress. Only `--show-bodies` prints the original API request bodies. No provider is contacted. Retain stdout for verification, as the mailbox is deleted when the command exits.

`SUMMARY.directory.available` counts eligible operations at admission. `directory.invocations` and `directory.returned` count actual attempts and returns at the gateway. `receipts` lists temporary storage results. `directory.deliveredOperations` lists operation IDs represented in the final trace. On v3 and v4, `noLookup` records the legacy selection flag only. A failed admission or timeout is a diagnostic.

## Original v3 controls

Pass `--policy 3` with an original v3 bundle and its own digest. The original five scenarios exclude `continue`. The old host sends the final frame after three planning calls for `nil` and `hint`.

## Original v2 controls

Use the original v2 CPU bundle from `95fab9100` with its own binary digest. Separate driver markers prevent a wrong bundle from silently testing a different policy.

```sh
for scenario in discover direct wrong withheld none stop; do
    python3 -B scripts/continuity-eval/operation_directory.py demo --policy 2 --bundle "$V2_BUNDLE" --sha256 "$V2_SHA" --scenario "$scenario" || break
done
```

V2 `run --policy 2` requires `--catalogs` as an explicit ceiling. Selecting `all` grants the thousand operations, selecting `0` grants the first hundred and `none` disables lookups. The original `discover` control reads 0999, `direct` reads 0000, and the other four require zero receipts and zero delivered operations.
