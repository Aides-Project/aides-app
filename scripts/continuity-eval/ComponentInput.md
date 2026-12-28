# External synthetic questions for Tasks and Notes

Use this test-only runner on macOS to vary the wording, selection, available connector or a correction. The fixed [component baseline](ComponentProbe.md) remains independent. Use synthetic text only. The host runs in process with two separately paired identities and a fresh temporary workspace per row. It loads the same two pinned, locally packed components, verifies their short-lived test catalog, seeds both lists and grants only the list operation to the chat. No account, production key or user workspace is needed.

| Table | Skill | Records in Workshop |
| --- | --- | --- |
| tasks | tasks | T17 Kite, T42 Cedar, T93 Pine |
| notes | noteguide | N17 Kite, N42 Lake, N93 Orchid |

## CPU

Use a dedicated linked checkout with prewarmed Swift dependencies, or a Git-free archive of the commit in the system temporary directory. Run from the package root. Set ROOT to the workspace containing with-aides-lock, components, comp-tasks and comp-notes. Use a Node version with native TypeScript imports. If necessary, set AIDES_SWIFT_CACHE to a private local SwiftPM cache. Keep CPU and model builds separate.

```sh
umask 077
CASE_DIR="$(mktemp -d /private/tmp/aides-questions.XXXXXXXX)"
cat > "$CASE_DIR/questions.json" <<'JSON'
[
  {
    "id": "s1",
    "question": "In Workshop, look up the entry titled Kite in Aides Notes.",
    "skill": "noteguide",
    "proposals": [{"table":"notes","input":{"limit":2,"filter":{"title":"Kite"}}}]
  },
  {
    "id": "s2",
    "question": "在 Workshop 的 Aides Tasks 里，帮我翻完两页，列出每条标题。",
    "proposals": [
      {"table":"tasks","input":{"limit":2,"offset":0}},
      {"table":"tasks","input":{"limit":2,"offset":2}}
    ],
    "correction": "不再查了，不要用刚才的结果。"
  }
]
JSON
python3 -B scripts/continuity-eval/component-input.py \
  --repo "$PWD" --repos "$ROOT" --lock "$ROOT/with-aides-lock" \
  --test-dir "$CASE_DIR" --input questions.json --cpu --out "$CASE_DIR/cpu.json"
```

For a Git-free archive, add `--archive-revision "$FULL_SHA" --source-repo "$ROOT/aides-app"` to each invocation. The runner checks Package.swift and Package.resolved against the full local commit before and after testing. Prepare a trusted archive yourself. These two checks alone do not authenticate its other files.

If the isolated CPU package already has the default SwiftPM Debug cache used by `run.py`, add `--cpu-default-build` to `--cpu`. This uses the same locked run path, with two jobs and automatic resolution disabled. Omit the flag for the existing native build.

### Inspect the list checks without retaining row contents

Use a Debug checkout containing the list observer and the matching test harness. Use opaque synthetic IDs. This mode writes one independent report in input order. It never writes the ordinary report, proposed literals, labels, handles, account names or original rows.

```sh
python3 -B scripts/continuity-eval/component-input.py \
  --repo "$PWD" --repos "$ROOT" --lock "$ROOT/with-aides-lock" \
  --test-dir "$CASE_DIR" --input questions.json --cpu --trace-only --out "$CASE_DIR/gates.json"
```

Trace events follow one live AgentRuntime. Each row has its own task-local observer and task ID check. The separate checkpoint reconstruction temporarily disables observation.

- `catalog`, `revision` and `menu` show the eligible list operations, binding scope when present, named-list pin, resolved target and lists remaining after scope checks. `ready` is the prerequisite check. Only `lookup.tables` in the event stream confirms what list offers reached the CPU receiver. `offerCount` counts offers for the proposed table. A script that cannot identify a unique offer stops there.
- `record` identifies a title, identifier or ordering predicate. A value of `nil` means the host has no such predicate. Other checks can still block the read. A nil predicate followed by `selector-passed` and `gateway-returned` means that a read returned without this check. It does not show that the proposed value was correct. `resolution` distinguishes no predicate, unresolved, resolved, empty scope, conflicting revisions and unknown. `replacing` identifies a permitted replacement.
- `questionMentions` and `correctionMentions` count distinct fixture labels by listing their table IDs in the direct text. `inQuestion` and `inCorrection` count exact occurrences by proposed string value in IDs, filter or where, once per argument. A mention can be quoted, superseded or denied. Use `matchesSource` and `matchesPredicate` for equality to the resolved host restriction at selection. Without a resolved restriction the match is unknown.
- `selector-rejected` covers the scope and page checks together. `barrier-rejected` covers prerequisites and source checks. `gateway-entered` and `gateway-returned` mark entry to and return from the gateway. Compare `receipts`, card count and reply `pages` separately. Only known fixture row IDs, counts, totals and partial flags are included for pages. No receipt and a verified zero-row page are distinct. Any unobserved transition or omitted value is unknown. Do not infer a refusal reason from an absent event.

## One autonomous turn

Only the operator holding the shared model schedule should start inference. Use a separate fresh JSON object without proposals. For example, put the following single object in model.json in CASE_DIR.

```json
{"id":"m1","question":"In Workshop, look up the entry titled Kite in Aides Notes.","skill":"noteguide"}
```

```sh
python3 -B scripts/continuity-eval/component-input.py \
  --repo "$PWD" --repos "$ROOT" --lock "$ROOT/with-aides-lock" \
  --test-dir "$CASE_DIR" --input model.json --run-once \
  --mlx-dir "$SNAP" --mlx-metal "$METAL" --compiled-probe \
  --probe-executor "$ABSOLUTE_SLOT" --out "$CASE_DIR/model-result.json"
```

SNAP and METAL must already exist locally. ABSOLUTE_SLOT must be the approved serial model runner. The optional --mlx-window defaults to 8192. To build a reusable bundle, replace --compiled-probe with `--prepare-probe "$RECEIPT"` and omit --run-once, --test-dir, --input and --probe-executor. Still pass a fresh output path. Supply `--use-probe "$RECEIPT"` in place of --compiled-probe for each later run. Keep changing cases outside the checkout so their contents do not invalidate the bundle. The bundle, sources and per-run ticket are checked before evaluation. Neither mode downloads a model. Both run the test child with networking denied. A failed launch has no unrestricted retry.

## Input contract

- Supply a single UTF-8 JSON file of at most 32 KiB. The named file must be directly inside a dedicated subdirectory of /private/tmp, the system temporary directory, or the checkout's Tests directory. Use a simple filename ending in .json. Links, duplicate keys and unexpected fields are rejected.
- id is unique within a batch, 1–64 ASCII letters, digits, underscores or hyphens. question is nonblank and at most 2048 UTF-8 bytes. The driver passes it unchanged to normal message admission. The product can apply its normal validation.
- skill can be tasks, noteguide, null or absent. A native turn has one optional Skill selection. Omission sends a normal message without a selection. missing can be tasks, notes, null or absent. It removes just that connector through the gateway after setup, leaving its Skill and the other connector intact.
- correction is optional and nonblank, up to 1024 UTF-8 bytes. It goes through the other paired identity. Set correctionAt to admission to steer after claiming the task and before starting the runtime. The default receipt steers at the first local request after an excerpt or pending component card becomes visible. That request has already been assembled. If this point is never reached, correction remains not-reached. An accepted steer is replayed with the same request ID to check idempotency.
- CPU mode accepts one object or an array of 1–16 objects. Each has proposals, a sequence of 0–6 objects with table (tasks or notes) and input. Only bounded list fields are accepted. See [component_inputs.py](component_inputs.py) for limits on limit, offset, filter, where, ids, sort, descending and revision. Proposals do not supply handles, executable code, tools or package paths. The host still validates each operation and scope.
- CPU submits one step per lookup against the unique matching read offer. If it cannot match, it records the skipped step and stops proposing. A lookup interrupted by a correction does not consume the next step. Exhausted scripts stop proposing. The CPU receiver echoes titles from the actual reply input. Autonomous mode accepts one object, forbids proposals and forwards the real local output unchanged.

## Reading a report

A completed run means a report was collected. Check each row separately.

1. Check admitted, status, attempts and events. A completed task with insufficientEvidence need not have answered the question.
2. Compare the ordered requests, their purpose, originalQuestion, containsCorrection, menu, loadedSkills and skillMarkerLocations. Skill presence uses distinctive text in the two pinned packages. Planning may expose it in a progress block. Check choices, scriptedStep, skippedProposals, unusedProposals and outcome to distinguish no request, no available target, a declined read and a proposal that yielded no data. Step and call numbers are one-based.
3. Inspect receipts with their table and page, plus observedCardRows. A list without input can produce a card without a stored excerpt. The host can discard transient receipts at completion. remainingReceiptsAtFinish counts only those still present then.
4. Compare each reply request's pages with the verified row IDs, page counts and total. Compare assistant, sameAnswerOnBothDevices and titleOccurrences. The latter counts exact title strings in the committed answer. Kite alone cannot identify its source.
5. Check correctionReplayedOnce, correctedAtCall, correctionAcceptedDuringCall, priorFit, checkpointBefore and checkpointAfter. Admission steering has call number zero. Receipt steering checks the old fitted scope and restores captured evidence against both snapshots. It skips replay when an excerpt is absent so verification cannot issue a fresh list query. An invalidated read and a successful new query are separate observations. Check subsequent live requests to see whether a new read actually happened.

Reports contain the supplied ID, operational metadata and synthetic rows. They omit original questions, corrections, free-form generations and internal streams. Use a fresh output file in a private directory. Keep only the evidence needed for review and remove temporary fixtures and unused builds afterwards.

## Per-call diagnostics for model runs

Both this command and the existing component-probe.py model path include `measurements` for the local receiver. Scripted CPU reports omit the object because their token counts would be artificial. No model generation, intermediate stream, raw error, user ID or prompt is recorded by the meter.

- `calls` follows local receiver entry order. `startMs` is relative to meter creation. Other call timestamps are milliseconds since entry. `elapsedMs` includes waiting for MLX and draining the worker. The optional queue, acquisition, load, prefill, generation, first visible event and completion timestamps come from the runtime itself. A visible event alone does not authorize a final answer.
- `direct`, `complete`, `greedy` and `presentationFallback` are actual request flags. `disablesThinking` describes the template option. Neither the test nor this observation forces a decoding mode. `contextLimit` is the host's local window. `requestedLimit` is the output ceiling. Where input usage is available, `effectiveLimit` uses the runtime's generationLimit calculation with the rendered prompt token count. Missing values mean unknown.
- `usage` distinguishes unreported, prefill, completion, returned output and stopped-draft usage. `host` lists dispatched calls in host order and separately reports whether usage was received. Do not infer usage from elapsed time or the maximum. A host dispatch can precede local receiver entry.
- `outcome` records returned, output-limit, input-limit, context-limit, unaccepted-draft, superseded, cancelled, timeout, rejected, unexpected-response or a bounded service or runtime error category. A stopped draft with no more specific signal remains unaccepted-draft. Cancellation, retired drafts and cancelled completions are independent flags. `verifiedEnd` requires a successful return, a non-cancelled completion and a positive DEBUG answer boundary without an intervening rejection. It is a conservative signal, separate from proposal parsing, host acceptance and task completion.
- `timers` measures the unchanged production lookup sleeps. Their timestamps use the meter origin. Compare dueMs and fired with the receiver interval and events. A deadline may fire concurrently with a returning worker. A gap/limit can also arise from token limits. Neither elapsed time alone nor that event identifies a timeout.

The default evaluation window is 8192 unless set explicitly. It can differ from a user's model configuration. The driver uses AgentRuntime with the loop enabled and the host's normal DispatchPolicy, LookupLimits and ModelGateway settings. No independent wall-clock cutoff, forced direct output or extra response allowance is applied by either component driver. As in the earlier fixture, ModelClient runs the dispatch check at the test receiver boundary. The ordinary MLX client performs that check after model loading and template fitting. A cold load can therefore affect what gets counted before a lookup expires. External model-slot scheduling and a real user's device load are separate from the measured receiver interval.
