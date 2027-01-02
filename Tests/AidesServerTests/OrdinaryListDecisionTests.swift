import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OrdinaryListDecisionTests {
    // All three turns offer the same operation. Only the model's explicit
    // decision, never the words in the user message, can open a table.
    @Test func pairedReaderCanStopOrRequestEvidence() async throws {
        let text = "Find the note for East in Harbor Index."
        let questions = [text, "Translate this into French: " + text, "Without looking anything up, rephrase: " + text]
        var firstMenu: String?
        for question in questions {
            let f = try await OperationFixture()
            defer { f.cleanup() }
            let binding = RecordBindingTests()
            var (turn, claim) = try await binding.prepare(f, question, ordinary: true)
            let store = f.service.store
            let latest: @Sendable () async -> ServerState = { await store.snapshot() }
            let devices = try #require(turn.request.deviceTurn)
            #expect(devices.origin == f.peer && devices.host != f.peer)
            guard case .request(let plan) = try turn.prepareLookup(model: f.model) else {
                Issue.record("Missing paired lookup menu")
                return
            }
            let read = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Harbor") })
            let frame = try plan.input.reviewableText()
            #expect(frame.contains(read.handle) && frame.contains("Physical relationship unknown"))
            #expect(!frame.contains("Harbor-old") && !frame.contains("Studio-old"))
            let rules = turn.lookupFormat
            #expect(plan.input.applicationInstructions.contains(rules))
            #expect(rules.contains("The host checks each listed read_operation."))
            #expect(rules.contains("Device location does not determine table access."))
            #expect(rules.contains("No table has been read in this turn. Only returned cells prove values."))
            if let firstMenu { #expect(firstMenu == rules) } else { firstMenu = rules }
            #expect(turn.checked.isEmpty && !turn.declinedListLookup)
            #expect((await latest()).agentReceipts(claim.run.id).isEmpty)

            if question == text {
                let input = #"{"filter":{"title":"East"},"limit":1}"#
                _ = try await turn.evaluate(binding.read(read.handle, input, column: "note"), latest: latest)
            }
            let stopped = try await turn.evaluate(#"{"action":"answer"}"#, latest: latest)
            let result = try turn.plan(.reply, model: f.model)
            let receipts = (await latest()).agentReceipts(claim.run.id)
            #expect(stopped.answer)
            if question == text {
                #expect(receipts.count == 1 && !turn.declinedListLookup)
                #expect(result.includesCheckedList)
                #expect(result.input.blocks.contains { $0.kind == .reference && $0.text.contains("Harbor-old") })
            } else {
                #expect(receipts.isEmpty && turn.declinedListLookup)
                #expect(!result.includesCheckedList && turn.checked.isEmpty)
            }
        }
    }
}
