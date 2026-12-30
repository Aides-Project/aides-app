#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FileReportComparisonReviewTests {
    private typealias PDF = FileReportComparisonTests

    /// Use a real queued turn for each choice, including the operation ceiling
    /// and paired origin. Never construct the catalog from chooser metadata.
    private struct Turn {
        let fixture: OperationFixture
        let gateway: OperationGateway
        let request: ContextRequest
        let catalog: TurnCatalog
        let bindings: [ComponentBinding]

        init(_ f: OperationFixture, labels: [String], approved: [Int], target: UUID? = nil,
             text: String = "Compare the selected reports", archive: LocalImport? = nil) async throws {
            try await f.registerResourceHost()
            let registry = ComponentRegistry(workspace: f.service.host.directory, testImports: true)
            let area = try #require(f.chat.areaID)
            let store = f.service.store
            let connectors = try await store.update { state in
                try registry.install(archive ?? PDF.archive(), state: &state)
                let key = try #require(state.installed?.keys.first)
                state.components.areaMembers = [area: [key]]
                return try labels.enumerated().map { index, label in
                    let folder = f.root.appending(path: "Source-\(index)")
                    try PDF.report("Synthetic \(index)", at: folder)
                    return try PDF.bind(folder, label: label, state: &state, registry: registry,
                                        installation: key, area: area)
                }
            }
            var choice = TurnSelection(revision: await store.snapshot().contextRevision ?? 0)
            choice.modelID = f.model.id
            choice.lookup = true
            choice.approved = approved.map { connectors[$0].id }
            let input = NewMessage(text: text, modelID: f.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice, targetDevice: target)
            _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
            let claim = try #require(try await store.claimQueuedReply())
            let state = await store.snapshot()
            let pin = try #require(state.context.requests[claim.run.id])
            let gateway = OperationGateway(registry: registry)
            let (_, catalog) = try gateway.runCatalog(for: pin, in: state, local: true, checking: nil)
            #expect(pin.deviceTurn?.origin == f.peer)
            #expect(pin.deviceTurn?.host == f.owner)
            #expect(Set(pin.basis?.selectedConnectors ?? []) == Set(choice.approved))
            try #require(catalog.operations.filter { $0.id == "files" }.count == labels.count)
            try #require(catalog.operations.filter { $0.id == "inspect" }.count == labels.count)
            self.fixture = f
            self.gateway = gateway
            self.request = pin
            self.catalog = catalog
            self.bindings = connectors
        }

        func list(_ index: Int) async throws -> CJ {
            try await gateway.invokeAgent(store: fixture.service.store, request: request,
                binding: bindings[index], operation: "files", input: .object([:]), host: fixture.service.host)
        }
    }

    @Test(arguments: [[], [0], [1, 1], [2, 0], [0, 1, 2]])
    func explicitBindingsAreCountedOnceAndNeverSilentlyNarrowed(_ selection: [Int]) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let turn = try await Turn(f, labels: ["East", "West", "North"], approved: selection)
        let allowed = Set(selection).count > 2 ? Set<UUID>() : Set(selection.map { turn.bindings[$0].id })
        for item in turn.catalog.operations where item.id == "files" || item.id == "inspect" {
            #expect(turn.catalog.unambiguous(item) == allowed.contains(item.binding.id))
        }
        for (index, binding) in turn.bindings.enumerated() {
            if allowed.contains(binding.id) {
                let listed = try await turn.list(index)
                #expect(listed["items"]?.list.first?["name"] == .string("Report.pdf"))
            } else {
                await #expect(throws: ComponentAdapterError.denied) { try await turn.list(index) }
            }
        }
    }

    @Test(arguments: [
        ["Éast", "ＥＡＳＴ"], ["East", "Ea\u{200b}st"], ["East", "E\u{feff}ast"],
        ["East", "Ea\u{00ad}st"], ["East", "East\u{200d}"], ["East", "\u{2066}"],
        ["East", "West\nEast"], ["East HQ", "East   HQ"],
        ["A", "B"].map { String(repeating: "x", count: 160) + $0 }
    ])
    func indistinguishableOrUnsafeLabelsRemainAmbiguous(_ labels: [String]) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let turn = try await Turn(f, labels: labels, approved: [0, 1])
        for item in turn.catalog.operations { #expect(!turn.catalog.unambiguous(item)) }
        for index in turn.bindings.indices {
            await #expect(throws: ComponentAdapterError.denied) { try await turn.list(index) }
        }
    }

    /// Operation names and resource names alone cannot opt a service or a
    /// specialized file adapter into the two-source local read exception.
    @Test func serviceAndProfiledOperationsAreStillSingleBinding() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let manifest = #"""
        {"id":"pdf","name":"Synthetic","version":"1.0.0","schemaVersion":1,"minAidesVersion":"0.8.0",
         "connectors":[{"id":"pdf","name":"Reports","entry":"connector/pdf.json"}],
         "views":[{"id":"pages","name":"Pages","entry":"views/pages.json","requires":["connector:pdf"]}]}
        """#
        func operation(_ name: String, _ capability: String, _ action: String,
                       _ effects: [String], _ profile: String? = nil) -> CJ {
            var execution: [String: CJ] = ["adapter": .string("host"), "capability": .string(capability),
                                           "action": .string(action), "version": .int(1)]
            if let profile { execution["profile"] = .object(["id": .string(profile)]) }
            return .object(["id": .string(name), "name": .string(name), "effects": .array(effects.map(CJ.string)),
                "availability": .array([.string("agent"), .string("view")]), "resources": .array([.string("source")]),
                "input": .object(["type": .string("object")]), "output": .object(["type": .string("object")]),
                "execution": .object(execution)])
        }
        let operations = [
            operation("files", "file", "list", ["read"], "pinned"),
            operation("inspect", "service", "read", ["read", "outbound"]),
            operation("stage", "format", "render", ["read"], "pdf"),
            operation("save", "file", "create", ["create"])
        ]
        let connector = CJ.object(["resources": .array([.object(["id": .string("source"), "type": .string("directory")])]),
                                   "operations": .array(operations)])
        let view = #"{"title":"Reports","dataSources":[{"id":"files","operation":"files"}],"layout":[{"type":"text","text":"Reports"}]}"#
        let archive = LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
            "connector/pdf.json": try JSONEncoder().encode(connector), "views/pages.json": Data(view.utf8)])
        let turn = try await Turn(f, labels: ["East", "West"], approved: [0, 1], archive: archive)
        for item in turn.catalog.operations {
            #expect(item.explicit)
            #expect(!turn.catalog.unambiguous(item))
        }
        #expect(turn.catalog.operations.filter { $0.effects == "read,outbound" }.count == 2)
        #expect(turn.catalog.operations.filter { $0.fileExecution?["profile"]?["id"] == .string("pinned") }.count == 2)
    }

    @Test(arguments: ["host", "peer", "peerWithHostMention", "hostWithPeerMention"])
    func remoteTargetAndRevocationRemainAuthoritative(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let target = scenario.hasPrefix("host") ? f.owner : f.peer
        let prompt = switch scenario {
        case "peerWithHostMention": "Compare reports on the host"
        case "hostWithPeerMention": "Compare reports on the paired Mac"
        default: "Compare reports"
        }
        let turn = try await Turn(f, labels: ["East", "West"], approved: [0, 1], target: target, text: prompt)
        #expect(turn.request.deviceTurn?.clarify == false)
        #expect(turn.request.deviceTurn?.target == target)
        for index in turn.bindings.indices {
            if target == f.owner {
                let listed = try await turn.list(index)
                #expect(listed["items"]?.list.first?["name"] == .string("Report.pdf"))
            } else {
                await #expect(throws: ComponentAdapterError.denied) { try await turn.list(index) }
            }
        }
        _ = try await f.service.revoke(f.peer, deviceID: f.owner)
        for index in turn.bindings.indices {
            await #expect(throws: StorageError.self) { try await turn.list(index) }
        }
    }
}
#endif
