@testable import AidesCore
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct ReplyWakeTests {
    // Synchronize on observable state. No machine-specific latency threshold.
    private func waitUntil(_ ready: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await ready()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func idleMaintenanceDoesNotWriteOrResubscribeOnEveryTick() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let ticks = Mutex(0)
        await store.beginMeasuringWrites()
        let worker = Task {
            await f.service.jobs.start { _ in
                if ticks.withLock({ $0 += 1; return $0 }) == 1 {
                    try await store.update { _ in }
                }
            }
        }
        defer { worker.cancel() }
        try await waitUntil { ticks.withLock { $0 >= 2 } }
        #expect(await store.observerCount == 1)
        #expect(await store.measuredWrites?.commits == 1)
        worker.cancel()
        await worker.value
        #expect(await store.observerCount == 0)
    }

    @Test func queuedRepliesStayBlockedAfterRestartThenRunOnceInOrder() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let parent = try await ContinuityConversation(fixture: f).submit("Draft a title.")
        let first = try await f.sendFollowUp(to: parent, mode: .queue, "Write a short caption.")
        let second = try await f.sendFollowUp(to: parent, mode: .queue, "Write a last line.")
        let ids = [try #require(first.queuedTaskID), try #require(second.queuedTaskID)]
        let service = try await AidesService(host: f.service.host)
        let worker = Task { await service.jobs.start() }
        defer { worker.cancel() }
        try await waitUntil { await service.store.observerCount == 1 }
        try await service.store.update { _ in }
        let paused = await service.store.snapshot()
        #expect(paused.runs.map(\.status) == [.waiting, .queued, .queued])
        #expect(paused.context.calls.isEmpty)
        _ = try await service.cancelTask(parent.run.id, deviceID: f.owner)
        try await waitUntil { await service.store.snapshot().runs.last?.status == .completed }
        worker.cancel()
        await worker.value
        #expect(await service.store.observerCount == 0)
        let state = await service.store.snapshot()
        #expect(state.runs.map(\.status) == [.cancelled, .completed, .completed])
        #expect(state.app.chats.first?.messages.filter { $0.role == .assistant }.map(\.id) == ids)
        #expect(state.context.calls.count == 2)
        #expect(Set(state.context.calls.values.map(\.taskID)) == Set(ids))
    }

    @Test func onlyVisibleOutputWakesPairedWaitersAndDisconnectReleasesOne() async throws {
        let notifications = ReplyNotifications()
        let owner = AttemptToken(workspaceID: UUID(), taskID: UUID(), attemptID: UUID())
        let stale = AttemptToken(workspaceID: owner.workspaceID, taskID: owner.taskID, attemptID: UUID())
        let requests = (0..<3).map { _ in Task { try await notifications.preview(after: nil, byteCount: 0) } }
        defer { requests.forEach { $0.cancel() } }
        try await waitUntil { await notifications.waitingForFirstText == 3 }
        requests[0].cancel()
        await #expect(throws: CancellationError.self) { try await requests[0].value }
        #expect(await notifications.waitingForFirstText == 2)
        await notifications.begin(owner, chatID: UUID(), origin: UUID())
        let hidden = try await notifications.openStream(owner, previewsText: false)
        #expect(await notifications.append("Private", owner: owner, stream: hidden) == false)
        let stream = try await notifications.openStream(owner)
        #expect(await notifications.append("Old owner", owner: stale, stream: stream) == false)
        #expect(await notifications.append("Old stream", owner: owner, stream: hidden) == false)
        #expect(await notifications.append("AIDES-PRES", owner: owner, stream: stream) == false)
        #expect(await notifications.waitingForFirstText == 2)
        let retry = try await notifications.openStream(owner)
        #expect(await notifications.append("First visible line", owner: owner, stream: retry))
        #expect(await notifications.waitingForFirstText == 0)
        for request in requests.dropFirst() {
            let result = try await request.value
            #expect(result.preview?.attemptID == retry)
            #expect(result.preview?.text == "First visible line")
        }
        let replacement = try await notifications.openStream(owner)
        let pending = Task { try await notifications.preview(after: replacement, byteCount: 0) }
        defer { pending.cancel() }
        try await waitUntil { await notifications.waitingForFirstText == 1 }
        await notifications.end(owner, status: .cancelled)
        #expect(try await pending.value.preview == nil)
        #expect(await notifications.waitingForFirstText == 0)
    }
}
