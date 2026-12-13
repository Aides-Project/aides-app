# Reply ownership at a9990cd

This map and the frozen inputs under `Tests/Fixtures/RunsV1` describe the pre-migration server. Use the original SQL and recorded JSON as compatibility inputs even if both sides of the current protocol change.

| Fact | Creator and writer | Persisted owner | Readers |
| --- | --- | --- | --- |
| User input and chat association | AidesService.message appends Message, WorkItem and replyMessages together | state.app.threads, state.app.tasks, replyMessages | ReplyStore, TaskBasis, ChatContextPreparation, ChatHistory, follow-ups |
| Grant ceiling and history cutoff | Acceptance freezes ContextRequest and TaskBasis | context_v1 request row | TurnSession, DispatchPolicy, memory and replay checks |
| Attempt | JobRunner asks ReplyStore to claim one queued item | ContextRequest.attemptID or legacyAttempts | ReplyAttempt, gateway, conditional progress and completion |
| Reads and verified evidence | TurnSession reads, ReadOnlyLoop decides, ReplyAttempt checkpoints | sync_v1_checkpoint, summary, events and log in one transaction | Explicit retry and authorized progress endpoints |
| Dispatch and receipt | ModelGateway checks the actual handoff, ReplyStore reserves and receives once | context_v1 call rows and app metrics | Quota checks and usage UI |
| Draft | ReplyEvents starts and replaces a stream under the owner attempt | Memory only | Independent preview poll and ReplyDrafts |
| Final output | ReplyStore.completeReply inserts the assistant after its origin and copies the result into WorkItem | state, context_v1 trace and usage, terminal journal transaction | chatState, WorkspaceSync, title and refinement after success |
| Waiting and cancellation | TaskService, device revocation and startup recovery | WorkItem status, task sequence, retained waiting checkpoint | JobRunner and per-message desktop controls |
| Client projection | SyncService authorizes a consistent view, TaskLedger stores message references | WorkspaceSync confirms a cursor only after a full merge | Workspace, ChatView and progress rows |

A migration must identify legacy operations before dropping any discriminator. Only exact, unique input and answer relationships may lose redundant text. Ambiguous rows remain private, never enter the queue or supply replay evidence. Inspecting a workspace must not upgrade it. A failed upgrade leaves the old database usable.
