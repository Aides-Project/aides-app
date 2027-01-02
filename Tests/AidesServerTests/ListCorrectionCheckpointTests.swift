#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct ListCorrectionCheckpointTests {
    @Test(arguments: [false, true])
    func rebuildingFromAStoredGapDoesNotRegenerateAProposal(_ malformed: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (_, claim) = try await RecordBindingTests().prepare(f, "Check North in Harbor Index.", ordinary: true)
        let store = f.service.store
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
            localModels: f.service.localModels, client: ModelClient(
                exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { _, _ in throw ModelExecutionError.unavailable }))
        let registry = ContinuityConversation(fixture: f).registry
        let preparation = TurnPreparation(claim: claim, gateway: gateway, registry: registry, clock: .init(), useLoop: true)
        let frames = Mutex(0)
        // Only the first proposal arrives. The provider goes away before the
        // correction comes back. Neither frame has reached the read gateway.
        do {
            _ = try await ModelClient.$stubReceiver.withValue({ request in
                let n = frames.withLock { $0 += 1; return $0 }
                guard n == 1 else { throw ModelExecutionError.rateLimited }
                let offers = request.context.blocks.flatMap { $0.offers ?? [] }
                let handle = try #require(offers.first { $0.op == "read_operation" }?.handle)
                let raw = malformed ? #"{"requests":[{"op":"rejected-fragment"}"# :
                    #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"filter":{"title":"North"},"column":"note"}}]}"#
                return ModelOutput(text: raw, inputTokens: 25, outputTokens: 8)
            }) {
                try await preparation.prepare(f.model, state: await store.snapshot())
            }
            Issue.record("A blocked planner must not produce a successful correction.")
        } catch ModelExecutionError.rateLimited {}
        #expect(frames.withLock { $0 } == 2)
        let checkpoint = try await store.inspect { state, tx in
            try TaskLedger(tx).resumeCheckpoint(claim, in: state)
        }
        let saved = try #require(checkpoint)
        #expect(saved.decision?.listFeedback == .pending)
        let encoded = String(decoding: try AppJSON.encoder().encode(saved), as: UTF8.self)
        #expect(!encoded.contains("rejected-fragment") && !encoded.contains("North"))
        let before = await store.snapshot()
        #expect(before.agentReceipts(claim.run.id).isEmpty)
        // Reconstruct from the real SQLite checkpoint using the same owner.
        // No request is reconstructed. The planner chooses again from a fresh
        // menu and can finish without issuing a read.
        let rebuilt = TurnPreparation(claim: claim, gateway: gateway, registry: registry, clock: .init(), useLoop: true)
        let answer = try await ModelClient.$stubReceiver.withValue({ request in
            let n = frames.withLock { $0 += 1; return $0 }
            try #require(n == 3)
            let wire = try request.context.reviewableText()
            #expect(wire.contains("Lookup rejected") && !wire.contains("rejected-fragment"))
            #expect(request.context.blocks.contains { $0.offers?.contains { $0.op == "read_operation" } == true })
            return ModelOutput(text: #"{"action":"answer"}"#, inputTokens: 11, outputTokens: 5)
        }) {
            try await rebuilt.prepare(f.model, state: before)
        }
        #expect(answer.purpose == .reply && answer.fittedReads == nil)
        #expect(!answer.input.blocks.contains { $0.kind == .reference })
        let after = await store.snapshot()
        #expect(frames.withLock { $0 } == 3)
        #expect(Set(before.context.calls.keys).isSubset(of: Set(after.context.calls.keys)))
        #expect(after.context.calls.count == before.context.calls.count + 1)
        #expect(after.agentReceipts(claim.run.id).isEmpty)
        let next = try await store.inspect { state, tx in
            try TaskLedger(tx).resumeCheckpoint(claim, in: state)
        }
        #expect(next?.attempt == saved.attempt)
        #expect(next?.step == saved.step + 1)
    }
}
#endif
