import AidesCore
import Foundation

/// Reconcile reminders and expiry independently of open windows.
/// Waiting uses a committed-write stream and one timer for the next deadline.
actor HomeCoordinator {
    private var running = false
    private var timer: Task<Void, Never>?
    private var deadline: Date?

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
        }
        wake.finish()
        observer.cancel()
        timer?.cancel()
        timer = nil
        deadline = nil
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

extension AidesService {
    func homeTick(now: Date) async throws {
        guard let due = await store.snapshot().homeAgent?.nextCheck, due <= now else { return }
        try await store.commitHomeTick(now: now)
    }
}
