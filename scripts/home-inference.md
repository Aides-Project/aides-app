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
| window | fixed | Fit once at the requested cap of 512, 1,024, 2,048, 4,096 or 8,192, subject to the model capacity. |
| requiredEvidence | adaptive | Use distinct one-based indexes of live sources necessary for an action. Only these sources may exceed 8 KiB. On a template overflow, try up to 4,096 and 8,192. A missing or redundant citation blocks positive advice. |
| candidate | connection, handoff or queuedCorrection | Run the same classification, citation check, permitted reason and window policy as the live coordinator. Supply neither window nor requiredEvidence. |

The candidate arm starts **after** source authorization. It cannot test a workspace grant, submit a decision or deliver a notification. For a connection or handoff, supply the projected records in order. For a queued correction, supply the two synthetic user requests directly. The runner applies the same wrappers as the task comparison. Only this live comparison can expand past 2,048 and only when the complete near-side and far-side requirements do not otherwise fit. The interactive Home answer path has a separate 8,192 limit.

```json
{"id":"queue","candidate":"queuedCorrection","evidence":["Draft a notice for Tuesday.","Correction: the notice should say Friday, not Tuesday."]}
```

Use 2–4 different nonempty facts. Admission is bounded at 32 KiB per extended source and 64 KiB including the prompt. Missing evidence and an overlong template have distinct outcomes. Template measurement uses the actual tokenizer. The default experiment carries no expected answer. Required indices are host constraints and are never sent to the model. Production also checks the permitted action category, grant and source version, and restricts interruptions to separately confirmed calendar changes.

Each output includes the policy, model revision, attemptedWindows, dispatches and elapsedMS. A completed evaluation includes the actual window, input and output token counts, reason, suggest and selected references. Compare the selected set with independently specified evidence. A `quiet` verdict is a deliberate decision. Keep `insufficientEvidence`, `invalid`, and errors such as `timeout` and `contextExceeded` separate. Interpret the peak memory counters as process high-water marks. Run one arm per process to compare peaks.

## Foreground interruption

Use one row per fresh process with an optional foreground question, then append `--competition soloCold`, `--competition cold`, `--competition soloHot` or `--competition hot`. Optionally pass `--foreground qwen3.5-9b-4bit`. The competing arms start the foreground request at a weight read or the start of generation. Compare queue wait and first visible text against the matching solo arm. Check `preempted` and the background cancellation receipt before counting a successful interruption.

## Two paired clients

```sh
"$AIDES_LOCK" python3 -B scripts/test-home-agent.py "$SERVER"
"$AIDES_LOCK" python3 -B scripts/test-home-agent.py "$SERVER" \
  --models "$ISOLATED_MODELS" --model qwen3.5-4b-4bit --lock "$MLX_LOCK"
```

These use disposable workspaces and loopback HTTP. The first command exercises recovery, membership, settings and source navigation without weights. The second also selects the isolated model independently of ordinary chat and verifies private multi-turn replies and draft revisions. Neither test delivers a system notification.
