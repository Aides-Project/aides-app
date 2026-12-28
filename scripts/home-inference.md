# Reproducing local Home decisions

Use a debug AidesServer with MLX enabled and its matching `mlx.metallib` beside the executable. Pass a verified, dedicated model library containing the catalog variant directory. Keep the lock file on the same host as every other MLX evaluation. The Python driver makes a private same-volume APFS clone, uses a temporary home and blocks network access in the classifier process. Each invocation needs a new output file.

Run the example from a package root with `AIDES_LOCK` set to the absolute path of the workspace's `with-aides-lock` script.

```sh
"$AIDES_LOCK" python3 -B scripts/home-inference.py \
  --binary "$SERVER" --models "$ISOLATED_MODELS" --model qwen3.5-4b-4bit \
  --input "$CASES" --output "$RESULT" --lock "$MLX_LOCK"
```

## Inputs and outputs

Use synthetic JSON Lines. IDs can repeat across comparison modes. A fixed window and explicit required sources are mutually exclusive.

```json
{"id":"pair","evidence":["A shared connection requires new authorization.","Two live jobs use it in separate Areas."]}
{"id":"pair","evidence":["A shared connection requires new authorization.","Two live jobs use it in separate Areas."],"window":4096}
{"id":"pair","evidence":["A shared connection requires new authorization.","Two live jobs use it in separate Areas."],"requiredEvidence":[1,2]}
```

| Input | Policy | Interpretation |
| --- | --- | --- |
| No extra fields | default | Try 1,024 and then 2,048 if the rendered template exceeds the first limit. |
| window | fixed | Fit once at 512, 1,024, 2,048, 4,096, 8,192, 16,384, 32,768 or 65,536. An unsupported model capacity fails before dispatch. |
| mode and window | queuedCorrection | Compare two unwrapped synthetic requests at the fixed window. This offline diagnostic cannot produce a Home proposal. |
| mode and question, optional window | reply | Answer a local Home question using up to 12 ordered evidence records. Optional fields are language, history and includeReply. |
| requiredEvidence | adaptive | Use distinct one-based indexes of live sources necessary for an action. Only these sources may exceed 8 KiB. On a template overflow, try up to 4,096 and 8,192. A missing or redundant citation blocks positive advice. |
| candidate | connection, handoff or queuedCorrection | Connection and handoff use the live coordinator’s classification and window policy. The queue arm retains the earlier diagnostic comparison for measuring errors. Supply neither window nor requiredEvidence. |

The candidate arm starts **after** source authorization. It cannot test a workspace grant, submit a decision or deliver a notification. For a connection or handoff, supply the projected records in order. For a queued correction, supply the two synthetic user requests directly. The diagnostic comparison can expand past 2,048 before dispatch. The product never sends those pending messages to the classifier. It links to the exact queued message for its author after checking the receipt, parent and current permissions. It makes no claim of a contradiction. The interactive Home answer path tries 4,096 then 8,192 if the full template requires it, with the same output allowance and one shared deadline.

```json
{"id":"queue","candidate":"queuedCorrection","evidence":["Draft a notice for Tuesday.","Correction: the notice should say Friday, not Tuesday."]}
```

Classification accepts 2–4 different nonempty facts. Adaptive and live comparisons retain the production limits of 32 KiB per extended source and 64 KiB including the prompt. Missing evidence and an overlong template have distinct outcomes. Template measurement uses the actual tokenizer. The default experiment carries no expected answer. Required indices are host constraints and are never sent to the model. Production also checks the permitted action category, grant and source version, and restricts interruptions to separately confirmed calendar changes.

Each output includes the policy, model revision, `attemptedWindows`, `dispatches` and `elapsedMS`. A completed evaluation includes the actual window and input and output token counts. `firstTextMS` measures time from the start of the case to the first visible text when available. Classification also returns the reason, suggestion flag and selected references. Compare the selected set with independently specified evidence. A `quiet` verdict is a deliberate decision. Keep `insufficientEvidence`, `invalid`, and errors such as `timeout` and `contextExceeded` separate. Interpret the peak memory counters as process high-water marks. Run one arm per process to compare peaks.

## Long synthetic comparisons

Keep generated cases and answers outside the repository. Use at most 2,000 rows and 8 MiB per file. For fixed windows through 32,768, each UTF-8 evidence record, question and history field may occupy up to 128 KiB. Allow room for the host's queue wrappers within the record limit. The combined raw fields and the formatted Home context must each fit within 256 KiB. Only the 65,536 arm raises these limits to 384 KiB per field and 640 KiB combined. The model's tokenizer measures the final chat template with space reserved for generation. The runner rejects oversized inputs without clipping the text or silently switching to a smaller window.

Use the same records in each arm. Place decisive evidence at different positions across tasks and keep a separate answer key. To confirm a genuine long-context run, check that `dispatches` is 1, `error` is absent and `inputTokens` exceeds 8,192, 16,384 or 32,768 as intended. A requested window alone does not establish prompt length. A rejected fit has zero dispatches and may lack token counts. The 16,384, 32,768 and 65,536 arms have a 180-second per-case deadline. Size the driver's `--timeout` for the entire batch.

For questions, set `mode` to `reply`. Supply a nonempty `question`, an `evidence` array and optionally a fixed `window`. Omit `window` for the production fit, per-field limits and 90-second deadline. The output then omits `requestedWindow`. The optional `history` array holds up to six objects with nonempty `question` and `answer` strings, oldest first. Use `language` of `zh-Hans` for Chinese or `en` for English. The default is English. For queue comparisons, set `mode` to `queuedCorrection` and supply the original and queued texts in order. Leave out `candidate` and `requiredEvidence` in both modes.

For a production-size reply, omit `window`. The host first tries all eligible turns. When the byte budget or largest allowed template cannot fit them, ordinary conversation loses one oldest optional pair at a time. For recall, the host matches object terms, identifiers, fields and references against authorized user messages. It keeps the matching pairs and linked corrections together in their original order. Previous assistant replies cannot identify a source. If the required wording is missing or cannot fit, expect zero dispatches. A clear change of topic starts without history. Set `drafting` to `true` for composition or revision, with at most one previous draft from the same object. This pair, the question and all current evidence are mandatory.

To replay a sparse production history, supply optional `historyIndices` alongside `history` on a non-draft reply without `window` or competition. Use one strictly increasing nonnegative source position per pair. For instance, `[0, 2]` means the middle pair is unavailable. A correction that relies on that missing predecessor needs clarification. A repeated object name or exact prior identifier can link records across the gap. Omitting this field keeps the original contiguous input convention.

For reply probes, `requiredPositions` records the protected history pairs after selection. `historyFits` records each pre-tokenization candidate as `{window, positions}`, including failed attempts. These fields use the original `historyIndices` when supplied. An additional `historyAttribution` array records selection reasons as bounded `source` categories with optional `position` and `relatedPosition` in the original history. It records neither matching terms nor user or model prose. A missing selection and an empty attempt list indicate a rejection before fit. These counts do not indicate that generation started. Check `dispatches` separately.

Successful replies report `retainedTurns`, `omittedTurns` and `retainedIndices`. Indices are zero-based positions in the supplied `history` array. For example, `[0, 3]` means the first and fourth pairs reached the model. Compare those positions with the separate answer key alongside `dispatches`, `inputTokens`, `outputTokens`, `firstTextMS` and `elapsedMS`. A fixed window preserves every supplied pair even for a new topic. The inference runner accepts synthetic history directly. Use host tests to check ownership, source access, earlier omissions and the surviving indices after restart.

Reply text is omitted by default. Only use `includeReply` set to `true` for explicitly synthetic questions needing independent review. The server requires both temporary files to share one private directory owned by the current user. Keep the exported report in a private directory too. Only a validated answer appears in `reply`. Competition runs always omit answer text.

## Foreground interruption

Use one row per fresh process with an optional foreground question, then append `--competition soloCold`, `--competition cold`, `--competition soloHot` or `--competition hot`. Optionally pass `--foreground qwen3.5-9b-4bit`. The competing arms start the foreground request at a weight read or the start of generation. Compare queue wait and first visible text against the matching solo arm. Check `preempted` and the background cancellation receipt before counting a successful interruption.

For a foreground Home question, use one `mode:"reply"` row with an optional fixed window and omit `includeReply`. With `--competition prefill` the ordinary question starts as prompt processing begins in a warm runtime. With `cold` it starts during weight loading. Compare `foreground.queueWaitMS`, `firstTextMS`, `background.error`, and whether the worker was preempted. The 180-second diagnostic limit does not change the normal 20-second observation or 90-second Home question deadline.

## Two paired clients

```sh
"$AIDES_LOCK" python3 -B scripts/test-home-agent.py "$SERVER"
"$AIDES_LOCK" python3 -B scripts/test-home-agent.py "$SERVER" \
  --models "$ISOLATED_MODELS" --model qwen3.5-4b-4bit --lock "$MLX_LOCK"
```

These use disposable workspaces and loopback HTTP. The first command exercises recovery, membership, settings and source navigation without weights. The second also selects the isolated model independently of ordinary chat and verifies private multi-turn replies and draft revisions. Neither test delivers a system notification.

For an optional per-answer check, add `--check-answers` to the local-model invocation of `test-home-agent.py`. It uses two paired HTTP clients and the regular Home action endpoint. The temporary host gets two turns about a fictional room opening, an explicit request for a four-part answer and two ordinary tasks with distinct names. The test requests a follow-up about the second task, opens its citation and archives the original on the other client. It checks that the same task is cited and that the prior link and history are withdrawn. Lines starting with `SYNTHETIC` contain the synthetic reply, the number of task links and the HTTP round-trip time. Evaluate the decisions, details and length separately from the transport checks. The run never asks for internal reasoning.

To check the entire host route, add `--check-history /path/to/synthetic.json` to the isolated local invocation of `test-home-agent.py`. Provide a JSON array of six long standalone synthetic questions in English, each under 4,096 characters, whose combined formatted history exceeds the 8,192-token production ceiling. Use different records and request a very short acknowledgment. Only the questions are imported. The local host generates and persists its own replies through `POST /home/action`, restarts, and answers an independent question, a reference to that answer, a request for an omitted premise and a change of topic. The test checks that earlier turns are intact, no ordinary work changes and no history reaches the paired client. The `HISTORY` records give round-trip time, answer length and omission status. Use the isolated inference comparison above for token and dispatch accounting.
