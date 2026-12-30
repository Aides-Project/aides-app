#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import Synchronization

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct ListDeliveryTests {
    enum Example: CaseIterable, Sendable {
        case key, record, field, attributed, presence
        var question: String {
            switch self {
            case .key: "In Tasks, find T42 and tell me its title."
            case .record: "Workshop 里有篇 Aides Notes 笔记叫「Kite」。请只打开这篇，把正文原样抄给我。"
            case .attributed: "What is the priority of the task named Kite?"
            case .field: "在 Workshop 的 Aides Tasks 里查标题为「Kite」的任务，告诉我优先级。"
            case .presence: "Check whether the exact title Kite appears in both Tasks and Notes. No helpers."
            }
        }
        var owners: [Flagship.Package] {
            switch self {
            case .key, .field, .attributed: [.tasks]
            case .record: [.notes]
            case .presence: [.tasks,.notes]
            }
        }

    }

    // Older hosts could read the same unique match at three limits.
    // Recreate those real receipts from independent sessions on one claim.
    // On recovery they are three citations of one result, not three matches.
    @Test func repeatedLegacyReceiptsKeepTheirOriginalCitations() async throws {
        try await RealComponentFixture.isolated(syntheticSubscription:true) { f in
            let (claim,_,_) = try await SubagentFixture.submit(Example.attributed.question,fixture:f,grants:"tasks",solo:true)
            let store = f.service.store
            let latest: @Sendable () async -> ServerState = { await store.snapshot() }
            let state = await latest()
            let model = try #require(state.replyProfile(for:claim.run))
            let request = try #require(state.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
            func open(_ recovering: Bool) async throws -> TurnSession {
                try await TurnSession(request,latest:latest,work:claim.run,model:model,registry:f.registry,
                    base:base,recovering:recovering,componentStore:store,componentHost:f.service.host)
            }
            var reads = [VerifiedEvidence.Read]()
            var uses = Set<SourceUse>()
            for limit in [1,10,50] {
                var turn = try await open(false)
                _ = try turn.prepareLookup(model:model)
                let offer = try #require(turn.offers.first { $0.op == "read_operation" })
                let args: [String:CJ] = ["filter":.object(["title":.string("Kite")]),"limit":.int(limit)]
                _ = try await turn.evaluate(RealComponentFixture.proposal(offer.handle,args,column:"priority"),latest:latest)
                reads += try turn.evidence().checked(for:request).operations
                uses.formUnion(turn.consulted)
            }
            let checkpoint = try VerifiedEvidence(request,consulted:uses,operations:reads)
            var turn = try await open(true)
            try await turn.restore(checkpoint, latest:latest)
            #expect(turn.fittedReads?.reads.count == 3)
            let input = try turn.plan(.reply,model:model).input
            let references = input.blocks.filter { $0.kind == .reference }
            #expect(Set(references.map(\.citation)).count == 3)
            for ref in references {
                let page = try AppJSON.decoder().decode(Flagship.Page.self,from:Data(ref.text.utf8))
                #expect(page.items == [.object(["priority":.string("high")])])
            }
            #expect(await latest().agentReceipts(claim.run.id).count == 3)
        }
    }

    @Test(arguments: [Example.field, .key, .attributed])
    func resumeUsesTheSameVerifiedOutput(_ sample: Example) async throws {
        try await RealComponentFixture.isolated(syntheticSubscription:true) { f in
            let (claim,sources,_) = try await SubagentFixture.submit(sample.question,fixture:f,grants:"tasks",solo:true)
            let store = f.service.store
            let latest: @Sendable () async -> ServerState = { await store.snapshot() }
            let state = await latest()
            let model = try #require(state.replyProfile(for:claim.run))
            let request = try #require(state.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
            func open(_ recovering: Bool) async throws -> TurnSession {
                try await TurnSession(request,latest:latest,work:claim.run,model:model,registry:f.registry,
                    base:base,recovering:recovering,componentStore:store,componentHost:f.service.host)
            }
            var turn = try await open(false)
            _ = try turn.prepareLookup(model:model)
            let offer = try #require(turn.offers.first { $0.op == "read_operation" })
            var args: [String:CJ] = sample == .key ? ["ids":.array([.string("T42")])] :
                ["filter":.object(["title":.string("Kite")])]
            args["limit"] = .int(1)
            let column = sample == .key ? "title" : "priority"
            _ = try await turn.evaluate(RealComponentFixture.proposal(offer.handle,args,column:column),latest:latest)
            let bytes = try AppJSON.encoder().encode(turn.evidence())
            let saved = try AppJSON.decoder().decode(VerifiedEvidence.self,from:bytes)
            let original = try turn.plan(.reply,model:model).input.blocks.filter { $0.kind == .reference }
            var restored = try await open(true)
            try await restored.restore(saved, latest:latest)
            let reply = try restored.plan(.reply,model:model).input.blocks.filter { $0.kind == .reference }
            #expect(reply == original && reply.count == 1)
            let rows = await latest().agentReceipts(claim.run.id)
            let text = try #require(rows.first?.1["preview"]?.text)
            let page = try AppJSON.decoder().decode(Flagship.Page.self,from:Data(text.utf8))
            #expect(reply.first?.text == text)
            #expect(page.items == [.object([column:.string(sample == .key ? "Cedar" : "high")])])
            let binding = try #require(sources.first { $0.package == .tasks })
            var pending = try await open(true)
            try await f.manage("remove",["binding":.id(binding.connector)])
            await #expect(throws:(any Error).self) { try await pending.restore(saved,latest:latest) }
            #expect(await latest().agentReceipts(claim.run.id).count == 1)
        }
    }

    @Test(arguments: Example.allCases,[false,true])
    func parentAndChildUseOneSelection(_ example: Example, solo: Bool) async throws {
        let grants = example.owners.count == 2 ? "both" : example.owners[0].rawValue
        let column = example == .key || example == .presence ? "title" : example == .record ? "body" : "priority"
        let columns = Dictionary(uniqueKeysWithValues: example.owners.map { ($0,column) })
        let check = ColumnChecks(columns,grants:Set(example.owners),solo:solo,
                                 names:example == .key ? [.tasks:"Cedar"] : [:])
        let result = try await SubagentFixture.run(example.question,grants:grants,solo:solo) {
            try await check.receive($0)
        }
        #expect(result.status == .completed && result.answer == "Reviewed.")
        #expect(result.receipts.map(\.package).sorted() == example.owners.map(\.rawValue).sorted())
        #expect(result.calls.contains { $0.subagent != nil } == !solo)
        let state = result.snapshot
        let task = result.taskID
        #expect(state.context.pendingChatCards[task] == nil)
        #expect(state.agentReceipts(task).isEmpty && state.context.chatCards[task]?.isEmpty != false)
        let trace = try #require(state.context.traces[task])
        #expect(trace.sources.filter { $0.location.position.hasPrefix("operation/") }.count == example.owners.count)
    }
}
#endif
