import AidesCore
import Foundation
import Testing

struct AnalysisWorkerProgressTests {
    @Test func firstSnapshotAndImmutableTransitions() throws {
        let first = AnalysisWorkerProgress(ordinal: 1, assignment: .tableReview)
        let second = AnalysisWorkerProgress(ordinal: 2, assignment: .textReview)
        let pending = [first, second]
        let accepts = AnalysisWorkerProgress.advances
        #expect(accepts(pending, nil, .searching))
        #expect(!accepts(pending, pending, .searching))
        #expect(!accepts([], nil, .searching))
        #expect(!accepts([first, first], nil, .searching))
        #expect(!accepts([second, first], nil, .searching))
        let now = Date(timeIntervalSince1970: 1_760_000_000.75)
        var active = pending
        active[0].start(at: now)
        #expect(!accepts(active, nil, .searching))
        #expect(accepts(active, pending, .searching))
        let readback = try AppJSON.decoder().decode([AnalysisWorkerProgress].self, from: AppJSON.encoder().encode(active))
        #expect(active == readback)
        var completed = active
        completed[0].finish(.completed, at: now.addingTimeInterval(2))
        #expect(accepts(completed, readback, .verified))
        #expect(!accepts(completed, readback, .ready))
        #expect(!accepts(completed, pending, .verified))
        #expect(!accepts(active, completed, .searching))
        var invalid = active
        invalid[1].start(at: now)
        #expect(!accepts(invalid, active, .searching))
        var replaced = pending
        replaced[0] = AnalysisWorkerProgress(ordinal: 1)
        replaced[0].start(at: now)
        #expect(!accepts(replaced, pending, .searching))
        var running = completed
        running[1].start(at: now.addingTimeInterval(3))
        #expect(accepts(running, completed, .searching))
        for stage in [AnalysisWorkerProgress.Stage.failed, .timedOut, .completed] {
            var terminal = running
            terminal[1].finish(stage, at: now.addingTimeInterval(4))
            #expect(accepts(terminal, running, stage == .completed ? .ready : .gap))
            #expect(!accepts(terminal, terminal, .gap))
            #expect(AnalysisWorkerProgress.valid(terminal, status: .completed))
        }
        var cancelled = running
        cancelled[1].finish(.cancelled, at: now.addingTimeInterval(3))
        #expect(AnalysisWorkerProgress.valid(cancelled, status: .waiting))
        #expect(!AnalysisWorkerProgress.valid(cancelled, status: .completed))
        #expect(!AnalysisWorkerProgress.valid(running, status: .failed))
    }

    @Test func oldTwoWorkerJournalDecodesWithoutNewRoles() throws {
        let bytes = try JSONSerialization.data(withJSONObject: (1...2).map { ordinal -> [String: Any] in
            ["id": UUID().uuidString, "ordinal": ordinal, "stage": "queued"]
        })
        let old = try AppJSON.decoder().decode([AnalysisWorkerProgress].self, from: bytes)
        #expect(old.allSatisfy { $0.assignment == nil })
        #expect(AnalysisWorkerProgress.valid(old, status: .running))
        #expect(!AnalysisWorkerProgress.valid([old[0]], status: .running))
        #expect(!AnalysisWorkerProgress.advances(old, from: nil, phase: .searching))
    }
}
