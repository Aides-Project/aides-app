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
