@testable import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct GroupH04pumpMonitorTests {
    @Test(.timeLimit(.minutes(1)))
    func idleWorkspaceAndObserverShutdown() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try await AidesService(host: Host(environment: ["AIDES_DATA_DIR": directory.path]))
        await service.store.beginMeasuringWrites()
        let monitor = Task { await service.monitorBotChannels() }
        defer { monitor.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while await service.store.observerCount == 0 {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        // No installed or bound bot. Initial prune must not rewrite state.
        try await Task.sleep(for: .milliseconds(200))
        #expect(await service.store.measuredWrites?.commits == 0)
        try await service.store.update { $0.revise() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await service.store.measuredWrites?.commits == 1)
        monitor.cancel()
        await monitor.value
        #expect(await service.store.observerCount == 0)
    }
}
