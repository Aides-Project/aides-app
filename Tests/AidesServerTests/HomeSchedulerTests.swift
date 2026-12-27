import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeSchedulerTests {
    @Test func timerRechecksWithoutAnyHomeRequestOrInterveningWrite() async throws {
        let f = try await ActionFixture(cloud: false, storageOnly: true)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        let service = f.service
        let before = await f.latest()
        let version = try #require(before.homeAgent?.entries.keys.first)
        let due = Date.now.addingTimeInterval(0.35)
        try await service.store.update {
            $0.homeAgent?.entries[version]?.read = true
            $0.homeAgent?.entries[version]?.snoozedUntil = due
            $0.revise()
        }
        let observer = Task { await service.homeCoordinator.start(service) }
        defer { observer.cancel() }
        let clock = ContinuousClock()
        let limit = clock.now + .seconds(5)
        while await f.latest().homeAgent?.entries[version]?.snoozedUntil != nil && clock.now < limit {
            try await Task.sleep(for: .milliseconds(25))
        }
        let after = await f.latest()
        #expect(after.homeAgent?.entries[version]?.read == false)
        #expect(after.app.revision == before.app.revision + 2)
        try await Task.sleep(for: .milliseconds(400))
        #expect(await f.latest().app.revision == after.app.revision)
        observer.cancel()
        await observer.value
    }

    @Test func onlyRunnableForegroundWorkDefersAHomeAssessment() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let parent = try await chat.submit("Prepare the agenda.")
        let state = await f.service.store.snapshot()
        let queue = ChatFollowUpRequest(workspaceID: parent.owner.workspaceID, chatID: parent.chatID,
            taskID: parent.run.id, originMessageID: parent.origin, attemptID: parent.owner.attemptID,
            requestID: UUID(), mode: .queue, text: "Then save a copy.",
            expectedRoute: try #require(ChatModelRoute(f.model, in: state.app)), approveCloud: false)
        _ = try await f.service.followUp(in: parent.chatID, input: queue, deviceID: f.peer)
        #expect(await f.service.store.snapshot().homeForegroundBusy)
        try await f.service.store.update { try $0.stopReply(parent, status: .waiting, reason: "needsInput") }
        let waiting = await f.service.store.snapshot()
        #expect(waiting.runs.last?.status == .queued && waiting.claimableReply == nil)
        #expect(!waiting.homeForegroundBusy)
        _ = try await f.service.cancelTask(parent.run.id, deviceID: f.owner)
        let ready = await f.service.store.snapshot()
        #expect(ready.claimableReply != nil && ready.homeForegroundBusy)
    }

    @Test func temporaryBackoffDoesNotBlockAReplacementModelOrExpiredVersion() {
        var retries = HomeBackoff()
        let first = UUID(), next = UUID()
        let now = Date.now
        retries.deferAttempt("v1", model: first, now: now, interrupted: false)
        #expect(retries.blocked(model: first, now: now).contains("v1"))
        #expect(!retries.blocked(model: next, now: now).contains("v1"))
        #expect(retries.blocked(model: first, now: now.addingTimeInterval(901)).isEmpty)
        retries.deferAttempt("v2", model: first, now: now, interrupted: true)
        #expect(retries.blocked(model: first, now: now).contains("v2"))
        retries.retain(["v2"], model: first)
        #expect(retries.blocked(model: first, now: now) == ["v2"])
        retries.retain([], model: first)
        #expect(retries.next(after: now) == nil)
    }
}
