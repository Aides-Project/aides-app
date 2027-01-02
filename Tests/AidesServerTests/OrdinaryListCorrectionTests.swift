#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Observe the ordinary planner, adapter and final recipient separately.
/// Neither the host nor this fixture rewrites a proposed filter.
struct OrdinaryListCorrectionTests {
    enum Scenario: CaseIterable, Sendable {
        case correct, correctColumn, misplacedColumn, missingLimit, wrongAgain, staleHandle, ungranted, revoked, notList, noFilter, mixedBatch

        var readsOnce: Bool { self == .correct || self == .correctColumn || self == .misplacedColumn || self == .missingLimit }

        var lookups: Int {
            switch self {
            case .correct, .correctColumn, .misplacedColumn, .missingLimit: 3
            case .wrongAgain: 3
            case .revoked: 1
            default: 2
            }
        }
    }

    private static let question = "Check the hue of North."
    private static let matched = "Verdigris-47"
    private static let other = "Copper-83"

    private func install(_ f: OperationFixture, cloud: Bool, scenario: Scenario) async throws -> UUID {
        let registry = ContinuityConversation(fixture: f).registry
        let area = try #require(f.chat.areaID)
        let manifest = #"""
        {"id":"swatches","name":"Swatches","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
        "connectors":[{"id":"desk","name":"Desk","entry":"connector/desk.json"}]}
        """#
        let filter = scenario == .noFilter ? "" : #","filter":{"type":"object"}"#
        let connector = """
        {"datasets":[{"id":"badges","version":1,"collections":[{"id":"cards","schema":{"type":"object",
        "properties":{"title":{"type":"string"},"hue":{"type":"string"}}}}]}],
        "operations":[
        {"id":"browse","name":"Browse cards","availability":["agent"],"effects":["read"],
        "input":{"type":"object","properties":{"limit":{"type":"integer"}\(filter)},"required":["limit"]},
        "output":{"type":"object"},"execution":{"adapter":"storage","collection":"cards","action":"list"}},
        {"id":"inspect","name":"Inspect card","availability":["agent"],"effects":["read"],
        "input":{"type":"object","properties":{"id":{"type":"string"}},"required":["id"]},
        "output":{"type":"object"},"execution":{"adapter":"storage","collection":"cards","action":"get"}}]}
        """
        return try await f.service.store.update { state in
            try registry.install(LocalImport(source: "fixture", files: [
                "component.json": Data(manifest.utf8), "connector/desk.json": Data(connector.utf8)
            ]), state: &state)
            let pack = try #require(state.installed?.values.first { $0.manifest.id == "swatches" })
            state.components.areaMembers = [area: [pack.storageKey]]
            var binding = ComponentBinding(area: area, component: pack.storageKey, kind: .connector, entry: "desk")
            binding.eligible = cloud
            let schema = try #require(pack.definition(binding)?["datasets"]?.list.first)
            var table = ComponentDataset(area: area, name: "Cards", definition: schema, manager: pack.installation)
            table.records["cards"] = [
                .object(["id": .string("hostOnlyRowEast"), "title": .string("East"), "hue": .string(Self.other)]),
                .object(["id": .string("hostOnlyRowNorth"), "title": .string("North"), "hue": .string(Self.matched)])
            ]
            state.components.datasets[table.id] = table
            try state.bind(binding)
            let grants = scenario == .ungranted ? ["inspect"] : ["browse", "inspect"]
            state.components.settings[binding.id] = .object([
                "dataset": .id(table.id), "operations": .array(grants.map(CJ.string))
            ])
            state.revise()
            return binding.id
        }
    }

    private actor Frames {
        let scenario: Scenario
        nonisolated let invocations = Mutex<[String]>([])
        private(set) var count = 0

        init(_ scenario: Scenario) { self.scenario = scenario }

        private func propose(_ rules: String, _ text: String, _ blocks: [ContextBlock]) throws -> String {
            count += 1
            let lookup = Flagship.Frame.isLookup(rules)
            try #require(count <= scenario.lookups + 1)
            try #require(lookup == (count <= scenario.lookups))
            let delivered = scenario.readsOnce && count >= 3
            #expect(invocations.withLock { $0 } == (delivered ? ["invoke", "return"] : []))
            #expect(text.contains(question))
            #expect(!text.contains(other) && !text.contains("hostOnlyRow"))
            #expect(text.contains(matched) == delivered)
            #expect(text.contains("titleEquals") == delivered)
            let retry = lookup && count == 2
            if lookup && count > 1 && !scenario.readsOnce && count == scenario.lookups {
                #expect(text.contains("Lookup rejected") || text.contains("Invalid filter field"))
                return #"{"action":"answer"}"#
            }
            if retry {
                if scenario == .misplacedColumn || scenario == .missingLimit {
                    #expect(text.contains("Supply input.limit (integer 1...500)"))
                    #expect(text.contains("column beside input, never inside it"))
                } else {
                    let feedback = scenario == .correctColumn ? "Invalid output column" : "Invalid filter field"
                    #expect(text.contains(feedback))
                }
            }
            if !lookup { return delivered ? matched : "No verified value." }
            if delivered { return #"{"action":"answer"}"# }

            let reads = blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }
            let list = reads.first { $0.name.contains("Browse cards") }
            let get = try #require(reads.first { $0.name.contains("Inspect card") })
            #expect(!get.name.contains("filter {"))
            if scenario == .ungranted {
                try #require(list == nil)
                #expect(!text.contains("Browse cards"))
            } else {
                let displayed = try #require(list)
                #expect(displayed.name.contains("filter {hue,title}") == (scenario != .noFilter))
                #expect(displayed.name.contains("column {hue,title}"))
            }
            let handle: String
            switch scenario {
            case .notList: handle = get.handle
            case .ungranted: handle = "oUnavailable"
            case .staleHandle:
                let shown = try #require(list?.handle)
                // Keep a syntactically valid handle. Test the current menu,
                // not the parser's byte-length ceiling.
                handle = String(shown.dropLast()) + (shown.last == "1" ? "2" : "1")
            default: handle = try #require(list?.handle)
            }
            if !retry && scenario == .misplacedColumn {
                return #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"filter":{"title":"North"},"column":"hue"}}]}"#
            }
            if !retry && scenario == .missingLimit {
                return RecordBindingTests().read(handle, #"{"filter":{"title":"North"}}"#, column: "hue")
            }
            let params = (retry && scenario.readsOnce) || scenario == .correctColumn
                ? #"{"limit":1,"filter":{"title":"North"}}"#
                : #"{"limit":1,"filter":{"name":"North"}}"#
            if scenario == .mixedBatch {
                return #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":1,"filter":{"title":"North"}},"column":"hue"},{"op":"read_operation","handle":"\#(handle)","input":\#(params),"column":"hue"}]}"#
            }
            let column = scenario == .correctColumn && !retry ? "colour" : "hue"
            return RecordBindingTests().read(handle, params, column: column)
        }

        func local(_ request: ModelRequest) throws -> ModelOutput {
            try #require(request.provider == .stub && request.apiKey == nil)
            let input = request.context
            let answer = try propose(input.applicationInstructions, input.reviewableText(), input.blocks)
            return .init(text: answer, inputTokens: 18, outputTokens: 4)
        }

        func api(_ request: URLRequest) throws -> HTTPPayload {
            let data = try #require(request.httpBody)
            let body = try ComponentJSONDocument.decode(data, path: "synthetic")
            let rules = try #require(body["instructions"]?.stringValue)
            let blocks = Flagship.Frame.isLookup(rules) ? try Flagship.Frame(request, expectsStream: false).blocks : []
            let answer = try propose(rules, String(decoding: data, as: UTF8.self), blocks)
            let result: [String: Any] = ["status": "completed", "output": [["type": "message", "role": "assistant",
                "content": [["type": "output_text", "text": answer]]]], "usage": ["input_tokens": 18, "output_tokens": 4]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: result))
        }
    }

    @Test(arguments: [false, true], Scenario.allCases)
    func aRejectedListCanBeCorrectedOrLeftUnverified(_ cloud: Bool, _ scenario: Scenario) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let id = try await install(f, cloud: cloud, scenario: scenario)
        let store = f.service.store
        let model: ModelProfile
        if cloud {
            // No model discovery. Only synthetic credentials and an in-memory transport.
            let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
            model = ModelProfile(name: "Synthetic", kind: .openAI, endpoint: "", model: "fixture",
                                 hasCredential: true, connectionID: connection.id, contextLength: 16_384)
            try await store.update { state in
                state.app.cloudConnections = [connection]
                state.app.models = [model]
                state.app.settings.defaultModelID = model.id
                state.revise()
            }
            let app = await store.snapshot()
            try f.service.host.saveAPIKey("fixture-only", for: app.keyFiles(for: connection).id(for: model))
        } else { model = f.model }
        let initial = await store.snapshot()
        let input = NewMessage(text: Self.question, modelID: model.id, approveCloud: cloud,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: nil, expectedRoute: ChatModelRoute(model, in: initial.app), requestID: UUID())
        try #require(input.inputPolicyVersion == 4)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let task = claim.run.id
        let pin = try #require(await store.snapshot().context.requests[task])
        try #require(pin.selection == nil && pin.basis?.defaultTools == true)
        let frames = Frames(scenario)
        @Sendable func afterProposal() async throws {
            guard scenario == .revoked, await frames.count == 1 else { return }
            try await store.update { state in
                var settings = try #require(state.components.settings[id]?.objectValue)
                settings["operations"] = .array([.string("inspect")])
                state.components.settings[id] = .object(settings)
                state.revise()
            }
        }
        let client = ModelClient(exchange: { request in
            let output = try await frames.api(request)
            try await afterProposal()
            return output
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: ContinuityConversation(fixture: f).registry, useLoop: true)
        let status = await ListReadProbe.$observe.withValue({ observed, event in
            guard observed == task else { return }
            switch event {
            case .invoking: frames.invocations.withLock { $0.append("invoke") }
            case .returned: frames.invocations.withLock { $0.append("return") }
            default: break
            }
        }) {
            await ModelClient.$stubReceiver.withValue({ request in
                let output = try await frames.local(request)
                try await afterProposal()
                return output
            }) { await runtime.run() }
        }
        let state = await store.snapshot()
        let calls = state.context.calls.values.filter { $0.taskID == task }
        if scenario == .revoked {
            #expect(state.components.settings[id]?["operations"]?.strings == ["inspect"])
            #expect(status != .completed)
            #expect(await frames.count == 1)
            #expect(calls.count == 1 && calls.first?.purpose == .lookup)
            #expect(frames.invocations.withLock { $0.isEmpty } && state.agentReceipts(task).isEmpty)
            return
        }
        try #require(status == .completed, "\(state.runs.first?.error ?? "Missing reply")")
        #expect(await frames.count == scenario.lookups + 1)
        #expect(frames.invocations.withLock { $0 } == (scenario.readsOnce ? ["invoke", "return"] : []))
        #expect(state.app.chats.first?.messages.last?.text == (scenario.readsOnce ? Self.matched : "No verified value."))
        #expect(calls.count == scenario.lookups + 1 && calls.filter { $0.purpose == .lookup }.count == scenario.lookups)
        #expect(calls.allSatisfy { $0.attemptID == claim.owner.attemptID && $0.modelID == model.id &&
            $0.dispatchedAt != nil && $0.receivedAt != nil })
        let trace = try #require(state.context.traces[task])
        let sources = trace.sources.filter { $0.location.id == id && $0.location.position.hasPrefix("operation/browse/") }
        #expect(sources.count == (scenario.readsOnce ? 1 : 0))
        #expect(state.agentReceipts(task).isEmpty)
    }
}
#endif
