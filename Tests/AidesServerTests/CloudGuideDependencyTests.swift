#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// A method dependency enables the method. Independent binding grants and an
/// unambiguous handle are still required to read a table for a cloud recipient.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct CloudGuideDependencyTests {
    enum Selection: String, CaseIterable {
        case requiredOnly, optionalOnly, noRequirement, bothAskOptional, optionalNotEligible
    }

    private func package(required: Bool) -> LocalImport {
        let dependency = required ? #","requires":["connector:atlas"]"# : ""
        let manifest = """
        {"id":"dual","name":"Dual","schemaVersion":1,"minAidesVersion":"0.8.6","version":"1.0.0",
         "connectors":[{"id":"atlas","name":"Atlas","entry":"connectors/atlas.json"},
                       {"id":"beacon","name":"Beacon","entry":"connectors/beacon.json"}],
         "skills":[{"id":"method","name":"Method","entry":"skills/method/SKILL.md",
                    "optionalRequires":["connector:beacon"]\(dependency)}]}
        """
        let guide = "---\nname: Method\ndescription: Reading preferences.\n---\nKeep the list in its original order."
        var files = ["component.json":Data(manifest.utf8), "skills/method/SKILL.md":Data(guide.utf8)]
        for entry in ["atlas","beacon"] {
            let source = """
            {"datasets":[{"id":"\(entry)","version":1,"collections":[{"id":"rows","schema":{"type":"object",
                "properties":{"title":{"type":"string"}}}}]}],
             "operations":[{"id":"list","name":"List \(entry)","availability":["agent"],"effects":["read"],
              "input":{"type":"object","properties":{"limit":{"type":"integer"},"offset":{"type":"integer"}}},
              "output":{"type":"object"},"execution":{"adapter":"storage","collection":"rows","action":"list"}}]}
            """
            files["connectors/\(entry).json"] = Data(source.utf8)
        }
        return LocalImport(source:"dual",files:files)
    }

    @Test(arguments: Selection.allCases)
    func dependencyPrecedence(_ choice: Selection) async throws {
        try await RealComponentFixture.isolated(syntheticSubscription:true) { f in
            let store = f.service.store, area = f.area.id
            try await store.update { state in
                try f.registry.install(package(required:choice != .noRequirement),state:&state)
                let item = try #require(state.installed?.values.first { $0.manifest.id == "dual" })
                state.components.areaMembers?[area,default:[]].append(item.storageKey)
                for entry in ["atlas","beacon"] {
                    var binding = ComponentBinding(area:area,component:item.storageKey,kind:.connector,entry:entry)
                    binding.eligible = entry != "beacon" || choice != .optionalNotEligible
                    let definition = try #require(item.definition(binding))
                    let schema = try #require(definition["datasets"]?.list.first)
                    var data = ComponentDataset(area:area,name:entry.capitalized,definition:schema,manager:item.installation)
                    data.records["rows"] = [.object(["id":.string("host-" + entry),
                        "title":.string(entry == "atlas" ? "WQ52" : "NF76")])]
                    state.components.datasets[data.id] = data
                    try state.bind(binding)
                    state.components.settings[binding.id] = .object(["dataset":.id(data.id),
                        "operations":.array([.string("list")]),"name":.string(entry.capitalized)])
                }
                var method = ComponentBinding(area:area,component:item.storageKey,kind:.skill,entry:"method")
                method.eligible = true
                try state.bind(method)
                state.revise()
            }
            let profile = try await SubscriptionBudgetTests.authorize(f.service,device:f.owner)
            let id = try #require(profile.connectionID)
            let state = try await f.service.enableCloudConnection(id,deviceID:f.owner)
            let model = try #require(state.chatModels.first { $0.id == profile.id && $0.kind == .chatGPT })
            let latest: @Sendable () async -> ServerState = { await store.snapshot() }
            let before = await latest()
            let method = try #require(before.bindings?.first { $0.entry == "method" }?.id)
            let a = try #require(before.bindings?.first { $0.entry == "atlas" }?.id)
            let b = try #require(before.bindings?.first { $0.entry == "beacon" }?.id)
            var selection = TurnSelection(revision:before.contextRevision ?? 0)
            selection.lookup = true
            selection.modelID = model.id
            selection.credentialRevision = state.cloudConnection(for:model)?.credentialRevision
            selection.connectionID = id
            selection.skill = method
            let atlas = choice == .requiredOnly || choice == .optionalNotEligible
            selection.approved = [method,atlas ? a : b]
            if choice == .bothAskOptional { selection.approved.append(a) }
            let source = atlas ? "Atlas" : "Beacon"
            let input = NewMessage(text:"Check \(source). Read both pages and show me every title once.",
                modelID:model.id,approveCloud:true,cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,
                toolkitResourceID:nil,toolkitMailAccountID:nil,selection:selection)
            _ = try await f.service.message(in:f.chat.id,input:input,deviceID:f.peer)
            let claim = try #require(try await store.claimQueuedReply())
            let initial = await latest()
            let request = try #require(initial.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:initial)
            var turn = try await TurnSession(request,latest:latest,work:claim.run,model:model,registry:f.registry,
                                             base:base,componentStore:store,componentHost:f.service.host)
            #expect(turn.catalog.skills.contains { $0.binding.id == method })
            let basis = try #require(request.basis)
            try #require(basis.approvedCloud && basis.defaultTools)
            let available = Set(turn.catalog.operations.map(\.binding.id))
            let chosen = Set(selection.approved.filter { $0 != method })
            #expect(Set(basis.selectedConnectors ?? []) == chosen)
            #expect(available == Set(choice == .optionalNotEligible ? [a] : [a,b]))
            #expect(basis.permitsAreaTool(b) == (choice != .optionalNotEligible))
            #expect(turn.catalog.operations.allSatisfy {
                $0.binding.eligible && $0.explicit == chosen.contains($0.binding.id) && ReadConditions.pagedList($0)
            })
            var offered = [UUID]()
            var handle: String?
            if turn.needsLookup, case let .request(plan) = try turn.prepareLookup(model:model) {
                let reads = plan.input.blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }
                offered = turn.catalog.operations.filter { op in
                    reads.contains { $0.handle.hasPrefix(op.handle + "-") }
                }.map(\.binding.id)
                #expect(offered.count == reads.count)
                handle = reads.first?.handle
            }
            let expected = choice == .bothAskOptional ? [] : [atlas ? a : b]
            print("GuideDependencies \(choice.rawValue) authorized=\(available.count) requiredOffered=\(offered.contains(a)) optionalOffered=\(offered.contains(b))")
            #expect(offered == expected)
            #expect(await latest().agentReceipts(claim.run.id).isEmpty)
            // The model cannot substitute the unchosen sibling, including
            // when the Skill names that sibling as a dependency.
            let gateway = OperationGateway(registry: f.registry)
            for id in [a,b] where !expected.contains(id) {
                let binding = try #require(before.bindings?.first { $0.id == id })
                await #expect(throws: (any Error).self) {
                    try await gateway.invokeAgent(store: store, request: request, binding: binding,
                        operation: "list", input: .object(["limit":.int(1)]))
                }
            }
            #expect(await latest().agentReceipts(claim.run.id).isEmpty)
            if let target = expected.first {
                let selectedHandle = try #require(handle)
                let command = #"{"requests":[{"op":"read_operation","handle":"\#(selectedHandle)","input":{"limit":1},"column":"title"}]}"#
                let result = try await turn.evaluate(command, latest: latest)
                #expect(result.verified == 1)
                let reads = try turn.evidence().checked(for: request).operations.filter { $0.operation == .read_operation }
                #expect(reads.compactMap(\.target?.id) == [target])
                let item = try #require(turn.items.first { $0.source.id == target && $0.kind == .reference })
                #expect(item.text.contains(atlas ? "WQ52" : "NF76"))
                #expect(!item.text.contains(atlas ? "NF76" : "WQ52") && !item.text.contains("host-"))
            }
        }
    }
}
#endif
