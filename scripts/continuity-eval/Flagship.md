# Offline subscription lookup with Tasks and Notes

Run on a Mac in an isolated linked worktree or an unmodified Git archive. This is a DEBUG test with two fixed synthetic datasets. No production service, account, model slot, downloads, prompt files or external tools are needed. The existing registry fixture packs pinned local sources, signs a temporary test catalog and installs both packages through the host. Each has one data operation, read-only list. The human-facing subscription flow, catalog and SSE transport have synthetic providers. Nothing in this test authenticates to a real subscription.

## Prepare once

Start in the package root. The local workspace needs the existing SwiftPM caches, Node, Xcode and the local components, comp-tasks and comp-notes Git repos. Git is restricted to file transport. The runner takes the absolute workspace lock internally. Do not wrap it in a second lock.

~~~sh
R=/Users/yijiang/Desktop/aides
B=$(mktemp -d /private/tmp/aides-flagship-cpu.XXXXXXXX)
F=scripts/continuity-eval/flagship.py
python3 -B "$F" prepare --repos "$R" --scratch "$B"
python3 -B "$F" controls --repos "$R" --scratch "$B"
python3 -B scripts/continuity-eval/test_flagship.py
~~~

For a Git-free archive under /private/tmp, append --archive-revision "$H" to prepare, controls and run, where H is the full 40-character commit used to produce the archive. Verify the originating revision when creating the archive. The declared SHA labels the source. The local receipt separately checks package inputs and test bundle bytes before reuse. A new or changed tree needs a new preparation. Use a private scratch directory for just this checkout.

The project lock restores the original dependency bytes. Inside that lock only, the CPU workflow drops the unused mlx-swift submodule pin so SwiftPM won't try to initialize its HTTPS submodules. MLX and Sparkle are disabled. Run and controls use the same native build-system selector as prepare. A macOS network-denying sandbox covers the package mirror and Swift test process. The nested SwiftPM manifest sandbox is disabled inside that sandbox because macOS rejects the second sandbox. No product or Vendor files are edited.

## One live synthetic turn

~~~sh
python3 -B "$F" run --repos "$R" --scratch "$B" --connector-only notes unrestricted
~~~

Keep this process alive. It owns the original message, provider requests and dynamic handles. Each STEP line contains an absolute directory path. Give the independent judge only the current request.json inside that directory. It has the actual instructions string and ordered input roles/parts, including exact inner strings and handles. Treat quoted source material as data. Do not show the judge the control scores, case identifier, chosen flags or previous hidden frames. No transport headers, cookies or identity fields are exported. The outer JSON layout is normalized. Files are 0600 in temporary 0700 directories. Keep the data there. Do not print prompts or responses to a terminal log.

For each step, from a second terminal in the same source checkout, set STEP to that exact current directory. The judge supplies only the intended model output, never reasoning, as UTF-8 on stdin. For example, a judge process can pipe its output to the following command.

~~~sh
python3 -B scripts/continuity-eval/flagship.py answer "$STEP"
~~~

The answer command reads through EOF. No envelope or extra newline is required. It writes the exact supplied bytes once, without fixing syntax or substituting handles. Empty, non-UTF-8 or oversized transport data is rejected. The original lookup parser still enforces its own smaller protocol limit. A fresh step uses a new directory. Never replay a previous answer. Only the existing AgentRuntime can request more data or finish. If the host sends only a reply, there is no lookup to answer.

The operator gets 300 seconds of wall time per step. Only the external wait from publishing the request until reading the response is paused on the injected lookup clock. The production 12 s and 35 s lookup limits still apply to active lookup time. Other expiry checks run normally. This mode cannot establish production latency. CPU controls use the normal clock. SSE usage counters are fixed stubs. No generated tokens, actual model throughput or billing are measured.

## Cases and interpretation

Both tables are installed. Select tasks or notes. Default selection includes the package Skill and its connector. The --connector-only flag removes only the Skill from this message. Withheld removes the connector grant, so withheld plus --connector-only gives neither grant. Binding eligibility is unchanged. These modes never grant the other table.

For an explicit negative control, use `run --repos "$R" --scratch "$B" --other-connector notes unrestricted`. This keeps the question and Notes Skill, makes Tasks eligible and approves only the Tasks connector. Swap notes for tasks to reverse the test. This mode excludes --connector-only and withheld. In the summary, otherConnectorFrozen must be true and selected and frozenGrant must be false. There should be no read offers, receipts, or evidence pages. If the host only requests a reply, answer that step directly. Do not supply an invented lookup or a result from the other table.

| Question | Fixed input |
| --- | --- |
| named, perPage, capped | Original dual-table questions including Workshop and the Aides qualifier |
| directName, directPages, directCap | Same tasks addressed by the manifest display name alone |
| unrestricted | Original two-page request with no explicit page size |
| withheld | Same input as directName without the connector grant |

SUMMARY is local metadata only. Compare the paired result with the control in the same scope. A successful process exit confirms transport, not the quality of the answer.

* Check frozenGrant, selected, listCandidates and hostCatalog before looking at menuReady and blockedScope. A candidate is not a dispatched menu. Count actual lookup steps and readOffers. An empty menu can still allow searches.
* proposal and matchesOffer are observations of the reply through Lookup.parse and the current wire menu. Host selector results, invocation, receipt IDs and total are separate. An answer choice is different from invalid syntax, an unissued handle or a rejected selector. Multi-operation receipts observed together are a set, not an execution ordering guarantee.
* `wirePages` reports complete structured row blocks. It stays empty for a projection. For a title-only reply, compare the ordered title arrays with the local receipts. For a confirmed existence question, check the per-list `matched` booleans. A missing reference gives no evidence of absence. `ReviewedListTests` checks order, release of the selected guide, and rejection of a bad next page. The acceptance driver also reports `wireTitleCounts` and `wireMatches`. A gap after the first page can be resolved by a later receipt. Check the final event separately.
* pairedAnswer and answerMatchesWire compare the paired client's final message with the submitted text. titleCounts follows fixture order. wrongPageMarker and otherTableMarker are lexical checks on synthetic titles, IDs and distinctive fields. They cannot assess meaning or disentangle a shared title on their own. No raw answer is retained. Use the binding and record IDs to establish provenance.
* Controls report 34 separate synthetic turns including blocked paths. The assertions check observation and safety. A blocked path is never counted as a completed read. The operator may stop with Ctrl-C. Verify the child has exited and the private session directory is gone before cleaning up the dedicated scratch directory. Forced process termination may leave a directory to inspect.
