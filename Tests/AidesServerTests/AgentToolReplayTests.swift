#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import Vapor

/// Offline substitutes below the normal grant, dispatch and completion checks.
/// Never turn the fixture's free-form responses into network or shell requests.
struct AgentToolReplayTests {
    enum Route: String, Codable, Sendable { case subscription, api, local }
    private enum Invalid: Error { case fixture, route, grant, transport, script, ledger }
    private struct Story: Codable, Sendable {
        let route: Route
        let ask: String
        let web: Bool
        let terminal: Bool
        let scripts: [String]?
    }

    private struct Report: Encodable {
        var stage = "fixture"
        var status: String?
        var rejection: Int?
        var failure: String?
        var answer: String?
        var peerAnswer: String?
        var phases = [String]()
        var frames = [String]()
        var calls = [String]()
        var received = 0
        var inputTokens = 0
        var outputTokens = 0
        var tasks = 0
        var actions = [String]()
        var terminalClosed = false
    }

    private actor Tools: WebAccess, TerminalAccess {
        static let url = "https://example.org/synthetic"
        static let first = "PAGE-A: indigo."
        static let last = "PAGE-B: ochre."
        private(set) var actions = [String]()
        private(set) var closed = false
        private var id: UUID?
        private var opened = false

        func search(query: String) throws -> [WebHit] {
            actions.append("search_web")
            return [.init(title: "Palette", url: Self.url, snippet: "SNIPPET-A: two colours.")]
        }

        func open(url: String, offset: Int) throws -> WebPage {
            actions.append("open_url")
            guard url == Self.url else { throw WebAccessError.denied }
            let next = Self.first.utf8.count
            guard offset == 0 || (opened && offset == next) else { throw WebAccessError.invalidOffset }
            opened = true
            return .init(title: "Palette", url: url, text: offset == 0 ? Self.first : Self.last,
                         nextOffset: offset == 0 ? next : nil)
        }

        func start(command: String) throws -> TerminalFrame {
            actions.append("terminal_start")
            guard id == nil, !closed else { throw TerminalAccessError.busy }
            let key = UUID()
            id = key
            return .init(id: key, text: "FAKE-READY\n", running: true, exitCode: nil, truncated: false)
        }

        func read(id: UUID) throws -> TerminalFrame {
            actions.append("terminal_read")
            guard self.id == id else { throw TerminalAccessError.missing }
            return .init(id: id, text: "FAKE-WAITING\n", running: true, exitCode: nil, truncated: false)
        }

        func write(id: UUID, input: String) throws -> TerminalFrame {
            actions.append("terminal_write")
            guard self.id == id else { throw TerminalAccessError.missing }
            self.id = nil
            return .init(id: id, text: "FAKE-RECEIVED: " + input, running: false, exitCode: 0, truncated: false)
        }

        func stop(id: UUID) throws -> TerminalFrame {
            actions.append("terminal_stop")
            guard self.id == id else { throw TerminalAccessError.missing }
            self.id = nil
            return .init(id: id, text: "FAKE-STOPPED", running: false, exitCode: nil, truncated: false)
        }

        func close() { id = nil; closed = true }
    }

    private actor Receiver {
        let io: ProbeExchange
        private(set) var frames = [String]()
        init(_ io: ProbeExchange) { self.io = io }

        func next(_ body: Data) async throws -> ProbeExchange.Proposal {
            let step = frames.count
            guard step < 4 else { throw Invalid.transport }
            frames.append(LocalImport.digest(body))
            if let scripts = io.scripts, !scripts.indices.contains(step) { throw Invalid.script }
            return try await ProbeExchange.exchange(data: body, request: io.file(step, "request"),
                proposal: io.file(step, "proposal"), script: io.scripts?[step])
        }

        func reply(_ request: URLRequest, streaming: Bool) async throws -> Data {
            guard let data = request.httpBody else { throw Invalid.transport }
            let proposal = try await next(data)
            let item: [String: Any] = ["type": "message", "role": "assistant",
                "content": [["type": "output_text", "text": proposal.text]]]
            let output: [String: Any] = ["status": "completed", "output": [item],
                "usage": ["input_tokens": proposal.inputTokens, "output_tokens": proposal.outputTokens]]
            if !streaming { return try JSONSerialization.data(withJSONObject: output) }
            let event: [String: Any] = ["type": "response.completed", "response": output]
            return Data("data: ".utf8) + (try JSONSerialization.data(withJSONObject: event))
        }

        func local(_ request: ModelRequest) async throws -> ModelOutput {
            guard request.provider == .stub, request.apiKey == nil else { throw Invalid.transport }
            let view = ["model": request.model, "reviewableText": try request.context.reviewableText()]
            let value = try await next(JSONEncoder().encode(view))
            return ModelOutput(text: value.text, inputTokens: value.inputTokens, outputTokens: value.outputTokens)
        }
    }

    private func model(_ route: Route, service: AidesService, owner: UUID) async throws -> ModelProfile {
        switch route {
        case .subscription:
            let plan = try await SubscriptionBudgetTests.authorize(service, device: owner)
            guard let connection = plan.connectionID else { throw Invalid.route }
            _ = try await service.enableCloudConnection(connection, deviceID: owner)
            return plan
        case .api:
            let saved = try await service.saveCloudKey(.init(apiKey: "demo-key", replace: false),
                                                       method: .openAIKey, deviceID: owner)
            guard let connection = saved.cloudConnections?.first(where: { $0.method == .openAIKey }) else {
                throw Invalid.route
            }
            let app = try await service.enableCloudConnection(connection.id, deviceID: owner)
            guard let profile = app.chatModels.first(where: { $0.kind == .openAI }) else { throw Invalid.route }
            return profile
        case .local:
            let profile = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
            try await service.store.update { state in
                state.app.models.append(profile)
                state.revise()
            }
            return profile
        }
    }

    private func run(_ story: Story, folder: URL) async throws -> Report {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let io = ProbeExchange(folder: folder, scripts: story.scripts)
        let receiver = Receiver(io)
        let tools = Tools()
        var report = Report()
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path], deviceDescription: .init(family: .mini))
        let client = ModelClient(exchange: { request in
            guard story.route == .api else { throw Invalid.transport }
            return HTTPPayload(statusCode: 200, body: try await receiver.reply(request, streaming: false))
        }, exchangeLines: { request, receive in
            guard story.route == .subscription else { throw Invalid.transport }
            let event = try await receiver.reply(request, streaming: true)
            try await receive(event)
            return event.count
        })
        let service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: client) {
            #","context_window":32768"#
        }
        let owner = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        guard let workspace = await service.store.snapshot().workspaceID else { throw Invalid.fixture }
        var register = DeviceCall(.register, workspace: workspace)
        register.profile = .init(owner, alias: "Studio", enabled: false, description: host.deviceDescription)
        register.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.deviceCall(register, device: owner)
        let profile = try await model(story.route, service: service, owner: owner)
        let created = try await service.createChat(
            .init(title: "Tool fixture", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: owner)
        let snapshot = await service.store.snapshot()
        guard let chat = created.chats.first?.id, let route = ChatModelRoute(profile, in: snapshot.app),
              let offer = snapshot.agentToolOffer(for: owner) else { throw Invalid.grant }
        var selection = TurnSelection(revision: snapshot.contextRevision ?? 0)
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.agentTools = .init(offer: offer, web: story.web, terminal: story.terminal)
        var input = NewMessage(text: story.ask, modelID: route.modelID, approveCloud: !profile.kind.isLocal,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        input.agentToolProof = try host.createDesktopProof(workspace: workspace, device: owner)
        report.stage = "admission"
        do {
            _ = try await service.message(in: chat, input: input, deviceID: owner, agentToolRoute: true)
        } catch let error as Abort {
            report.rejection = Int(error.status.code)
            report.tasks = await service.store.snapshot().runs.count
            return report
        }
        guard let claim = try await service.store.claimQueuedReply(), claim.chatID == chat,
              claim.reviewModelID == nil else { throw Invalid.ledger }
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: host.directory), useLoop: true, web: tools, terminal: tools)
        let status = await ModelClient.$stubReceiver.withValue({ request in
            guard story.route == .local else { throw Invalid.transport }
            return try await receiver.local(request)
        }) { await runtime.run() }
        let state = await service.store.snapshot()
        let task = claim.run.id
        let progress = try await service.taskProgress(task, after: 0, deviceID: peer)
        let calls = state.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
            .sorted { $0.reservedAt < $1.reservedAt }
        report.stage = "runtime"
        report.status = status.rawValue
        report.tasks = state.runs.count
        report.failure = state.runs.first(where: { $0.id == task })?.error
        report.phases = progress.events.map { $0.phase.rawValue }
        report.frames = await receiver.frames
        report.actions = await tools.actions
        report.terminalClosed = await tools.closed
        report.calls = calls.map { $0.purpose.rawValue }
        report.received = calls.filter { $0.receivedAt != nil }.count
        report.inputTokens = calls.reduce(0) { $0 + ($1.inputTokens ?? 0) }
        report.outputTokens = calls.reduce(0) { $0 + ($1.outputTokens ?? 0) }
        func answer(_ device: UUID) -> String? {
            state.chatState(for: device).chats.first(where: { $0.id == chat })?.messages
                .first(where: { $0.id == task && $0.role == .assistant })?.text
        }
        report.answer = answer(owner)
        report.peerAnswer = answer(peer)
        guard report.tasks == 1, calls.count == report.frames.count, calls.allSatisfy({
            $0.attemptID == claim.owner.attemptID && $0.modelID == profile.id && $0.subagent == nil
        }) else { throw Invalid.ledger }
        if status == .completed {
            guard !calls.isEmpty, calls.count == report.received, report.answer != nil,
                  progress.summary?.status == .completed else { throw Invalid.ledger }
            report.stage = "complete"
        }
        return report
    }

    @Test(arguments: [Route.subscription, .api, .local])
    func searchThenOpen(_ route: Route) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let story = Story(route: route, ask: "Find the palette and read its two colours.", web: true, terminal: false,
            scripts: [#"{"action":"search_web","query":"palette"}"#,
                      #"{"action":"open_url","url":"https://example.org/synthetic","offset":0}"#,
                      #"{"action":"open_url","url":"https://example.org/synthetic","offset":15}"#,
                      "Indigo and ochre."])
        let result = try await run(story, folder: folder)
        try #require(result.stage == "complete" && result.frames.count == 4)
        #expect(result.actions == ["search_web", "open_url", "open_url"])
        #expect(result.calls == Array(repeating: "reply", count: 4))
        #expect(result.received == 4)
        #expect(result.answer?.hasPrefix("Indigo and ochre.") == true)
        #expect(result.answer?.contains("](" + Tools.url + ")") == true)
        #expect(result.answer == result.peerAnswer)
        #expect(result.inputTokens == 44 && result.outputTokens == 28)
        let wire = ProbeExchange(folder: folder, scripts: nil)
        let bodies = try (0..<4).map { try String(contentsOf: wire.file($0, "request"), encoding: .utf8) }
        #expect(!bodies[0].contains("SNIPPET-A") && bodies[1].contains("SNIPPET-A"))
        #expect(!bodies[1].contains("indigo") && bodies[2].contains("indigo"))
        #expect(!bodies[2].contains("ochre") && bodies[3].contains("ochre"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AGENT_TOOL_REPLAY"] == "synthetic"))
    func replay() async throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_AGENT_TOOL_DIRECTORY"] else {
            throw Invalid.fixture
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let story = try JSONDecoder().decode(Story.self, from: Data(contentsOf: folder.appending(path: "story.json")))
        let result = try await run(story, folder: folder)
        try JSONEncoder().encode(result).write(to: folder.appending(path: "result.json"), options: .withoutOverwriting)
    }
}
#endif
