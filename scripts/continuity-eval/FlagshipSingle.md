# One synthetic subscription question

Use the same offline macOS DEBUG CPU setup and [response procedure](Flagship.md) as the fixed controls. The new command accepts exactly one synthetic question from one private file. Do not put real data, assessment keys, credentials or model responses in it. The input is never a source of package code, handles, operation parameters or automatic answers.

~~~sh
umask 077
R=/Users/yijiang/Desktop/aides
F=scripts/continuity-eval/flagship.py
B=$(mktemp -d /private/tmp/aides-flagship-cpu.XXXXXXXX)
Q=$(mktemp -d /private/tmp/aides-flagship-input.XXXXXXXX)
printf '%s\n' '{"id":"s01","question":"Look up the entry titled Kite in Notes.","skill":"notes","tables":["notes"]}' > "$Q/one.json"
python3 -B "$F" prepare --repos "$R" --scratch "$B"
python3 -B "$F" single --repos "$R" --scratch "$B" --test-dir "$Q" --case one.json
~~~

For a Git-free temporary archive append `--archive-revision "$H"` to prepare and single, using the exact 40-character source commit. Reuse the prepared scratch only with the same checkout, package files and test binary. The wrapper uses the project lock internally. Run the initial checks with `python3 -B scripts/continuity-eval/test_flagship_single.py`.

Each STEP prints an absolute private directory. Read only its request.json. In a second terminal in the same isolated package, provide that step's raw answer on standard input to the following command. For lookup, use the actual handle from this frame. There is no replacement or inferred proposal. For reply, send just the synthetic user-facing answer. The handoff times out after 300 seconds per step. The original lookup clock excludes only operator waiting. Existing host deadlines and grant checks still apply.

~~~sh
python3 -B scripts/continuity-eval/flagship.py answer "$STEP"
~~~

The input directory must be a real 0700 directory under /private/tmp. The named file is an owned, single-link regular 0600 file. The relay deletes the per-session copies, requests and responses on exit. It leaves your input and prepared bundle under your control.

| Field | Meaning |
| --- | --- |
| id | Opaque ASCII letters, digits, hyphens or underscores, 1–64 bytes. Used for reporting only. |
| question | Original nonblank text, at most 2048 UTF-8 bytes. |
| skill | Exactly none, tasks or notes. The last two use the signed package's own Skill binding. |
| tables | Distinct subset of tasks and notes, including the empty list. Only these connectors are checked. The request separately permits planning. |

Both original packages are installed, verified against the temporary signed catalog and made eligible for this synthetic service. Only list is bound. Check grants per table against the chosen tables. Skill and connector choices are independent. Neither the question nor a Skill supplies an unselected binding.

Read SUMMARY in processing order. A reply-only path with zero read offers differs from a lookup frame with a menu and an answer proposal. Compare hostCatalog, menuReady, steps[].guides, menu, readOffers, proposal, matchesOffer, host, receiptsAfter and wirePages. Guide detection compares the complete digest-checked package entry bytes against the actual progress and Skill blocks. readTables matches each offered list handle against the current host menu without rewriting it. A missing match is reported as unknown. A selected Skill alone does not prove inclusion. The actual serialized menu and dynamic handles stay in the temporary request. Receipts report the actual dataset and synthetic IDs. A receipt does not prove that the main answer received those rows.

Compare completed, pairedAnswer and answerMatchesWire with pairedMarkers. The latter counts literal title occurrences and marks matching synthetic IDs or distinct details in the paired message. Both tables have Kite. Title counts alone cannot establish origin or factual correctness. No expected answer, target inference or preset score is applied to custom cases.

## After the first actual receipt

Optionally add one correction object. To run the queue control change only mode from steer to queue. Use a fresh private file for each run.

~~~json
{"id":"s02","question":"Look up the entry titled Kite in Notes.","skill":"notes","tables":["notes"],"correction":{"mode":"steer","text":"Only check the note titled Lake instead."}}
~~~

The other valid paired identity attempts the follow-up through the normal host API. It uses that device's current attempt, recipient, settings revision and an explicit synthetic decision for the new text. No response, read, credential, or additional approval is injected into the chat. The original relay still needs a response for every STEP.

The trigger is the first outbound request after a *committed*, successfully decoded read receipt. That request was already dispatched. It must not be attributed to the amendment. The relay attempts delivery before waiting for the operator's response. It does not change a previous request, attach the new text to an unrelated model input or pretend a rejected update was applied.

In result.followUp, noReceipt means there was nothing to amend. noSubsequentRequest means a receipt was seen only when the task closed. Neither case sends a follow-up. Otherwise compare advertised, step, receiptsBefore, lookupsBefore, operationGrant, status, state and the immediate changes in entries, runs and calls. unsupported means the normal host explicitly declined this type of follow-up. In this baseline cloud requests with a source selection, lookup or operation grant cannot receive either kind of follow-up. A rejected attempt leaves the original task running. Do not treat its final paired reply as a corrected answer or a successfully queued task.

## CPU regression

Run `python3 -B "$F" matrix --repos "$R" --scratch "$B"` after prepare. Append the same archive option if applicable. This separately runs the 34 original controls, 12 combinations for one fixed question, the two post-receipt controls and the existing cloud follow-up tests. Only the matrix uses its own fixed proposals. The single command never fills in a response. The scope grid deliberately answers immediately when offered a menu, so it measures menu visibility and does not request business records.
