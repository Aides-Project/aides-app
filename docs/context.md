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
quarantined. The version 2 SQLite state row holds `app.threads` and a single
ordered `runs` array. The wire protocol keeps `threadID`. `context_v1` stores requests, approvals, notes, turn excerpts, tombstones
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

## Runs, storage upgrades and compatible clients

A successful submission writes a user Message, a Run and a private
ContextRequest atomically. The chat owns both message bodies. The Run
holds its input ID, text digest, original authorization mode, model,
status, error and timestamps. The Run ID is the old task ID and the ID
of the one final assistant message. The server resolves the original
user turn in that chat and checks the pinned cutoff and fingerprint.
See the [previous ownership map](run-ownership.md) and the
[frozen pre-upgrade workspaces](../Tests/Fixtures/RunsV1/README.md).

Opening a v1 database read-only performs an in-memory conversion.
The first writable open validates the conversion, private rows and sync
state before committing. Only exact associations are deduplicated.
Retired operations, unmatched results and conflicting records stay in
the private legacy archive. They cannot be claimed. Legacy data alone
still requires confirmation before workspace deletion. A missing grant
on a v2 Run cannot silently turn into an unscoped request. Keep a
consistent backup of the database and associated resources before
upgrading. Older servers reject v2. Roll back on a separate copy of the
original backup, which will lack any later edits.

The public snapshot reconstitutes v1 `tasks` from Run summaries and
authorized messages. The journal stores references and display metadata.
Old deltas still decode, and the v1 delta adapter supplies an empty
required instruction field. Drafts use the existing preview endpoint.
The desktop chooses the chat route once before posting. An uncertain
response never causes a second POST on a different route.

## Task authority and recovery

The edit revision protects settings writes, previews and submitted selections.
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

JobRunner claims work serially. AgentRuntime is scoped to that claim.
TurnPreparation builds the direct or evidence-backed plan, without
a classification call. TurnSession manages evidence and AgentLoop
chooses the next step. ModelGateway and DispatchPolicy check authority
before delivery. Providers receive ModelContext only. If the measured
MLX template overflows, the server reselects optional inputs and
recomputes evidence, dependencies and citations. A stream restart changes the
preview cursor. The legacy wire key for this cursor remains `attemptID`.
Private call rows track reservations at handoff and receipts by call ID.
A confirmed preflight rejection consumes no lookup. An uncertain handoff
still counts toward the task's three lookups across retries and restarts.
Only a matching running attempt can commit a final message, trace, status
and usage together. Title generation and opt-in refinement run separately
after success. A restart leaves interrupted work waiting for explicit retry.

Pause unfinished work before restoring a backup. Reconcile attempts and
consumed calls before retrying. Never delete private rows to downgrade.

## Incremental task sync

The paired desktop starts with `GET /api/v1/sync/bootstrap`. It confirms a
cursor only after merging a whole page from `GET /api/v1/sync/changes?after=…`.
A cursor identifies one workspace, log generation and commit position.
The server registers the waiter before reading SQLite. Idle polls recheck
authorization and return an empty page after about 15 seconds. The page
budget is 100 complete commits and 4 MiB. Uncovered business revisions
invalidate the projection. POST responses cannot acknowledge log cursors.

Task sequence numbers survive retries. Open a row or fill a gap with
`GET /api/v1/tasks/{id}/progress?after=…`. Compaction keeps the last 10,000
commits in batches of 256. A reset uses the current authorized baseline or
task summary. Only the active attempt and a matching draft stream can show
text at the original message. A cold start reacquires the baseline.

The existing SQLite writer updates the snapshot, private rows and task
journal atomically on transitions. Step writes use only the small sync
tables. The public event schema has no free-form evidence or error payload.
The server reads new message bodies from current authorized messages. It
removes private checkpoints at terminal status and keeps usage receipts.

## The agent loop and project actions

The same Run can answer directly, use typed lookups or carry an explicit
one-message project check. The App Server owns the plan. Free-form replies,
imported text and historic requests never create process or write authority.
Read [operation boundaries](operation-boundaries.md) for the permission
matrix, UI, private receipts, failure states and test instructions. The
[review evaluation](operation-review.md) covers local model choice and
[Linux verification](../Helpers/LinuxVM/README.md) covers the optional helper.

### Read-only lookup

The existing reply queue runs one attempt at a time. A greeting, a turn
without relevant sources, or a cloud turn without lookup approval needs
no planner. When authorized, the server lets the model propose up to three
strictly parsed reads per batch. Automatic recall, fallback and recovery
share six supplemental reads per attempt. The lookup stage has 35 seconds,
each inference at most 12 seconds within that deadline. The final reply
has its own limits. Lookup approval cannot authorize writes, workers or additional paid planning.

A directory entry alone cannot verify evidence. A search miss can lead to a
different authorized query. Duplicate operations, two batches without new
evidence, resolving a gap or exhausting the budget end the search. Recheck
the retained citations after prompt fitting. The public progress row is
separate from model observations, private source fingerprints and history.

Only a deliberate retry starts a new attempt. Send the sequence displayed
by the waiting row to `POST /api/v1/tasks/{id}/resume?after=…`. An old
unversioned client can acknowledge only the first wait. Validate the
checkpoint, current device, original grant and actual dependencies before
reuse. Reopen confirmed evidence at the original version and issue fresh
handles. Never reset the three-call allowance or automatically repeat an
uncertain final delivery. Invalid authorization requires a new message.

To exercise rollback on an isolated server, set `AIDES_DISABLE_SYNC=1` to
hide the new endpoints or `AIDES_DISABLE_AGENT_LOOP=1` to use bounded
legacy lookup for new turns. The flags are independent. Existing saved
work still requires checkpoint validation. Remove the respective flag and
restart the isolated process to re-enable it. Leave the database intact.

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
python3 scripts/test-sync.py "$fixture/AidesServer"
python3 scripts/freeze-run-fixtures.py --replay "$fixture/AidesServer"
python3 scripts/test-context.py "$fixture/AidesServer"
python3 scripts/test-context.py "$fixture/AidesServer" --preview
```

Export AIDES_PREVIEW_DIR as the directory printed after “Preview ready” and run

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

Use **Coding → Project A → 直接回复** for the direct path. Expand the
reply steps in **改查重连记录** to see the missing evidence and changed
search. Compare **缺证对照 → Project B → 缺少重连记录** for the same
question with a different record. **Coding → 随时停止** uses a debug-only
pausing model that can be stopped during a visible draft.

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
  stay in memory and use a separate preview endpoint. Initial sync, low
  frequency invalidations, reservations and final commits remain candidates
  for pagination or targeted persistence.
- Changing a project approval setting invalidates the earlier selection.
  Richer cross-chat source selection and revocation controls remain open.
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
- Views and Dashboard widgets are discoverable only. The built-in project
  check supports one reviewed script copy and an optional create-only report.
  Marketplace code, hosted tools and background workers remain unavailable.

## First-round verification record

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


## Second-round verification record

On 2026-12-13 the code at `cbfc52a` passed 144 Swift tests without MLX
and 146 with MLX. Both runs included the opt-in desktop subscription and
208-point light and dark recovery layouts. Both debug products built.
The temporary signed helper passed test-server.py, test-sync.py and
test-context.py. Two independently paired HTTP clients exercised replay,
revocation during a poll, process loss after the second lookup handoff,
a simultaneous retry and one final answer. The direct fixture made one
reply call. The changed-query and missing-record fixtures each made two
lookup calls and one reply. The 16 cloud cases intercepted the transport.
These runs did not use an account or perform inference with model weights.

Logical JSON payload sizes below exclude SQLite keys, pages and WAL.
The checkpoint test includes a synthetic versioned evidence point, a
source dependency, a normalized query digest and the decision state.

| Operation | Response bytes at 100 / 10,000 messages | Sync writes at both sizes | Main row plus old and new private rows encoded at 100 / 10,000 |
| --- | ---: | ---: | ---: |
| Bootstrap | 18,714 / 1,716,566 | 0 | 0 / 0 |
| Empty poll | 186 / 186 | 0 | 0 / 0 |
| Progress | 691 / 691 | 1,504 | 0 / 0 |
| Progress with checkpoint | 690 / 690 | 2,828 | 0 / 0 |
| Reserve, then poll | 186 / 186 | 0 | 38,330 / 3,547,880 |
| Receipt | 394 / 394 | 350 | 38,687 / 3,548,237 |
| Final reply | 1,432 / 1,432 | 2,011 | 39,754 / 3,549,304 |

The counters measure logical encoding and writes, not CPU time. The
separate HTTP idle poll returned 188 bytes in 15.15 seconds. Preview
verified direct, revised-search, unresolved and interrupted states.
Stopping a synthetic stream removed its draft. Accessibility navigation
can bring an expanded row into view. Pointer-only scroll stability and a
full manual review of every language and appearance remain unverified.

## Third-round verification record

On 2026-12-13 the code at `828726a` passed 178 Swift tests with MLX
disabled and 180 with MLX enabled, including the opt-in Preview tests.
Both debug products and all three integration suites passed. The old
reader rejected an upgraded copy without changing it and reopened a
separate restore. Inputs were synthetic. Model responses were controlled,
cloud transport was intercepted and no weights were downloaded.

With a completed Run for each pair of historical messages, the first
user text and reply each occurred once on disk, down from twice.
The full v1-compatible bootstrap still includes both legacy fields,
plus input IDs. The journal inspects changed Run slots and new appends.
Progress with a minimal checkpoint wrote 1,868 sync bytes and returned
690 bytes at both sizes, without encoding the main row or private rows.

| Historical messages | Main row before → after, bytes | Private rows, bytes | Bootstrap before → after, bytes | Final delta before → after, bytes |
| ---: | ---: | ---: | ---: | ---: |
| 100 | 45,553 → 39,666 | 9,965 | 41,870 → 44,267 | 1,369 → 1,416 |
| 10,000 | 4,416,403 → 3,821,466 | 915,815 | 4,026,623 → 4,261,669 | 1,369 → 1,416 |

Run `swift test --filter WorkspaceLoadTests` for the original and paired
groups. Sizes are logical payloads. Full snapshots, reservations, receipts
and final commits remain sensitive to history size.
