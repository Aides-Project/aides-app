#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// The two connectors live in a single synthetic import. A required binding can
/// be active without having an operation grant for the current cloud request.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct CloudGuideDependencyTests {
    enum Selection: String, CaseIterable {
        case requiredOnly, optionalOnly, noRequirement, bothAskOptional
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
            {"datasets":[{"id":"\(entry)","version":1,"collections":[{"id":"rows","schema":{"type":"object"}}]}],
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
                    binding.eligible = true
                    let definition = try #require(item.definition(binding))
                    let schema = try #require(definition["datasets"]?.list.first)
                    let data = ComponentDataset(area:area,name:entry.capitalized,definition:schema,manager:item.installation)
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
            selection.approved = [method,choice == .requiredOnly ? a : b]
            if choice == .bothAskOptional { selection.approved.append(a) }
            let source = choice == .requiredOnly ? "Atlas" : "Beacon"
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
            let available = Set(turn.catalog.operations.map(\.binding.id))
            #expect(available == Set(selection.approved.filter { $0 != method }))
            var offered = [UUID]()
            if turn.needsLookup, case let .request(plan) = try turn.prepareLookup(model:model) {
                let reads = plan.input.blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }
                offered = turn.catalog.operations.filter { op in
                    reads.contains { $0.handle.hasPrefix(op.handle + "-") }
                }.map(\.binding.id)
                #expect(offered.count == reads.count)
            }
            let expected = choice == .requiredOnly ? [a] : choice == .noRequirement ? [b] : []
            print("GuideDependencies \(choice.rawValue) authorized=\(available.count) requiredOffered=\(offered.contains(a)) optionalOffered=\(offered.contains(b))")
            #expect(offered == expected)
            #expect(await latest().agentReceipts(claim.run.id).isEmpty)
        }
    }
}
#endif
