import AidesCore
import AidesExecution
import Foundation

/// One foreground worker. A suspended approval retains its live attempt and
/// private terminal, but an unrelated chat may use the foreground slot.
actor JobRunner {
    @TaskLocal static var current: JobRunner?

    private let store: StateStore<ServerState>
    private let gateway: ModelGateway
    private let registry: ComponentRegistry
    private let followUp: ReplyFollowUp
    nonisolated let notifications = ReplyNotifications()
    private typealias Worker = (owner: AttemptToken, chat: UUID, origin: UUID, handle: Task<Void, Never>)
    private var running: Worker?
    private var research: Worker?
    private var parked: [AttemptToken: Worker] = [:]
    private var ready: [(owner: AttemptToken, permit: AsyncStream<Void>.Continuation)] = []
    private var wakeQueue: AsyncStream<Void>.Continuation?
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
        let workers = [running, research].compactMap { $0 } + Array(parked.values)
        for worker in workers { worker.handle.cancel() }
        for worker in workers { await worker.handle.value }
        await followUp.stop()
        started = false
    }

    /// Only an ordinary, durably registered review can release the slot.
    /// A legacy one-turn grant has no such checkpoint and stays serialized.
    func parkForReview(_ owner: AttemptToken) async throws {
        try Task.checkCancellation()
        let state = await store.snapshot()
        guard let worker = running, worker.owner == owner, state.workspaceID == owner.workspaceID,
              state.attemptID(for: owner.taskID) == owner.attemptID,
              let run = state.runs.first(where: { $0.id == owner.taskID && $0.status == .running })
        else { throw ObsoleteAttempt() }
        guard let review = run.hostReview, review.status == .pending,
              review.attempt == owner.attemptID else { return }
        // ReplyNotifications owns exactly one preview. Release it before the
        // next worker can call begin. The durable run remains running.
        await notifications.end(owner, status: .waiting)
        try Task.checkCancellation()
        parked[owner] = worker
        running = nil
        wakeQueue?.yield(())
    }

    func renewExpiredApproval(_ prompt: AgentActionPrompt, owner: AttemptToken, elapsed: Bool) async throws -> Bool {
        try Task.checkCancellation()
        guard running?.owner == owner else { throw ObsoleteAttempt() }
        let state = await store.snapshot()
        guard let review = state.runs.first(where: { $0.id == owner.taskID })?.hostReview,
              review.id == prompt.id else { throw ObsoleteAttempt() }
        guard elapsed || review.expires <= AgentActionReviews.wallNow else { return false }
        try await store.update { state in
            try state.renewExpiredApproval(prompt, owner: owner, elapsed: elapsed)
        }
        return true
    }

    /// Acceptance of a decision does not confer execution rights. Rejoin in
    /// readiness order, then have the caller validate policy again. Cancelling
    /// the worker also wakes its stream during revocation and server shutdown.
    func resumeAfterReview(_ owner: AttemptToken) async throws {
        try Task.checkCancellation()
        if running?.owner == owner { return }
        guard let worker = parked[owner], let wakeQueue else { throw CancellationError() }
        let (admission, permit) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        ready.append((owner, permit))
        defer {
            ready.removeAll { $0.owner == owner }
            permit.finish()
        }
        wakeQueue.yield(())
        for await _ in admission { break }
        try Task.checkCancellation()
        guard running?.owner == owner else { throw ObsoleteAttempt() }
        await notifications.begin(owner, chatID: worker.chat, origin: worker.origin)
        try Task.checkCancellation()
    }

    private func run(_ writes: AsyncStream<Void>, maintenance: (@Sendable (ModelGateway) async throws -> Void)?) async {
        let (events, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wakeQueue = wake
        let observer = Task {
            for await _ in writes where running == nil { wake.yield(()) }
        }
        let timer = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(300))
                if running == nil && research == nil { wake.yield(()) }
            }
        }
        var nextMaintenance = ContinuousClock.now
        wake.yield(())
        for await _ in events {
            if Task.isCancelled { break }
            do {
                guard running == nil else { continue }
                if !ready.isEmpty {
                    // A research job may have started during the review. As
                    // with a fresh claim, only borrow its remote wait time.
                    if let owner = research?.owner {
                        let state = await store.snapshot()
                        guard !Task.isCancelled, !ready.isEmpty,
                              state.attemptID(for: owner.taskID) == owner.attemptID,
                              state.researchDelivery(owner.taskID).pending,
                              !state.context.calls.values.contains(where: {
                                  $0.taskID == owner.taskID && $0.attemptID == owner.attemptID &&
                                      $0.purpose == .review && $0.dispatchedAt != nil && $0.receivedAt == nil
                              }) else { continue }
                    }
                    let next = ready.removeFirst()
                    running = parked.removeValue(forKey: next.owner)
                    next.permit.yield(())
                } else if let claim = try await store.claimQueuedReply(alongside: research?.owner, parked: Set(parked.keys)) {
                    // Research never publishes partial text or takes ownership
                    // of an ordinary chat's preview, edits or cancellation.
                    let stream = claim.isHomeResearch ? ReplyNotifications() : notifications
                    let attempt = AgentRuntime(claim, gateway: gateway, notifications: stream, registry: registry)
                    let handle = Task {
                        let outcome = await Self.$current.withValue(self) { await attempt.run() }
                        if outcome == .completed, !Task.isCancelled { await followUp.schedule(claim) }
                        if running?.owner == claim.owner { running = nil }
                        if research?.owner == claim.owner { research = nil }
                        parked[claim.owner] = nil
                        wake.yield(())
                    }
                    let worker: Worker = (claim.owner, claim.chatID, claim.origin, handle)
                    if claim.isHomeResearch { research = worker }
                    else { running = worker }
                } else if research == nil, parked.isEmpty, let maintenance, ContinuousClock.now >= nextMaintenance {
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
        wakeQueue = nil
        wake.finish()
        timer.cancel()
        observer.cancel()
        await observer.value
        _ = await timer.result
    }

    func cancel(_ id: UUID) async {
        if let parkedWorker = parked.values.first(where: { $0.owner.taskID == id }) {
            parkedWorker.handle.cancel()
        }
        if let research, research.owner.taskID == id {
            research.handle.cancel()
            return
        }
        guard let running, running.owner.taskID == id else { return }
        running.handle.cancel()
        await notifications.end(running.owner, status: .cancelled)
    }
}

#if DEBUG
extension JobRunner {
    func awaitingForeground(_ owner: AttemptToken) -> Bool {
        ready.contains { $0.owner == owner }
    }
}
#endif
