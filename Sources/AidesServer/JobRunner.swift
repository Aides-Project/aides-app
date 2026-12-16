import AidesCore
import AidesExecution
import Foundation

/// Serial queue arbitration. A claim owns all per-reply state until its task exits.
actor JobRunner {
    private let store: StateStore<ServerState>
    private let gateway: ModelGateway
    private let registry: ComponentRegistry
    private let followUp: ReplyFollowUp
    nonisolated let notifications = ReplyNotifications()
    private var running: (owner: AttemptToken, handle: Task<Void, Never>)?
    private var started = false

    init(host: Host, store: StateStore<ServerState>, chatGPT: ChatGPTConnection, localModels: LocalModelLibrary,
         client: ModelClient = ModelClient(), registry: ComponentRegistry? = nil) {
        self.store = store
        gateway = ModelGateway(host: host, store: store, chatGPT: chatGPT, localModels: localModels, client: client)
        self.registry = registry ?? ComponentRegistry(workspace: host.directory)
        followUp = ReplyFollowUp(gateway: gateway, registry: self.registry)
    }

    func start(maintenance: (@Sendable (ModelGateway) async throws -> Void)? = nil) async {
        guard !started else { return }
        started = true
        var nextMaintenance = ContinuousClock.now
        while !Task.isCancelled {
            do {
                if running == nil, let claim = try await store.claimQueuedReply() {
                    await followUp.interruptIdle()
                    let attempt = AgentRuntime(claim, gateway: gateway, notifications: notifications, registry: registry)
                    running = (claim.owner, Task {
                        let outcome = await attempt.run()
                        if outcome == .completed, !Task.isCancelled { await followUp.schedule(claim) }
                        if running?.owner == claim.owner { running = nil }
                    })
                } else if running == nil, let maintenance, ContinuousClock.now >= nextMaintenance {
                    nextMaintenance = ContinuousClock.now + .seconds(1)
                    try await maintenance(gateway)
                }
                try await Task.sleep(for: .milliseconds(300))
            } catch is CancellationError {
                break
            } catch {
                FileHandle.standardError.write(Data("Task queue could not update local state.\n".utf8))
                try? await Task.sleep(for: .seconds(3))
            }
        }
        running?.handle.cancel()
        await running?.handle.value
        await followUp.stop()
        started = false
    }

    func cancel(_ id: UUID) async {
        guard let running, running.owner.taskID == id else { return }
        running.handle.cancel()
        await notifications.end(running.owner, status: .cancelled)
    }
}
