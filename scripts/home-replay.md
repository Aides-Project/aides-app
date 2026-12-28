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

For multi-turn examples, substitute `scripts/home-replay-turns.jsonl` as the input and use another fresh output path.

The runner creates an isolated SQLite workspace per story, calls the server methods used by paired clients, and removes its own workspace. It starts no network listener, notification center, model runtime or automation executor. Use synthetic text only. The output includes the questions and replies visible to the selected device. An invalid operation, unavailable fixture, unknown saved item or duplicate story ID fails the batch. A host rejection is recorded in the step's `status` so later steps can check for side effects.

## Input

Each JSONL object needs a unique string `id`, a `fixture` and a nonempty array of `events`. Each event needs an `op`. Device actions accept `device` set to `owner` (default) or `peer`.

| Fixture | Initial state and source operations |
| --- | --- |
| `empty` | Two paired devices, no Area, provider, chats or tasks. |
| `tasks` | A story-level `tasks` array seeds ordinary chats from paired devices. See below for task changes, permission controls and observations. |
| `approval` | A running local fixture task. `propose` creates the pending component approval. `deny` rejects it through the original review flow. Restarting **before** `propose` interrupts the already running reply and leaves one recoverable `waiting` task. Use `empty` to check an idle restart. |
| `calendar` | The approval is already pending. Two separate events have identical titles. `link` selects the signed reference to the later event. `move` changes that event, `moveOther` the other one. Specify `time` as `HH:mm` on its current Shanghai date, initially 2099-06-15, or `seconds` from the simulated clock, default 1800 and rounded down to the minute. `cancelEvent` deletes the linked row, `revokeCalendar` removes access, `deny` rejects the approval. Story-level `localOnly: true` limits the relation to the linking device. |
| `accounts` | Three scheduled automations share a synthetic connection across two Areas. A fourth uses a different same-name connection. `fail` and `failOther` mark each as requiring renewed authorization. `recover` and `recoverOther` simulate the corresponding healthy local state without contacting the provider. |

| Common operations | Parameters and behavior |
| --- | --- |
| `snapshot` | Fetch the device projection. Optional `save` names an immutable item and version, selected by zero-based `index` (default 0). Use a fresh name for a newer version. |
| `open`, `read`, `dismiss`, `snooze`, `resume`, `follow`, `unfollow` | Set `use` to the saved name. `snooze` and `follow` take `seconds`, default 90. |
| `ask` | Supply `text`, optional `language` (`en` or `zh`), optional `use` to bind a saved version and optional `conversation` to continue a local thread. No installed model is available in these fixtures. |
| `notify`, `enable`, `suggestions`, `pause`, `mute` | Boolean `value` defaults to true. Notification preference is per device. Pause takes `seconds`, default 3600. Mute requires `kind`, such as `meeting` or `connection`. |
| `claim`, `delivered`, `failed`, `race` | Set `use` to a saved item. Test the host's delivery reservation or acknowledge a simulated delivery result. `race` concurrently submits one claim from each device, with `owner` listed first. |
| `tick`, `restart` | Advance the Home clock by `seconds` and run the due check, or reopen the same database and run a check. The underlying business services use wall time. Submit source changes before advancing the clock. |
| `noise` | Add a separate synthetic chat with `count` repeated assistant source updates (1–1000) containing `text`. |
| `revoke`, `wrongWorkspace`, `clear` | Revoke the opposite device, attempt a clear with a foreign workspace ID, or clear Home records in this fixture. |

### Follow-up questions

Omit `conversation` for a fresh thread on every question. Reuse a nonblank string such as `"conversation":"progress"` within a story to send the same randomly assigned conversation ID, even after `restart`. The runner remembers the ID after a successful question and inherits the saved `use` label on later turns. A different device or an incompatible explicit `use` goes through the host's normal ownership and version checks. Reusing an active thread from the other device returns 409.

The runner never supplies prior text. If the host removes a thread, a subsequent unbound question can start with empty history under the same ID. An inherited binding to an unavailable version still returns 409. Check `snapshot.conversations[].turns` to distinguish a continuation from a fresh start.

For optional planning diagnostics, add `"inspectPlan":true` to an `ask` event. Only a successful question returns a `plan`. Its `shown`, `hasMore` and `continuation` describe the display page. Optional `totalMatches` counts the full revalidated scope when that is known. `permitsGeneration` checks if this question and its available sources would allow local interpretation or drafting. `evidenceCount` and `historyCount` count the proposed inputs, both zero when generation is disallowed. These are authorization and routing checks on the input snapshot, before model availability and token fitting. They do not measure real inference. Inspection adds the cost of reconstructing one plan to the event time. Rejections expose no planning information.

The optional plan also distinguishes the initial query category (`operation`) from the host’s resolved category (`resultScope`). `statusFilterCount`, `hasTitle` and `hasTerms` describe the current question before restoring a prior list. Optional `role` identifies a device role. `unresolvedDevice` means Home could not identify a unique authorized device for that role. Optional `issue` reports a scope failure. Optional `replyCount` counts generated replies within the verified scope, including earlier pages. An absent count is unknown. A count of zero requires a verified total. `checksEarlierList` indicates an attempt to verify response coverage or receipts against a saved scope. `receiptOnly` identifies a request for external confirmation that cannot be inferred from a reply. These diagnostics never include the title, device, raw search terms or previous answers.

### Task sources and updates

For `"fixture":"tasks"`, provide at least one entry such as `{"id":"draft","title":"Outline","device":"peer","status":"running"}`. Each task needs a unique nonblank `id` and synthetic `title`. The initiating `device` defaults to `owner` (Studio). The other device is `peer` (MacBook). An optional `target` names either device. Each task has its own chat, even when titles match.

Initial `status` defaults to `queued`. The fixture first submits completed, failed, cancelled and waiting jobs, then at most one running job, then the queue, preserving array order within each group. Use the corresponding lowercase status strings. Approvals belong to the separate `approval` fixture. The event field `task` refers only to a task's story-local `id`.

| Task operation | Effect |
| --- | --- |
| `startTask` | Claim the next eligible task through the serial reply queue. An occupied worker or a different next task gives 409. |
| `waitTask`, `failTask`, `completeTask` | Simulate a worker result for the running task. Completion commits a fixed mock reply and one call receipt. No model runs. The event device must still be paired and selects the observation view. |
| `resumeTask`, `cancelTask` | Retry an interrupted reply or cancel work through the selected device's task service. |
| `pauseTaskSource` | Pause automatic memory for the selected task’s chat. The source disappears from Home. `"value":false` resumes that scope and rechecks surviving grants and history. |
| `archiveTaskChat` | Archive the selected task’s chat through the ordinary chat service. This permanently retires dependent Home answers even during a pause. |
| `excludeTask` | Exclude the original user message from context using the selected device's memory controls. `"value":false` reopens admission for future requests. It cannot restore revoked history or the old task's original admission. |

The `updated` example asks about two jobs, commits one reply, reopens the workspace and asks about the second row. Compare the owner's `taskVersion` across the first and fourth steps with `turns[0].tasks[].version`. The original answer stays intact and `updatedTaskIDs` identifies the changed row. Excluding its source then removes the dependent conversation. The `device-filter`, `worker` and `bound` examples deliberately include rejected requests.

## Reading results

Each output object retains the story ID and has one ordered `steps` entry per event. Inspect a pre-view step, then match its opaque `version` to the first explicit `snapshot.items` or `snapshot.snoozed`. Compare versions only within a story. The observations reuse the committed state already captured for the existing counters. They do not fetch Home, write a receipt or run the scheduler.

| Output | Evidence |
| --- | --- |
| `indexed`, `nextCheck`, `claims`, `revision` | Recorded host state. The workspace-wide count can include snoozed, dismissed or different device-specific versions. It is not a visible item count. |
| `derived[]` | The requesting device's currently permitted facts, including snoozed items, reconstructed at query time. `kind`, `id`, `version` and `count` come from source projection. Only `indexed: true` confirms that this exact version already had a committed ledger entry. No titles, payloads or raw source IDs are copied here. |
| `receipts[version]` | Recorded `read`, `dismissed`, optional `snoozedUntil`, `followUntil` and notification `delivery` (`claimed`, `delivered`, `failed`). `claimedHere` compares the recorded claimant with this device. The successful `dismiss` step keeps the receipt of that selection even after it leaves `derived`. Rejected actions report empty derived rows and receipts. |
| `taskStatus` | For approval and calendar fixtures, the task status when allowed by the workspace overview. On `deny` it comes directly from the original decision response. |
| `taskStatus`, `taskVersion` with `tasks` | Add `task` to any event, including `snapshot`, to observe the selected task when the event succeeds and the device can still see it. Versions are device-specific. Hidden or rejected rows omit both fields. The task and conversation labels are never added to the output. |
| `snapshot` | The actual Home response to a requested read or action. Count visible items in `snapshot.items`. A same-title change or cancelled meeting may still leave the ordinary approval visible. |

A minimal control for restart attribution is `{"id":"interrupt","fixture":"approval","events":[{"op":"tick"},{"op":"restart"},{"op":"restart"},{"op":"snapshot"}]}`. The initial task is running. The first restart changes it to waiting, and the second preserves the same item and version. For a silent control, change only `fixture` to `empty`.

`granted` and `peerGranted` capture notification claim results. `chats`, `messages`, `runs` and `calls` count ordinary workspace records, including any deliberately inserted noise. `calls` counts persisted context calls only. `at` is the simulated Home time and `elapsedMS` measures the in-process step. These runs do not measure network latency, actual notification delivery, inference quality or elapsed sleep time.

### Query diagnostics

For a successful authorized `ask` with `inspectPlan: true`, `priorAnchor` classifies the input as `none`, `list`, `selection` or `pendingDevice`. The label describes prior context only. The host still checks membership, version and permission before use. `pendingDevice` says whether the resulting turn awaits a device clarification. Optional `clarification` classifies an unresolved query as `nameNotMatched`, `nameAmbiguous`, `roleUnresolved`, `deviceNotMatched`, `noVerifiedScope`, `scopeChanged`, `positionUnavailable`, `scopeTooBroad`, `unsupportedTime`, `unsupportedState`, `unsupportedAction`, `uncertainFilter` or `chooseSubject`. The classification describes the failed restriction visible to the test. It never looks for hidden matches or reports names, identifiers or text. An unauthorized request has no plan.

The optional plan also reports the host's pre-lookup decision as three categories. `scopeUpdate` describes whether the request keeps, narrows, replaces or removes an origin, or starts independently. `requestedTarget` describes a single object, a page, a population, an independent question or an unresolved reference. `requestedOperation` separates explanation, progress, drafting, proof of delivery and reply coverage. These fields contain no names or values. Check `resultScope`, `clarification`, references and `permitsGeneration` for the actual outcome. A proposed update cannot authorize a match.
