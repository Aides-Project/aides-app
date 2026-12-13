# Context, memory and components

## Try a review

1. On the hosting Mac, open **Settings → Components**. The development DMG
   includes Library. In a source build, import the [library folder](../Components/library).
   For an update use the same folder. A changed package disables its bindings
   until you review and enable them again.
2. Open an Area's gear → **Add Components**. Choose Library, enable Documents,
   import a folder of notes, and enable Review a specification. Leave **Manual
   only** off for automatic discovery. A second Area can reuse the package with
   a different folder. Restrict projects in the Area binding.
3. Under **Settings → Memory & Instructions**, select the project and add
   a decision. In the Area scope add standing instructions. Right-click a user
   message and choose **Remember…** to confirm its exact contents and scope.
   Forgetting a memory leaves the original chat intact. Automatic chat memory
   keeps the latest goal and proposes explicit decisions for review. Local
   refinement is optional and accepts verbatim quotations only.
4. In a project chat choose a local model, attach a draft and ask for a review
   against the applicable standard. Expand **Context used** under the response
   and open a source. The source number identifies material supplied to the
   model. It does not verify every claim in the answer.
5. Use **+ → Skills and references** for an explicit selection, a one-turn
   message reference, or per-turn cloud consent. The destination chat keeps
   the response. Cancel a pending reply to withdraw its remaining reads.
   Disabling or removing a binding prevents subsequent reads. Already
   transmitted content cannot be recalled.

## Storage and access

The server resolves Global → Area → Project → Chat, skipping missing levels.
Home has no ambient Area access. The pre-upgrade memory array remains
quarantined. The SQLite state row retains the legacy threads and threadID
keys. context_v1 stores requests, approvals, notes, turn excerpts, tombstones
and traces as individual keyed rows in the same transaction. These rows
stay out of normal workspace events. Context APIs require a paired device.

A host import stages a bounded snapshot under Context using a random ID.
A paired client cannot submit a server path. Components holds declarative
packages. Only the documents handler and text skills are active. An imported
library is a copy of supported top-level files. Re-import a changed file
to replace the copy. Context/Libraries contains immutable document versions
and disposable FTS5 indexes. FTS5 ranks authorized passages, and the server
reads evidence from the hash-verified original copy. A missing index can be
rebuilt in memory while the background build runs.

Cloud approval for the user's message does not grant access to a library.
First mark a note, connector or skill eligible. Expand the source and opt in
for the current message. Planning needs its own opt-in and can make up to
three extra model calls. An explicit skill or full document is required
material. Temporary attachments and one-turn cross-chat references remain
local. Only untainted completed history on the same cloud model and
credential revision may be replayed, up to six complete pairs.

## Task authority and recovery

The edit revision protects settings writes, previews and submitted selections.
On acceptance, the message, task and private request share one transaction.
The request pins the original scope, device, message, history cutoff, model,
window, review choice, applicable preference, connection and grants. Private
version 1 fingerprints bound source metadata without copying file bodies.
A new grant cannot enlarge an older request. Recreating a binding with the same
ID, replacing a component or enabling a previously disabled binding changes
its generation. Legacy requests without a basis still require the original
edit revision. Unreadable or inconsistent records fail closed.

For each call, ContextPlan distinguishes catalog metadata from text reads,
selected documents, one-turn references, memory and replayed messages.
Lookup results retain the restrictions of their inputs even after optional
blocks are trimmed. Only live, unchanged standing instructions permit
restricted local replay. Each read checks current access. The dispatch gate
checks again after cloud encoding or local template measurement, before
transport or inference. A missing, unused library file cannot block a greeting
or an unrelated search. An explicitly selected missing source stops the turn.

The serial queue claims an attempt once. A template restart changes the
preview cursor. The legacy wire key for this cursor remains `attemptID`.
Private call rows track reservations at handoff and receipts by call ID.
A confirmed preflight rejection consumes no lookup. An uncertain handoff
still counts toward the task's three lookups across retries and restarts.
Only a matching running attempt can commit a final message, trace, status
and usage together. Title generation and opt-in refinement run separately
after success. A restart leaves interrupted work waiting for explicit retry.

Keep a consistent backup of the stopped workspace before downgrading.
Earlier servers can reject the new private call rows. Never delete these
rows to force a downgrade. Pause unfinished work and use a compatible
server to reconcile attempts and consumed calls before retrying. Restore a
backup only to a separate directory until the change in history and grants
has been reviewed.

## Isolated verification

Use an Apple silicon Mac or an Intel test host with the development toolchain.
The following commands run with synthetic inputs and a signed debug server.

```sh
export AIDES_ENABLE_MLX=0
swift test
swift build --product AidesServer
swift build --product AidesDesktop
products="$(swift build --show-bin-path)"
fixture="$(mktemp -d)"
install -m 755 "$products/AidesServer" "$fixture/AidesServer"
codesign --force --sign - "$fixture/AidesServer"
python3 scripts/test-server.py "$fixture/AidesServer"
python3 scripts/test-context.py "$fixture/AidesServer"
python3 scripts/test-context.py "$fixture/AidesServer" --preview
```

Set AIDES_PREVIEW_DIR to the directory printed after “Preview ready” and run

```sh
AIDES_CONTEXT_PREVIEW=1 AIDES_PREVIEW_WORKSPACE=1 AIDES_BUILD_PRODUCTS_DIR="$products" scripts/macos/preview.sh
```

The preview starts a private debug helper with the fixture workspace beside
the app. Its temporary pairing is separate from the login keychain. Keep
this directory private. Open **Coding → Project A → 验收核对**, attach the
generated draft.txt and send “沿用上次的范围，按规范核对这份稿子，列出缺项”.
The debug fixture chooses the registered Skill and searches the real local
library. It returns a deterministic comparison. Verify the cited document
contains “断网恢复”, open Learning to compare its independent document, then
disable Documents in Coding and repeat. Unit tests inspect the model input
and intercepted HTTP bodies directly. For a weights-free MLX build run
`AIDES_ENABLE_MLX=1 swift test`. The separate scripts/test-mlx.py exercise
requires preverified model weights.

The preview fixture also creates **Coding → Stop and retry**. Retry the
interrupted reply to start a controlled draft, then stop it. To exercise
the desktop client programmatically against a newly opened fixture, run

```sh
AIDES_TEST_CONTEXT_PREVIEW="$AIDES_PREVIEW_DIR" swift test --filter ContextPreviewTests
```

This opt-in test uses the temporary loopback pairing and consumes that
interrupted reply. Use a fresh fixture for the next run.

## Limits and follow-up

- The legacy events endpoint still returns a full snapshot. Counter updates
  still encode the main row and compare old and new private rows. Drafts
  stay in memory and use a separate preview endpoint. Persistent event
  replay, checkpoints and high-frequency progress are future work.
- Live approval changes during a turn and richer cross-chat selection
  and revocation controls remain open.
- History uses complete exchanges and extractive turn summaries. A richer
  multi-turn state summary, structured preference keys, additional low-risk
  auto-save policies, and broad sensitivity detection need more work.
- Library folders import their immediate files. CSV queries support simple
  unquoted rows. Refine multilingual ranking, neighboring-page range reads,
  overlap merging, and multi-document fusion against a larger evaluation set.
  Search does not depend on hosted embeddings or an external vector service.
- The settings picker previews individual sources. Full-document approval
  may be too large for a small window. Split the document or choose a larger
  model. Cloud token counts are estimates until the provider returns usage.
- Package replacement and the database transaction have separate durability
  boundaries. After a crash, mismatched content fails closed. Reinstall from
  the original folder if verification fails. Further work includes crash
  recovery for staged files and atomic rollback across both stores.
- Views and Dashboard widgets are discoverable only. No marketplace, scripts,
  external connector calls, remote writes or new background workers are enabled.

## Development verification record

On 2026-12-13, code at `e961cb8` passed 115 Swift tests without MLX
and 117 with MLX, including the opt-in desktop preview client test in
each configuration. Both debug products built. The isolated server and
two-client context scripts passed. The deterministic Coding review made
two lookup calls and one reply with 303 reported input tokens using an
intercepted OpenAI transport. Editing Learning mid-turn or removing an
unused file produced the same result. A greeting used one call.

WorkspaceLoadTests measured these logical JSON bytes for 64-byte messages.
SQLite pages, keys and WAL overhead are excluded. Each counter update
rewrote one main row. The private row payloads were unchanged.

| Messages | Full events response | Main row encoded and written | Old / new private rows encoded | Private bytes written | Preview |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 100 | 17,905 | 18,205 | 8,967 / 8,967 | 0 | 231 |
| 10,000 | 1,715,758 | 1,716,055 | 914,817 / 914,817 | 0 | 231 |

The same draft changed no snapshot revision and triggered no database
write or private row encoding. Preview size still scales with the current
draft's length. Full events size may vary slightly with process metrics.

The tests used synthetic data and intercepted cloud transports. No cloud
account or model weights were used. English and Simplified Chinese action
labels, approval gating, previews, citation opening, stopping and retry
were checked through code and client requests. The desktop window was
unavailable to UI automation, so visual inspection remains outstanding.
