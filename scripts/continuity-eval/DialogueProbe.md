# Offline, single-chat search trial

This is a DEBUG test receiver for *synthetic* conversations. It does not register an app tool, contact a provider, or change the desktop or production service. Use a new private directory for each trial. Input, raw model request bodies, proposals and answer can all contain the synthetic text.

## Scope

The fixture creates an isolated temporary host, two paired devices and a simulated subscription. Completed turns have fixed scripted replies. The final request goes through ordinary cloud message admission and claim. In addition to today's permission for lookup, require a separate test-only `synthetic-chat-v1` approval for these original exchanges and this recipient. No inference from an old signature. No memory, other chats, preference, attachment, workspace file, delegation, or steering is offered. Each exposed position maps to a verified user/assistant pair. A hole in the selected scope stops this trial. A blocked request never falls back to broader history. Dates and limits are supplied by the fixture as the user's explicit choice, never inferred from the model's text. Ordinary textual vetoes still apply and can require the production reviewed-range flow.

`first` and `last` are 1-based **inclusive** pair bounds, required. Optionally intersect with `lastPairs` measured back from the end of the chat, and/or `fromDay` and `throughDay` inclusive on an ordered array of synthetic integer `days`, one per pair. This intersection happens before constructing a searchable set. Set the grant to reflect **every** user restriction. A natural language date alone cannot stand in for a verified date selection. A user-facing version needs a versioned, reviewed task-specific grant for the chosen chat, range, device, recipient, price/call ceiling, source versions, and whether relative positions may be shown.

The test takes 1–1024 synthetic pairs, each with the existing seed constraints. The first frame fits at most six recent approved pairs. It can finish with a plain-text answer immediately. The model alone decides whether to read more. There is no extra classification call. Requests for missing evidence can be any of

* `{"action":"read","start":1,"count":3}` for one to four contiguous pairs, indexed **within the grant**.
* `{"action":"search","terms":["keyword","alias"],"after":1,"offset":0}` for one to four literal substrings, case insensitive, either role. Include zero to three successors per hit. Use the same terms and nextOffset for the next page. Search returns at most four distinct positions per step. Only the model chooses terms, depth and when to stop. Empty results never imply a complete answer.

Subsequent frames include the union of surfaced original pairs in source order and the local receipts. If a requested batch would no longer fit, the trial stops instead of silently dropping evidence. No summary, ranking by unapproved material or transcript-wide upload. Searching is not proof of coverage. A withdrawal using different words may still be missed.

## Run

Use the matching checkout or the frozen package's `runner` folder. On a rebuild, invoke `/Users/yijiang/Desktop/aides/with-aides-lock swift test --disable-automatic-resolution --filter DialogueProbeTests` at the isolated package root. Copy the compiled server test bundle into a private 0700 folder. Set `B` to the absolute location of its `AidesServerTests.xctest`, and `H` to the expected SHA-256 of `Contents/MacOS/AidesServerTests`.

```sh
D=$(mktemp -d /private/tmp/aides-chat-trial.XXXXXX)
cat > "$D/example.json" <<'JSON'
{"turns":[["Cove tag is kiwi.","Noted."],["Change that to lime.","OK."],["Third","OK."],["Fourth","OK."],["Fifth","OK."],["Sixth","OK."],["Seventh","OK."],["Eighth","OK."]],"ask":"Which tag did I choose for Cove?","grant":{"version":"synthetic-chat-v1","first":1,"last":8},"window":32768,"scripts":["{\"action\":\"search\",\"terms\":[\"Cove\"],\"after\":1}","lime"]}
JSON
python3 -B scripts/continuity-eval/dialogue_probe.py run --case "$D/example.json" --bundle "$B" --sha256 "$H" --out "$D/trial"
```

Omit `scripts` entirely to pause at each raw `00.request.json`, `01.request.json`, etc. Only the body is retained. Do not forward credentials, private chat history or hidden reasoning. Keep the test running and supply the corresponding model's text and measured token counts from another shell. Use the hash of the exact body you reviewed. For example

```sh
printf '%s' '{"action":"read","start":1,"count":2}' > "$D/proposal.txt"
python3 -B scripts/continuity-eval/dialogue_probe.py respond --out "$D/trial" --step 0 --request-sha256 "$REQUEST_HASH" --text-file "$D/proposal.txt" --input-tokens 0 --output-tokens 0
```

A plain-text answer completes the task. A leading brace is reserved for a strict command. A response for a different body, an attempted cross-chat argument, or an out-of-bounds read is invalid. `result.json` distinguishes `complete` from a refusal at admission, scope validation, fit, dispatch, recheck, proposal, or commit. A successful test process means the trial was recorded. Verify stage, frames, raw bytes, receipts and answer separately. Set `lookup:false` to test missing permission. The optional revoke value can be grant, forget or withdraw. These simulate loss of the current grant, forgetting a saved note, or pausing the chat source after the first frame.

## Interpretation

This isolated driver runs a continuation loop around real ModelGateway reply dispatch. The existing lookup role forbids carrying prior chat messages. Each frame therefore uses reply encoding, normal model admission, immutable dependency verification, a call record and the normal receiver. Successful answers use the ordinary reply commit. The test separately limits proposals to three plus the final reply, with no retry after a rejected proposal. The ten-minute offline pause is for manual testing only. Scripted token counts (11 in, 7 out) are accounting controls. Manual values are provided by the reviewer. Neither is an independent token estimate. File receipts are diagnostic evidence, not new reusable business grants. No production quota or time limit is changed.

For the unchanged comparison path use `SubscriptionHistoryReplayTests/batch` with the same turns and question, peer enabled and no lookup or with ordinary lookup only. That input uses a JSON array of stories with id, turns, ask and peer. Do not send the synthetic grant as an ordinary selection. The baseline and experiment have different instructions and must be compared using both answer quality and total cost.

## Capacity experiment

Use the same driver with a fresh "synthetic-chat-v2" grant to enable these additional commands. The version is part of the local binding. A v1 grant cannot issue either command.

* `{"action":"range","start":1,"end":12}` asks for an inclusive interval of any length inside the grant.
* `{"action":"all"}` asks for all eligible pairs in the approved slice.

The v2 fixture models explicit consent to disclose the number and approximate combined size of approved pairs. It shows relative positions and a host estimate of the cost of the current frame and the entire approved slice. The full-size estimate uses the current prompt, before new receipts. A local fit check against the actual next input includes ordered original messages, the new receipt, role overhead, device facts and the original question, with output space reserved by ContextBudget. This uses the production estimator, not a live provider tokenizer. Cost is per request. Each continuation resends the union, which may cost more than a single full-context answer.

A proposal that does not fit gets an empty receipt with requiredUnits. No newly requested messages enter the next request. A shorter range or plain text answer is available if steps remain. If even the refusal notice with the previous evidence does not fit, stop. No earlier material is silently discarded. The first, before-proposal recent frame can still be shortened in whole pairs. To test the fallback, use an 8192 window and a 16 kB ASCII pair outside the recent six. Try a small read, all, then a range excluding the oversized pair.

## Optional sender-side restriction trial

Use `synthetic-chat-v3` or `synthetic-chat-v4-local` for this separate test stage. It requires a fresh `senderReview` permission for a specific local test profile on the input device and the exact UTF-8 bytes of the current question. A missing, mismatched or unavailable reviewer stops the trial. Do not send the local review request to a cloud service or a paired computer. Use synthetic data throughout.

Take the example above and generate a v3 input. Keep the existing versioned explicit chat bounds. The two script streams are independent.

```sh
python3 -B - "$D/example.json" "$D/sender.json" <<'PY'
import hashlib, json, sys
with open(sys.argv[1]) as f:
    case = json.load(f)
case["grant"]["version"] = "synthetic-chat-v3"
case["senderReview"] = {
    "version":"synthetic-sender-v1", "device":"sender", "model":"qwen3.5-4b-4bit",
    "questionSHA256":hashlib.sha256(case["ask"].encode()).hexdigest(),
    "proposal":json.dumps({"scope":"last","count":2,"excludeProjectMemory":True})
}
case["scripts"] = ['{"action":"all"}', "I cannot establish the earlier choice."]
with open(sys.argv[2], "x") as f:
    json.dump(case, f)
PY
python3 -B scripts/continuity-eval/dialogue_probe.py run --case "$D/sender.json" --bundle "$B" --sha256 "$H" --out "$D/limited"
```

This injects a deliberately narrow ceiling to check enforcement. To pause locally, omit `senderReview.proposal`. The test intercepts a local-only MLX-shaped request before creating the receiving fixture. It uses no weights or network. The local model would see only instructions and the current question. The file also identifies the test profile, the output cap and a per-run nonce outside the model context. To simulate a local response to that exact file, use the same respond command with `--step sender` and the digest of `sender.request.json`. Omit top-level `scripts` to pause separately on the simulated subscription frames. The local response never goes into those frames.

Use exactly the three keys in the example proposal. For `last`, count is a positive number of complete pairs. It intersects the signed bounds, including dates, **before** searching. Other modes require a null count. `ordinary` leaves existing limits in place. `none` stops this chat-only trial with noChat. `review` stops with reviewRequired. An invalid response stops at sender. Project memory is never available, regardless of excludeProjectMemory. An independently rejected host request stays rejected. A proposed ceiling can only narrow existing structured permissions and cannot prove that the reviewer understood an unrestricted question. Missing or ambiguous user choices need local review.

Compare `result.json` local usage separately from the subscription frames. The local advice is optional research overhead. V1 and v2 have no such step. This fixture does not establish natural-language accuracy, a production authorization protocol, or the behavior of a live model.

## Position-based search and correction

Choose `synthetic-chat-v4` to test the new search interface without sender review. Choose `synthetic-chat-v4-local` to require the v3 sender check first. These versions keep v2 answer, read, range and all. The provider sees only relative positions inside the approved intersection. There is no extra classification request in v4. To compare the evidence guidance independently of the command vocabulary, set the optional top-level `guide` on v2 or v4.

| Grant | Default guide | Search | Local scope stage |
| --- | --- | --- | --- |
| synthetic-chat-v1 | original | after and offset | none |
| synthetic-chat-v2 | original | after and offset | none |
| synthetic-chat-v3 | original | after and offset | required |
| synthetic-chat-v4 | checkGaps | startAt and followingPairs | none |
| synthetic-chat-v4-local | checkGaps | startAt and followingPairs | required |

Use `guide:"original"` for the previous guidance or `guide:"checkGaps"` to encourage looking for missing evidence while there are unread positions and budget. With sufficient evidence or no need for history, a plain answer still ends the task immediately. Compare four arms by running both guides on v2 and v4 with the same question and explicit bounds. Changes in guidance affect input cost and can affect capacity. No result is inferred from a model failing to search.

For v4, a valid example command is `{"action":"search","terms":["route","fare"],"startAt":5,"followingPairs":2}`. Search begins at position 5 inclusive. Each hit can include 0–3 subsequent pairs. With no optional arguments it searches from 1 and includes no successors. To continue use the same terms with the startAt of the local receipt, stored as nextStartAt. It advances past the last consumed hit. A successor can itself be another hit. Duplicate positions are sent once per frame. Use range to read a contiguous interval without matching a term.

Legacy paging fields or an excessive followingPairs count can produce one invalidSearch receipt while there is still a search attempt left. This consumes a step within the original three. The invalid command does not run. No search term, additional pair or match count is returned by the diagnostic. The next frame keeps previous evidence. The model can correct its own command, change strategy or answer. A second mistake, a bad position, duplicate keys, unknown arguments, malformed JSON, changed authorization or no room for correction stops this trial. The host does not infer an intended value.

A stopped sender trial with no provider frame reports draftRetained by comparing the original synthetic input against the file on disk. This is an offline draft check only. To adjust bounds create a new trial with a fresh explicit scope. Nothing resends automatically.

In the mixed-response variant, the same one-correction budget also covers a response starting with a valid command followed by a second valid command or simple answer text. Validation checks shapes and positions without accessing any messages. Neither command runs, and the suffix is neither posted as an answer nor copied into instructions. The receipt is mixedResponse. Respond afresh. A repeated correction, malformed command, extra argument, duplicate key or out-of-bounds interval still stops the trial. V1 through v3 retain the earlier behavior. The experiment uses text commands only.

## Agent-selected keyword pages

Opt in with `synthetic-chat-v5`. Use `synthetic-chat-v5-local` only for a separate sender grant and local review, as in v4-local. Versions 1–4 keep their prior command grammars. Use the same CLI, optional stop files, per-question approval, relative positions, three attempts and one answer. This version does not perform additional intent inference.

* `{"action":"search","terms":["route","dock","改期","approval","press"],"maxHits":12,"startAt":1,"precedingPairs":1,"followingPairs":2}` requests up to twelve matching positions that contribute new context. Choose one to twelve literal terms, matched with OR in either role, case insensitive. The host does not translate, stem or add terms. Optional maxHits is 1–1024, default 4. Optional startAt is the first eligible hit position, default 1. Both context widths are optional and independently default to 0, with a maximum of 3. Context can extend before the hit search start, within the signed slice only.
* `{"action":"around","positions":[2,19],"precedingPairs":1,"followingPairs":2}` expands one or more **already visible** positions. Both widths are required, 0–3 per side, at least one nonzero. Centers are distinct. Adjacent windows overlap safely. This operation is atomic.
* `range` already retrieves any complete interval within the approved slice. Use it for longer contiguous passages, even ones that contain no search words. Plain answers, small reads and all remain available.

The search receipt gives relative hit centers, covered positions and a continuation when more is available. A fully visible window is skipped, even if the next proposal uses identical terms and omits startAt. Empty results mean no additional matching windows for that search. Repeating an empty query cannot produce evidence. Only host-checked positions, fixed diagnostics and cost numbers go into instructions. The local proposal file is the record of actual terms. No raw term or proposed command is replayed to the model.

Each search page is explicitly bounded by both maxHits and remaining space. Only whole hit windows are admitted, in order. Fit is checked with the retained evidence, new receipt, role overhead and output reservation. A page reduced for space reports fullPageUnits and nextStartAt. If even the first window cannot be delivered, no later hit is substituted. requiredUnits describes the first window and no positions are added. The model can request another range, fewer neighbors or a new search, subject to the original budget. An error notice that cannot fit with previous evidence stops the trial. There is no automatic follow-up. An atomic oversize request never becomes a partial result.

For longer chats the initial prompt supplies only relative approved bounds, visible positions and estimated costs. No automatic snippets or directory of messages is sent. An optional future directory would be a separate model-selected, paged source of partial quotations, requiring explicit disclosure and accounting. A snippet would not establish a full message or rule out a late withdrawal. This trial has no such directory.

When a previous V5 page leaves too little room for a no-data receipt, the receiver first tries a shorter static search example with the same controls and a fresh capacity estimate. It preserves the complete prior evidence, question, receipts, remaining calls and output budget. Failure to fit even the short form still stops the trial.

## Comparing a proposed suffix with the existing signed selection

Use only synthetic inputs. The DEBUG runner simulates a paired sender and a subscription host. It needs no account or service. All model outputs are injected and the test process has network access denied. Use a private test bundle from this revision and the executable digest from its build. Keep the files in a private directory. Run from the matching package or archived runner.

```sh
umask 077
tool=scripts/continuity-eval/dialogue_probe.py
python3 -B "$tool" range-index --cases "$D/cases.json" --window 32768 --out "$D/reviews.json"
# Add the raw proposals and any independent human decisions to reviews.json.
python3 -B "$tool" ranges --cases "$D/cases.json" --reviews "$D/reviews.json" --window 32768 \
  --bundle "$B" --sha256 "$H" --control-v4 --ordinary --out "$D/results.jsonl"
```

The cases file is the same unscored array used in the subscription history replay. Each row contains a unique string or integer `id`, `ask`, and `turns` as complete pairs in user–assistant order. The optional `peer` must be true for this trial. Windows are 32768, 65536 and 131072. The index contains no decisions. It binds the question bytes for the simulated local sender and the ordered fixture and window for review. Keep the returned id and digests intact. For example, add these fields to one index row with seven original pairs.

```json
{
  "proposal":"{\"scope\":\"last\",\"count\":2,\"excludeProjectMemory\":true}",
  "confirm":[5,7],
  "manual":[5,7],
  "event":"normal"
}
```

* `proposal` is the raw sender text, including mistakes. The optional `model` is a supported synthetic local profile, defaulting to `qwen3.5-4b-4bit`. This offline parser replay does not establish model accuracy.
* `confirm` simulates the user's affirmative approval after reviewing the proposed full text. It must independently specify the same complete suffix. Withhold it to simulate an unanswered suggestion, or set `decline:true` instead. A stop, invalid proposal, stale snapshot, or different range never submits this arm. The comparison does not disclose a chat start.
* `manual` is a separate explicit choice, even if the proposal is absent or wrong. Both ranges use zero-based, half-open **pair** offsets. To test a corrected choice, give the separate manual interval. The host still decides whether it satisfies the original restrictions. To test a refusal alone, omit `manual` and the optional controls.
* `event` applies to signed arms only. Choose `normal`, `reopen` (new service from the persisted queue), `revokeAfterReview` (remove the paired sender before admission), or `revokeQueued` (reopen, revoke, check cancellation and claimability).
* `--control-v4` explicitly opts into the old V4-local synthetic lookup experiment using the same injected sender output. `--ordinary` independently exercises a normal request with no manual selection or extra lookup. These use new stores and operate independently even on rows with a declined suggestion. No arm falls back to another.

Every signed attempt uses the real range constructor, preview, source receipts, admission, queue, authorization rechecks, runtime and subscription body encoder. `signedPositions` is proof of preview only. `exact:true` requires the submitted question and the selected authors and text in order in the actual request, no ordinary history, no additional lookup, and one simulated reply frame. All reported positions use zero-based **message** offsets. A process exit of zero only confirms that the experiment ran.

Read the JSONL records and the joint stage counts on stdout. Compare the same row across arms. An unsigned lookup stopped at `admission/boundedRange` can still be usable as a separately confirmed interval. A signed suffix stopped at that same stage with `directions.range=needsReview` indicates that the host could not resolve the whole restriction. `isolatedCounts` reuses the host parser on up to 32 separate read clauses, for diagnosis only. A count found in isolation cannot establish the user's intent. `cloudRangeReview`, `priorSourceConflict`, recipient restrictions, changed credentials and invalid previews remain distinct. A V4 `scope` failure occurs **after** admission and does not measure whether the signed path accepts the original.

For single-story runs, add `--diagnose` to `run` to record frozen scope flags in `result.json`. This works with V5 as well. `fileIntent` is the lexical file action. `deviceAction`, `deviceTarget` and `deviceClarify` are facts on the admitted task. `memoryRequest` reports only the pre-existing memory suggestion predicate. None of these observations grant access or establish a write. The extra flags stay outside all model requests.
