# Observing the first list lookup decision

Use a CPU DEBUG test bundle and the disposable signed component mirror described in Flagship.md. The replay submits one unchanged synthetic question per row. It stops at admission, the frozen scope, or the original menu. No proposal, business operation, model request or retry is permitted.

```sh
python3 -B scripts/continuity-eval/field-observation.py --diagnose \
    --bundle "$B/AidesServerTests.xctest" --sha256 "$H" \
    --mirror "$MIRROR" --synthetic "$INPUT"
```

The input accepts 1 to 100 synthetic objects. Each requires `question` and `grants` (tasks, notes, both, none). Optional `route` selects subscription or api simulation. Use `noLookup:true` only with `grants:"none"`. Proposals are invalid in this mode.

```json
[
  {"question":"Is there a task titled Kite in Tasks?","grants":"tasks"},
  {"question":"Is there a task titled Kite in Tasks?","grants":"notes"},
  {"question":"Ask me first before reading. Is there a task titled Kite in Tasks?","grants":"both","route":"api"}
]
```

Results are JSON lines in input order. All entries have `limitation=noIndependentClearance`. A menu means an operation was offered. The actual selector, revision, permissions and evidence still need validation at execution.

* `stage` locates the stop. `scope` means the fixture declined to build a list session for the frozen request. The host might have planned a different kind of lookup. `selected` counts frozen explicit selections. `available` counts catalog operations only when observed. `offered` counts read operations on an actual prepared plan.
* `path` records executed checkpoints. Nested `begin` and `end` delimit validation of a separate read command. Barrier checkpoints appear on first visit. `notReached` is the complement of common checkpoints across all these paths. A check may be inapplicable, bypassed by the exact-command branch, or skipped after an earlier stop.
* `denials` preserves individual guard failures in order. `category` and `reason` summarize the decisive stop. For example `recordLiteral` means the parser did not bind a usable literal. It cannot establish why that happened or that a title was the only missing requirement. A title-intent conflict can also indicate an incomplete parse. `noApprovedPopulation` means the host could not establish a valid whole list or page, even when a table was approved.
* `observed` contains secondary signals. In particular the negative pattern may apply to another source. It does not prove a blanket prohibition. A policy for later changes can be split off yet fail inside the independent command. An absent marker does not mean the corresponding check passed.
* `frames`, `reads` and `receipts` remain zero. No category can be used to authorize a function or infer the result of an unexecuted check.
