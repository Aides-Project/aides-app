# Operation boundaries

## Baseline at 3c8e28a

The archived v2 service accepted a message, froze a private request, claimed
the Run and entered ReadOnlyPreparation. TurnSession constructed TurnAccess,
called document and Skill readers for selection, prefetch, lookup batches,
fallback and checkpoint reopening. Component screens, citations and index
maintenance could access the registry separately. DispatchPolicy guarded
inference, not a general execution boundary.

The baseline suites cover direct replies, batch revocation, changed search,
late receipts, terminal rollback and load. Tests/Fixtures/RunsV2 holds the
signed debug helper's six raw HTTP responses, SQL, assets and hashes from
before the new capabilities. Its interrupted Run owns a format 1 checkpoint.
Run `python3 scripts/freeze-run-fixtures.py --folder Tests/Fixtures/RunsV2 --replay "$fixture/AidesServer"`
on a disposable debug build. The original pre-Run suite remains independent.

## Dependencies and authority

    authenticated submit → Run + frozen ceiling + private request
    claim → AgentRuntime → AgentLoop → selected typed operation
                                      ↓
    component UI / maintenance → OperationGateway → Policy
                                      ↓              ↓
                             pending approval     ModelGateway → local review only
                                      ↓
                          authenticated decision + wait sequence
                                      ↓
                              new serial claim → revalidate
                                      ↓
                       durable dispatch → scoped executor → verify
                                      ↓
                  receipt + checkpoint + event → bounded observation
                                      ↓
                    ContextPlan → ModelGateway → conditional final commit

A disconnect only replays the journal. A restart requires user continuation.
A dispatched mutation with a missing receipt must be reconciled against the
original operation and expected target before planning anything else.

| Action | Default | Delegated | Full |
| --- | --- | --- | --- |
| Authorized scoped lookup and inspection | Allow | Allow | Allow |
| Configured, trusted project check and new report | Ask once per effect | Local advice with manual fallback | Only within the selected project and plan |
| Strong isolation or mandatory confirmation | Human | Human | Human |
| Overwrite, unbound path, arbitrary command, secret or unsupported export | Deny | Deny | Deny |

Host-selected project resources are independent of imported knowledge.
Existing clients and historic requests have no implicit process or file
creation capability. Project observations remain local. Ordinary conversation
has no operation planning surcharge or virtual machine startup.

## Try a project check

1. On the hosting Mac, create a disposable project folder and a UTF-8
   `check.sh` with the two lines below. Open the project settings in a
   Coding Area. Choose that folder, confirm the script was reviewed,
   select the trusted macOS environment and allow new reports.
2. In its project chat, select a local model. Open the approval selector
   at the bottom left and choose **Project check for next message…**.
   Enable execution and the report. Enter `audit.md`, then send
   “Run check.sh and create audit.md”. Selection applies once.
3. In **Ask for approval**, review and approve the script and the report
   separately. Check the exit code, report preview and final verification.
   Denial cancels the Run. An existing report is never overwritten.
4. **Approve for me** uses a separately enabled local reviewer. A delegated
   process always needs a person. A consistent native allow can cover only
   a new report matching the explicit command above or its Chinese equivalent
   `运行 check.sh 并新建 audit.md`. Substitute the exact selected filename.
   Missing, inconclusive or late advice gives no permission. A denial stops
   the operation. **Full access** requires confirmation for the chat. It
   cannot lift a prohibition or the human requirement for a Linux guest.

```sh
test 4 -eq $((2 + 2))
printf 'verified\n'
```

A paired remote device can choose an already bound check. Only the host
can stage a new folder capability. The server checks its device and project,
consumes the short-lived ticket and pins the root, file identity and digest.
The script runs as a copy in a fresh directory. The macOS shell supports
built-ins only. It cannot traverse the project, run a compiler or start a
subprocess. Bind again after changing the script. The optional Linux helper
can run compatible inputs offline and cannot mount the project. Unsupported
Mac workloads stop at inspection. There is no automatic VM fallback.

## Receipts and limits

- The project plan consists of inspection, optional process execution and
  optional report creation plus independent reopening. The dependencies
  are logical IDs. New connector implementations can supply different
  dependencies and observations without adding a branch to AgentLoop.
  Old lookups keep their strict model-facing request grammar.
- A caller cannot choose the attempt or environment. The frozen request
  carries the binding digest, setting and planned actions. The Run carries
  a matching seal. A changed setting invalidates a pending grant even if
  later reverted. The effective scope is checked again before delivery.
- GET `/api/v1/tasks/{id}/operations` returns paired, authorized details.
  POST to its `/decision` child with the operation ID, fingerprint, waiting
  sequence and decision. A concurrent second decision receives HTTP 409.
  The five-minute approval is valid for exactly one operation.
- The private `operation_v1` row is limited to 16 KiB per selected Run.
  It replaces each pending entry in place, retaining bounded receipts
  with the Run. Checkpoints are limited to 64 KiB, cleared at terminal
  status and validated against the original request. Existing format 1
  checkpoints stay read-only. Format 2 requires the operation seal.
  Do not remove a receipt to force a retry. Workspace removal retires its
  private ledger and leaves external project files intact.
- A Run has at most eight logical project steps, two approval grants,
  six attempts, 60 seconds of reserved operation time, six local review
  calls, three supplemental lookup calls and two final handoffs.
  Lookup has its own 35-second budget per attempt. Process execution
  reserves 12 seconds and the manager stops the child within its
  ten-second window. Review has a separate twelve-second decision deadline.
  The script and combined output are capped independently at 16 KiB.
  Only exit status, lengths, digests and operation identity enter the
  deterministic report. The local main model gets a shorter observation.
  There is no paid planner or cloud target for a project check.
- Receipt status describes what could be verified. A nonzero exit can
  be a verified execution and must yield a FAIL report. A missing create
  receipt is reconciled against the exact expected contents and operation
  ID on explicit continuation or cancellation. Missing or replaced data
  cannot trigger another create. An unknown process result cannot be retried
  by guessing success. Cancel and inspect the host before a new request.

## Reproduce with isolated data

Use a locally signed debug helper as described in [context.md](context.md).
All HTTP tests create their own workspace. The main chat uses a fixture.
The file writes, shell and guest tests exercise real operating-system APIs.

```sh
python3 scripts/test-operations.py "$fixture/AidesServer"
python3 scripts/test-operations.py "$fixture/AidesServer" --previous-server "$PRE_OPERATION_SERVER"
bash scripts/macos/test-sandbox.sh
python3 scripts/test-operations.py "$fixture/AidesServer" --preview
```

Use the printed directory with the Preview environment in context.md.
Choose **Coding → Checks trustedMac → approval.md** to review the two
pending actions. The earlier `verified.md` demonstrates an automatic check.
The previous-server argument expects a signed v2 binary built at 3c8e28a.
That test checks rejection on a separate SQLite backup.

For real local inference use the [isolated reviewer test](operation-review.md).
After [explicit guest preparation](../Helpers/LinuxVM/README.md), enable
`AIDES_ENABLE_LINUX_VM=1` when packaging an isolated debug build. Pass
its sealed `Aides.app/Contents/Helpers/AidesServer` to test-operations.py
with `--linux`. The harness samples children of that test host and checks
the guest result, then verifies a separate report on the host. No script
downloads weights, prepares a guest on demand or updates a running service.
