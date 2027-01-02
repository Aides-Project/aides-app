#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Only the provider is simulated. Every proposed read uses a handle from
/// the actual first request of a new, unselected, ordinary v4 task.
struct PlannerEnvelopeBoundaryTests {
    enum Response: CaseIterable, Sendable {
        case complete, implicitItemStatus
        case refusal, mixedRefusal, responseRefusal, itemRefusal
        case toolFirst, toolLast, splitMessages, incompleteItem, incompleteResponse

        var accepted: Bool { self == .complete || self == .implicitItemStatus }
    }

    private static let question = "Check the status of Cedar in Tasks."
    private static let matched = "done"
    private static let other = "NotSelected83"

    private func install(_ registry: ComponentRegistry, area: UUID, in state: inout ServerState) throws -> UUID {
        let manifest = #"""
        {"id":"planner-tasks","name":"Tasks","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"desk","name":"Desk","entry":"connector/desk.json"}]}
        """#
        let connector = #"""
        {"datasets":[{"id":"records","version":1,"collections":[{"id":"tasks","schema":{"type":"object",
        "properties":{"title":{"type":"string"},"status":{"type":"string"}}}}]}],
        "operations":[{"id":"browse","name":"Read tasks","availability":["agent"],"effects":["read"],
        "input":{"type":"object","properties":{"limit":{"type":"integer"},"filter":{"type":"object"}},"required":["limit"]},
        "output":{"type":"object"},"execution":{"adapter":"storage","collection":"tasks","action":"list"}}]}
        """#
        try registry.install(LocalImport(source: "fixture", files: [
            "component.json": Data(manifest.utf8), "connector/desk.json": Data(connector.utf8)
        ]), state: &state)
        let pack = try #require(state.installed?.values.first { $0.manifest.id == "planner-tasks" })
        state.components.areaMembers = [area: [pack.storageKey]]
        var binding = ComponentBinding(area: area, component: pack.storageKey, kind: .connector, entry: "desk")
        binding.eligible = true
        let schema = try #require(pack.definition(binding)?["datasets"]?.list.first)
        var table = ComponentDataset(area: area, name: "Tasks", definition: schema, manager: pack.installation)
        table.records["tasks"] = [
            .object(["id": .string("Private41"), "title": .string("Maple"), "status": .string(Self.other)]),
            .object(["id": .string("Private42"), "title": .string("Cedar"), "status": .string(Self.matched)])
        ]
        state.components.datasets[table.id] = table
        try state.bind(binding)
        state.components.settings[binding.id] = .object([
            "dataset": .id(table.id), "operations": .array([.string("browse")])
        ])
        return binding.id
    }

    private actor Provider {
        let first: Response
        private(set) var count = 0
        nonisolated let reads = Mutex<[String]>([])

        init(_ first: Response) { self.first = first }

        func reply(_ request: URLRequest, stream: Bool) throws -> Data {
            count += 1
            try #require(count <= 3)
            let data = try #require(request.httpBody)
            let body = try ComponentJSONDocument.decode(data, path: "synthetic")
            let rules = try #require(body["instructions"]?.stringValue)
            let lookup = Flagship.Frame.isLookup(rules)
            let frame = try Flagship.Frame(request, expectsStream: stream)
            let text = String(decoding: data, as: UTF8.self)
            #expect(text.contains(question) && !text.contains(other) && !text.contains("Private4"))
            #expect(!rules.contains("Invalid choice format") && !rules.contains("Invalid filter field"))
            #expect(lookup == (count < 3))
            let proposal: String
            if count == 1 {
                try #require(lookup && reads.withLock { $0.isEmpty })
                let operation = try #require(frame.reads.first { $0.name.contains("Read tasks") })
                proposal = RecordBindingTests().read(operation.handle,
                    #"{"limit":1,"filter":{"title":"Cedar"}}"#, column: "status")
            } else {
                // No invalid provider envelope may become a planner repair
                // or even allow a previously hidden table value to surface.
                #expect(first.accepted)
                #expect(reads.withLock { $0 } == ["invoke", "return"])
                #expect(frame.blocks.contains { $0.text.contains(#""status":"done""#) })
                proposal = lookup ? #"{"action":"answer"}"# : matched
            }
            return try Self.envelope(proposal, shape: count == 1 ? first : .complete, stream: stream)
        }

        private static func envelope(_ proposal: String, shape: Response, stream: Bool) throws -> Data {
            typealias Item = [String: Any]
            func content(_ text: String) -> Item { ["type": "output_text", "text": text] }
            func message(_ parts: [Item]) -> Item {
                var item: Item = ["type": "message", "role": "assistant", "content": parts]
                if shape != .implicitItemStatus { item["status"] = shape == .incompleteItem ? "incomplete" : "completed" }
                return item
            }
            let valid = message([content(proposal)])
            let tool: Item = ["type": "function_call", "status": "completed", "call_id": "synthetic",
                              "name": "read_operation", "arguments": "{}"]
            let output: [Item]
            switch shape {
            case .refusal:
                output = [message([["type": "refusal", "refusal": proposal]])]
            case .mixedRefusal:
                output = [message([content(proposal), ["type": "refusal", "refusal": " "]])]
            case .itemRefusal:
                // Keep exactly the same completed text as the positive case.
                // A sibling refusal field must veto the whole decision.
                var refused = valid
                refused["refusal"] = "Declined"
                output = [refused]
            case .toolFirst: output = [tool, valid]
            case .toolLast: output = [valid, tool]
            case .splitMessages:
                // A newline between these two separate answers happens to
                // form legal JSON. It must never become one proposal.
                output = [message([content("{")]), message([content(String(proposal.dropFirst()))])]
            default: output = [valid]
            }
            let incomplete = shape == .incompleteResponse
            var response: Item = ["status": incomplete ? "incomplete" : "completed", "output": output,
                                  "usage": ["input_tokens": 18, "output_tokens": 4]]
            if shape == .responseRefusal { response["refusal"] = "Declined" }
            if incomplete { response["incomplete_details"] = ["reason": "max_output_tokens"] }
            if !stream { return try JSONSerialization.data(withJSONObject: response) }
            let event: Item = ["type": incomplete ? "response.incomplete" : "response.completed", "response": response]
            return Data("data: ".utf8) + (try JSONSerialization.data(withJSONObject: event))
        }
    }

    @Test(arguments: [false, true], Response.allCases)
    func onlyCompletedSingleMessagesCanStartARead(_ subscription: Bool, _ response: Response) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                                       "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path])
        let provider = Provider(response)
        let client = ModelClient(exchange: { request in
            try #require(!subscription && request.url?.absoluteString == "https://api.openai.com/v1/responses")
            return HTTPPayload(statusCode: 200, body: try await provider.reply(request, stream: false))
        }, exchangeLines: { request, receive in
            try #require(subscription && request.url?.absoluteString == ChatGPTPlan.resource + "/responses")
            let data = try await provider.reply(request, stream: true)
            try await receive(data)
            return data.count
        })
        let service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: client) {
            #","context_window":16384"#
        }
        let owner = try await service.pair(code: host.createInvite(), name: "Host").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let connection: UUID
        if subscription {
            let plan = try await SubscriptionBudgetTests.authorize(service, device: owner)
            connection = try #require(plan.connectionID)
        } else {
            let app = try await service.saveCloudKey(.init(apiKey: "demo-key", replace: false),
                                                     method: .openAIKey, deviceID: owner)
            connection = try #require(app.cloudConnections?.first { $0.method == .openAIKey }?.id)
        }
        let enabled = try await service.enableCloudConnection(connection, deviceID: owner)
        let model = try #require(enabled.chatModels.first { $0.connectionID == connection })
        let registry = ComponentRegistry(workspace: host.directory)
        let area = Area(name: "Workshop", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Task check", role: .task, areaID: area.id)
        let store = service.store
        let binding = try await store.update { state in
            state.app.areas = [area]
            state.app.chats = [chat]
            let id = try install(registry, area: area.id, in: &state)
            state.revise()
            return id
        }
        let initial = await store.snapshot()
        let input = NewMessage(text: Self.question, modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: nil, expectedRoute: ChatModelRoute(model, in: initial.app), requestID: UUID())
        try #require(input.inputPolicyVersion == 4)
        _ = try await service.message(in: chat.id, input: input, deviceID: peer)
        let claim = try #require(try await store.claimQueuedReply())
        let id = claim.run.id
        let pin = try #require(await store.snapshot().context.requests[id])
        try #require(pin.selection == nil && pin.basis?.defaultTools == true && !pin.permitsSubagents)
        let gateway = ModelGateway(host: host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: registry, useLoop: true)
        let status = await ListReadProbe.$observe.withValue({ task, event in
            guard task == id else { return }
            switch event {
            case .invoking: provider.reads.withLock { $0.append("invoke") }
            case .returned: provider.reads.withLock { $0.append("return") }
            default: break
            }
        }) { await runtime.run() }
        let end = await store.snapshot()
        let calls = end.context.calls.values.filter { $0.taskID == id }
        #expect(calls.allSatisfy { $0.modelID == model.id && $0.attemptID == claim.owner.attemptID && $0.dispatchedAt != nil })
        // These synthetic provider envelopes always carry complete usage,
        // including refusals, mixed output and truncation. None authorizes a read.
        #expect(calls.allSatisfy { $0.receivedAt != nil && $0.inputTokens == 18 && $0.outputTokens == 4 })
        #expect(end.agentReceipts(id).isEmpty)
        if response.accepted {
            try #require(status == .completed)
            #expect(await provider.count == 3)
            #expect(calls.count == 3 && calls.filter { $0.purpose == .lookup }.count == 2)
            #expect(provider.reads.withLock { $0 } == ["invoke", "return"])
            let trace = try #require(end.context.traces[id])
            let checked = trace.sources.filter { $0.location.id == binding && $0.location.position.hasPrefix("operation/browse/") }
            #expect(checked.count == 1)
            #expect(end.app.chats.first?.messages.last?.text == Self.matched)
        } else {
            #expect(status == .failed)
            #expect(await provider.count == 1)
            #expect(calls.count == 1 && calls.first?.purpose == .lookup)
            #expect(provider.reads.withLock { $0.isEmpty })
            #expect(end.app.chats.first?.messages.map(\.role) == [.user])
        }
    }
}
#endif
