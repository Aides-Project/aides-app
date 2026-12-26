import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditContinuityTests {
    @Test func onlyMatchingVersionPinsJoinHistoryAcrossPlans() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, run) = try await f.editContext()

        func commit(_ input: ProjectEditInput) throws -> ProjectEditRecord {
            var record = try f.editPlan([input], gateway: gateway, state: state, run: run)
            let plan = record.plan
            let decision = ProjectEditDecision(id: plan.id, fingerprint: plan.fingerprint,
                                               sequence: plan.sequence, selected: [input.id])
            try gateway.decideEdits(decision, record: &record, device: f.peer, state: state)
            let permit = try gateway.dispatchEdit(input.id, record: &record, state: state)
            let result = try gateway.applyEdit(permit, state: state)
            try gateway.finishEdit(input.id, result: result, record: &record)
            try #require(result.status == .verified)
            return try AppJSON.decoder().decode(ProjectEditRecord.self, from: AppJSON.encoder().encode(record))
        }

        var first = try commit(.init(kind: .create, name: "draft.txt", text: "first\n"))
        // Foundation can encode a folder URL with or without a trailing
        // slash. The path, root identity and complete file version still match.
        let alternate = URL(fileURLWithPath: f.folder.path, isDirectory: false)
        let root = try ComponentFilePin.choose(alternate, directory: true)
        let output = try root.withParent { try root.child("draft.txt", at: $0) }
        first.results[first.plan.items[0].id] = .init(status: .verified, pin: output)
        let second = try commit(.init(kind: .move, name: "draft.txt", destination: "final.txt"))
        let third = try commit(.init(kind: .modify, name: "final.txt", text: "first\nsecond\n"))
        // A user replaces the file with byte-identical content. A name or
        // digest heuristic would wrongly merge the next edit into this chain.
        try Data("first\nsecond\n".utf8).write(to: f.folder.appending(path: "final.txt"), options: .atomic)
        let fourth = try commit(.init(kind: .modify, name: "final.txt", text: "first\nsecond"))
        let history = ProjectEditHistory.verified([first, second, third, fourth])
        let encoded = try AppJSON.encoder().encode(history)
        #expect(!String(decoding: encoded, as: UTF8.self).contains(f.folder.path))
        let restored = try AppJSON.decoder().decode(ProjectEditHistory.self, from: encoded)
        let chains = restored.chains
        try #require(chains.count == 2)
        #expect(chains[0].steps.map(\.planID) == [first.plan.id, second.plan.id, third.plan.id])
        #expect(chains[0].name == "final.txt")
        #expect(chains[0].additions == 2 && chains[0].deletions == 0)
        #expect(chains[1].steps.map(\.planID) == [fourth.plan.id])
        #expect(chains[1].additions == 1 && chains[1].deletions == 1)
        #expect(ProjectEditHistory(plans: history.plans).chains.count == 4)
        #expect(ProjectEditHistory.verified([first, third]).chains.count == 2)
    }
}
