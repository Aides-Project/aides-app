# Frozen pre-Run workspace and protocol samples

Captured on 2026-12-13 with the debug AidesServer built from
`a9990cd2358b9c438b0b366516efa4d8a7081388`. Only synthetic paired clients,
mock responses, temporary files and loopback HTTP were used. The two
pairing hashes belong to the fixtures. Neither bearer token was saved.

## Check a current host

Run from the package root. The workspace command below uses its dependency
lock wrapper. In a separate worktree, set `AIDES_LOCK` to the absolute path
of that wrapper. The Swift tests restore disposable databases and run the
host in process.

```sh
python3 scripts/freeze-run-fixtures.py --verify
AIDES_ENABLE_MLX=0 "${AIDES_LOCK:-../with-aides-lock}" swift test --no-parallel \
    --filter 'RunMigrationTests|SelectionPolicyUpgradeTests|ReplyLifecycleTests|TaskStorageTests'
```

These requests predate the current input policy. On this host the original
answer and journal remain readable through the old cursor. The interrupted
lookup and stream show `deliveryUnknown`. Both queued requests stop at
`approvalChanged` before model dispatch. The first attachment stays private
on the host. Reopening preserves all five call records. Resuming any of those
four waiting tasks returns HTTP 409. Review the recorded outcome first,
then select the model and sources in a new message. A separate current-policy
control resumes its own checkpoint exactly once.

The historical `--replay` checks the contract of `a9990cd`. It expects the
retired Toolkit message to return HTTP 400, both queued replies to complete
and the waiting lookup to resume. A current host rejects the unversioned
message earlier with HTTP 409. With the current policy version, the same
retired Toolkit field still returns HTTP 400.

To inspect the original databases separately, restore each to a new directory.

```sh
scratch="$(mktemp -d)"
python3 scripts/freeze-run-fixtures.py --restore "$scratch/workspace"
python3 scripts/freeze-run-fixtures.py --restore "$scratch/legacy" --legacy
```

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
  restarted before capture. On that host the user could confirm one more
  lookup under the original policy.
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

Use the old reader only on fresh restores of the original inputs. Keep
upgraded workspaces separate. The historical `--rollback` check assumes a
schema-4 candidate. Current hosts use a later schema. Each `--replay` invocation
below restores disposable copies and pairs a new synthetic client.

```sh
lock="${AIDES_LOCK:-$(cd .. && pwd)/with-aides-lock}"
old="$(mktemp -d)"
git archive a9990cd2358b9c438b0b366516efa4d8a7081388 | tar -x -C "$old"
(
    cd "$old" || exit 1
    export AIDES_ENABLE_MLX=0
    "$lock" swift build --product AidesServer
    install -m 755 "$("$lock" swift build --show-bin-path)/AidesServer" "$old/AidesServer"
    codesign --force --sign - "$old/AidesServer"
)
python3 scripts/freeze-run-fixtures.py --replay "$old/AidesServer"
```

To recreate the scenario for comparison, use the original reader and a new
output directory. IDs, times and content digests will vary. Never replace
the fixtures during an upgrade test.

```sh
python3 scripts/freeze-run-fixtures.py --capture "$old/AidesServer" --folder "$old/new-samples"
python3 scripts/freeze-run-fixtures.py --folder "$old/new-samples" --replay "$old/AidesServer"
```
