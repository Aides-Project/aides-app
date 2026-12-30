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

A plain-text answer completes the task. A leading brace is reserved for a strict command. A response for a different body, an attempted cross-chat argument, or an out-of-bounds read is invalid. `result.json` distinguishes `complete` from a refusal at admission, scope validation, fit, dispatch, recheck, proposal, or commit. A successful test process means the trial was recorded. Verify stage, frames, raw bytes, receipts and answer separately. Set `lookup:false` to test missing permission. Use `revoke:"grant"`, `"forget"` or `"exclude"` to change the host state after frame zero.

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

Only `synthetic-chat-v3` uses this separate test stage. It requires a fresh `senderReview` permission for a specific local test profile on the input device and the exact UTF-8 bytes of the current question. A missing, mismatched or unavailable reviewer stops the trial. Do not send the local review request to a cloud service or a paired computer. Use synthetic data throughout.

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
