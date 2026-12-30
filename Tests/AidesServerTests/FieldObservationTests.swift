#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// No executor, model or component operation is started. Only the two
/// disposable signed list bindings of the existing fixture can be selected.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled &&
    ProcessInfo.processInfo.environment["AIDES_FIELD_OBSERVATION"] == "synthetic"))
struct FieldObservationTests {
    struct Replay: Decodable {
        let question: String
        let proposal: [String:String]?
        var grants: String? = nil
        var noLookup: Bool? = nil
        var route: String? = nil
    }

    /// Report only structured menu availability, without dispatching the proposal.
    @discardableResult
    static func inspect(_ sample: Replay, index: Int, grants: String = "both", noLookup: Bool = false) async throws -> Bool {
        let q = sample.question
        let api = sample.route == "api"
        return try await RealComponentFixture.isolated(syntheticSubscription:!api, syntheticResponses:api) { f in
            let store = f.service.store
            let admission: (ClaimedReply,[RealComponentFixture.Enabled],ServerState)
            do { admission = try await SubagentFixture.submit(q,fixture:f,grants:grants,solo:true,
                billing:api ? .openai : .subscription,noLookup:noLookup) }
            catch is SubagentFixture.AdmissionFailure {
                let state = await store.snapshot()
                try #require(state.runs.isEmpty && state.context.calls.isEmpty)
                print("field-observe n=\(index) preflight=blocked frames=0 receipts=0")
                return false
            }
            let (claim,sources,_) = admission
            let latest: @Sendable () async -> ServerState = { await store.snapshot() }
            let state = await latest()
            let model = try #require(state.replyProfile(for:claim.run))
            let request = try #require(state.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
            var turn = try await TurnSession(request,latest:latest,work:claim.run,model:model,registry:f.registry,
                base:base,componentStore:store,componentHost:f.service.host)
            if turn.needsLookup { _ = try turn.prepareLookup(model:model) }
            let offered = turn.offers.filter { $0.op == "read_operation" }
            let suggestion = sample.proposal ?? [:]
            let owner = sources.first { $0.package.rawValue == suggestion["table"] }
            let matched = turn.catalog.operations.contains { op in
                op.binding.id == owner?.connector && ReadConditions(request).permits(op) &&
                    op.listFieldNames.contains(suggestion["field"] ?? "") &&
                    offered.contains { $0.handle.hasPrefix(op.handle + "-") }
            }
            let end = await latest()
            try #require(end.context.calls.isEmpty && end.agentReceipts(claim.run.id).isEmpty)
            print("field-observe n=\(index) offered=\(offered.count) matches=\(matched) frames=0 receipts=0")
            return matched
        }
    }

    @Test func aLiteralOccurrenceCannotSelectAListOrGrantLookup() async throws {
        let title = "Kite"
        let ask = "What is the status of the task named Kite in Tasks?"
        let candidate = ["action":"suggest", "table":"tasks", "title":title, "field":"status",
                         "sourceQuote":"Tasks", "fieldQuote":"status"]
        let base = Replay(question:ask,proposal:candidate)
        let same = try await Self.inspect(base,index:-1)
        #expect(same)
        let other = try await Self.inspect(base,index:-2,grants:"notes")
        #expect(!other)
        let disabled = try await Self.inspect(base,index:-3,grants:"none",noLookup:true)
        #expect(!disabled)
        for (index,q) in [
            "Translate this sentence into French: “" + ask + "”",
            ask + " Actually do not look up Tasks or any other source.",
            "Do not check Kite. What is the status of the task named Pine in Tasks?",
            "There are two Tasks lists. What is the status of Kite? Wait for me to select the list."
        ].enumerated() {
            let result = try await Self.inspect(Replay(question:q,proposal:candidate),index:-4-index)
            #expect(result)
        }
    }

    @Test func firstPlanOnly() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_FIELD_INPUT"])
        let bytes = try Data(contentsOf:URL(fileURLWithPath:path))
        try #require(bytes.count <= 150_000)
        let rows = try JSONDecoder().decode([Replay].self,from:bytes)
        try #require((1...100).contains(rows.count))
        for (index,row) in rows.enumerated() { try await Self.inspect(row,index:index, grants:row.grants ?? "both", noLookup:row.noLookup ?? false) }
    }
}
#endif
