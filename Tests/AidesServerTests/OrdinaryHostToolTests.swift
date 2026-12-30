#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Fixed provider frames exercise the ordinary message route, including
/// pending reviews and the actual ledger. Neither adapter can do real I/O.
struct OrdinaryHostToolTests {
    enum Route: Sendable { case api, subscription, local }
    enum Scope: Sendable { case plain, emptySelection, messageOnly, document }
    enum End: Sendable { case approve, declineLast, revoke }
    enum Action: String, Sendable {
        case search = "search_web", open = "open_url", start = "terminal_start", write = "terminal_write"

        var field: (key: String, value: String) {
            switch self {
            case .search: ("query", "blue swatches")
            case .open: ("url", "https://example.org/swatches")
            case .start: ("command", "FIXTURE-PALETTE")
            case .write: ("input", "浅蓝  AX83\n")
            }
        }

        func arguments(textProtocol: Bool) throws -> String {
            var fields: [String: Any] = [field.key: field.value]
            if textProtocol { fields["action"] = rawValue }
            if self == .open { fields["offset"] = 0 }
            if self == .write { fields["session"] = "T1" }
            return String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        }
    }

    private static let paper = "Swatch P843 · 雾蓝"
    private static let filename = "Palette.md"
    private static let previous = ["Earlier question Q83", "Earlier answer A94"]

    private actor Probe: WebAccess, TerminalAccess {
        private let withDocument: Bool
        private var original: ContextBlock?
        private(set) var lookups = 0
        let script: [Action]
        let session = UUID()
        private(set) var effects = [Action]()
        private(set) var frames = 0
        private(set) var initialMenu = Set<String>()
        private(set) var closed = false

        init(_ script: [Action], withDocument: Bool) {
            self.script = script
            self.withDocument = withDocument
        }

        private func record(_ action: Action, _ value: String) {
            effects.append(action)
            #expect(value.utf8.elementsEqual(action.field.value.utf8))
            #expect(!closed)
        }

        func search(query: String) -> [WebHit] {
            record(.search, query)
            return [.init(title: "Palette", url: Action.open.field.value, snippet: "HIT67")]
        }

        func open(url: String, offset: Int) -> WebPage {
            record(.open, url)
            #expect(offset == 0)
            return .init(title: "Palette", url: url, text: "PAGE38", nextOffset: nil)
        }

        func start(command: String) -> TerminalFrame {
            record(.start, command)
            return .init(id: session, text: "READY41", running: true, exitCode: nil, truncated: false)
        }

        func write(id: UUID, input: String) -> TerminalFrame {
            record(.write, input)
            #expect(id == session)
            return .init(id: session, text: "SAVED52", running: false, exitCode: 0, truncated: false)
        }

        func read(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func read(id: UUID, waitSeconds: Int) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func stop(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func close() { closed = true }

        private func next(_ text: String, nativeMenu: Set<String>? = nil) throws -> Action? {
            let step = frames
            frames += 1
            guard step <= script.count else { throw ModelExecutionError.unexpectedResponse }
            let menu = nativeMenu ?? Set([Action.search, .open, .start, .write].map(\.rawValue).filter { text.contains($0) })
            if step == 0 { initialMenu = menu }
            if let previous = effects.last {
                let marker = switch previous {
                case .search: "HIT67"
                case .open: "PAGE38"
                case .start: "READY41"
                case .write: "SAVED52"
                }
                #expect(text.contains(marker))
            }
            guard step < script.count else { return nil }
            try #require(menu.contains(script[step].rawValue))
            return script[step]
        }

        func local(_ request: ModelRequest) throws -> ModelOutput {
            try #require(request.provider == .stub && request.apiKey == nil)
            let action = try next(request.context.reviewableText())
            return ModelOutput(text: try action?.arguments(textProtocol: true) ?? "FINAL74", inputTokens: 22, outputTokens: 8)
        }

        // Inspect the provider payload itself on every answer step, including
        // the final call after a refusal. A trace alone cannot prove delivery.
        private func checkDocument(_ body: ComponentJSON, stream: Bool) throws {
            let input = try #require(body["input"]?.arrayValue)
            try #require(input.count >= 3)
            #expect(input.prefix(3).compactMap { $0["role"]?.stringValue } == ["user", "assistant", "user"])
            #expect(input.prefix(2).compactMap { $0["content"]?.stringValue } == previous)
            let parts = try #require(input[2]["content"]?.arrayValue)
            #expect(parts.last?["text"]?.stringValue == "Pick a colour.")
            let prefix = "Context data (use only for its stated purpose):\n"
            let blocks = try parts.dropLast().compactMap { part -> ContextBlock? in
                guard let text = part["text"]?.stringValue, text.hasPrefix(prefix) else { return nil }
                return try JSONDecoder().decode(ContextBlock.self, from: Data(text.dropFirst(prefix.count).utf8))
            }
            let refs = blocks.filter { $0.kind == .reference }
            try #require(refs.count == 1)
            #expect(refs[0].label.contains(filename) && refs[0].text == paper)
            #expect(body["instructions"]?.stringValue?.contains(paper) == false)
            if let original { #expect(refs[0] == original) } else { original = refs[0] }
            if !stream && frames > 0 {
                let pair = input.filter { $0["call_id"]?.stringValue == "call_fixture_1" }
                try #require(pair.count == 2)
                #expect(pair[0]["type"]?.stringValue == "function_call" && pair[0]["name"]?.stringValue == Action.open.rawValue)
                #expect(pair[1]["type"]?.stringValue == "function_call_output" && pair[1]["output"]?.stringValue?.contains("PAGE38") == true)
            }
            if frames == script.count && effects.count < script.count {
                let last = stream ? blocks.last?.text : input.last?["content"]?.stringValue
                let refusal = try #require(last)
                #expect(refusal.contains("terminal_start") && refusal.contains("Not authorized. No operation performed."))
                #expect(!refusal.contains(Action.start.field.value) && !refusal.contains("READY41"))
                #expect(body["tools"]?.arrayValue?.isEmpty != false)
            }
        }

        func reply(_ request: URLRequest, stream: Bool) throws -> Data {
            let data = try #require(request.httpBody)
            let body = try ComponentJSONDocument.decode(data, path: "request")
            let functions = body["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
            let planning = withDocument && Flagship.Frame.isLookup(body["instructions"]?.stringValue ?? "")
            let action: Action?
            if planning {
                let frame = try Flagship.Frame(request, expectsStream: stream)
                try #require(lookups == 0 && frames == 0 && effects.isEmpty && functions.isEmpty)
                try #require(frame.offers.contains { $0.op == "search_resources" && $0.name == filename })
                lookups += 1
                action = nil
            } else {
                if withDocument { try checkDocument(body, stream: stream) }
                action = try next(String(decoding: data, as: UTF8.self), nativeMenu: stream ? nil : Set(functions))
            }
            let item: [String: Any]
            if let action, !stream {
                item = ["type": "function_call", "status": "completed", "name": action.rawValue,
                        "id": "fc_fixture_\(frames)", "call_id": "call_fixture_\(frames)",
                        "arguments": try action.arguments(textProtocol: false)]
            } else {
                let text = try action?.arguments(textProtocol: true) ?? (planning ? #"{"action":"answer"}"# : "FINAL74")
                item = ["type": "message", "role": "assistant", "status": "completed",
                        "content": [["type": "output_text", "text": text]]]
            }
            let response: [String: Any] = ["status": "completed", "output": [item],
                "usage": ["input_tokens": 22, "output_tokens": 8]]
            if !stream { return try JSONSerialization.data(withJSONObject: response) }
            let event: [String: Any] = ["type": "response.completed", "response": response]
            return Data("data: ".utf8) + (try JSONSerialization.data(withJSONObject: event))
        }
    }

    private func install(_ route: Route, service: AidesService, owner: UUID) async throws -> ModelProfile {
        switch route {
        case .local:
            let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
            try await service.store.update { $0.app.models.append(model); $0.revise() }
            return model
        case .subscription:
            let plan = try await SubscriptionBudgetTests.authorize(service, device: owner)
            let id = try #require(plan.connectionID)
            _ = try await service.enableCloudConnection(id, deviceID: owner)
            return plan
        case .api:
            let app = try await service.saveCloudKey(.init(apiKey: "demo-key", replace: false),
                                                     method: .openAIKey, deviceID: owner)
            let id = try #require(app.cloudConnections?.first { $0.method == .openAIKey }?.id)
            let enabled = try await service.enableCloudConnection(id, deviceID: owner)
            return try #require(enabled.chatModels.first { $0.kind == .openAI })
        }
    }

    private func pending(_ service: AidesService, task: UUID, owner: UUID) async throws -> AgentActionPrompt {
        let deadline = ContinuousClock.now + .seconds(8)
        repeat {
            if let prompt = try await service.reviewToolAction(task: task, device: owner, decision: nil).pending {
                return prompt
            }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        throw ModelExecutionError.unexpectedResponse
    }

    private func check(_ route: Route, _ scope: Scope, _ actions: [Action], end: End = .approve) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path], deviceDescription: .init(family: .mini))
        let probe = Probe(actions, withDocument: scope == .document)
        let reads = Mutex<[UUID]>([])
        let registry = ComponentRegistry(workspace: host.directory, onDocumentRead: { id in
            reads.withLock { $0.append(id) }
        })
        let client = ModelClient(exchange: { request in
            try #require(route == .api)
            return HTTPPayload(statusCode: 200, body: try await probe.reply(request, stream: false))
        }, exchangeLines: { request, receive in
            try #require(route == .subscription)
            let event = try await probe.reply(request, stream: true)
            try await receive(event)
            return event.count
        })
        let service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: client) {
            #","context_window":32768"#
        }
        let owner = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let workspace = try #require(await service.store.snapshot().workspaceID)
        var registration = DeviceCall(.register, workspace: workspace)
        registration.profile = .init(owner, alias: "Studio", enabled: false, description: host.deviceDescription)
        registration.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.deviceCall(registration, device: owner)
        let model = try await install(route, service: service, owner: owner)
        let area = scope == .document ? Area(name: "Studio", icon: .book, sortOrder: 0) : nil
        if let area {
            try await service.store.update { $0.app.areas.append(area); $0.revise() }
        }
        let app = try await service.createChat(
            .init(title: "Synthetic", role: .task, projectID: nil, areaID: area?.id, id: nil), deviceID: owner)
        let chat = try #require(app.chats.first?.id)
        let target = try #require(ChatModelRoute(model, in: app))
        let document: LibraryDocument?
        if let area {
            try await SubscriptionHistoryReplayTests.seed([Self.previous], in: service, chat: chat, owner: owner,
                                                          route: target, model: model)
            document = try await service.store.update { state in
                try registry.install(LocalImport(at: ComponentTests.library), state: &state)
                var binding = ComponentBinding(area: area.id, component: try #require(state.installed?.keys.first),
                                               kind: .connector, entry: "documents")
                binding.eligible = true
                try state.bind(binding)
                let bytes = Data(Self.paper.utf8)
                let doc = LibraryDocument(binding: binding.id, name: Self.filename, digest: LocalImport.digest(bytes), version: 1)
                try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
                try bytes.write(to: registry.file(doc.id))
                state.documents = [doc]
                state.revise()
                return doc
            }
        } else { document = nil }
        let state = await service.store.snapshot()
        let offer = try #require(state.agentToolOffer(for: owner))
        var selection = TurnSelection(revision: state.contextRevision ?? 0)
        selection.modelID = model.id
        selection.connectionID = target.connectionID
        selection.credentialRevision = target.credentialRevision
        selection.preferenceRevision = state.app.settings.preferenceRevision
        if scope == .messageOnly { selection.messageOnly = true }
        if let document {
            let selected = try #require(state.app.chats.first { $0.id == chat })
            let menu = try OperationGateway(registry: registry).options(OptionsRequest(selected), device: owner, in: state)
            let option = try #require(menu.options().first { $0.kind == .reference && $0.id == document.id })
            selection.approved = [option.id]
            selection.documents = [option.id]
            #expect(!selection.lookup)
        }
        let request = NewMessage(text: "Pick a colour.", modelID: model.id, approveCloud: !model.kind.isLocal,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: scope == .plain ? nil : selection, expectedRoute: target, requestID: UUID())
        try #require(request.inputPolicyVersion == 3 && request.selection?.agentTools == nil && request.agentToolProof == nil)
        let queued = try await service.message(in: chat, input: request, deviceID: owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let queuedSummary = try #require(queued.tasks.first { $0.id == task })
        #expect(queuedSummary.status == .queued && queuedSummary.agentActionReview != true)
        let live = await service.store.snapshot().chatState(for: owner)
        let running = try #require(live.tasks.first { $0.id == task })
        let ordinary = scope != .messageOnly
        #expect(running.status == .running && (running.agentActionReview == true) == ordinary)
        if ordinary {
            #expect(try await service.reviewToolAction(task: task, device: owner, decision: nil).pending == nil)
        }
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: registry, useLoop: true, web: probe, terminal: probe)
        let job = Task {
            await ModelClient.$stubReceiver.withValue({ try await probe.local($0) }) { await runtime.run() }
        }
        var accepted = [Action]()
        var previousProof: String?
        var seen = Set<UUID>()
        do {
            for (i, action) in actions.enumerated() {
                let prompt = try await pending(service, task: task, owner: owner)
                let isNew = seen.insert(prompt.id).inserted
                try #require(isNew)
                try #require(prompt.task == task && prompt.modelID == model.id && prompt.offer == offer)
                if document != nil && i > 0 {
                    let pin = try #require(await service.store.snapshot().context.requests[task])
                    #expect(pin.hostActionAttempt == claim.owner.attemptID)
                    #expect(pin.deviceID == owner && prompt.offer.host == owner && prompt.offer.workspace == workspace)
                }
                try #require(prompt.action == action.rawValue && prompt.value.utf8.elementsEqual(action.field.value.utf8))
                try #require(prompt.offset == (action == .open ? 0 : nil))
                try #require(prompt.session == (action == .write ? "T1" : nil))
                try #require(await probe.effects == accepted)
                await #expect(throws: (any Error).self) {
                    try await service.reviewToolAction(task: task, device: peer, decision: nil)
                }
                let stale = try previousProof ?? host.createDesktopProof(workspace: workspace, device: peer)
                await #expect(throws: (any Error).self) {
                    try await service.reviewToolAction(task: task, device: owner,
                        decision: .init(id: prompt.id, allow: true, proof: stale))
                }
                // Even a fresh local proof cannot be spent on another prompt.
                let wrong = try host.createDesktopProof(workspace: workspace, device: owner)
                await #expect(throws: (any Error).self) {
                    try await service.reviewToolAction(task: task, device: owner,
                        decision: .init(id: UUID(), allow: true, proof: wrong))
                }
                let proof = try host.createDesktopProof(workspace: workspace, device: owner)
                if end == .revoke {
                    _ = try await service.revoke(owner, deviceID: peer)
                    await #expect(throws: (any Error).self) {
                        try await service.reviewToolAction(task: task, device: owner,
                            decision: .init(id: prompt.id, allow: true, proof: proof))
                    }
                    break
                }
                let allow = end != .declineLast || i + 1 < actions.count
                try #require(await probe.effects == accepted)
                _ = try await service.reviewToolAction(task: task, device: owner,
                    decision: .init(id: prompt.id, allow: allow, proof: proof))
                if allow { accepted.append(action) }
                previousProof = proof
            }
        } catch {
            job.cancel()
            _ = await job.value
            throw error
        }
        let status = await job.value
        let final = await service.store.snapshot()
        let calls = final.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
        let menu = await probe.initialMenu
        for action in [Action.search, .open, .start] { #expect(menu.contains(action.rawValue) == ordinary) }
        #expect(await probe.effects == accepted)
        let plans = await probe.lookups
        #expect(await probe.frames == calls.count - plans)
        #expect(plans == (scope == .document ? 1 : 0))
        #expect(calls.filter { $0.purpose == .lookup }.count == plans)
        if end == .revoke {
            #expect(status != .completed && calls.count == 1)
            return
        }
        #expect(status == .completed && calls.count == actions.count + 1 + plans)
        #expect(calls.filter { $0.purpose == .reply }.count == actions.count + 1)
        #expect(calls.allSatisfy { $0.receivedAt != nil && $0.modelID == model.id && $0.attemptID == claim.owner.attemptID })
        if let document {
            #expect(reads.withLock { !$0.isEmpty && Set($0) == [document.id] })
            let sources = try #require(final.context.traces[task]?.sources)
            #expect(sources.filter { $0.kind == .reference }.map(\.location.id) == [document.id])
            #expect(seen.count == actions.count)
        }
        let view = final.chatState(for: owner)
        #expect(view.tasks.first { $0.id == task }?.agentActionReview != true)
        let messages = try #require(view.chats.first { $0.id == chat }?.messages)
        let text = try #require(messages.first { $0.role == .assistant && $0.id == task }?.text)
        #expect(text.contains("FINAL74"))
        if document != nil { #expect(text.contains(Action.open.field.value)) }
        if actions.contains(.start) { #expect(await probe.closed) }
    }

    @Test func nativeMenuKeepsTheOriginalRoleAndReferenceSequence() throws {
        let original = ModelContext(applicationInstructions: "Host instructions.",
            preference: .init(text: "Reply in paragraphs.", revision: 2),
            history: [.init(role: .user, text: "Previous Q83"), .init(role: .assistant, text: "Earlier A94")],
            currentMessage: .init(role: .user, text: "Current M36", sourceMessageID: UUID()))
        let source = ContextBlock(.reference, citation: "R1", label: "Row", text: "Kite K53")
        let base = original.including([source], localOnly: false, removalOrder: [])
        let messages = try WireMessage.encodeConversation(base, textBlockType: .inputText)
        let expected = try JSONDecoder().decode([ComponentJSON].self, from: JSONEncoder().encode(messages))
        let result = ContextBlock(.progress, citation: "tool1", label: "Untrusted tool result", text: "Page H46")
        var next = base.including([source, result], localOnly: false, removalOrder: [])
        let functions = ResponseFunctions(tools: [], replay: [:], originalBlockCount: 1)
        next.responseFunctions = functions
        let payload = try functions.payload(in: next)
        let items = try #require(payload["input"]?.arrayValue)
        #expect(Array(items.dropLast()) == expected)
        #expect(items.last?["content"]?.stringValue?.contains("Page H46") == true)
        #expect(throws: (any Error).self) { try ResponseFunctions(tools: [], replay: [:]).payload(in: next) }
        #expect(throws: (any Error).self) {
            try functions.payload(in: next.including([source, source], localOnly: false, removalOrder: []))
        }
        #expect(throws: (any Error).self) {
            try functions.payload(in: next.including([source, result], localOnly: true, removalOrder: []))
        }
    }

    @Test(arguments: [Route.api, .subscription, .local], [Scope.plain, .emptySelection, .messageOnly])
    func directReplyUsesOneFrame(_ route: Route, _ scope: Scope) async throws {
        try await check(route, scope, [])
    }

    @Test(arguments: [Route.api, .subscription, .local])
    func confirmsEachExactAction(_ route: Route) async throws {
        try await check(route, route == .subscription ? .emptySelection : .plain,
                        [.search, .open, .start, .write])
    }

    @Test(arguments: [Route.api, .subscription], [End.approve, .declineLast])
    func selectedDocumentSurvivesHostReviews(_ route: Route, _ end: End) async throws {
        try await check(route, .document, [.open, .start], end: end)
    }

    @Test(arguments: [Action.search, .open, .start, .write])
    func refusalNeverDispatchesTheDeclinedAction(_ action: Action) async throws {
        try await check(.api, .emptySelection, action == .write ? [.start, .write] : [action], end: .declineLast)
    }

    @Test(arguments: [Action.search, .start])
    func revokingOwnerVoidsPendingReview(_ action: Action) async throws {
        try await check(.local, .plain, [action], end: .revoke)
    }
}
#endif
