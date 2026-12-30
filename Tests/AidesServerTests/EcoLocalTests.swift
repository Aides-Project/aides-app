#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

private final class LocalScriptBundle: NSObject {}

struct EcoLocalTests {
    private static func archive(_ package: String) -> LocalImport {
        let manifest = #"""
        {"id":"\#(package)","name":"Local","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"records","name":"Records","entry":"connector/records.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:records"]}]}
        """#
        let connector = #"""
        {"datasets":[{"id":"records","name":"Records","version":1,"collections":[{"id":"rows","schema":{"type":"object"}}]}],
         "operations":[
            {"id":"list","name":"List","effects":["read"],"availability":["script","view"],
             "input":{"type":"object"},"output":{"type":"object"},
             "execution":{"adapter":"storage","slot":"records","action":"list","collection":"rows"}},
            {"id":"save","name":"Save","effects":["create"],"availability":["view","agent"],
             "input":{"type":"object"},"output":{"type":"object"},
             "execution":{"adapter":"storage","slot":"records","action":"commit","collection":"rows"}},
            {"id":"summary","name":"Private report","effects":["read"],"availability":["agent","automation"],
             "input":{"type":"object"},"output":{"type":"object"},
             "execution":{"adapter":"javascript","script":"connector/scripts/report.js","reads":["list"]}}]}
        """#
        let page = #"""
        {"title":"Panel","actions":[{"id":"add","operation":"save"}],
         "dataSources":[{"id":"rows","operation":"list"}],"layout":[{"type":"button","action":"add"}]}
        """#
        let script = #"""
        function main(input,sdk) {
          const result = sdk.operations.read("list", {});
          return {excerpt:result.items[0].title, token:"should-never-reach-the-model"};
        }
        """#
        return LocalImport(source: "test", files: [
            "component.json": Data(manifest.utf8), "connector/records.json": Data(connector.utf8),
            "views/panel.json": Data(page.utf8), "connector/scripts/report.js": Data(script.utf8)])
    }

    private struct Installed: Sendable {
        let source: ComponentBinding
        let page: ComponentBinding
        let dataset: UUID
        let registry: ComponentRegistry
    }

    private func install(_ f: OperationFixture, package: String, model: Bool) async throws -> Installed {
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let area = try #require(f.chat.areaID)
        return try await f.service.store.update { state in
            try registry.install(Self.archive(package), state: &state)
            let key = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area: [key]]
            state.contextRevision = state.contextRevision ?? 0
            let id = try state.editDataset(.object(["action": .string("createDataset"), "area": .id(area),
                "installation": .string(key), "entry": .string("records"), "name": .string("Private fixture")]),
                in: registry).identifier("dataset")
            state.components.datasets[id]?.records["rows"] = [
                .object(["id": .string("demo"), "title": .string("synthetic-private-record"), "version": .int(1)])]
            var fields: [String:CJ] = ["installation": .string(key), "area": .id(area), "kind": .string("connector"),
                "entry": .string("records"), "eligible": .bool(true),
                "operations": .array(["list", "save", "summary"].map(CJ.string)),
                "slots": .object(["records": .object(["dataset": .id(id),
                    "permissions": .array([.string("read"), .string("manage")])])])]
            if model { fields["dataPurposes"] = .array(DataPurpose.allCases.map { .string($0.rawValue) }) }
            let binding = try state.saveBinding(.object(fields), registry: registry, device: f.owner)
            let page = try state.saveBinding(.object(["installation": .string(key), "area": .id(area),
                "kind": .string("view"), "entry": .string("panel"), "connector": .id(binding)]),
                registry: registry, device: f.peer)
            state.revise()
            return try Installed(source: state.activeBinding(binding), page: state.activeBinding(page),
                                 dataset: id, registry: registry)
        }
    }

    @Test(arguments: ["nutrition", "travel", "bookmarks", "books", "ordinary"])
    func pinsAndLifecycle(package: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let setup = try await install(f, package: package, model: true)
        var state = await f.service.store.snapshot()
        let binding = setup.source
        let installed = try #require(state.installed?[binding.component])
        let definition = try #require(installed.definition(binding))
        let operation = try #require(definition["operations"]?.list.last)
        let grant = try DataPurposePolicy.grant(for: operation, binding: binding, state: state)
        if package == "ordinary" {
            #expect(grant == nil)
            _ = try RecordDatasetSearch(setup.dataset, in: state)
            return
        }
        let catalog = DataPurposePolicy.catalog(definition, entry: binding.entry, package: installed, state: state)
        #expect(catalog?["save"]?.strings == ["display"])
        #expect(catalog?["summary"]?.strings == ["display", "localModel"])
        let original = try #require(grant)
        #expect(original.allowed == [.display, .localModel])
        #expect(throws: StorageError.self) { try CloudBoundary.validateModelUse(original, current: original, local: false) }
        #expect(throws: (any Error).self) {
            try state.automationLock(binding: binding, operation: "summary", input: .object([:]),
                device: f.peer, model: nil, executor: nil, recipient: nil)
        }
        var fields = try #require(state.components.settings[binding.id]?.objectValue)
        #expect(!SelectionSourceGrant.mayRetain(binding, settings: .object(fields), original: definition, in: state))
        state.components.datasets[setup.dataset]?.revision += 1
        let changed = try LocalDatasetUse.grant(operation, binding: binding, state: state)
        #expect(!original.permits(.localModel, current: changed.sources))
        fields["operations"] = .array([.string("summary")])
        state.components.settings[binding.id] = .object(fields)
        #expect(throws: ComponentAdapterError.denied) {
            try LocalDatasetUse.grant(operation, binding: binding, state: state)
        }
        state.uninstallComponent(binding.component)
        #expect(state.components.datasets[setup.dataset]?.privateLocal == true)
        #expect(throws: StorageError.self) { try RecordDatasetSearch(setup.dataset, in: state) }
        let export = try state.editDataset(.object(["action": .string("export"), "dataset": .id(setup.dataset)]),
                                           in: setup.registry)
        let copy = try #require(export["data"])
        #expect(copy["privateLocal"] == .bool(true))
        _ = try state.editDataset(.object(["action": .string("restore"), "area": .id(binding.area), "data": copy]),
                                  in: setup.registry)
        let restored = try #require(state.components.datasets.keys.first { $0 != setup.dataset })
        #expect(throws: StorageError.self) { try RecordDatasetSearch(restored, in: state) }
    }

    @Test(arguments: [false, true])
    func pairedNativeWrite(peerInitiates: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let setup = try await install(f, package: "nutrition", model: false)
        let origin = peerInitiates ? f.peer : f.owner
        let reviewer = peerInitiates ? f.owner : f.peer
        let state = await f.service.store.snapshot()
        let installed = try #require(state.installed?[setup.source.component])
        let options = try ComponentContextRead.available(setup.source, package: installed, state: state, basis: nil, offset: 0)
        #expect(options.isEmpty)
        let id = UUID()
        let input: CJ = .object(["revision": .int(0), "records": .array([
            .object(["id": .string("second"), "title": .string("approved-only")])])])
        var payload: [String:CJ] = ["binding": .id(setup.page.id), "area": .id(setup.source.area),
            "version": .int(setup.page.version), "requestID": .id(id), "operation": .string("save"),
            "readOnly": .bool(false), "input": input, "action": .string("invoke")]
        let waiting = try await f.service.invokePage(.object(payload), device: origin)
        #expect(waiting["status"] == .string("waiting"))
        let before = await f.service.store.snapshot()
        #expect(before.components.receipts[id]?["payload"] == nil)
        #expect(before.components.receipts[id]?["summary"] == nil)
        #expect(before.components.datasets[setup.dataset]?.revision == 0)
        payload["action"] = .string("approve")
        payload["approval"] = .id(id)
        payload["allow"] = .bool(true)
        payload["reviewDigest"] = try before.reviewPage(id, payload: .object(payload), device: reviewer)["reviewDigest"]
        let decision = try await f.service.invokePage(.object(payload), device: reviewer)
        #expect(decision["status"] == .string("ok") && decision["data"] == nil)
        let pickup = try await f.service.pickupPageResult(id, payload: .object(payload), device: origin)
        #expect(pickup["data"]?["changed"] == .int(1))
        let after = await f.service.store.snapshot()
        #expect(after.components.receipts[id]?["resultDigest"] == nil)
        #expect(after.components.datasets[setup.dataset]?.revision == 1)
        let replay = try await f.service.pickupPageResult(id, payload: .object(payload), device: origin)
        #expect(replay["data"] == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func pairedScriptReview(peerInitiates: Bool, withHint: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let setup = try await install(f, package: "bookmarks", model: true)
        let origin = peerInitiates ? f.peer : f.owner
        let reviewer = peerInitiates ? f.owner : f.peer
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var selection = TurnSelection(revision: await latest().contextRevision ?? 0)
        selection.lookup = true
        selection.modelID = f.model.id
        selection.approved = [setup.source.id]
        let message = NewMessage(text: "Compare my private records", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: withHint ? selection : nil)
        _ = try await f.service.message(in: f.chat.id, input: message, deviceID: origin)
        let task = try #require(try await store.claimQueuedReply()).run.id
        let state = await latest()
        let request = try #require(state.context.requests[task])
        let basis = try #require(request.basis)
        let installed = try #require(state.installed?[setup.source.component])
        func choices(_ basis: TaskBasis, in snapshot: ServerState) throws -> [String] {
            try ComponentContextRead.available(setup.source, package: installed, state: snapshot, basis: basis, offset: 0).map(\.id)
        }
        #expect(basis.defaultTools && (request.selection != nil) == withHint)
        #expect(try choices(basis, in: state) == ["summary"])
        #expect(state.components.receipts.isEmpty && state.context.mail[task] == nil)

        // An ordinary v3 offer survives removal of the hint. A pin without
        // that authority still needs an explicitly selected connector.
        var unselected = basis
        unselected.selectedConnectors = []
        #expect(try choices(unselected, in: state) == ["summary"])
        var previous = unselected
        previous.ordinaryToolsVersion = nil
        #expect(try choices(previous, in: state).isEmpty)
        unselected.selectionPolicy = 2
        #expect(try choices(unselected, in: state).isEmpty)
        let gateway = OperationGateway(registry: setup.registry)
        let delivery = ComponentDelivery(testRunnerURL: Bundle(for: LocalScriptBundle.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("AidesComponentRunner"))
        await #expect(throws: ApprovalWait.self) {
            try await gateway.invokeAgent(store: store, request: request, binding: setup.source, operation: "summary",
                input: .object([:]), host: f.service.host, delivery: delivery, requestKey: "fixture")
        }
        let details = try await f.service.operationDetails(task, device: reviewer)
        let row = try #require(details.componentReview)
        let decision = OperationDecision(id: try row.identifier("operationID"), fingerprint: try row.field("digest"),
                                         sequence: try #require(details.sequence), approve: true)
        let pending = await latest()
        #expect(pending.components.receipts[decision.id]?["payload"] == nil)
        #expect(pending.context.mail[task]?.evidence.isEmpty == true)
        _ = try await f.service.decide(task, input: decision, device: reviewer)
        let claim = try #require(try await store.claimQueuedReply())
        let snapshot = await latest()
        let current = try #require(snapshot.context.requests[task])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: snapshot)
        var turn = try await TurnSession(current, latest: latest, work: claim.run, model: f.model, registry: setup.registry,
            base: base, recovering: true, componentStore: store, componentHost: f.service.host, delivery: delivery)
        try await turn.continueActions(latest: latest)
        #expect(!turn.needsLookup)
        let plan = try turn.plan(.reply, model: f.model, privateTurn: true)
        let prompt = try plan.input.reviewableText()
        #expect(prompt.contains("synthetic-private-record"))
        #expect(!prompt.contains("should-never-reach-the-model"))
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: setup.registry)
        let valid = await latest()
        try policy.validate(valid)
        #expect(valid.components.receipts[decision.id]?["evidence"] == nil)
        #expect(valid.components.receipts[decision.id]?["resultDigest"] == nil)
        await #expect(throws: ComponentAdapterError.denied) {
            try await gateway.invokeAgent(store: store, request: current, binding: setup.source, operation: "summary",
                input: .object([:]), host: f.service.host, delivery: delivery, requestKey: "again")
        }
        try await store.update { state in
            var fields = try #require(state.components.settings[setup.source.id]?.objectValue)
            fields["dataPurposes"] = .array([.string("display")])
            state.components.settings[setup.source.id] = .object(fields)
            state.revise()
        }
        let revoked = await latest()
        #expect(try choices(basis, in: revoked).isEmpty)
        #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
    }
}
#endif
