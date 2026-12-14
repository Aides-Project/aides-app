# Frozen pre-Run workspace and protocol samples

Captured on 2026-12-13 with the debug AidesServer built from
`a9990cd2358b9c438b0b366516efa4d8a7081388`. Only synthetic paired clients,
mock responses, temporary files and loopback HTTP were used. The two
pairing hashes belong to the fixtures. Neither bearer token was saved.

## Reuse

From the repository root, check the digests and invariants, then restore fresh
copies. To replay both fixtures, build and sign a temporary debug helper.

```sh
python3 scripts/freeze-run-fixtures.py --verify
scratch="$(mktemp -d)"
python3 scripts/freeze-run-fixtures.py --restore "$scratch/workspace"
python3 scripts/freeze-run-fixtures.py --restore "$scratch/legacy" --legacy

fixture="$(mktemp -d)"
AIDES_ENABLE_MLX=0 swift build --product AidesServer
products="$(AIDES_ENABLE_MLX=0 swift build --show-bin-path)"
install -m 755 "$products/AidesServer" "$fixture/AidesServer"
codesign --force --sign - "$fixture/AidesServer"
python3 scripts/freeze-run-fixtures.py --replay "$fixture/AidesServer"
```

Each restore requires a new directory. Each replay creates its own two
disposable restores and pairs a new client. It checks the original pairings,
old snapshot and cursor, queued replies, interruption, explicit continuation,
remaining lookup budget, unique answer, historical chats, and rejection of
retired tools. Keep these frozen inputs independent of the new encoder.

## Inputs

* `workspace.sql` is a SQLite online backup exported with Python's
  `iterdump()`. Run it on an empty database with `sqlite3_exec` or
  `executescript`. SQL hex literals preserve the original BLOBs, including the
  checkpoint and its digest. Copy the contents of `assets/` beside
  `aides.sqlite3` to exercise recovery. Library search indexes are rebuildable.
* `ids.json` lists the task IDs in storage order for each dump. The main
  workspace has one completed direct reply, a waiting lookup, a cancelled
  stream, a running stream, and two queued replies. The first queued reply
  has a pending local attachment. The waiting lookup was interrupted after
  its second handoff, with one receipt and one unknown outcome. The old server
  restarted before capture. User confirmation permits only one more lookup.
  There are 14 private rows, 33 journal positions, 14 task events, six
  summaries and one checkpoint.
* `legacy.sql` is a separate backup taken just after the direct reply.
  The generator deliberately edited its main row to model records no longer
  creatable over HTTP. It adds a waiting reply with no context request, seven
  broken associations (missing input, map or final message, different text,
  role, chat or result), six retired cases (Toolkit, mail, Computer, child
  work, schedule and shared memory), plus retired workspace records.
  The control reply, private rows and journal remain from the old server.
  The old binary was tested against both restores.
* `http/` contains unmodified HTTP 200 response bodies from the old service.
  `baseline.json` and `changes.json` are the sync bootstrap before the first
  reply and the changes after its completion. `progress.json` is the waiting
  task's full progress page. `preview.json` is the running stream.
  `state.json` and `bootstrap.json` are the two final snapshot routes.
  Live process metrics can vary. The draft is intentionally absent from the
  database. `SHA256SUMS` covers the dumps, IDs, HTTP bodies and assets.

## Recover the original reader

For a rollback rehearsal, use the old reader on a fresh restore of the
original inputs. Keep upgraded workspaces separate. A test of old-writer
rejection must also use its own throwaway copy of the upgraded database.

```sh
old="$(mktemp -d)"
git archive a9990cd2358b9c438b0b366516efa4d8a7081388 | tar -x -C "$old"
(
    cd "$old" || exit 1
    export AIDES_ENABLE_MLX=0
    swift build --product AidesServer
    install -m 755 "$(swift build --show-bin-path)/AidesServer" "$old/AidesServer"
    codesign --force --sign - "$old/AidesServer"
)
python3 scripts/freeze-run-fixtures.py --replay "$old/AidesServer"
python3 scripts/freeze-run-fixtures.py --rollback "$fixture/AidesServer" "$old/AidesServer"
```

To recreate the scenario for comparison, use the original reader and a new
output directory. IDs, times and content digests will vary. Never replace
the fixtures during an upgrade test.

```sh
python3 scripts/freeze-run-fixtures.py --capture "$old/AidesServer" --folder "$old/new-samples"
python3 scripts/freeze-run-fixtures.py --folder "$old/new-samples" --replay "$old/AidesServer"
```
