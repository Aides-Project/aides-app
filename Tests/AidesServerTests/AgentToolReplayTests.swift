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
    enum Event: String, Codable, Sendable { case peerProof, spentProof, revokeFirst, cancelSecond, approve, deny, refusal, mixedRefusal }
    private enum Invalid: Error { case fixture, route, grant, transport, script, ledger }
    private struct Story: Codable, Sendable {
        let route: Route
        let ask: String
        let web: Bool
        let terminal: Bool
        let scripts: [String]?
        var event: Event? = nil
    }

    private struct Review: Encodable, Sendable {
        let action: String
        let valueSHA256: String
        let offset: Int?
        let allow: Bool
    }

    private struct Report: Encodable {
        var stage = "fixture"
        var status: String?
        var committedStatus: String?
        var rejection: Int?
        var failure: String?
        var answer: String?
        var peerAnswer: String?
        var phases = [String]()
        var reviews = [Review]()
        var frames = [String]()
        var calls = [String]()
        var received = 0
        var inputTokens = 0
        var outputTokens = 0
        var tasks = 0
        var actions = [String]()
        var terminalClosed = false
    }

    // Not Decodable or part of Story. Only the two explicit integration
    // controls below can select a real adapter, never the replay CLI.
    private enum Fixed: Sendable { case shell, page }

    private actor Tools: WebAccess, TerminalAccess {
        static let publicExample = "https://example.org/"
        static let command = #"printf 'PTY-%s\n' READY; IFS= read -r colour && printf 'PTY-VALUE:%s\n' "$colour"; IFS= read -r stop"#
        static let reply = "teal\n"
        private let fixed: Fixed?
        private let terminal: (any TerminalAccess)?
        private var written = false

        init(fixed: Fixed?, directory: URL) throws {
            self.fixed = fixed
            if fixed == .shell {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                terminal = HostTerminal(directory: directory)
            } else { terminal = nil }
        }

        static let url = "https://example.org/synthetic"
        static let first = "PAGE-A: indigo."
        static let last = "PAGE-B: ochre."
        private(set) var actions = [String]()
        private(set) var closed = false
        private var id: UUID?
        private var opened = false

        func search(query: String) throws -> [WebHit] {
            actions.append("search_web")
            guard fixed == nil else { throw WebAccessError.denied }
            return [.init(title: "Palette", url: Self.url, snippet: "SNIPPET-A: two colours.")]
        }

        func open(url: String, offset: Int) async throws -> WebPage {
            actions.append("open_url")
            if let fixed {
                guard fixed == .page, !opened, offset == 0, url.utf8.elementsEqual(Self.publicExample.utf8)
                else { throw WebAccessError.denied }
                opened = true
                return try await PublicWebClient().open(url: Self.publicExample, offset: 0)
            }
            guard url == Self.url else { throw WebAccessError.denied }
            let next = Self.first.utf8.count
            guard offset == 0 || (opened && offset == next) else { throw WebAccessError.invalidOffset }
            opened = true
            return .init(title: "Palette", url: url, text: offset == 0 ? Self.first : Self.last,
                         nextOffset: offset == 0 ? next : nil)
        }

        func start(command: String) async throws -> TerminalFrame {
            actions.append("terminal_start")
            guard id == nil, !closed else { throw TerminalAccessError.busy }
            if let fixed {
                guard fixed == .shell, let terminal, actions.count == 1,
                      command.utf8.elementsEqual(Self.command.utf8) else { throw TerminalAccessError.invalid }
                let frame = try await terminal.start(command: Self.command)
                id = frame.id
                return frame
            }
            let key = UUID()
            id = key
            return .init(id: key, text: "FAKE-READY\n", running: true, exitCode: nil, truncated: false)
        }

        func read(id: UUID) async throws -> TerminalFrame {
            actions.append("terminal_read")
            guard self.id == id else { throw TerminalAccessError.missing }
            if let terminal { return try await terminal.read(id: id) }
            return .init(id: id, text: "FAKE-WAITING\n", running: true, exitCode: nil, truncated: false)
        }

        func write(id: UUID, input: String) async throws -> TerminalFrame {
            actions.append("terminal_write")
            guard self.id == id else { throw TerminalAccessError.missing }
            if let terminal {
                guard !written, input.utf8.elementsEqual(Self.reply.utf8) else { throw TerminalAccessError.invalid }
                written = true
                return try await terminal.write(id: id, input: Self.reply)
            }
            self.id = nil
            return .init(id: id, text: "FAKE-RECEIVED: " + input, running: false, exitCode: 0, truncated: false)
        }

        func stop(id: UUID) async throws -> TerminalFrame {
            actions.append("terminal_stop")
            guard self.id == id else { throw TerminalAccessError.missing }
            self.id = nil
            if let terminal { return try await terminal.stop(id: id) }
            return .init(id: id, text: "FAKE-STOPPED", running: false, exitCode: nil, truncated: false)
        }

        func close() async {
            id = nil
            closed = true
            await terminal?.close()
        }
    }

    private actor Receiver {
        let io: ProbeExchange
        private(set) var frames = [String]()
        private var interrupt: (@Sendable (Int) async throws -> Void)?
        let event: Event?
        init(_ io: ProbeExchange, event: Event?) { self.io = io; self.event = event }

        func onProposal(_ callback: (@Sendable (Int) async throws -> Void)?) {
            interrupt = callback
        }

        func next(_ body: Data) async throws -> ProbeExchange.Proposal {
            let step = frames.count
            guard step < 7 else { throw Invalid.transport }
            frames.append(LocalImport.digest(body))
            if let scripts = io.scripts, !scripts.indices.contains(step) { throw Invalid.script }
            let proposal = try await ProbeExchange.exchange(data: body, request: io.file(step, "request"),
                proposal: io.file(step, "proposal"), script: io.scripts?[step])
            // The body has passed dispatch. Change real state before the provider replies.
            try await interrupt?(step)
            return proposal
        }

        func reply(_ request: URLRequest, streaming: Bool) async throws -> Data {
            guard let data = request.httpBody else { throw Invalid.transport }
            let proposal = try await next(data)
            var parts = [["type": "output_text", "text": proposal.text]]
            if event == .refusal { parts = [["type": "refusal", "refusal": proposal.text]] }
            if event == .mixedRefusal { parts.insert(["type": "refusal", "refusal": ""], at: 0) }
            let item: [String: Any] = ["type": "message", "role": "assistant", "content": parts]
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

    // No model-supplied proof. Drive the same pending action and one-shot
    // host decision as the desktop. Record only the action and value digest.
    private static func review(_ story: Story, service: AidesService, task: UUID, owner: UUID,
                               offer: AgentToolOffer, model: UUID) async throws -> [Review] {
        guard story.web && story.terminal else { return [] }
        var decisions = [Review]()
        var seen = Set<UUID>()
        let allow = story.event == .approve
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { break }
            do {
                let state = try await service.reviewToolAction(task: task, device: owner, decision: nil)
                guard let pending = state.pending else { continue }
                guard pending.task == task, pending.offer == offer, pending.modelID == model,
                      seen.insert(pending.id).inserted else { throw Invalid.grant }
                let proof = try service.host.createDesktopProof(workspace: offer.workspace, device: owner)
                _ = try await service.reviewToolAction(task: task, device: owner,
                    decision: .init(id: pending.id, allow: allow, proof: proof))
                decisions.append(Review(action: pending.action,
                    valueSHA256: LocalImport.digest(Data(pending.value.utf8)), offset: pending.offset, allow: allow))
            } catch {
                let status = await service.store.snapshot().runs.first { $0.id == task }?.status
                if status?.isTerminal == true || Task.isCancelled { break }
                _ = try? await service.cancelTask(task, deviceID: owner)
                throw error
            }
        }
        return decisions
    }

    private func run(_ story: Story, folder: URL, fixed: Fixed? = nil) async throws -> Report {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let io = ProbeExchange(folder: folder, scripts: story.scripts)
        let receiver = Receiver(io, event: story.event)
        let tools = try Tools(fixed: fixed, directory: root.appending(path: "shell"))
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
        let enabled = story.web || story.terminal
        if enabled { selection.agentTools = .init(offer: offer, web: story.web, terminal: story.terminal) }
        var input = NewMessage(text: story.ask, modelID: route.modelID, approveCloud: !profile.kind.isLocal,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: enabled ? selection : nil, expectedRoute: route,
            requestID: UUID())
        if enabled {
            input.agentToolProof = story.event == .spentProof ? register.localProof
                : try host.createDesktopProof(workspace: workspace, device: story.event == .peerProof ? peer : owner)
        }
        report.stage = "admission"
        do {
            _ = try await service.message(in: chat, input: input, deviceID: owner, agentToolRoute: enabled)
        } catch let error as Abort {
            report.rejection = Int(error.status.code)
            report.tasks = await service.store.snapshot().runs.count
            return report
        }
        guard let claim = try await service.store.claimQueuedReply(), claim.chatID == chat,
              claim.reviewModelID == nil else { throw Invalid.ledger }
        let task = claim.run.id
        if let event = story.event {
            await receiver.onProposal { step in
                if step == 0 && event == .revokeFirst { _ = try await service.revoke(owner, deviceID: peer) }
                if step == 1 && event == .cancelSecond { _ = try await service.cancelTask(task, deviceID: owner) }
            }
        }
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: host.directory), useLoop: true, web: tools, terminal: tools)
        let review = Task {
            try await Self.review(story, service: service, task: task, owner: owner, offer: offer, model: profile.id)
        }
        let status = await ModelClient.$stubReceiver.withValue({ request in
            guard story.route == .local else { throw Invalid.transport }
            return try await receiver.local(request)
        }) { await runtime.run() }
        let terminalClosed = await tools.closed
        if fixed == .shell && !terminalClosed { await tools.close() }
        review.cancel()
        await receiver.onProposal(nil)
        report.reviews = try await review.value
        let state = await service.store.snapshot()
        let progress = try await service.taskProgress(task, after: 0, deviceID: peer)
        let calls = state.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
            .sorted { $0.reservedAt < $1.reservedAt }
        report.stage = "runtime"
        report.status = status.rawValue
        report.committedStatus = progress.summary?.status.rawValue
        report.tasks = state.runs.count
        report.failure = state.runs.first(where: { $0.id == task })?.error
        report.phases = progress.events.map { $0.phase.rawValue }
        report.frames = await receiver.frames
        report.actions = await tools.actions
        report.terminalClosed = terminalClosed
        report.calls = calls.map { $0.purpose.rawValue }
        report.received = calls.filter { $0.receivedAt != nil }.count
        report.inputTokens = calls.reduce(0) { $0 + ($1.inputTokens ?? 0) }
        report.outputTokens = calls.reduce(0) { $0 + ($1.outputTokens ?? 0) }
        func answer(_ device: UUID) -> String? {
            state.chatState(for: device).chats.first(where: { $0.id == chat })?.messages
                .first(where: { $0.id == task && $0.role == .assistant })?.text
        }
        if state.app.devices.contains(where: { $0.id == owner }) { report.answer = answer(owner) }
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

    private func check(_ story: Story, fixed: Fixed? = nil,
                       _ verify: (Report, [String]) throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let report = try await run(story, folder: folder, fixed: fixed)
        let wire = ProbeExchange(folder: folder, scripts: nil)
        let bodies = try report.frames.indices.map { try String(contentsOf: wire.file($0, "request"), encoding: .utf8) }
        try verify(report, bodies)
    }

    @Test(arguments: [Route.api, .subscription], [Event.refusal, .mixedRefusal])
    func aRefusalCannotExecute(_ route: Route, _ event: Event) async throws {
        for proposal in [#"{"action":"search_web","query":"palette"}"#,
                         #"{"action":"terminal_start","command":"pwd"}"#] {
            let story = Story(route: route, ask: "Check the synthetic sample.", web: true, terminal: true,
                              scripts: [proposal], event: event)
            try await check(story) { result, bodies in
                #expect(bodies.count == 1)
                #expect(result.stage == "runtime" && result.committedStatus == "failed")
                #expect(result.actions.isEmpty && result.reviews.isEmpty)
                #expect(result.answer == nil && result.peerAnswer == nil)
            }
        }
    }

    @Test(arguments: [Route.subscription, .api, .local])
    func searchThenOpen(_ route: Route) async throws {
        let story = Story(route: route, ask: "Find the palette and read its two colours.", web: true, terminal: false,
            scripts: [#"{"action":"search_web","query":"palette"}"#,
                      #"{"action":"open_url","url":"https://example.org/synthetic","offset":0}"#,
                      #"{"action":"open_url","url":"https://example.org/synthetic","offset":15}"#,
                      "Indigo and ochre."])
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 4)
            #expect(result.actions == ["search_web", "open_url", "open_url"])
            #expect(result.calls == Array(repeating: "reply", count: 4))
            #expect(result.received == 4)
            #expect(result.answer?.hasPrefix("Indigo and ochre.") == true)
            #expect(result.answer?.contains("](" + Tools.url + ")") == true)
            #expect(result.answer == result.peerAnswer)
            #expect(result.inputTokens == 44 && result.outputTokens == 28)
            #expect(!bodies[0].contains("SNIPPET-A") && bodies[1].contains("SNIPPET-A"))
            #expect(!bodies[1].contains("indigo") && bodies[2].contains("indigo"))
            #expect(!bodies[2].contains("ochre") && bodies[3].contains("ochre"))
        }
    }

    @Test(arguments: [true, false])
    func interactiveSession(_ stop: Bool) async throws {
        let finish = stop ? #"{"action":"terminal_stop","session":"T1"}"#
            : #"{"action":"terminal_write","session":"T1","input":"blue\n"}"#
        let story = Story(route: .api, ask: "Use the terminal to check the test session.", web: false, terminal: true,
            scripts: [#"{"action":"terminal_start","command":"read colour"}"#,
                      #"{"action":"terminal_read","session":"T1"}"#, finish, "Session complete."])
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 4)
            let last = stop ? "terminal_stop" : "terminal_write"
            #expect(result.actions == ["terminal_start", "terminal_read", last])
            #expect(bodies[1].contains("FAKE-READY") && bodies[1].contains("T1"))
            #expect(bodies[2].contains("FAKE-WAITING"))
            #expect(bodies[3].contains(stop ? "FAKE-STOPPED" : "FAKE-RECEIVED"))
            #expect(result.terminalClosed)
        }
    }

    @Test(arguments: [Event.spentProof, .peerProof, .revokeFirst, .cancelSecond])
    func onlyLiveOwnerMayContinue(_ event: Event) async throws {
        let story = Story(route: .subscription, ask: "Use the terminal to check the test session.",
            web: false, terminal: true, scripts: [#"{"action":"terminal_start","command":"read colour"}"#,
                #"{"action":"terminal_write","session":"T1","input":"late"}"#, "Unexpected."], event: event)
        try await check(story) { result, bodies in
            switch event {
            case .approve, .deny, .refusal, .mixedRefusal: throw Invalid.fixture
            case .spentProof, .peerProof:
                #expect(result.stage == "admission" && result.rejection != nil)
                #expect(result.tasks == 0 && bodies.isEmpty && result.actions.isEmpty)
            case .revokeFirst, .cancelSecond:
                #expect(result.committedStatus == "cancelled")
                #expect(bodies.count == (event == .revokeFirst ? 1 : 2))
                #expect(result.actions == (event == .revokeFirst ? [] : ["terminal_start"]))
                #expect(result.peerAnswer == nil)
                if event == .cancelSecond { #expect(result.terminalClosed) }
            }
        }
    }

    @Test(arguments: [true, false])
    func directAnswerCostsOneCall(_ enabled: Bool) async throws {
        let story = Story(route: .subscription, ask: "What is two plus two?", web: enabled, terminal: enabled,
                          scripts: ["Four."])
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 1)
            #expect(result.actions.isEmpty && result.answer == "Four.")
            #expect(bodies[0].contains("search_web") == enabled)
            #expect(bodies[0].contains("terminal_start") == enabled)
        }
    }

    @Test(arguments: [true, false])
    func grantsAreIndependent(_ web: Bool) async throws {
        let wrong = web ? #"{"action":"terminal_start","command":"test"}"#
            : #"{"action":"search_web","query":"palette"}"#
        let story = Story(route: .subscription, ask: "Check the synthetic sample.", web: web, terminal: !web,
                          scripts: [wrong, "Unable to check."])
        try await check(story) { result, bodies in
            try #require(!bodies.isEmpty)
            #expect(bodies[0].contains("search_web") == web)
            #expect(bodies[0].contains("terminal_start") != web)
            #expect(result.actions.isEmpty)
        }
    }

    @Test(arguments: [true, false])
    func webThenTerminalRequiresApprovalForEachAction(_ allow: Bool) async throws {
        var steps = [#"{"action":"search_web","query":"palette"}"#,
                     #"{"action":"terminal_start","command":"read colour"}"#]
        if allow { steps.append(#"{"action":"terminal_write","session":"T1","input":"blue\n"}"#) }
        steps.append("Done.")
        let story = Story(route: .subscription, ask: "Search for a palette and enter the colour in the terminal.",
            web: true, terminal: true, scripts: steps, event: allow ? .approve : .deny)
        try await check(story) { result, _ in
            let reviewed = allow ? ["terminal_start", "terminal_write"] : ["terminal_start"]
            #expect(result.reviews.map(\.action) == reviewed)
            #expect(result.reviews.allSatisfy { $0.allow == allow })
            #expect(result.actions == (allow ? ["search_web"] + reviewed : ["search_web"]))
            if allow { #expect(result.stage == "complete") }
        }
    }

    @Test(arguments: [true, false])
    func terminalThenWebRequiresApprovalForEachAction(_ allow: Bool) async throws {
        var steps = [#"{"action":"terminal_start","command":"read colour"}"#,
                     #"{"action":"terminal_stop","session":"T1"}"#,
                     #"{"action":"search_web","query":"palette"}"#]
        if allow { steps.append(#"{"action":"open_url","url":"https://example.org/synthetic","offset":0}"#) }
        steps.append("Done.")
        let story = Story(route: .api, ask: "Check the terminal first and then find the palette online.",
            web: true, terminal: true, scripts: steps, event: allow ? .approve : .deny)
        try await check(story) { result, _ in
            let reviewed = allow ? ["search_web", "open_url"] : ["search_web"]
            #expect(result.reviews.map(\.action) == reviewed)
            #expect(result.reviews.allSatisfy { $0.allow == allow })
            #expect(result.actions == ["terminal_start", "terminal_stop"] + (allow ? reviewed : []))
            if allow { #expect(result.stage == "complete") }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AGENT_TOOL_PTY"] == "fixed"))
    func fixedTerminal() async throws {
        let action = try JSONEncoder().encode(["action": "terminal_start", "command": Tools.command])
        let story = Story(route: .subscription, ask: "Run the fixed interactive terminal check.",
            web: false, terminal: true, scripts: [
                String(decoding: action, as: UTF8.self),
                #"{"action":"terminal_write","session":"T1","input":"teal\n"}"#,
                #"{"action":"terminal_read","session":"T1"}"#,
                #"{"action":"terminal_stop","session":"T1"}"#,
                "Checked teal."])
        try await check(story, fixed: .shell) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 5)
            #expect(result.actions == ["terminal_start", "terminal_write", "terminal_read", "terminal_stop"])
            #expect(result.terminalClosed)
            #expect(bodies.dropFirst().contains { $0.contains("PTY-READY") })
            #expect(bodies.dropFirst(2).contains { $0.contains("PTY-VALUE:teal") })
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AGENT_TOOL_PUBLIC"] == "example.org"))
    func fixedPublicExample() async throws {
        let story = Story(route: .subscription, ask: "Open https://example.org/ and identify this page.",
            web: true, terminal: false, scripts: [
                #"{"action":"open_url","url":"https://example.org/","offset":0}"#,
                "Example Domain."])
        try await check(story, fixed: .page) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 2)
            #expect(result.actions == ["open_url"])
            #expect(!bodies[0].contains("Example Domain") && bodies[1].contains("Example Domain"))
            #expect(result.answer?.contains("](https://example.org") == true)
            #expect(result.answer == result.peerAnswer)
        }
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
