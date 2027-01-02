#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Actual admission, component registry, operation gateway, usage accounting
/// and recipient encoders. Only the installed data and provider are synthetic.
@Suite(.serialized)
struct CompositeReadRuntimeTests {
    private static let question = "Which notes accompany open tasks?"
    private static let links = ["MarkerQuartz48", "MarkerBeryl72"]
    private static let values = ["ResultAster53", "ResultSlate92"]
    private static let excluded = ["OpaqueRow", "OpaqueChosen", "NotAColumn", "OmittedTitle",
                                   "UnrelatedBody", "OtherAccountBody"]

    private static func install(_ f: OperationFixture, cloud: Bool) async throws -> [UUID] {
        let registry = ContinuityConversation(fixture: f).registry
        let area = try #require(f.chat.areaID)
        return try await f.service.store.update { state in
            var ids = [UUID]()
            for source in ["Tasks", "Notes"] {
                let tasks = source == "Tasks"
                let column = tasks ? "status" : "body"
                let manifest = """
                {"id":"tiny\(source.lowercased())","name":"\(source)","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
                 "connectors":[{"id":"desk","name":"\(source)","entry":"connector/desk.json"}]}
                """
                let definition = """
                {"datasets":[{"id":"sheets","version":1,"collections":[{"id":"records","schema":{"type":"object",
                  "properties":{"title":{"type":"string"},"\(column)":{"type":"string"},"extra":{"type":"string"}}}}]}],
                 "operations":[{"id":"browse","name":"Read \(source)","availability":["agent"],"effects":["read"],
                 "input":{"type":"object","properties":{"limit":{"type":"integer"},"offset":{"type":"integer"},
                   "filter":{"type":"object"}},"required":["limit"]},
                 "output":{"type":"object"},"execution":{"adapter":"storage","collection":"records","action":"list"}}]}
                """
                try registry.install(LocalImport(source: "fixture", files: [
                    "component.json": Data(manifest.utf8), "connector/desk.json": Data(definition.utf8)
                ]), state: &state)
                let pack = try #require(state.installed?.values.first { $0.manifest.id == "tiny" + source.lowercased() })
                state.components.areaMembers?[area, default: []].append(pack.storageKey)
                var binding = ComponentBinding(area: area, component: pack.storageKey, kind: .connector, entry: "desk")
                binding.eligible = cloud
                let schema = try #require(pack.definition(binding)?["datasets"]?.list.first)
                var table = ComponentDataset(area: area, name: source, definition: schema, manager: pack.installation)
                var rows = [CJ]()
                for index in 0..<101 {
                    rows.append(.object(["id": .string("OpaqueRow\(index)"), "title": .string("OmittedTitle\(index)"),
                        column: .string(tasks ? "closed" : "UnrelatedBody\(index)"), "extra": .string("NotAColumn")]))
                }
                for (index, title) in links.enumerated() {
                    rows.append(.object(["id": .string("OpaqueChosen\(index)"), "title": .string(title),
                        column: .string(tasks ? "open" : values[index]), "extra": .string("NotAColumn")]))
                }
                table.records["records"] = rows
                state.components.datasets[table.id] = table
                if !tasks {
                    // Same collection/keys in a dataset not granted to this binding.
                    var foreign = ComponentDataset(area: area, name: source, definition: schema, manager: pack.installation)
                    foreign.records["records"] = [.object(["id": .string("OpaqueChosen0"), "title": .string(links[0]),
                                                           "body": .string("OtherAccountBody")])]
                    state.components.datasets[foreign.id] = foreign
                }
                try state.bind(binding)
                state.components.settings[binding.id] = .object([
                    "dataset": .id(table.id), "operations": .array([.string("browse")])
                ])
                ids.append(binding.id)
            }
            state.revise()
            return ids
        }
    }

    private actor Recipient {
        let joined: Bool
        private(set) var sizes = [Int]()
        nonisolated let receipts = Mutex<[CJ]>([])
        nonisolated let reads = Mutex(0)

        init(joined: Bool) { self.joined = joined }

        private func respond(_ input: String, _ instructions: String, _ blocks: [ContextBlock]) throws -> String {
            let index = sizes.count
            sizes.append(input.utf8.count)
            let lookup = Flagship.Frame.isLookup(instructions)
            let allowed = joined ? 2 : 3
            try #require(index <= allowed)
            #expect(lookup == (index < allowed))
            for hidden in excluded {
                #expect(!input.contains(hidden))
            }
            if joined {
                for key in links { #expect(!input.contains(key)) }
            }
            if index >= allowed - 1 {
                for value in values { #expect(input.contains(value)) }
                return lookup ? #"{"action":"answer"}"# : values.joined(separator: " ")
            }
            let offers = blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }
            let first = try #require(offers.first { $0.name.contains("Read Tasks") }?.handle)
            let last = try #require(offers.first { $0.name.contains("Read Notes") }?.handle)
            if joined {
                try #require(instructions.contains(CompositeRead.guide))
                return #"{"compose":[{"handle":"\#(first)","input":{"limit":25,"filter":{"status":"open"}},"column":"title"},{"handle":"\#(last)","input":{"limit":10},"match":"title","column":"body"}]}"#
            }
            if index == 0 {
                return #"{"requests":[{"op":"read_operation","handle":"\#(first)","input":{"limit":25,"filter":{"status":"open"}},"column":"title"}]}"#
            }
            for key in links { try #require(input.contains(key)) }
            let requests = links.map { key in
                #"{"op":"read_operation","handle":"\#(last)","input":{"limit":10,"filter":{"title":"\#(key)"}},"column":"body"}"#
            }
            return #"{"requests":[\#(requests.joined(separator: ","))]}"#
        }

        func local(_ request: ModelRequest) throws -> ModelOutput {
            try #require(request.provider == .stub && request.apiKey == nil)
            let context = request.context
            let answer = try respond(context.reviewableText(), context.applicationInstructions, context.blocks)
            return .init(text: answer, inputTokens: 19, outputTokens: 3)
        }

        func api(_ request: URLRequest) throws -> HTTPPayload {
            let data = try #require(request.httpBody)
            let body = try ComponentJSONDocument.decode(data, path: "synthetic")
            let instructions = try #require(body["instructions"]?.stringValue)
            let blocks = Flagship.Frame.isLookup(instructions) ? try Flagship.Frame(request, expectsStream: false).blocks : []
            let answer = try respond(String(decoding: data, as: UTF8.self), instructions, blocks)
            let result: [String: Any] = ["status": "completed", "output": [["type": "message", "role": "assistant",
                "content": [["type": "output_text", "text": answer]]]], "usage": ["input_tokens": 19, "output_tokens": 3]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: result))
        }
    }

    private func run(cloud: Bool, joined: Bool) async throws -> Int {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let ids = try await Self.install(f, cloud: cloud)
        let store = f.service.store
        let model: ModelProfile
        if cloud {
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
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let task = claim.run.id
        let recipient = Recipient(joined: joined)
        let client = ModelClient(exchange: { request in
            guard cloud else { throw ModelExecutionError.unavailable }
            return try await recipient.api(request)
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: ContinuityConversation(fixture: f).registry, useLoop: true)
        let status = await ListReadProbe.$observe.withValue({ observed, event in
            guard observed == task, case .invoking = event else { return }
            recipient.reads.withLock { $0 += 1 }
        }) {
            await ListReadProbe.$observeReceipt.withValue({ _, row in
                recipient.receipts.withLock { $0.append(row) }
            }) {
                await ModelClient.$stubReceiver.withValue({ try await recipient.local($0) }) { await runtime.run() }
            }
        }
        let state = await store.snapshot()
        let sizes = await recipient.sizes
        let calls = state.context.calls.values.filter { $0.taskID == task }
        try #require(status == .completed)
        #expect(state.app.chats.first?.messages.last?.text == Self.values.joined(separator: " "))
        #expect(calls.count == (joined ? 3 : 4) && sizes.count == calls.count)
        #expect(calls.allSatisfy { $0.dispatchedAt != nil && $0.receivedAt != nil && $0.subagent == nil })
        #expect(calls.allSatisfy { $0.inputTokens == 19 && $0.outputTokens == 3 })
        #expect(calls.filter { $0.purpose == .lookup }.count == (joined ? 2 : 3))
        #expect(calls.filter { $0.purpose == .reply }.count == 1)
        #expect(recipient.reads.withLock { $0 } == 3)
        let receipts = recipient.receipts.withLock { $0 }
        #expect(receipts.compactMap { $0["binding"]?.uuid } == [ids[0], ids[1], ids[1]])
        let trace = try #require(state.context.traces[task])
        let sources = trace.sources.filter { ids.contains($0.location.id) && $0.location.position.hasPrefix("operation/browse/") }
        #expect(sources.count == 3)
        #expect(state.agentReceipts(task).isEmpty)
        if joined {
            var chain: UUID?
            for (i, row) in receipts.enumerated() {
                let preview = try #require(row["preview"]?.stringValue)
                for key in Self.links + Self.excluded { #expect(!preview.contains(key)) }
                let entry = try ComponentJSONDocument.decode(Data(preview.utf8), path: "preview")
                let join = try #require(entry["join"]?.uuid)
                if i == 0 { chain = join }
                #expect(chain == join)
                #expect(entry["step"] == .int(i == 0 ? 1 : 2))
                #expect(entry["offset"] == .int(0) && entry["count"] == .int(i == 0 ? 2 : 1))
                #expect(entry["revision"] == row["previewRevision"] && entry["partial"] == .bool(false))
                if i == 0 {
                    #expect(entry["items"] == nil && entry["parentRows"] == nil && entry["intermediate"] == .bool(true))
                } else {
                    #expect(entry["branch"] == .int(i))
                    #expect(entry["parentRows"] == .array([.array([.int(1), .int(i - 1)])]))
                    #expect(entry["items"] == .array([.object(["body": .string(Self.values[i - 1])])]))
                }
            }
            for device in [f.peer, f.owner] {
                let records = try state.contextDocumentCalls(for: task, device: device)
                #expect(records.count == calls.count)
                for id in records {
                    let document = try state.contextDocument(for: task, device: device, call: id)
                    for section in document.sections {
                        for key in Self.links + Self.excluded { #expect(section.text?.contains(key) != true) }
                    }
                }
            }
        }
        return sizes.reduce(0,+)
    }

    @Test(arguments: [false, true])
    func theHostJoinsWithoutSendingKeysOrOtherRows(_ cloud: Bool) async throws {
        let joined = try await run(cloud: cloud, joined: true)
        let ordinary = try await run(cloud: cloud, joined: false)
        print("Composite read cloud=\(cloud) input bytes joined=\(joined) ordinary=\(ordinary)")
        #expect(joined < ordinary)
    }
}
#endif
