import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Synthetic, pre-authorized bindings. Nothing is selected by the message.
struct OrdinaryAreaToolTests {
    private func install(_ f: OperationFixture, sibling: String? = nil) async throws {
        try await AgentScaleTests().install(1, enabled: 1, perPackage: 1, on: f,
            guidance: "Guide marker ZV14", paged: true, titled: true)
        try await f.service.store.update { state in
            let source = try #require(state.bindings?.first { $0.kind == .connector })
            let guide = try #require(state.bindings?.first { $0.kind == .skill })
            let set = try #require(state.components.settings[source.id]?["dataset"]?.uuid)
            let schema = try #require(state.components.datasets[set])
            var method = guide
            method.manual = true
            try state.bind(method)
            let examples: [(String?, String)] = [("Mint", "VP38"), (sibling, "KR74")]
            for (index, pair) in examples.enumerated() {
                let (label, value) = pair
                guard let label else { continue }
                var binding = index == 0 ? source :
                    ComponentBinding(area: source.area, component: source.component, kind: .connector, entry: source.entry)
                binding.manual = true
                try state.bind(binding)
                var data = ComponentDataset(area: source.area, name: "Undisclosed-" + value,
                    definition: schema.definition, manager: schema.manager)
                data.records["rows"] = [.object(["id": .string("private-" + value), "title": .string(value)])]
                state.components.datasets[data.id] = data
                state.components.settings[binding.id] = .object(["name": .string(label), "dataset": .id(data.id),
                                                               "operations": .array([.string("read0000")])])
            }
            state.revise()
        }
    }

    private func prepare(_ f: OperationFixture) async throws -> TurnSession {
        let chat = ContinuityConversation(fixture: f)
        let claim = try await chat.submit("检查列表。", peer: true)
        let store = f.service.store
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let basis = try #require(pin.basis)
        try #require(basis.defaultTools && basis.selectedConnectors == nil && pin.selection?.lookup != true)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        return try await TurnSession(pin, latest: { await store.snapshot() }, work: claim.run,
            model: f.model, registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
    }

    @Test(arguments: ["Mint", "Pine"])
    func visibleLocalListHandleOwnsExactlyOneRead(_ label: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(f, sibling: "Pine")
        var turn = try await prepare(f)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let planning = try turn.plan(.lookup, model: f.model).input.reviewableText()
        let action = try #require(turn.catalog.operations.first { $0.component == label })
        #expect(turn.catalog.operations.count == 2 && !action.explicit && action.binding.manual)
        #expect(turn.catalog.unambiguous(action) && ReadConditions(turn.request).permits(action))
        #expect(!planning.contains("VP38") && !planning.contains("KR74") && !planning.contains("ZV14"))
        #expect((await latest()).agentReceipts(turn.request.taskID).isEmpty)
        let offer = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.hasPrefix(label + " · ") })
        let command = #"{"requests":[{"op":"read_operation","handle":"\#(offer.handle)","input":{"limit":1}}]}"#
        let result = try await turn.evaluate(command, latest: latest)
        #expect(result.verified == 1)
        let delivered = try turn.plan(.reply, model: f.model).input.reviewableText()
        #expect(delivered.contains(label == "Mint" ? "VP38" : "KR74"))
        #expect(!delivered.contains(label == "Mint" ? "KR74" : "VP38"))
        #expect(!delivered.contains("private-") && !delivered.contains("Undisclosed-"))
        let reads = try turn.evidence().checked(for: turn.request).operations.filter { $0.operation == .read_operation }
        #expect(reads.count == 1 && reads.first?.target == action.location)
    }

    @Test(arguments: ["Mint", "Ｍｉｎｔ", "Mínt"])
    func indistinguishableLabelsCannotChooseAnAccount(_ other: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(f, sibling: other)
        let turn = try await prepare(f)
        try #require(turn.catalog.operations.count == 2)
        let gateway = OperationGateway(registry: ContinuityConversation(fixture: f).registry)
        let store = f.service.store
        for op in turn.catalog.operations {
            #expect(!turn.catalog.unambiguous(op))
            await #expect(throws: (any Error).self) {
                try await gateway.invokeAgent(store: store, request: turn.request, binding: op.binding,
                    operation: op.id, input: .object(["limit": .int(1)]), host: f.service.host)
            }
        }
        #expect((await store.snapshot()).agentReceipts(turn.request.taskID).isEmpty)
    }

    @Test func manualMethodRequiresAnActualLoadAndCannotReplaceRevokedAccess() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(f)
        var turn = try await prepare(f)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let method = try #require(turn.catalog.skills.first)
        let action = try #require(turn.catalog.operations.first)
        var old = try #require(turn.request.basis)
        old.selectionPolicy = 2
        #expect(!old.permitsAreaSkill(method.binding.id) && !old.permitsAreaTool(action.binding.id))
        #expect(method.binding.manual && turn.catalog.canLoad(method))
        _ = try turn.plan(.lookup, model: f.model)
        #expect(!turn.items.contains { $0.kind == .skill })
        let offer = try #require(turn.offers.first { $0.op == "load_skill" })
        let load = #"{"requests":[{"op":"load_skill","handle":"\#(offer.handle)"}]}"#
        _ = try await turn.evaluate(load, latest: latest)
        #expect(turn.items.contains { $0.kind == .skill && $0.text.contains("ZV14") })
        #expect((await latest()).agentReceipts(turn.request.taskID).isEmpty)
        let request = turn.request
        try await store.update { $0.detach([action.binding.id]) }
        let gateway = OperationGateway(registry: ContinuityConversation(fixture: f).registry)
        await #expect(throws: (any Error).self) {
            try await gateway.invokeAgent(store: store, request: request, binding: action.binding,
                operation: action.id, input: .object(["limit": .int(1)]), host: f.service.host)
        }
        #expect((await latest()).agentReceipts(turn.request.taskID).isEmpty)
    }
}
