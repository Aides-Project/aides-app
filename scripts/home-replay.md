# Home event replay

Run the debug Swift test from the package root. Use a new output path for each run. Each line of the example file is an independent synthetic story.

```sh
result_dir=$(mktemp -d)
AIDES_ENABLE_MLX=0 \
AIDES_HOME_REPLAY_INPUT="$PWD/scripts/home-replay.jsonl" \
AIDES_HOME_REPLAY_OUTPUT="$result_dir/results.jsonl" \
/Users/yijiang/Desktop/aides/with-aides-lock swift test -j 4 --filter 'HomeReplayTests/batch'
wc -l "$result_dir/results.jsonl"
```

The runner creates an isolated SQLite workspace per story, calls the server methods used by paired clients, and removes its own workspace. It starts no network listener, notification center, model runtime or automation executor. Use synthetic text only. The output includes the questions and replies visible to the selected device. An invalid operation, unavailable fixture, unknown saved item or duplicate story ID fails the batch. A host rejection is recorded in the step's `status` so later steps can check for side effects.

## Input

Each JSONL object needs a unique string `id`, a `fixture` and a nonempty array of `events`. Each event needs an `op`. Device actions accept `device` set to `owner` (default) or `peer`.

| Fixture | Initial state and source operations |
| --- | --- |
| `empty` | Two paired devices, no Area, provider, chats or tasks. |
| `approval` | A running local fixture task. `propose` creates the pending component approval. `deny` rejects it through the original review flow. Restarting **before** `propose` interrupts the already running reply and leaves one recoverable `waiting` task. Use `empty` to check an idle restart. |
| `calendar` | The approval is already pending. Two separate events have identical titles. `link` selects the signed reference to the later event. `move` changes that event, `moveOther` the other one. Specify `time` as `HH:mm` on its current Shanghai date, initially 2099-06-15, or `seconds` from the simulated clock, default 1800 and rounded down to the minute. `cancelEvent` deletes the linked row, `revokeCalendar` removes access, `deny` rejects the approval. Story-level `localOnly: true` limits the relation to the linking device. |
| `accounts` | Three scheduled automations share a synthetic connection across two Areas. A fourth uses a different same-name connection. `fail` and `failOther` mark each as requiring renewed authorization. `recover` and `recoverOther` simulate the corresponding healthy local state without contacting the provider. |

| Common operations | Parameters and behavior |
| --- | --- |
| `snapshot` | Fetch the device projection. Optional `save` names an immutable item and version, selected by zero-based `index` (default 0). Use a fresh name for a newer version. |
| `open`, `read`, `dismiss`, `snooze`, `resume`, `follow`, `unfollow` | Set `use` to the saved name. `snooze` and `follow` take `seconds`, default 90. |
| `ask` | Supply `text`, optional `language` (`en` or `zh`) and optionally `use` to bind a new local conversation to one saved version. No installed model is available in these fixtures. |
| `notify`, `enable`, `suggestions`, `pause`, `mute` | Boolean `value` defaults to true. Notification preference is per device. Pause takes `seconds`, default 3600. Mute requires `kind`, such as `meeting` or `connection`. |
| `claim`, `delivered`, `failed`, `race` | Set `use` to a saved item. Test the host's delivery reservation or acknowledge a simulated delivery result. `race` concurrently submits one claim from each device, with `owner` listed first. |
| `tick`, `restart` | Advance the Home clock by `seconds` and run the due check, or reopen the same database and run a check. The underlying business services use wall time. Submit source changes before advancing the clock. |
| `noise` | Add a separate synthetic chat with `count` repeated assistant source updates (1–1000) containing `text`. |
| `revoke`, `wrongWorkspace`, `clear` | Revoke the opposite device, attempt a clear with a foreign workspace ID, or clear Home records in this fixture. |

## Reading results

Each output object retains the story ID and has one ordered `steps` entry per event. Inspect a pre-view step, then match its opaque `version` to the first explicit `snapshot.items` or `snapshot.snoozed`. Compare versions only within a story. The observations reuse the committed state already captured for the existing counters. They do not fetch Home, write a receipt or run the scheduler.

| Output | Evidence |
| --- | --- |
| `indexed`, `nextCheck`, `claims`, `revision` | Recorded host state. The workspace-wide count can include snoozed, dismissed or different device-specific versions. It is not a visible item count. |
| `derived[]` | The requesting device's currently permitted facts, including snoozed items, reconstructed at query time. `kind`, `id`, `version` and `count` come from source projection. Only `indexed: true` confirms that this exact version already had a committed ledger entry. No titles, payloads or raw source IDs are copied here. |
| `receipts[version]` | Recorded `read`, `dismissed`, optional `snoozedUntil`, `followUntil` and notification `delivery` (`claimed`, `delivered`, `failed`). `claimedHere` compares the recorded claimant with this device. The successful `dismiss` step keeps the receipt of that selection even after it leaves `derived`. Rejected actions report empty derived rows and receipts. |
| `taskStatus` | For approval and calendar fixtures, the task status when allowed by the workspace overview. On `deny` it comes directly from the original decision response. |
| `snapshot` | The actual Home response to a requested read or action. Count visible items in `snapshot.items`. A same-title change or cancelled meeting may still leave the ordinary approval visible. |

A minimal control for restart attribution is `{"id":"interrupt","fixture":"approval","events":[{"op":"tick"},{"op":"restart"},{"op":"restart"},{"op":"snapshot"}]}`. The initial task is running. The first restart changes it to waiting, and the second preserves the same item and version. For a silent control, change only `fixture` to `empty`.

`granted` and `peerGranted` capture notification claim results. `chats`, `messages`, `runs` and `calls` count ordinary workspace records, including any deliberately inserted noise. `calls` counts persisted context calls only. `at` is the simulated Home time and `elapsedMS` measures the in-process step. These runs do not measure network latency, actual notification delivery, inference quality or elapsed sleep time.
