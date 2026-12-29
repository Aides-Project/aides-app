import AidesCore
import Foundation
import Testing

struct SubagentProgressTests {
    private let now = Date(timeIntervalSince1970: 1_760_000_000.75)

    @Test func concurrentSiblingsMayFinishOutOfOrder() throws {
        var jobs = [
            SubagentProgress(id: UUID(), ordinal: 1, local: false, source: .tasks),
            SubagentProgress(id: UUID(), ordinal: 2, local: false, source: .notes)
        ]
        jobs[0].start(at: now)
        jobs[1].start(at: now.addingTimeInterval(1))
        #expect(SubagentProgress.valid(jobs, status: .running))
        jobs[1].finish(.completed, at: now.addingTimeInterval(2))
        #expect(SubagentProgress.valid(jobs, status: .running))
        for status in [WorkStatus.waiting, .completed, .failed, .cancelled] {
            #expect(!SubagentProgress.valid(jobs, status: status))
        }
        let bytes = try AppJSON.encoder().encode(jobs)
        let restored = try AppJSON.decoder().decode([SubagentProgress].self, from: bytes)
        #expect(restored == jobs)
        jobs[0].finish(.timedOut, at: now.addingTimeInterval(3))
        #expect(SubagentProgress.valid(jobs, status: .completed))
        #expect(jobs.map(\.stage) == [.timedOut, .completed])
    }

    @Test func rejectsInvalidIdentityOrderAndTimestamps() throws {
        var first = SubagentProgress(id: UUID(), ordinal: 1, local: true, source: .document)
        let duplicate = SubagentProgress(id: first.id, ordinal: 2, local: true, source: .message)
        #expect(!SubagentProgress.valid([], status: .running))
        #expect(!SubagentProgress.valid([first, duplicate], status: .running))
        #expect(!SubagentProgress.valid([duplicate], status: .running))
        first.start(at: now)
        first.finish(.completed, at: now.addingTimeInterval(2))
        let bytes = try AppJSON.encoder().encode(first)
        var fields = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        fields["ended"] = "2000-01-01T00:00:00Z"
        let invalid = try AppJSON.decoder().decode(SubagentProgress.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(!SubagentProgress.valid([invalid], status: .completed))
    }

    @Test func onlyFollowUpCanReopenCompletedWork() {
        let id = UUID()
        var job = SubagentProgress(id: id, ordinal: 1, local: true, source: .message)
        job.finish(.completed, at: now)
        #expect(job.stage == .queued)
        job.start(at: now)
        job.finish(.completed, at: now.addingTimeInterval(1))
        let completed = job
        job.start(at: now.addingTimeInterval(2))
        job.finish(.failed, at: now.addingTimeInterval(3))
        #expect(job == completed)
        job.followUp()
        #expect(job.id == id && job.ordinal == 1 && job.round == 2)
        #expect(job.stage == .queued && job.started == nil && job.ended == nil)
        job.finish(.cancelled, at: now.addingTimeInterval(4))
        let stopped = job
        job.followUp()
        job.finish(.completed, at: now.addingTimeInterval(5))
        #expect(job == stopped && job.stage == .cancelled)
        #expect(SubagentProgress.valid([job], status: .cancelled))
    }

    @Test func oldProgressRemainsReadableAndDelegationRetainsItsRow() throws {
        let legacy = TaskProgress(workspaceID: UUID(), taskID: UUID(), chatID: UUID(),
                                  originMessageID: UUID(), attemptID: UUID(), sequence: 3,
                                  status: .completed, phase: .completed, verified: 0, missing: 0, date: now)
        let bytes = try AppJSON.encoder().encode(legacy)
        let fields = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(fields["subagents"] == nil)
        var item = try AppJSON.decoder().decode(TaskProgress.self, from: bytes)
        #expect(item.subagents == nil)
        #expect(!item.needsProgressRow(hasOperations: false))
        var job = SubagentProgress(id: UUID(), ordinal: 1, local: true, source: .component)
        job.start(at: now)
        job.finish(.completed, at: now)
        item.subagents = [job]
        let restored = try AppJSON.decoder().decode(TaskProgress.self, from: AppJSON.encoder().encode(item))
        #expect(restored == item)
        #expect(restored.needsProgressRow(hasOperations: false))
    }
}
