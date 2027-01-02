import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct SubscriptionBudgetTests {
    private static func catalog(_ fields: String) throws -> [ChatGPTPlan.CatalogModel] {
        let lines = fields.components(separatedBy: "\n").map {
            #"{"slug":"gpt-example","display_name":"Shared model","visibility":"list"\#($0)}"#
        }
        return try JSONDecoder().decode([ChatGPTPlan.CatalogModel].self, from: Data("[\(lines.joined(separator: ","))]".utf8))
    }

    // No socket, credential service or remote catalog. The same model label
    // appears on the two independent billing routes.
    static func subscriptionHost(_ host: AidesServer.Host, jobClient: ModelClient = ModelClient(),
                                 fields: @escaping @Sendable () -> String) async throws -> AidesService {
        let provider = ChatGPTConnection.Provider(
            exchange: { _, _, _, _ in
                try JSONDecoder().decode(ChatGPTPlan.Tokens.self, from: Data(
                    #"{"access_token":"demo-plan","refresh_token":"demo-refresh","expires_in":3600,"scope":"test","token_type":"Bearer"}"#.utf8))
            },
            identity: { _, _, _ in
                try JSONDecoder().decode(ChatGPTPlan.Identity.self, from: Data(
                    #"{"sub":"synthetic","iss":"test","aud":"test","exp":4102411234,"nonce":"test"}"#.utf8))
            },
            models: { _ in try Self.catalog(fields()) },
            refresh: { _, _ in throw ModelExecutionError.unavailable },
            revoke: { _, _ in })
        return try await AidesService(host: host, chatGPTProvider: provider, jobClient: jobClient, cloudCatalog: { _, _ in
            [.init(id: "gpt-example", name: "Shared model")]
        })
    }

    static func authorize(_ service: AidesService, device: UUID, replace: Bool = false) async throws -> ModelProfile {
        let flow = try await service.chatGPT.begin(deviceID: device, port: 51113, replace: replace)
        let state = try #require(URLComponents(url: flow.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value)
        let saved = try await service.chatGPT.finish(flow.id, deviceID: device, response:
            .init(state: state, code: "fixture", clientID: "client", issuer: nil, denied: false))
        return try #require(saved.models.first { $0.kind == .chatGPT })
    }

    private func signedIn(_ root: URL, fields: @escaping @Sendable () -> String) async throws
        -> (AidesService, UUID, ModelProfile) {
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path])
        let service = try await Self.subscriptionHost(host, fields: fields)
        let device = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        return (service, device, try await Self.authorize(service, device: device))
    }

    @Test func publishingEnablingRefreshingAndSwitchingRecheckTheWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fields = Mutex(#","context_window":65536"#)
        let (service, device, plan) = try await signedIn(root) { fields.withLock { $0 } }
        let id = try #require(plan.connectionID)
        #expect(plan.contextLength == 62260)
        fields.withLock { $0 = #","context_window":8192"# }
        let active = try await service.enableCloudConnection(id, deviceID: device)
        let small = try #require(active.chatModels.first { $0.id == plan.id })
        #expect(small.contextLength == 8192)
        let chat = try #require(try await service.createChat(
            .init(title: "Budget", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: device).chats.first)
        let input = NewMessage(text: "A short reply", modelID: plan.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await service.message(in: chat.id, input: input, deviceID: device)
        let claim = try #require(try await service.store.claimQueuedReply())
        try claim.validate(in: await service.store.snapshot(), model: small)
        let variants: [(String, Int?)] = [
            (#","context_window":32768"#, 32768),
            (#","context_window":65536,"effective_context_window_percent":75"#, 49152),
            (#","context_window":65536,"max_context_window":16384"#, 16384),
            (#","context_window":65536,"effective_context_window_percent":101"#, 32768),
            (#","context_window":4096,"max_context_window":"unknown""#, 4096),
            (#","context_window":1048576"#, 121242),
            (#","context_window":65536"# + "\n" + #","context_window":131072"#, 32768),
            (#","context_window":65536"# + "\n" + #","context_window":4096"#, 4096),
            (#","max_context_window":131072"#, nil),
            (#","max_context_window":16000"#, 16000),
            (#","context_window":"65536""#, nil),
            (#","context_window":true"#, nil),
            (#","context_window":-1"#, nil),
            ("", nil)
        ]
        for (metadata, expected) in variants {
            fields.withLock { $0 = metadata }
            let refreshed = try await service.chatGPT.refreshCatalog(deviceID: device)
            let model = try #require(refreshed.chatModels.first { $0.id == plan.id })
            #expect(model.contextLength == expected)
            let snapshot = await service.store.snapshot()
            let pin = try #require(snapshot.context.requests[claim.run.id])
            // A live claim can still send its original small plan on a
            // larger route, never the current catalog's larger allowance.
            if (expected ?? 32768) >= 8192 {
                try claim.validate(in: snapshot, model: small)
                let scope = try Policy().scope(for: pin, in: snapshot)
                #expect(scope.run == claim.run.id && scope.attempt == claim.owner.attemptID)
            } else {
                #expect(throws: StorageError.self) { try claim.validate(in: snapshot, model: small) }
                #expect(throws: StorageError.self) { try Policy().scope(for: pin, in: snapshot) }
            }
            #expect(throws: StorageError.self) { try claim.validate(in: snapshot, model: model) }
        }
        let key = try await service.saveCloudKey(.init(apiKey: "demo-key", replace: false),
                                                  method: .openAIKey, deviceID: device)
        let api = try #require(key.cloudConnections?.first { $0.method == .openAIKey })
        let switched = try await service.enableCloudConnection(api.id, deviceID: device)
        let counterpart = try #require(switched.chatModels.first { $0.kind == .openAI })
        #expect(counterpart.model == plan.model && counterpart.id != plan.id && counterpart.contextLength == nil)
        #expect(!switched.canUse(plan, interactively: true))
    }

    @Test func largerWindowStillRequiresApprovalAndHonorsSingleMessage() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fields = Mutex("")
        let (service, device, plan) = try await signedIn(root) { fields.withLock { $0 } }
        let peer = try await service.pair(code: service.host.createInvite(), name: "Peer").deviceID
        let id = try #require(plan.connectionID)
        let app = try await service.enableCloudConnection(id, deviceID: device)
        let route = try #require(ChatModelRoute(plan, in: app))
        let chat = try #require(try await service.createChat(
            .init(title: "Dispatch", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: device).chats.first)
        let bodies = Mutex<[String]>([])
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable }, exchangeLines: { request, receive in
            let bytes = try #require(request.httpBody)
            let body = String(decoding: bytes, as: UTF8.self)
            let first = bodies.withLock { $0.append(body); return $0.count == 1 }
            if first {
                // Capability discovery during the first delivery must not
                // strand the reply or erase it from the next ordinary turn.
                fields.withLock { $0 = #","context_window":65536"# }
                _ = try await service.chatGPT.refreshCatalog(deviceID: device)
            }
            if body.contains("LIMIT_CASE") {
                try await receive(Data(#"data: {"type":"response.failed","response":{"status":"failed","error":{"code":"context_length_exceeded"}}}"#.utf8))
            } else {
                try await receive(Data(#"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Receipt ZM74."}]}],"usage":{"input_tokens":24,"output_tokens":4}}}"#.utf8))
            }
            return bytes.count
        })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let unapproved = NewMessage(text: "Private TL96.", modelID: route.modelID, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, expectedRoute: route)
        await #expect(throws: (any Error).self) {
            try await service.message(in: chat.id, input: unapproved, deviceID: peer)
        }
        for (index, text) in ["Draft a note WR64.", "Shorten that note.", "LIMIT_CASE", "Do not send QA42."].enumerated() {
            let isolated = index == 2
            let snapshot = await service.store.snapshot()
            var choice = TurnSelection(revision: snapshot.contextRevision ?? 0)
            choice.modelID = route.modelID
            choice.connectionID = route.connectionID
            choice.credentialRevision = route.credentialRevision
            choice.preferenceRevision = snapshot.app.settings.preferenceRevision
            choice.messageOnly = true
            let input = NewMessage(text: text, modelID: route.modelID, approveCloud: true,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: isolated ? choice : nil, expectedRoute: route)
            _ = try await service.message(in: chat.id, input: input, deviceID: index == 0 ? device : peer)
            let claim = try #require(try await service.store.claimQueuedReply())
            let shrunk = index == 3
            if index == 1 || shrunk {
                fields.withLock { $0 = shrunk ? #","context_window":8192"# : #","context_window":65540"# }
                _ = try await service.chatGPT.refreshCatalog(deviceID: device)
            }
            let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: service.host.directory), useLoop: true).run()
            let end = await service.store.snapshot()
            let reason = end.runs.first { $0.id == claim.run.id }?.error ?? "none"
            #expect(status == (shrunk ? .waiting : isolated ? .failed : .completed), "turn \(index), reason \(reason)")
            #expect(end.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }.count == (shrunk ? 0 : 1),
                    "turn \(index)")
        }
        let wires = bodies.withLock { $0 }
        try #require(wires.count == 3)
        #expect(!wires.contains { $0.contains("TL96") || $0.contains("QA42") })
        #expect(wires[1].contains("WR64") && wires[1].contains("ZM74"))
        #expect(wires[2].contains("LIMIT_CASE") && !wires[2].contains("WR64") && !wires[2].contains("ZM74"))
    }

    @Test func evidenceNoticeCannotDisplaceDialogueOrUseOutputAllowance() throws {
        var model = ModelProfile(name:"Synthetic", kind:.chatGPT, endpoint:ChatGPTPlan.resource,
                                 model:"gpt-example", hasCredential:true, connectionID:UUID())
        model.contextLength = 4096
        let budget = ContextBudget(model:model, purpose:.reply)
        let ids = [UUID(),UUID()]
        func context(_ n: Int) -> ModelContext {
            ModelContext(applicationInstructions:"Answer directly.", history:[
                .init(role:.user,text:"Which value?",sourceMessageID:ids[0]),
                .init(role:.assistant,text:String(repeating:"A",count:n),sourceMessageID:ids[1])
            ],currentMessage:.init(role:.user,text:"What was the previous value?"))
        }
        var lower = 1, upper = 16000
        while upper - lower > 1 {
            let mid = (lower + upper)/2
            if budget.accommodates(context(mid)) { lower = mid } else { upper = mid }
        }
        for n in [lower,1] {
            let original = context(n)
            var plan = ContextPlan(purpose:.reply,input:original,trace:.init())
            plan.noteDialogueScope(budget:budget)
            #expect(budget.accommodates(plan.input))
            #expect(plan.input.history.map(\.sourceMessageID) == ids.map(Optional.some))
            #expect(plan.input.history.map(\.text) == original.history.map(\.text))
            #expect(plan.input.currentMessage.text == original.currentMessage.text)
            #expect(plan.input.applicationInstructions.contains("This chat excerpt") == (n == 1))
            if n == lower {
                #expect(try plan.input.reviewableText() == original.reviewableText())
            }
        }
    }

    @Test func confirmedWindowFitsPlanningAndReadReceiptsWithoutExtraDiscovery() throws {
        var plan = ModelProfile(name: "Shared model", kind: .chatGPT, endpoint: ChatGPTPlan.resource,
            model: "gpt-example", hasCredential: true, connectionID: UUID())
        let standard = ContextBudget(model: plan, purpose: .reply)
        let lookup = ContextBudget(model: plan, purpose: .lookup)
        plan.contextLength = 32768
        #expect(ContextBudget(model: plan, purpose: .reply).limit == 30208)
        plan.contextLength = 8192
        #expect(ContextBudget(model: plan, purpose: .reply).limit == 5632)
        plan.contextLength = 49152
        #expect(ContextBudget(model: plan, purpose: .reply).limit == 46592)
        plan.contextLength = 131072
        let expanded = ContextBudget(model: plan, purpose: .reply)
        let planning = ContextBudget(model: plan, purpose: .lookup)
        #expect(lookup.limit == 31_744 && planning.limit == 130_048)
        #expect(ContextBudget(model: plan, purpose: .reply, projectProposal: true).limit == expanded.limit)
        #expect(ContextBudget(model: plan, purpose: .lookup, projectProposal: true).limit == expanded.limit)
        let input = ModelContext(applicationInstructions: "Answer directly.", currentMessage: .init(role: .user, text: "Summarize."))
        let item = ContextBlock(.reference, citation: "R1", label: "Source", text: String(repeating: "a", count: 70000))
        for budget in [standard, expanded] {
            let fitted = try budget.fit(input, blocks: [item], scores: ["R1": 1])
            #expect(fitted.blocks.isEmpty)
        }
        #expect(throws: ModelExecutionError.inputLimit) { try standard.fit(input, blocks: [item], scores: [:]) }
        #expect(try expanded.fit(input, blocks: [item], scores: [:]).blocks == [item])
        let large = try planning.fit(input, blocks: [item], scores: [:])
        #expect(large.blocks == [item] && planning.accommodates(large) && !lookup.accommodates(large))
        #expect(try expanded.fit(input, blocks: [item], scores: ["R1": 1], readOrder: ["R1": 1]).blocks == [item])
        let unknown = ContextBlock(.reference, citation: "R2", label: "Unrequested", text: item.text)
        #expect(try expanded.fit(input, blocks: [item, unknown], scores: ["R1": 1, "R2": 2],
                                 readOrder: ["R1": 1]).blocks == [item])
        plan.hasCredential = false
        #expect(ContextBudget(model: plan, purpose: .reply).limit == standard.limit)
        #expect(ContextBudget(model: plan, purpose: .lookup).limit == lookup.limit)
        let unbound = ModelProfile(name: plan.name, kind: .chatGPT, endpoint: plan.endpoint, model: plan.model,
                                   hasCredential: true, connectionID: nil, contextLength: 131_072)
        #expect(ContextBudget(model: unbound, purpose: .lookup).limit == lookup.limit)
    }

    @Test(arguments: [8192, 32768, 65536, 131072])
    func grantedHistoryStaysPairedAndExcessFailsOnce(_ window: Int) async throws {
        let pairs = (0..<6).flatMap { n in [
            ModelMessage(role: .user, text: "Question\(n) " + String(repeating: "batch ", count: 1900)),
            ModelMessage(role: .assistant, text: "Receipt\(n)")
        ] }
        let input = ModelContext(applicationInstructions: "Answer directly.", history: pairs,
                                 currentMessage: .init(role: .user, text: "Keep this question."))
        let mandatory = ContextBlock(.reference, citation: "R1", label: "Approved", text: "Keep the evidence.")
        for method in [CloudConnectionMethod.chatGPTSubscription, .openAIKey] {
            let plan = method == .chatGPTSubscription
            let model = ModelProfile(name: "Shared model", kind: method.kind, endpoint: ChatGPTPlan.resource,
                model: "gpt-example", hasCredential: true, connectionID: UUID(), contextLength: window)
            let budget = ContextBudget(model: model, purpose: .reply)
            let large = plan && window > 32768
            #expect((budget.limit > 30208) == large)
            #expect(budget.limit <= window - 2048)
            let fitted = try budget.fit(input, blocks: [mandatory], scores: [:])
            #expect(fitted.history.count.isMultiple(of: 2))
            #expect((fitted.history.count == pairs.count) == large)
            #expect(fitted.blocks == [mandatory])
            let sent = Mutex<[Data]>([])
            let failure = #"{"status":"failed","error":{"code":"context_length_exceeded"}}"#
            let client = ModelClient(exchange: { outbound in
                #expect(!plan)
                let bytes = try #require(outbound.httpBody)
                sent.withLock { $0.append(bytes) }
                return HTTPPayload(statusCode: 200, body: Data(failure.utf8))
            }, exchangeLines: { outbound, receive in
                #expect(plan)
                let bytes = try #require(outbound.httpBody)
                sent.withLock { $0.append(bytes) }
                try await receive(Data("data: {\"type\":\"response.failed\",\"response\":\(failure)}".utf8))
                return 0
            })
            let request = ModelRequest(provider: method.executionProvider, endpoint: URL(string: model.endpoint)!,
                model: model.model, apiKey: "synthetic", context: fitted, cloudMethod: method)
            await #expect(throws: ModelExecutionError.inputLimit) { try await client.generate(request) }
            let records = sent.withLock { $0 }
            #expect(records.count == 1)
            let wire = String(decoding: try #require(records.first), as: UTF8.self)
            #expect(wire.contains("Keep this question.") && wire.contains("Keep the evidence."))
            for n in 0..<6 {
                let kept = n >= 6 - fitted.history.count / 2
                #expect(wire.contains("Question\(n)") == kept && wire.contains("Receipt\(n)") == kept)
            }
        }
    }
}

extension SubscriptionBudgetTests {
    // Ordinary chat can offer earlier messages even without an explicit lookup.
    // Respond to the host protocol, never to a phrase in the user's message.
    static func declineLookup(_ data: Data) throws -> Data? {
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let instructions = body["instructions"] as? String else { throw ModelExecutionError.unexpectedResponse }
        guard instructions.hasPrefix(Lookup.rules), instructions.contains(#"{"action":"answer"}"#) else { return nil }
        return try HomeResearchReceiverTests.ProviderReply.text.events(answer: #"{"action":"answer"}"#).first
    }

    // Rebuild the dispatched plan from the admission snapshot and the sole
    // possible preceding lookup. Only the clock reading comes from the host
    // receipt. The receiver cannot supply an arbitrary instruction suffix.
    static func fitted(_ plan: ContextPlan, model: ModelProfile, in state: ServerState,
                       call: ModelCallRecord, after lookup: (key: UUID, value: ModelCallRecord)? = nil) throws -> ModelContext {
        guard let pin = state.context.requests[call.taskID], pin.attemptID == call.attemptID,
              call.purpose == plan.purpose, call.modelID == model.id else { throw ModelExecutionError.unexpectedResponse }
        guard pin.recordsDocument else { return plan.input }
        let frame = try #require(call.documentFrame)
        var before = state
        if let lookup {
            let row = lookup.value
            try #require(row.taskID == call.taskID && row.attemptID == call.attemptID &&
                         row.purpose == .lookup && call.purpose == .reply && row.receivedAt != nil)
            before.context.calls[lookup.key] = row
        }
        let usage = try before.executionTokenUsage(for: call.taskID, modelID: model.id, purpose: plan.purpose)
        var elapsed: Double = 0
        if let line = frame.meter {
            let prefix = try #require(line.range(of: " Elapsed "))
            elapsed = try #require(Double(line[prefix.upperBound...].prefix { $0 != "s" }))
            try #require(elapsed.isFinite && elapsed >= 0)
        }
        let rebuilt = try plan.metered(usage, model: model, previous: nil, elapsed: elapsed,
            cost: .init(in: before, for: call.taskID), method: pin.basis?.method)
        try #require(rebuilt.publicMeter(in: rebuilt.input) == frame.meter)
        return rebuilt.input
    }

    // This is a separate input budget. Verify its entire menu, current message
    // and lack of historical roles before checking the actual reply frame.
    static func checkLookup(_ data: Data, session: TurnSession, model: ModelProfile, in state: ServerState,
                            lookup: (key: UUID, value: ModelCallRecord), issued: [(UUID, String?)]) throws {
        var copy = session
        guard case let .request(plan) = try copy.prepareLookup(model: model),
              plan.input.history.isEmpty, plan.input.blocks.allSatisfy({ $0.kind == .progress }),
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              body["stream"] as? Bool == true, body["store"] as? Bool == false,
              body["model"] as? String == model.model, body["tools"] == nil,
              body["previous_response_id"] == nil, body["context_management"] == nil,
              body["max_output_tokens"] == nil,
              let instructions = body["instructions"] as? String,
              let input = body["input"] as? [[String: Any]], input.count == 1,
              input[0]["role"] as? String == "user",
              let parts = input[0]["content"] as? [[String: String]] else { throw ModelExecutionError.unexpectedResponse }
        let fitted = try Self.fitted(plan, model: model, in: state, call: lookup.value)
        try #require(ContextBudget(model: model, purpose: .lookup).accommodates(fitted))
        var rules = fitted.applicationInstructions
        var delivered: String?
        if let nonce = plan.dependencies.document?.nonce {
            let marker = "{\"context\":{\"version\":\""
            let pieces = instructions.components(separatedBy: marker)
            try #require(pieces.count == 2)
            let value = String(pieces[1].prefix { $0 != "\"" })
            let id = try #require(UUID(uuidString: value + "0-0000-0000-000000000000"))
            try #require(value == String(id.uuidString.prefix(12)) && value != nonce)
            let actions = try #require(lookup.value.documentFrame?.runtime)
            try #require(["read", "compress", "restore"].allSatisfy(actions.contains))
            let original = marker + nonce + "\""
            try #require(rules.components(separatedBy: original).count == 2)
            rules = rules.replacingOccurrences(of: original, with: marker + value + "\"")
            delivered = value
        }
        #if DEBUG
        try #require(issued.count == 1 && issued.first?.0 == lookup.key)
        try #require(issued[0].1 == delivered)
        #endif
        try #require(instructions.utf8.elementsEqual(rules.utf8))
        let expected = try fitted.referenceBlocks() + [fitted.currentUserText()]
        guard parts.count == expected.count, zip(parts, expected).allSatisfy({ part, text in
            part["type"] == "input_text" && part["text"]?.utf8.elementsEqual(text.utf8) == true
        }) else { throw ModelExecutionError.unexpectedResponse }
    }

    private actor Receiver {
        struct Batch: Sendable {
            let bytes: Int
            let pairs: [Int]
            let lookup: Data?
        }
        private(set) var seen = [Batch]()
        func accept(_ request: URLRequest) throws -> Data {
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
            let input = try #require(body["input"] as? [[String:Any]])
            let roles = input.compactMap { $0["role"] as? String }
            #expect(body["store"] as? Bool == false && body["stream"] as? Bool == true)
            #expect(body["previous_response_id"] == nil && body["context_management"] == nil)
            #expect(body["tools"] == nil && body["max_output_tokens"] == nil)
            let raw = String(decoding:data, as:UTF8.self)
            if let event = try SubscriptionBudgetTests.declineLookup(data) {
                seen.append(.init(bytes:data.count, pairs:[], lookup:data))
                return event
            }
            let n = seen.filter { $0.lookup == nil }.count
            let pairs = (0..<n).filter { raw.contains("SourceRow\($0)End") }
            let replies = (0..<n).filter { raw.contains("AnswerRow\($0)End") }
            #expect(pairs == replies)
            #expect(roles == pairs.flatMap { _ in ["user","assistant"] } + ["user"])
            #expect(raw.contains("SourceRow\(n)End"))
            seen.append(.init(bytes:data.count, pairs:pairs, lookup:nil))
            if n == 9 {
                return Data(#"data: {"type":"response.incomplete","response":{"status":"incomplete","usage":{"input_tokens":117,"output_tokens":31}}}"#.utf8)
            }
            return Data(#"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"AnswerRow\#(n)End"}]}],"usage":{"input_tokens":137,"output_tokens":11,"input_tokens_details":{"cached_tokens":27},"output_tokens_details":{"reasoning_tokens":3}}}}"#.utf8)
        }
    }

    @Test(arguments: [0,32768,65536,131072])
    func sameAccountCatalogHistoryAndUsage(_ advertised: Int) async throws {
        let path = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:path) }
        let (service,owner,plan) = try await signedIn(path) {
            advertised == 0 ? "" : #","context_window":\#(advertised)"#
        }
        let host = service.host
        let peer = try await service.pair(code:host.createInvite(),name:"Other").deviceID
        let app = try await service.enableCloudConnection(try #require(plan.connectionID),deviceID:owner)
        let route = try #require(ChatModelRoute(plan,in:app))
        let chat = try #require(try await service.createChat(
            .init(title:"Preview",role:.task,projectID:nil,areaID:nil,id:nil),deviceID:owner).chats.first)
        let receiver = Receiver()
        let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
                                 exchangeLines:{ request,receive in
            let event = try await receiver.accept(request)
            try await receive(event)
            return event.count
        })
        var gateway = ModelGateway(host:host, store:service.store, chatGPT:service.chatGPT,
                                   localModels:service.localModels, client:client)
        let issued = Mutex<[(UUID, String?)]>([])
        #if DEBUG
        gateway.inspectSubscriptionLookup = { id, nonce in issued.withLock { $0.append((id, nonce)) } }
        #endif
        let registry = ComponentRegistry(workspace:host.directory)
        let budget = ContextBudget(model:plan,purpose:.reply)
        let usable = advertised == 0 ? 32768 : advertised - (advertised-32768)/10
        #expect(budget.limit == usable-2560)
        for i in 0..<10 {
            let text = "SourceRow\(i)End " + (i < 7 ? String(repeating:"春雨轻落。",count:1080) : "Summarize the discussion.")
            let before = await service.store.snapshot()
            var selection = TurnSelection(revision:before.contextRevision ?? 0)
            selection.modelID = route.modelID
            selection.connectionID = route.connectionID
            selection.credentialRevision = route.credentialRevision
            selection.preferenceRevision = before.app.settings.preferenceRevision
            selection.messageOnly = true
            let input = NewMessage(text:text,modelID:route.modelID,approveCloud:true,cloudPreferenceRevision:nil,
                computerObservation:nil, attachments:nil, toolkitResourceID:nil,toolkitMailAccountID:nil,
                selection:i >= 8 ? selection : nil, expectedRoute:route)
            _ = try await service.message(in:chat.id,input:input,deviceID:i.isMultiple(of:2) ? owner : peer)
            let claim = try #require(try await service.store.claimQueuedReply())
            let snapshot = await service.store.snapshot()
            let pin = try #require(snapshot.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work:claim.run,model:plan,snapshot:snapshot)
            var turn = try await TurnSession(pin,latest:fixedState(snapshot),work:claim.run,
                                             model:plan,registry:registry,base:base,
                                             componentStore:service.store,componentHost:host)
            let beforeLookup = turn
            // Large turns open the document menu as soon as a complete
            // dialogue no longer fits. The eighth turn has older history
            // independent of window size. Message-only grants have neither.
            let firstOverflow = advertised <= 32_768 ? 2 : advertised == 65_536 ? 5 : 7
            let expectedLookup = (firstOverflow...7).contains(i)
            if i < 7 { #expect(budget.accommodates(base) == (i < firstOverflow)) }
            #expect(turn.needsLookup == expectedLookup)
            let projected = try turn.plan(.reply,model:plan)
            let previous = await receiver.seen.count
            let previousIssues = issued.withLock { $0.count }
            let status = await AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),
                                            registry:registry,useLoop:true).run()
            let final = await service.store.snapshot()
            let attempts = final.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
            let sent = await receiver.seen.dropFirst(previous)
            let issuedHere = issued.withLock { Array($0.dropFirst(previousIssues)) }
            #if DEBUG
            #expect(issuedHere.count == (expectedLookup ? 1 : 0))
            #endif
            try #require(sent.count == (expectedLookup ? 2 : 1) && attempts.count == sent.count)
            let last = try #require(sent.last)
            try #require(last.lookup == nil)
            let call = try #require(attempts.first { $0.purpose == .reply })
            if expectedLookup {
                let body = try #require(sent.first?.lookup)
                let entry = try #require(final.context.calls.first {
                    $0.value.taskID == claim.run.id && $0.value.purpose == .lookup && $0.value.dispatchedAt != nil
                })
                try Self.checkLookup(body, session: beforeLookup, model: plan, in: snapshot,
                                     lookup: entry, issued: issuedHere)
                let lookup = entry.value
                #expect(lookup.receivedAt != nil && lookup.inputTokens == 41 && lookup.outputTokens == 12)
                #expect(lookup.attemptID == claim.owner.attemptID && lookup.modelID == plan.id)
            }
            #expect(call.attemptID == claim.owner.attemptID && call.modelID == plan.id)
            #expect(last.pairs.count*2 == projected.input.history.count)
            #expect(last.pairs == Array((0..<i).suffix(last.pairs.count)))
            if i >= 8 { #expect(last.pairs.isEmpty) }
            if i == 7 {
                #expect(base.history.count == 12)
                #expect(!last.pairs.contains(0))
                // Each user text alone costs at least 10,800 units.
                // Count only whole pairs and prove that one more cannot fit.
                let minimum = 1080 * 5 * 2
                let expected = min(6,budget.limit / minimum)
                #expect(last.pairs.count == expected)
                #expect(budget.accommodates(projected.input))
                if last.pairs.count < 6 {
                    #expect((last.pairs.count+1) * minimum > budget.limit)
                }
            }
            if i == 9 {
                #expect(status == .failed)
                #expect(call.receivedAt != nil && call.inputTokens == 117 && call.outputTokens == 31)
            } else {
                #expect(status == .completed)
                #expect(call.receivedAt != nil && call.inputTokens == 137 && call.outputTokens == 11)
            }
            if i >= 7 {
                print("cloudPath advertised=\(advertised) usable=\(usable) budget=\(budget.limit) turn=\(i+1) base=\(base.history.count/2) fitted=\(projected.input.history.count/2) sent=\(last.pairs.count) bytes=\(last.bytes) in=\(call.inputTokens ?? -1) out=\(call.outputTokens ?? -1) complete=\(status == .completed)")
            }
        }
    }
}
