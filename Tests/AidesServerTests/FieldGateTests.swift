#if DEBUG && !canImport(MLX)
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Observe one real admission and the existing menu path without dispatch.
/// Each call owns its capture. Never send questions, titles or handles to
/// the diagnostic sink. Based on the isolated fixture in FieldDenialTests.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct FieldGateTests {
    typealias Sample = FieldObservationTests.Replay
    private struct Capture: Sendable {
        var rule: ReadConditions?
        var ops: [ComponentContextRead] = []
        var ready: Bool?
    }

    private struct Report: Encodable {
        var stage: String
        var category: String
        var reason: String
        var frozenScope: String?
        var selected: Int?
        var available: Int?
        var offered: Int?
        var ready: Bool?
    }

    private static func inspect(_ sample: Sample) async throws -> Report {
        let q = sample.question
        let grants = try #require(sample.grants)
        let api = sample.route == "api"
        try #require(sample.proposal == nil)
        return try await RealComponentFixture.isolated(syntheticSubscription:!api,syntheticResponses:api) { f in
            let store = f.service.store
            let claim: ClaimedReply
            let sources: [RealComponentFixture.Enabled]
            do {
                (claim,sources,_) = try await SubagentFixture.submit(q,fixture:f,grants:grants,solo:true,
                    billing:api ? .openai : .subscription,noLookup:sample.noLookup == true)
            } catch let failure as SubagentFixture.AdmissionFailure {
                let end = await store.snapshot()
                try #require(end.context.calls.isEmpty && end.components.receipts.isEmpty)
                return Report(stage:failure.rawValue,category:"blocked",reason:"admission")
            }
            let id = claim.run.id
            let state = await store.snapshot()
            try #require(state.context.calls.isEmpty && state.agentReceipts(id).isEmpty)
            let pin = try #require(state.context.requests[id])
            let model = try #require(state.replyProfile(for:claim.run))
            let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
            try #require(base.currentMessage.text.utf8.elementsEqual(q.utf8))
            let chosen = Set(pin.selection?.approved ?? [])
            var report = Report(stage:"scope",category:"noGrant",reason:"lookupOff",
                                selected:chosen.count)
            guard let basis = pin.basis, !basis.blocksDiscovery, pin.selection?.lookup == true else { return report }
            try #require(Set(basis.selectedConnectors ?? []) == chosen)
            let capture = Mutex(Capture())
            let watch: @Sendable (UUID,ListReadProbe.Event) -> Void = { task,event in
                guard task == id else { return }
                switch event {
                case .catalog(let rule,let ops):
                    capture.withLock { $0 = .init(rule:rule,ops:ops) }
                case .menu(let rule,let ops,let ready):
                    capture.withLock { $0 = .init(rule:rule,ops:ops,ready:ready) }
                case .invoking,.returned: Issue.record("Unexpected read during diagnosis")
                default: break
                }
            }
            let stage: (String,String,String,Int?) = try await ListReadProbe.$observe.withValue(watch) {
                var turn = try await TurnSession(pin,latest:{ await store.snapshot() },work:claim.run,model:model,
                    registry:f.registry,base:base,componentStore:store,componentHost:f.service.host)
                guard turn.needsLookup else { return ("noPlan","bypassed","noPlanningStep",nil) }
                switch try turn.prepareLookup(model:model) {
                case .missingPrerequisite: return ("missing","hold","missingPrerequisite",nil)
                case .denied: return ("denied","unknown","unknownBarrier",nil)
                case .request(let plan):
                    let count = plan.input.blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }.count
                    return ("request","existing",count > 0 ? "readMenu" : "otherMenu",count)
                }
            }
            let result = capture.withLock { $0 }
            try #require(result.ops.allSatisfy { op in
                chosen.contains(op.binding.id) && sources.contains { $0.connector == op.binding.id } &&
                    op.explicit && !op.privateTurn && !op.mutatingAction && op.id == "list" &&
                    op.effects == "read" && op.revision != nil && op.binding.eligible
            })
            (report.stage,report.category,report.reason,report.offered) = stage
            report.available = result.ops.count
            report.ready = result.ready
            let end = await store.snapshot()
            try #require(end.context.calls.isEmpty && end.agentReceipts(id).isEmpty)
            return report
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FIELD_GATE"] == "synthetic"))
    func observe() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_FIELD_INPUT"])
        let rows = try JSONDecoder().decode([Sample].self,from:Data(contentsOf:URL(fileURLWithPath:path)))
        try #require((1...100).contains(rows.count))
        for (i,row) in rows.enumerated() {
            let report = try await Self.inspect(row)
            let data = try JSONEncoder().encode(report)
            print("field-gate \(i) \(data.base64EncodedString())")
        }
    }

    @Test func structuredGrantDoesNotChangeWithTheQuestion() async throws {
        let initial = try await Self.inspect(.init(question:"Is there a task titled Kite in Tasks?",
                                                   proposal:nil, grants:"tasks"))
        try #require(initial.offered == 1)
        for wording in ["Do not open Tasks.", "翻译「查询笔记」。", "What is this?", "暂停，等待授权。"] {
            let other = try await Self.inspect(.init(question:wording,proposal:nil,grants:"tasks"))
            #expect(other.available == initial.available && other.offered == initial.offered)
            #expect(other.ready == initial.ready)
        }
        let unselected = try await Self.inspect(.init(question:"Read all tasks.",proposal:nil,grants:"none",noLookup:true))
        #expect((unselected.offered ?? 0) == 0)
    }
}
#endif
