import AidesCore
import Foundation

/// A single background slot belongs to the host, independent of window count.
/// Waiting uses a committed-write stream and one timer for the next deadline.
actor HomeCoordinator {
    private var running = false
    private var assessment: (token: UUID, work: HomeObservation, task: Task<Void, Never>)?
    private var timer: Task<Void, Never>?
    private var deadline: Date?
    private var attempted = Set<String>()

    func interrupt() {
        assessment?.task.cancel()
    }

    func start(_ service: AidesService) async {
        guard !running else { return }
        running = true
        defer { running = false }
        await service.store.observingWrites { writes in
            await self.observe(service, writes: writes)
        }
    }

    private func observe(_ service: AidesService, writes: AsyncStream<Void>) async {
        let (events, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = Task {
            for await _ in writes { wake.yield(()) }
        }
        wake.yield(())
        for await _ in events {
            if Task.isCancelled { break }
            var state = await service.store.snapshot()
            let now = Date.now
            if let due = state.homeAgent?.nextCheck, due <= now {
                do {
                    try await service.homeTick(now: now)
                    state = await service.store.snapshot()
                } catch {
                    schedule(now.addingTimeInterval(3), wake: wake)
                    continue
                }
            }
            schedule(state.homeAgent?.nextCheck, wake: wake)
            if let assessment {
                if !assessment.work.valid(in: state, now: .now) { assessment.task.cancel() }
                continue
            }
            guard let ledger = state.homeAgent, let model = HomeInference.profile(ledger.settings.modelID, in: state.app),
                  ledger.settings.suggestions, ledger.active(now), !ledger.entries.isEmpty else { continue }
            attempted.formIntersection(ledger.entries.keys)
            guard let work = HomeObservation.next(in: state, model: model, now: now, excluding: attempted) else { continue }
            let token = UUID()
            assessment = (token, work, Task(priority: .background) {
                // Coalesce bursts without deferring a known expiry or a foreground task.
                do {
                    try await Task.sleep(for: .milliseconds(350))
                    let result = try await service.homeInference.assess(model: model, evidence: work.item.evidence) {
                        guard await work.valid(in: service.store.snapshot(), now: .now) else { throw CancellationError() }
                    }
                    try Task.checkCancellation()
                    try await service.store.update { state in
                        try Task.checkCancellation()
                        guard work.valid(in: state, now: .now) else { throw CancellationError() }
                        state.homeAgent?.entries[work.item.version]?.assessedBy = model.id
                        state.homeAgent?.entries[work.item.version]?.suggested = result.suggest
                        state.revise()
                    }
                } catch is CancellationError {
                    // A changed source can be reconsidered only by its new version.
                } catch {
                    // No tight retry loop on a cold model, power restriction or timeout.
                    attempted.insert(work.item.version)
                }
                if assessment?.token == token { assessment = nil }
                wake.yield(())
            })
        }
        wake.finish()
        observer.cancel()
        timer?.cancel()
        timer = nil
        deadline = nil
        interrupt()
        await assessment?.task.value
        await observer.value
    }

    private func schedule(_ date: Date?, wake: AsyncStream<Void>.Continuation) {
        guard deadline != date else { return }
        timer?.cancel()
        deadline = date
        guard let date else { return }
        timer = Task {
            // ContinuousClock includes sleep. Recheck civil time when woken.
            do {
                while date > .now {
                    try await Task.sleep(for: .seconds(min(3600, max(0, date.timeIntervalSinceNow))))
                }
                try Task.checkCancellation()
                deadline = nil
                wake.yield(())
            } catch {}
        }
    }
}

private struct HomeObservation: Sendable {
    let device: UUID
    let item: HomeCandidate
    let model: ModelProfile

    static func next(in state: ServerState, model: ModelProfile, now: Date, excluding: Set<String>) -> Self? {
        guard let ledger = state.homeAgent, ledger.entries.contains(where: {
            !$0.value.read && !$0.value.dismissed && $0.value.assessedBy != model.id && !excluding.contains($0.key)
        }) else { return nil }
        for device in state.app.devices {
            for item in state.homeCandidates(for: device.id, now: now) where
                !item.evidence.isEmpty && !excluding.contains(item.version) {
                let work = Self(device: device.id, item: item, model: model)
                if work.valid(in: state, now: now) { return work }
            }
        }
        return nil
    }

    func valid(in state: ServerState, now: Date) -> Bool {
        guard let ledger = state.homeAgent, ledger.workspace == state.workspaceID,
              ledger.settings.suggestions, ledger.visible(item, now: now),
              let entry = ledger.entries[item.version], !entry.read, entry.assessedBy != model.id,
              let selected = HomeInference.profile(ledger.settings.modelID, in: state.app),
              selected.id == model.id, selected.model == model.model,
              !state.runs.contains(where: { $0.status == .queued || $0.status == .running }) else { return false }
        return state.homeCandidates(for: device, now: now).contains(item)
    }
}

extension AidesService {
    func homeTick(now: Date) async throws {
        guard let due = await store.snapshot().homeAgent?.nextCheck, due <= now else { return }
        try await store.update { state in
            guard let due = state.homeAgent?.nextCheck, due <= now else { return }
            state.revise()
            state.reconcileHome(now: now, force: true)
        }
    }
}
