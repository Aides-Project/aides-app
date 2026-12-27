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
        // Subscribe before the first claim. Notifications carry no authority;
        // every wake still arbitrates the committed queue through the store.
        await store.observingWrites { writes in
            await self.run(writes, maintenance: maintenance)
        }
        running?.handle.cancel()
        await running?.handle.value
        await followUp.stop()
        started = false
    }

    private func run(_ writes: AsyncStream<Void>, maintenance: (@Sendable (ModelGateway) async throws -> Void)?) async {
        let (events, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = Task {
            for await _ in writes where running == nil { wake.yield(()) }
        }
        let timer = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(300))
                if running == nil { wake.yield(()) }
            }
        }
        var nextMaintenance = ContinuousClock.now
        wake.yield(())
        for await _ in events {
            if Task.isCancelled { break }
            do {
                if running == nil, let claim = try await store.claimQueuedReply() {
                    await followUp.interruptIdle()
                    let attempt = AgentRuntime(claim, gateway: gateway, notifications: notifications, registry: registry)
                    running = (claim.owner, Task {
                        let outcome = await attempt.run()
                        if outcome == .completed, !Task.isCancelled { await followUp.schedule(claim) }
                        // The final commit can precede release of the serial slot.
                        if running?.owner == claim.owner {
                            running = nil
                            wake.yield(())
                        }
                    })
                } else if running == nil, let maintenance, ContinuousClock.now >= nextMaintenance {
                    try await maintenance(gateway)
                    // Maintenance itself can write to the observed store.
                    nextMaintenance = ContinuousClock.now + .seconds(1)
                }
            } catch is CancellationError {
                break
            } catch {
                FileHandle.standardError.write(Data("Task queue could not update local state.\n".utf8))
                try? await Task.sleep(for: .seconds(3))
            }
        }
        wake.finish()
        timer.cancel()
        observer.cancel()
        await observer.value
        _ = await timer.result
    }

    func cancel(_ id: UUID) async {
        guard let running, running.owner.taskID == id else { return }
        running.handle.cancel()
        await notifications.end(running.owner, status: .cancelled)
    }
}
