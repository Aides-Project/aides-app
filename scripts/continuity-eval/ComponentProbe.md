# Offline component baseline

These opt-in macOS tests install the real Tasks and Notes packages from pinned local commits. They use synthetic rows, two paired device identities and one temporary App Server per example. No real credentials, private content, system access or network services are required. Use an isolated checkout with prewarmed Swift dependencies and a Node version that supports native TypeScript imports. The ordinary test suite skips these cases.

## CPU verification

Run inside a disposable linked worktree. Set ROOT to the directory containing components, comp-tasks, comp-notes and with-aides-lock. Use a new OUT file in a private directory.

    python3 -B scripts/continuity-eval/component-probe.py \
        --repo "$PWD" --repos "$ROOT" --lock "$ROOT/with-aides-lock" \
        --cpu all --out "$OUT"

For a Git-free source archive in the system temporary directory, also pass
    --archive-revision "$FULL_SHA" --source-repo "$ROOT/aides-app"
with the complete local commit of the candidate. The runner checks both package files against that commit before and after the run. It does not authenticate the entire source tree. Prepare the archive from that commit. Set AIDES_SWIFT_CACHE only to an isolated local SwiftPM cache. The CPU run disables MLX and Sparkle. Keep model preparations and CPU builds in separate directories.

The runner creates a fresh Ed25519 test root, uses the component CLI packer and registry publisher checks, then signs a short-lived v2 catalog. The verifier gets only the test public key. All distribution reads resolve to that temporary mirror. This tests the package and verification contract, not production publication. The pinned packages declare storage operations. The host implements them. Row seeding uses one schema-checked save per row before the chat receives its list-only grant.

- **install** checks the installed packages and grants. The full suite also rejects corrupted catalog signatures and truncated archives.
- **matrix** submits fixed proposals to the actual turn, checks the exact records, filtered totals, fitted reply fields and checkpoint recovery. A possible next lookup does not imply a business read.
- **worker** runs AgentRuntime with a CPU receiver that proposes pages of two and echoes only titles from the reply request. The two Exact controls request just one remaining row. The capped control probes one row beyond a two-row ceiling.
- **titles** checks exact, omitted and changed filters and a missing requested source with a still-authorized sibling table.
- **scope** checks ambiguity, explicit source choice, removal, changed bindings and pre-dispatch revalidation. Full-suite checks also cover account metadata and cross-client corrections. The local tables have no external account field. The detached same-name connection test covers identity grouping and pause/removal only.
- **all** runs the entire group. Failures keep a nonzero exit and write available diagnostic rows. Inspect Swift failures too. A partial report cannot prove a missing control ran.

## Optional single real turn

Only the designated operator should run this under the shared model slot. No model is loaded by default. Use the existing installed model directory and matching Metal library. Start with the same checkout arguments as above, replace the CPU option with the following arguments and choose a fresh OUT.

    --run-once --package tasks --goal perPage \
    --mlx-dir "$MODEL" --mlx-metal "$METAL" --mlx-window 8192 \
    --compiled-probe --probe-executor "$ABSOLUTE_SLOT"

One invocation runs one isolated turn with one selected Skill. Use tasks or notes. Supported goals include perPage, total, atMost, unrestricted, chinese, chineseOnly, named and missingSource. For a split run, use only --prepare-probe "$RECEIPT" with the checkout, model and output arguments, then use --use-probe "$RECEIPT" instead of --compiled-probe on execution. Each launch checks the build receipt again after acquiring the slot. The child uses the existing macOS network-denial profile and verified APFS clone. No download fallback is provided.

For named, omit --proposal to observe the model unchanged. The optional exact, broad and other variants replace the input of a single valid offered read chosen by the model with a two-row query that respectively filters for Kite, omits the filter or filters for the second title. A later valid retry receives the same intervention. No request is synthesized if the model declines, selects another action, uses an unknown handle or fails. Zero substitutions is inconclusive for that intervention. These are counterfactual runs, not autonomous successes. The receiver forwards to the actual local runtime after the normal test-client dispatch check. Its check runs before entry to MLX, not again after model loading.

Inspect requests in order. Each includes menu entries, Skill presence and the decoded pages at dispatch. Compare plannedByModel with proposals, then receipts and observedCardRows. An input-free list can lack an excerpt receipt. Keep that separate from card IDs and reply pages. Compare attempts, termination and events to distinguish a skipped lookup, invalid proposal, rejected input, partial evidence or a completed reply. Title occurrences count literal matches in the paired assistant message. They do not grade prose or factual attribution. The result never includes raw generations, intermediate streams or reasoning. A zero exit for an MLX measurement means a report was collected. Evaluate the problems and observed fields separately.
