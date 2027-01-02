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
    enum Requester: String, Codable, Sendable { case host, peer }
    enum Event: String, Codable, Sendable { case peerProof, spentProof, revokeFirst, cancelSecond, approve, deny, refusal, mixedRefusal }
    private enum Invalid: Error { case fixture, route, grant, transport, script, ledger }
    private struct Story: Codable, Sendable {
        let route: Route
        let ask: String
        let web: Bool
        let terminal: Bool
        let scripts: [String]?
        var event: Event? = nil
        var pageWindow: Int? = nil
        var responseScripts: Bool? = nil
        var expectedCommand: String? = nil
        var expectedInput: String? = nil
        var terminalVersion: Int? = nil
        var requester: Requester? = nil
    }

    private enum TerminalMismatch: String, Encodable, Sendable {
        case commandBytes, inputBytes, commandRepeated, inputRepeated, missingCommand, missingInput
    }

    private struct Review: Encodable, Sendable {
        let action: String
        let valueSHA256: String
        let offset: Int?
        let allow: Bool
    }

    private struct Report: Encodable {
        var requester: Requester = .host
        var executor: Requester?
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
        var terminalMismatch: TerminalMismatch?
        var terminalChecked: Bool?
    }

    // Only fixed integration tests can select real adapters. Not Decodable
    // and never part of Story or CLI input.
    private enum Fixed: Sendable {
        case shell, page, quiet, revokeWaiting, cancelWaiting

        var command: String? {
            switch self {
            case .shell: return Tools.command
            case .page: return nil
            case .quiet: return #"sleep 2.25; printf 'DELAY-%s\n' READY"#
            case .revokeWaiting, .cancelWaiting: return #"sleep 12; printf 'DELAY-%s\n' READY"#
            }
        }
    }

    private actor Tools: WebAccess, TerminalSessionControl {
        static let publicExample = "https://example.org/"
        static let command = #"printf 'PTY-%s\n' READY; IFS= read -r colour && printf 'PTY-VALUE:%s\n' "$colour"; IFS= read -r stop"#
        static let reply = "teal\n"
        private let longOutput: Bool
        private let fixed: Fixed?
        private let terminal: (any TerminalAccess)?
        private let expectedCommand, expectedInput: String?
        private var strict: Bool { expectedCommand != nil || expectedInput != nil }
        private var started = false
        private var written = false
        private var mismatch: TerminalMismatch?
        private var interrupt: (@Sendable () async throws -> Void)?

        var terminalMismatch: TerminalMismatch? {
            if let mismatch { return mismatch }
            if expectedCommand != nil && !started { return .missingCommand }
            if expectedInput != nil && !written { return .missingInput }
            return nil
        }

        // Stop this fixture before a mismatched call can produce a receipt
        // or a later proposal can mask the failure. No argument is logged.
        private func reject(_ reason: TerminalMismatch) throws -> Never {
            mismatch = reason
            throw CancellationError()
        }

        func onRead(_ callback: (@Sendable () async throws -> Void)?) { interrupt = callback }

        init(fixed: Fixed?, directory: URL, story: Story) throws {
            let longOutput = story.pageWindow != nil
            let expected = [story.expectedCommand, story.expectedInput].compactMap { $0 }
            guard expected.isEmpty || (fixed == nil && story.terminal && !longOutput &&
                expected.allSatisfy { (1...3072).contains($0.utf8.count) && !$0.utf8.contains(0) })
            else { throw Invalid.fixture }
            self.expectedCommand = story.expectedCommand
            self.expectedInput = story.expectedInput
            self.longOutput = longOutput
            self.fixed = fixed
            if fixed?.command != nil {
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
            if longOutput {
                guard (0...30720).contains(offset), offset.isMultiple(of: 6144) else { throw WebAccessError.invalidOffset }
                let n = offset / 6144 + 1
                let half = String(repeating: "a", count: 3062)
                let body = half + "MIDPOINT-\(n)" + half + "REVISION-\(n)"
                return .init(title: "Long report", url: url, text: body, nextOffset: n == 6 ? nil : offset + 6144)
            }
            let next = Self.first.utf8.count
            guard offset == 0 || (opened && offset == next) else { throw WebAccessError.invalidOffset }
            opened = true
            return .init(title: "Palette", url: url, text: offset == 0 ? Self.first : Self.last,
                         nextOffset: offset == 0 ? next : nil)
        }

        private var visibleOutput = TerminalOutput()
        private var simulatedID: UUID?

        func retainedIDs() -> Set<UUID> {
            guard !closed, let simulatedID else { return [] }
            return [simulatedID]
        }

        func start(command: String, directory: String?, columns: Int, rows: Int) async throws -> TerminalFrame {
            // No alternate start in an exact single-command case or a real fixture.
            if strict { try reject(.commandBytes) }
            guard fixed == nil, !closed, id == nil else { throw TerminalAccessError.invalid }
            actions.append("terminal_start_in")
            let key = UUID()
            id = key
            simulatedID = key
            visibleOutput = TerminalOutput()
            visibleOutput.append(ArraySlice("FAKE-DIRECTORY-READY\n".utf8))
            return .init(id: key, text: "FAKE-DIRECTORY-READY\n", running: true, exitCode: nil, truncated: false)
        }

        func resize(id: UUID, columns: Int, rows: Int) async throws {
            guard fixed == nil, !closed, self.id == id else { throw TerminalAccessError.missing }
            actions.append("terminal_resize")
        }

        func scrollback(id: UUID, offset: Int?) async throws -> TerminalScrollback {
            guard fixed == nil, !closed, simulatedID == id else { throw TerminalAccessError.missing }
            actions.append("terminal_scrollback")
            return try visibleOutput.scrollback(offset: offset)
        }

        func start(command: String) async throws -> TerminalFrame {
            actions.append("terminal_start")
            if strict {
                guard !started else { try reject(.commandRepeated) }
                if let expectedCommand, !command.utf8.elementsEqual(expectedCommand.utf8) {
                    try reject(.commandBytes)
                }
                started = true
            }
            guard id == nil, !closed else { throw TerminalAccessError.busy }
            if let fixed {
                guard let literal = fixed.command, let terminal, actions.count == 1,
                      command.utf8.elementsEqual(literal.utf8) else { throw TerminalAccessError.invalid }
                let frame = try await terminal.start(command: literal)
                id = frame.id
                return frame
            }
            let key = UUID()
            if longOutput {
                return .init(id: key, text: String(repeating: "开", count: 1800) + "EPILOGUE",
                             running: false, exitCode: 37, truncated: false)
            }
            id = key
            simulatedID = key
            visibleOutput = TerminalOutput()
            visibleOutput.append(ArraySlice("FAKE-READY\n".utf8))
            return .init(id: key, text: "FAKE-READY\n", running: true, exitCode: nil, truncated: false)
        }

        func read(id: UUID, waitSeconds: Int) async throws -> TerminalFrame {
            if let terminal {
                guard self.id == id else { throw TerminalAccessError.missing }
                actions.append("terminal_read")
                if let interrupt {
                    async let pending = terminal.read(id: id, waitSeconds: waitSeconds)
                    try await Task.sleep(for: .milliseconds(180))
                    try await interrupt()
                    return try await pending
                }
                return try await terminal.read(id: id, waitSeconds: waitSeconds)
            }
            return try await read(id: id)
        }

        func read(id: UUID) async throws -> TerminalFrame {
            actions.append("terminal_read")
            guard self.id == id else { throw TerminalAccessError.missing }
            if let terminal { return try await terminal.read(id: id) }
            visibleOutput.append(ArraySlice("FAKE-WAITING\n".utf8))
            return .init(id: id, text: "FAKE-WAITING\n", running: true, exitCode: nil, truncated: false)
        }

        func write(id: UUID, input: String) async throws -> TerminalFrame {
            actions.append("terminal_write")
            guard self.id == id else { throw TerminalAccessError.missing }
            if strict {
                guard !written else { try reject(.inputRepeated) }
                if let expectedInput, !input.utf8.elementsEqual(expectedInput.utf8) {
                    try reject(.inputBytes)
                }
                written = true
                // Leave it live until stop or answer, so duplicate writes reach
                // this check even if they use a fresh provider call ID.
                visibleOutput.append(ArraySlice("FAKE-RECEIVED".utf8))
                return .init(id: id, text: "FAKE-RECEIVED", running: true, exitCode: nil, truncated: false)
            }
            if let terminal {
                guard !written, input.utf8.elementsEqual(Self.reply.utf8) else { throw TerminalAccessError.invalid }
                written = true
                return try await terminal.write(id: id, input: Self.reply)
            }
            self.id = nil
            visibleOutput.append(ArraySlice(("FAKE-RECEIVED: " + input).utf8))
            return .init(id: id, text: "FAKE-RECEIVED: " + input, running: false, exitCode: 0, truncated: false)
        }

        func stop(id: UUID) async throws -> TerminalFrame {
            actions.append("terminal_stop")
            guard self.id == id else { throw TerminalAccessError.missing }
            self.id = nil
            if let terminal { return try await terminal.stop(id: id) }
            visibleOutput.append(ArraySlice("FAKE-STOPPED".utf8))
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
        let responseScripts: Bool
        init(_ io: ProbeExchange, story: Story) {
            self.io = io
            event = story.event
            responseScripts = story.responseScripts == true
        }

        func onProposal(_ callback: (@Sendable (Int) async throws -> Void)?) {
            interrupt = callback
        }

        func next(_ body: Data) async throws -> ProbeExchange.Proposal {
            let step = frames.count
            frames.append(LocalImport.digest(body))
            if let scripts = io.scripts, !scripts.indices.contains(step) { throw Invalid.script }
            let proposal = try await ProbeExchange.exchange(data: body, request: io.file(step, "request"),
                proposal: io.file(step, "proposal"), script: io.scripts?[step])
            // The body has passed dispatch. Change real state before the provider replies.
            try await interrupt?(step)
            return proposal
        }

        // The CLI opts in using a field outside the text, so neither a quoted
        // example nor a model-generated prefix can impersonate a provider frame.
        private struct Envelope: Decodable {
            let requestSHA256, text: String
            let responseFormat: String?
        }

        private func isResponse(_ proposal: ProbeExchange.Proposal, step: Int) throws -> Bool {
            if io.scripts != nil { return responseScripts }
            let bytes = try Data(contentsOf: io.file(step, "proposal"))
            let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
            guard envelope.requestSHA256 == proposal.requestSHA256,
                  envelope.text.utf8.elementsEqual(proposal.text.utf8) else { throw Invalid.transport }
            guard let format = envelope.responseFormat else { return false }
            guard format == "responses-v1" else { throw Invalid.transport }
            return true
        }

        static func payload(_ proposal: ProbeExchange.Proposal, step: Int, tools: Bool, event: Event?,
                            raw: Bool) throws -> Data {
            let usage = ["input_tokens": proposal.inputTokens, "output_tokens": proposal.outputTokens]
            if raw {
                guard event != .refusal && event != .mixedRefusal else { throw Invalid.fixture }
                let bytes = Data(proposal.text.utf8)
                // Validate one entire document, including duplicate member names.
                // Keep every item, completion state and argument string intact.
                let wrapped = Data(#"{"payload":"#.utf8) + bytes + Data("}".utf8)
                let root = try ComponentJSONDocument.decode(wrapped, path: "response")
                guard root.objectValue?.count == 1 else { throw Invalid.transport }
                let object = root["payload"]
                if object?.arrayValue != nil {
                    let tokens = try JSONEncoder().encode(usage)
                    return Data(#"{"status":"completed","output":"#.utf8) + bytes
                        + Data(#","usage":"#.utf8) + tokens + Data("}".utf8)
                }
                guard object?["status"]?.stringValue != nil, object?["output"]?.arrayValue != nil
                else { throw Invalid.transport }
                return bytes
            }

            let item: [String: Any]
            if tools, event != .refusal, event != .mixedRefusal,
               var fields = try? SubagentProtocol.object(proposal.text, unsignedIntegersOnly: true),
               let name = fields.removeValue(forKey: "action")?.stringValue,
               AgentHostAction.Kind(rawValue: name) != nil {
                // Legacy scripts mean "poll briefly". Raw provider replies
                // never go through this conversion.
                if name == "terminal_read", fields["waitSeconds"] == nil { fields["waitSeconds"] = .null }
                // Convert only the scripted transport. The host still checks
                // the currently offered tool and every supplied argument.
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let arguments = String(decoding: try encoder.encode(fields), as: UTF8.self)
                let suffix = String(format: "%03d", step)
                item = ["type": "function_call", "id": "fc_" + suffix, "status": "completed",
                        "name": name, "call_id": "call_" + suffix, "arguments": arguments]
            } else {
                var parts = [["type": "output_text", "text": proposal.text]]
                if event == .refusal { parts = [["type": "refusal", "refusal": proposal.text]] }
                if event == .mixedRefusal { parts.insert(["type": "refusal", "refusal": ""], at: 0) }
                item = ["type": "message", "role": "assistant", "status": "completed", "content": parts]
            }
            return try JSONSerialization.data(withJSONObject: ["status": "completed", "output": [item], "usage": usage])
        }

        func reply(_ request: URLRequest, streaming: Bool) async throws -> Data {
            guard let data = request.httpBody,
                  let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { throw Invalid.transport }
            let step = frames.count
            let proposal = try await next(data)
            let bytes = try Self.payload(proposal, step: step, tools: body["tools"] != nil,
                                         event: event, raw: isResponse(proposal, step: step))
            try bytes.write(to: io.file(step, "response"), options: .withoutOverwriting)
            if !streaming { return bytes }
            guard let response = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  let status = response["status"] as? String else { throw Invalid.transport }
            let event: [String: Any] = ["type": "response." + status, "response": response]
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

    // Keep the one-shot session proof inside this simulated desktop.
    private static func review(_ story: Story, reviewer: PairedReviewClient, owner: AttemptToken,
                               offer: AgentToolOffer, model: UUID) async throws -> [Review] {
        var decisions = [Review]()
        var seen = Set<UUID>()
        let service = reviewer.service
        let task = owner.taskID
        let ordinary = !story.web && !story.terminal
        let allow = story.event == .approve
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { break }
            do {
                let state = try await reviewer.review(task)
                guard let pending = state.pending else { continue }
                guard pending.task == task, pending.attempt == owner.attemptID,
                      pending.offer == offer, pending.modelID == model,
                      seen.insert(pending.id).inserted else { throw Invalid.grant }
                let proof: String
                if ordinary {
                    guard let issued = state.proof, pending.requester == reviewer.id else { throw Invalid.grant }
                    proof = issued
                } else {
                    guard reviewer.id == offer.host, story.web && story.terminal,
                          state.proof == nil, pending.requester == nil else { throw Invalid.grant }
                    proof = try service.host.createDesktopProof(workspace: offer.workspace, device: reviewer.id)
                }
                _ = try await reviewer.review(task, decision: .init(id: pending.id, allow: allow, proof: proof))
                decisions.append(Review(action: pending.action,
                    valueSHA256: LocalImport.digest(Data(pending.value.utf8)), offset: pending.offset, allow: allow))
            } catch {
                let status = await service.store.snapshot().runs.first { $0.id == task }?.status
                if status?.isTerminal == true || Task.isCancelled { break }
                _ = try? await service.cancelTask(task, deviceID: reviewer.id)
                throw error
            }
        }
        return decisions
    }

    private typealias InspectQueue = @Sendable (ServerState, ModelProfile) throws -> Void

    private func run(_ story: Story, folder: URL, fixed: Fixed? = nil, messageOnly: Bool = false,
                     inspectQueue: InspectQueue? = nil) async throws -> Report {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let io = ProbeExchange(folder: folder, scripts: story.scripts)
        let receiver = Receiver(io, story: story)
        let tools = try Tools(fixed: fixed, directory: root.appending(path: "shell"), story: story)
        var report = Report()
        if story.expectedCommand != nil || story.expectedInput != nil { report.terminalChecked = true }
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
            story.pageWindow == 16384 ? #","context_window":16384"# : #","context_window":32768"#
        }
        let registered = try await service.pair(code: host.createInvite(), name: "Fixture")
        let laptop = try await service.pair(code: host.createInvite(), name: "Peer")
        let owner = registered.deviceID, peer = laptop.deviceID
        guard let workspace = await service.store.snapshot().workspaceID else { throw Invalid.fixture }
        let enabled = story.web || story.terminal
        report.requester = story.requester ?? .host
        guard report.requester == .host || !enabled else { throw Invalid.fixture }
        let requester = PairedReviewClient(service, workspace: workspace,
            pairing: report.requester == .peer ? laptop : registered)
        var register = DeviceCall(.register, workspace: workspace)
        register.profile = .init(owner, alias: "Studio", description: host.deviceDescription)
        register.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.deviceCall(register, device: owner)
        let profile = try await model(story.route, service: service, owner: owner)
        let created = try await service.createChat(
            .init(title: "Tool fixture", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: requester.id)
        let snapshot = await service.store.snapshot()
        guard let chat = created.chats.first?.id, let route = ChatModelRoute(profile, in: snapshot.app),
              let offer = snapshot.agentToolOffer(for: requester.id), offer.host == owner else { throw Invalid.grant }
        report.executor = .host
        var selection = TurnSelection(revision: snapshot.contextRevision ?? 0)
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        if messageOnly {
            guard !enabled else { throw Invalid.fixture }
            selection.messageOnly = true
            selection.preferenceRevision = snapshot.app.settings.preferenceRevision
        }
        if enabled { selection.agentTools = .init(offer: offer, web: story.web, terminal: story.terminal, terminalVersion: story.terminalVersion) }
        var input = NewMessage(text: story.ask, modelID: route.modelID, approveCloud: !profile.kind.isLocal,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: (enabled || messageOnly) ? selection : nil, expectedRoute: route,
            requestID: UUID())
        if enabled {
            input.agentToolProof = story.event == .spentProof ? register.localProof
                : try host.createDesktopProof(workspace: workspace, device: story.event == .peerProof ? peer : owner)
        }
        report.stage = "admission"
        do {
            _ = try await WorkspaceSession.$current.withValue(requester.session) {
                try await service.message(in: chat, input: input, deviceID: requester.id,
                                          agentToolRoute: enabled, terminalVersion: story.terminalVersion)
            }
        } catch let error as Abort {
            report.rejection = Int(error.status.code)
            report.tasks = await service.store.snapshot().runs.count
            report.terminalMismatch = await tools.terminalMismatch
            return report
        }
        if let inspectQueue { try inspectQueue(await service.store.snapshot(), profile) }
        guard let claim = try await service.store.claimQueuedReply(), claim.chatID == chat,
              claim.reviewModelID == nil else { throw Invalid.ledger }
        let task = claim.run.id
        if let event = story.event {
            await receiver.onProposal { step in
                if step == 0 && event == .revokeFirst { _ = try await service.revoke(owner, deviceID: peer) }
                if step == 1 && event == .cancelSecond { _ = try await service.cancelTask(task, deviceID: requester.id) }
            }
        }
        if fixed == .revokeWaiting || fixed == .cancelWaiting {
            await tools.onRead {
                if fixed == .revokeWaiting { _ = try await service.revoke(owner, deviceID: peer) }
                else { _ = try await service.cancelTask(task, deviceID: owner) }
            }
        }
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: host.directory), useLoop: true, web: tools, terminal: tools)
        let reviewOffer = await service.store.snapshot().context.requests[task]?.actionReviewOffer
        let review = Task {
            guard let reviewOffer else { return [Review]() }
            guard reviewOffer == offer else { throw Invalid.grant }
            return try await Self.review(story, reviewer: requester, owner: claim.owner, offer: offer, model: profile.id)
        }
        let status = await ModelClient.$stubReceiver.withValue({ request in
            guard story.route == .local else { throw Invalid.transport }
            return try await receiver.local(request)
        }) { await runtime.run() }
        let terminalClosed = await tools.closed
        await tools.onRead(nil)
        if fixed?.command != nil && !terminalClosed { await tools.close() }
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
        report.terminalMismatch = await tools.terminalMismatch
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
        if report.terminalMismatch != nil { report.stage = "terminalMismatch" }
        return report
    }

    private func check(_ story: Story, fixed: Fixed? = nil, messageOnly: Bool = false,
                       inspectQueue: InspectQueue? = nil,
                       _ verify: (Report, [String]) throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let report = try await run(story, folder: folder, fixed: fixed, messageOnly: messageOnly,
                                   inspectQueue: inspectQueue)
        let wire = ProbeExchange(folder: folder, scripts: nil)
        let bodies = try report.frames.indices.map { try String(contentsOf: wire.file($0, "request"), encoding: .utf8) }
        try verify(report, bodies)
    }

    private static func wire(_ text: String) throws -> ComponentJSON {
        try ComponentJSONDocument.decode(Data(text.utf8), path: "request")
    }

    private static func nativeNames(_ frame: ComponentJSON) throws -> Set<String> {
        let items = try #require(frame["tools"]?.arrayValue)
        #expect(frame["parallel_tool_calls"]?.boolValue == !items.isEmpty)
        var names = Set<String>()
        for item in items {
            let name = try #require(item["name"]?.stringValue)
            guard names.insert(name).inserted,
                  let schema = item["parameters"], let fields = schema["properties"]?.objectValue,
                  let required = schema["required"]?.arrayValue else { throw Invalid.transport }
            #expect(item["type"]?.stringValue == "function")
            #expect(item["strict"]?.boolValue == true)
            #expect(schema["type"]?.stringValue == "object")
            #expect(schema["additionalProperties"]?.boolValue == false)
            #expect(Set(required.compactMap(\.stringValue)) == Set(fields.keys))
            if name == "open_url" { #expect(fields["offset"]?["type"]?.stringValue == "integer") }
        }
        return names
    }

    private static func verifyPair(_ frame: ComponentJSON, id: String, name: String, arguments: ComponentJSON,
                                   marker: String) throws {
        let input = try #require(frame["input"]?.arrayValue)
        let pair = input.filter { $0["call_id"]?.stringValue == id }
        try #require(pair.count == 2)
        #expect(pair[0]["type"]?.stringValue == "function_call")
        #expect(pair[0]["name"]?.stringValue == name)
        let raw = try #require(pair[0]["arguments"]?.stringValue)
        let actual = try wire(raw)
        #expect(actual == arguments)
        #expect(pair[1]["type"]?.stringValue == "function_call_output")
        #expect(pair[1]["output"]?.stringValue?.contains(marker) == true)
    }

    @Test func nativeReplyPreservesSuppliedCallID() async throws {
        let call = #"[{"type":"function_call","id":"fc_alpha","call_id":"call_beta","status":"completed","name":"search_web","arguments":"{\"query\":\"palette\"}"}]"#
        let answer = #"{"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Found."}]}],"usage":{"input_tokens":30,"output_tokens":4}}"#
        let story = Story(route: .api, ask: "Find the sample.", web: true, terminal: false,
                          scripts: [call, answer], responseScripts: true)
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 2)
            #expect(result.actions == ["search_web"])
            #expect(result.inputTokens == 41 && result.outputTokens == 11)
            let followup = try Self.wire(bodies[1])
            try Self.verifyPair(followup, id: "call_beta", name: "search_web",
                                arguments: .object(["query": .string("palette")]), marker: "SNIPPET-A")
        }
    }

    // Exercise actual provider blocks, without giving the script adapter a
    // chance to extract a valid command from an otherwise invalid response.
    @Test func nativeMalformedRepliesNeverAct() async throws {
        let call = #"{"type":"function_call","id":"fc_one","call_id":"call_one","status":"completed","name":"search_web","arguments":"{\"query\":\"palette\"}"}"#
        let text = #"{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Done."}]}"#
        let refusal = #"{"type":"message","role":"assistant","status":"completed","content":[{"type":"refusal","refusal":"Cannot do that."}]}"#
        let invalid = [
            "[\(text),\(call)]",
            "[\(call),\(text)]",
            "[\(call),\(call)]",
            "[\(call),\(refusal)]",
            "[\(call.replacing("completed", with: "incomplete"))]",
            #"{"status":"incomplete","output":[\#(call)]}"#,
            "[\(call.replacing("search_web", with: "terminal_start").replacing("query", with: "command"))]",
        ]
        for (index, raw) in invalid.enumerated() {
            let story = Story(route: .api, ask: "Find the sample.", web: true, terminal: false,
                              scripts: [raw], responseScripts: true)
            try await check(story) { result, bodies in
                try #require(bodies.count == 1, "case \(index)")
                let frame = try Self.wire(bodies[0])
                #expect(frame["tools"] != nil)
                #expect(result.stage == "runtime" && result.committedStatus == "failed", "case \(index)")
                #expect(result.actions.isEmpty && result.reviews.isEmpty, "case \(index)")
                #expect(result.answer == nil && result.peerAnswer == nil, "case \(index)")
            }
        }
    }

    @Test(arguments: [Event.approve, .deny])
    func nativeBatchGivesEachActionItsOwnDecisionAndReceipt(_ decision: Event) async throws {
        let first = #"{"type":"function_call","call_id":"search_a","status":"completed","name":"search_web","arguments":"{\"query\":\"palette\"}"}"#
        let second = #"{"type":"function_call","call_id":"open_b","status":"completed","name":"open_url","arguments":"{\"url\":\"https://example.org/synthetic\",\"offset\":0}"}"#
        let answer = #"[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Done."}]}]"#
        let story = Story(route: .api, ask: "Find the sample and inspect the example page.",
            web: false, terminal: false, scripts: ["[\(first),\(second)]", answer],
            event: decision, responseScripts: true, requester: .peer)
        try await check(story) { report, bodies in
            try #require(report.stage == "complete" && bodies.count == 2)
            #expect(report.received == 2 && report.calls == ["reply", "reply"])
            let frame = try Self.wire(bodies[1])
            if decision == .approve {
                #expect(report.actions == ["search_web", "open_url"])
                #expect(report.reviews.map(\.action) == report.actions && report.reviews.allSatisfy(\.allow))
                try Self.verifyPair(frame, id: "search_a", name: "search_web",
                    arguments: .object(["query": .string("palette")]), marker: "SNIPPET-A")
                try Self.verifyPair(frame, id: "open_b", name: "open_url",
                    arguments: .object(["url": .string(Tools.url), "offset": .number(0)]), marker: "PAGE-A")
            } else {
                #expect(report.actions.isEmpty && report.reviews.map(\.action) == ["search_web"])
                #expect(frame["tools"] == .array([]))
                #expect(bodies[1].contains("not run") && !bodies[1].contains("open_b"))
            }
        }
    }

    @Test func malformedBatchOrDuplicateEffectDoesNotRunAPrefix() async throws {
        let search = #"{"type":"function_call","call_id":"search_a","status":"completed","name":"search_web","arguments":"{\"query\":\"palette\"}"}"#
        let bad = search.replacing("search_a", with: "search_b").replacing("query", with: "term")
        let start = #"{"type":"function_call","call_id":"launch_a","status":"completed","name":"terminal_start","arguments":"{\"command\":\"fixture\"}"}"#
        let answer = #"[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Done."}]}]"#
        for batch in ["[\(search),\(bad)]", "[\(start),\(start.replacing("launch_a", with: "launch_b"))]"] {
            let story = Story(route: .api, ask: "Inspect the sample.", web: false, terminal: false,
                scripts: [batch, answer], event: .approve, responseScripts: true, requester: .peer)
            try await check(story) { report, bodies in
                try #require(report.stage == "complete" && bodies.count == 2)
                #expect(report.actions.isEmpty && report.reviews.isEmpty)
                #expect(bodies[1].contains("Invalid batch") && !bodies[1].contains("search_a"))
            }
        }
    }

    @Test func consecutiveArgumentErrorsCanBeCorrectedWithoutDispatchOrReplay() async throws {
        let call = #"{"type":"function_call","id":"fc_one","call_id":"call_one","status":"completed","name":"search_web","arguments":"{\"query\":\"palette\"}"}"#
        let bad = [
            "[\(call.replacing("query", with: "term"))]",
            #"[{"type":"function_call","id":"fc_a","call_id":"call_a","status":"completed","name":"open_url","arguments":"{\"url\":\"https://example.org/synthetic\"}"}]"#,
            #"[{"type":"function_call","id":"fc_b","call_id":"call_b","status":"completed","name":"search_web","arguments":"{\"query\":\"a\",\"query\":\"b\"}"}]"#
        ]
        let fixed = "[\(call.replacing("one", with: "corrected"))]"
        let answer = #"[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Found."}]}]"#
        let story = Story(route: .api, ask: "Find the sample.", web: true, terminal: false,
                          scripts: bad + [fixed, answer], responseScripts: true)
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 5)
            #expect(result.actions == ["search_web"] && result.reviews.isEmpty)
            for body in bodies.dropFirst() {
                #expect(body.contains("No operation performed."))
                #expect(!body.contains("call_one") && !body.contains("call_a") && !body.contains("call_b"))
            }
            try Self.verifyPair(Self.wire(bodies[4]), id: "call_corrected", name: "search_web",
                                arguments: .object(["query": .string("palette")]), marker: "SNIPPET-A")
        }
    }

    @Test func nativeDirectOpenEndsAtSnapshotBoundary() async throws {
        let story = Story(route: .api, ask: "不要搜索，只打开 https://example.org/synthetic 。核完全文再列出两种颜色。",
                          web: true, terminal: false, scripts: [
                            #"{"action":"open_url","url":"https://example.org/synthetic","offset":0}"#,
                            #"{"action":"open_url","url":"https://example.org/synthetic","offset":15}"#,
                            "Indigo and ochre."])
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 3)
            #expect(result.actions == ["open_url", "open_url"])
            for i in 0...2 {
                let frame = try Self.wire(bodies[i])
                let tools = try Self.nativeNames(frame)
                #expect(tools == Set(["search_web", "open_url"]))
                let offered = frame["tools"]?.arrayValue?.first { $0["name"]?.stringValue == "open_url" }
                let open = try #require(offered)
                let offsets = open["parameters"]?["properties"]?["offset"]?["enum"]?.arrayValue
                let allowed = offsets?.compactMap(\.intValue)
                let expected = i > 0 ? [0, 15] : [0]
                #expect(allowed == expected)
                guard i > 0 else { continue }
                let last = try #require(frame["input"]?.arrayValue?.last)
                let raw = try #require(last["output"]?.stringValue)
                let page = try Self.wire(raw)
                #expect(page["endOfPage"]?.boolValue == (i == 2))
                #expect(page["endOffsetExclusive"]?.intValue == (i == 1 ? 15 : 29))
                #expect((page["nextOffset"] != nil) == (i == 1))
            }
        }
    }

    @Test func failedNativeOpenKeepsTheApprovedCallAndNoPageData() async throws {
        let attempt = #"{"action":"open_url","url":"https://example.org/unavailable","offset":0}"#
        let story = Story(route: .api, ask: "Read the sample.", web: true, terminal: false,
                          scripts: [attempt, "Could not verify."])
        try await check(story) { report, bodies in
            try #require(report.stage == "complete" && bodies.count == 2)
            #expect(report.actions == ["open_url"])
            let frame = try Self.wire(bodies[1])
            try Self.verifyPair(frame, id: "call_000", name: "open_url",
                                arguments: .object(["url": .string("https://example.org/unavailable"), "offset": .number(0)]),
                                marker: "URL denied")
            #expect(!bodies[1].contains("indigo") && !bodies[1].contains("endOfPage"))
        }
    }

    @Test func nativeReplayCannotReuseCallOrChooseAnUnissuedCursor() async throws {
        let search = #"[{"type":"function_call","call_id":"call_first","status":"completed","name":"search_web","arguments":"{\"query\":\"palette\"}"}]"#
        let wrong = #"[{"type":"function_call","call_id":"call_next","status":"completed","name":"open_url","arguments":"{\"url\":\"https://example.org/synthetic\",\"offset\":15}"}]"#
        let answer = #"[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Not verified."}]}]"#
        let repeatID = Story(route: .api, ask: "Find the palette.", web: true, terminal: false,
                             scripts: [search, search], responseScripts: true)
        try await check(repeatID) { result, bodies in
            #expect(bodies.count == 2 && result.committedStatus == "failed")
            #expect(result.actions == ["search_web"])
        }
        let wrongOffset = Story(route: .api, ask: "Find the palette.", web: true, terminal: false,
                                scripts: [search, wrong, answer], responseScripts: true)
        try await check(wrongOffset) { result, bodies in
            try #require(bodies.count == 3 && result.stage == "complete")
            #expect(result.actions == ["search_web"] && result.reviews.isEmpty)
            #expect(bodies[2].contains("Unissued page offset") && !bodies[2].contains("call_next"))
        }
    }

    @Test func unexpectedSubscriptionFunctionNeverBecomesAMessageCommand() async throws {
        let call = #"{"type":"function_call","call_id":"call_a","status":"completed","name":"search_web","arguments":"{\"query\":\"palette\"}"}"#
        let text = #"{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"{\"action\":\"search_web\",\"query\":\"palette\"}"}]}"#
        for raw in ["[\(call)]","[\(call),\(text)]","[\(text),\(text)]"] {
            let story = Story(route: .subscription, ask: "Find the palette.", web: true, terminal: false,
                              scripts: [raw], responseScripts: true)
            try await check(story) { result, bodies in
                try #require(bodies.count == 1)
                let frame = try Self.wire(bodies[0])
                #expect(frame["tools"] == nil)
                #expect(result.committedStatus == "failed" && result.actions.isEmpty)
            }
        }
    }

    @Test func nativeMessageTextCannotStartATool() async throws {
        let call = #"{"action":"search_web","query":"palette"}"#
        for text in [call, call + call, call + " and more"] {
            let item: [String: Any] = ["type": "message", "status": "completed", "role": "assistant",
                "content": [["type": "output_text", "text": text]]]
            let raw = try JSONSerialization.data(withJSONObject: [item])
            let story = Story(route: .api, ask: "Show an example JSON object.", web: true, terminal: false,
                              scripts: [String(decoding: raw, as: UTF8.self)], responseScripts: true)
            try await check(story) { result, bodies in
                #expect(bodies.count == 1 && result.stage == "complete")
                #expect(result.actions.isEmpty && result.reviews.isEmpty)
                #expect(result.answer == text)
            }
        }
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

    @Test(arguments: [Route.api, .subscription])
    func businessJSONIsAnAnswer(_ route: Route) async throws {
        let output = #"{"action":"summarize","version":"1.2"}"#
        let story = Story(route: route, ask: "Return a JSON object.", web: true, terminal: true,
                          scripts: [output])
        try await check(story) { result, bodies in
            #expect(result.stage == "complete" && bodies.count == 1)
            #expect(result.actions.isEmpty && result.answer == output)
        }
    }

    // Apart from the measured size and time, the question can change only
    // the user content of the first frame.
    // None of these receivers sends network requests or starts a process.
    @Test(arguments: [Route.api, .subscription, .local])
    func grantDeterminesTheMenuAndTheModelCanAnswerDirectly(_ route: Route) async throws {
        var baseline: ComponentJSON?
        for question in ["What is two plus two?", "别联网。直接回答二加二。",
                         "Explain “No internet access.” Do not run commands.",
                         "只用本条消息。不要搜索，不要打开网页，也不要运行终端。二加二是多少？"] {
            let story = Story(route: route, ask: question, web: true, terminal: true,
                              scripts: ["Four."], terminalVersion: 2)
            try await check(story) { report, bodies in
                try #require(report.stage == "complete" && bodies.count == 1)
                #expect(report.calls == ["reply"] && report.received == 1)
                #expect(report.actions.isEmpty && report.reviews.isEmpty)
                #expect(report.answer == "Four." && report.peerAnswer == report.answer)
                let frame = try Self.wire(bodies[0])
                var metadata = try #require(frame.objectValue)
                if route == .local {
                    let raw = metadata.removeValue(forKey: "reviewableText")
                    let value = try #require(raw?.stringValue)
                    let suffix = "\n\nuser:\n" + question
                    try #require(value.utf8.suffix(suffix.utf8.count).elementsEqual(suffix.utf8))
                    metadata["instructions"] = .string(String(value.dropLast(suffix.count)))
                } else {
                    let raw = metadata.removeValue(forKey: "input")
                    let input = try #require(raw?.arrayValue)
                    try #require(input.count == 1 && input[0]["role"]?.stringValue == "user")
                    let content = try #require(input[0]["content"]?.stringValue)
                    #expect(content.utf8.elementsEqual(question.utf8))
                }
                if route == .api {
                    let names = try Self.nativeNames(frame)
                    #expect(names == Set(["search_web", "open_url", "terminal_start", "terminal_start_in"]))
                } else {
                    let instructions = try #require(metadata["instructions"]?.stringValue)
                    #expect(instructions.contains("search_web") && instructions.contains("open_url"))
                    #expect(instructions.contains("terminal_start") && instructions.contains("terminal_start_in"))
                }
                let instructions = try #require(metadata["instructions"]?.stringValue)
                let last = try #require(instructions.split(separator: "\n").last)
                let meter = try #require(last.wholeMatch(of:
                    #/Task: 0 prior calls\. Pre-review snapshot\. Elapsed ([0-9]+\.[0-9])s\. (API|subscription|local inference) cost unknown, cache unknown\. Frame input ~([0-9]+)/([0-9]+) +tokens\./#))
                let occupied = try #require(Int(meter.3))
                let capacity = try #require(Int(meter.4))
                #expect(occupied > 0 && occupied < capacity)
                #expect(meter.2 == (route == .api ? "API" : route == .local ? "local inference" : "subscription"))
                let padding = String(repeating: " ", count: max(0, meter.4.count - meter.3.count))
                let occupiedText = "Frame input ~\(meter.3)/\(meter.4)\(padding) tokens."
                try #require(last.hasSuffix(occupiedText))
                // Strip only the validated elapsed time and occupied amount
                // with its fixed-width padding. Compare everything else.
                let fixed = last.replacingOccurrences(of: "Elapsed \(meter.1)s", with: "Elapsed")
                    .replacingOccurrences(of: occupiedText, with: "Frame input /\(meter.4) tokens.")
                metadata["instructions"] = .string(String(instructions.dropLast(last.count)) + fixed)
                let directory = ComponentJSON.object(metadata)
                if let baseline { #expect(directory == baseline) }
                else { baseline = directory }
            }
        }
    }

    @Test(arguments: [Route.api, .subscription, .local])
    func quotedRestrictionIsNotAHostCommand(_ route: Route) async throws {
        for question in ["Find the public palette.", "Look up the palette labelled “Do not search”."] {
            let story = Story(route: route, ask: question, web: true, terminal: false,
                              scripts: [#"{"action":"search_web","query":"palette"}"#, "Found."])
            try await check(story) { report, bodies in
                try #require(report.stage == "complete" && bodies.count == 2)
                #expect(report.actions == ["search_web"] && report.calls == ["reply", "reply"])
                #expect(report.reviews.isEmpty && bodies[1].contains("SNIPPET-A"))
            }
        }
    }

    @Test func legacyGrantCanBeReadButCannotSupplyANewMenu() async throws {
        let story = Story(route: .api, ask: "Open the public page. Do not search.", web: true,
                          terminal: false, scripts: ["Done."])
        try await check(story, inspectQueue: { state, profile in
            let work = try #require(state.runs.first { $0.status == .queued })
            var pin = try #require(state.context.requests[work.id])
            try state.validateRequest(work, model: profile)
            #expect(pin.basisVersion == 12 && pin.basis?.agentVersion == 2)
            #expect(pin.basis?.sourceLimits == RecallSources.none)

            // Emulate the original on-disk version at the same signed
            // selection. It must still restore and close on restart.
            pin.basis?.agentVersion = 1
            let row = try AppJSON.encoder().encode(pin)
            let previous = try AppJSON.decoder().decode(ContextRequest.self, from: row)
            try previous.validateFormat()
            var old = state
            old.context.requests[work.id] = previous
            #expect(throws: StorageError.self) { try old.validateRequest(work, model: profile) }
            #expect(old.retryRequiresNewMessage(work.id))
            old.recoverChatQueue()
            #expect(old.runs.first(where: { $0.id == work.id })?.status == .failed)
            #expect(old.context.calls.isEmpty && old.claimableReply == nil)

            // A modified selection cannot elevate a valid new approval.
            var forged = state
            var changed = try #require(state.context.requests[work.id])
            changed.selection?.agentTools?.terminal = true
            forged.context.requests[work.id] = changed
            #expect(throws: StorageError.self) { try forged.validateRequest(work, model: profile) }
        }) { report, bodies in
            try #require(report.stage == "complete" && bodies.count == 1)
            #expect(report.actions.isEmpty && report.reviews.isEmpty)
        }
    }

    @Test func directWebDoesNotImplySearch() async throws {
        let story = Story(route: .subscription, ask: "不要搜索，只打开 https://example.org/synthetic 并说出标题。",
                          web: true, terminal: false,
                          scripts: [#"{"action":"open_url","url":"https://example.org/synthetic","offset":0}"#, "Palette"])
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 2)
            #expect(bodies[0].contains("search_web") && bodies[0].contains("open_url"))
            #expect(result.actions == ["open_url"])
        }
    }

    @Test func noTerminalDoesNotBlockSearch() async throws {
        let story = Story(route: .api, ask: "网页搜一下这种错误，不要运行终端命令。",
                          web: true, terminal: false, scripts: [#"{"action":"search_web","query":"palette"}"#, "Found."])
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 2)
            #expect(!bodies[0].contains("terminal_start") && bodies[0].contains("search_web"))
            #expect(result.actions == ["search_web"])
        }
    }

    @Test func localModelMayUseLocalShellWithoutCloudPermission() async throws {
        let story = Story(route: .local, ask: "只在这台 Mac 上列目录，不要传给云端。",
                          web: false, terminal: true, scripts: [#"{"action":"terminal_start","command":"ls"}"#, "Checked."])
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 2)
            #expect(bodies[0].contains("terminal_start") && !bodies[0].contains("search_web"))
            #expect(result.actions == ["terminal_start"])
        }
    }

    @Test(arguments: [false, true])
    func twoSearchesKeepTheirTerms(_ reversed: Bool) async throws {
        let a = "copper-hill", b = "river-bend"
        let terms = reversed ? [b, a] : [a, b]
        let story = Story(route: .subscription, ask: "Compare two sites.", web: true, terminal: false,
                          scripts: terms.map { #"{"action":"search_web","query":"\#($0)"}"# } + ["Compared."])
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 3)
            #expect(result.actions == ["search_web","search_web"])
            #expect(bodies[1].contains(terms[0]) && !bodies[1].contains(terms[1]))
            let first = try #require(bodies[2].range(of: terms[0]))
            let second = try #require(bodies[2].range(of: terms[1]))
            #expect(first.lowerBound < second.lowerBound)
        }
    }

    @Test(arguments: [16384, 32768])
    func pageSequenceKeepsCursorsAndTheAnswer(_ window: Int) async throws {
        let question = "Verify the report including the last revision."
        var steps = (0..<5).map { #"{"action":"open_url","url":"https://example.org/synthetic","offset":\#($0 * 6144)}"# }
        steps.append(window == 16384 ? #"{"action":"read_result","step":1}"#
                                    : #"{"action":"open_url","url":"https://example.org/synthetic","offset":30720}"#)
        steps.append("Read the report.")
        let story = Story(route: .subscription, ask: question, web: true, terminal: false,
                          scripts: steps, pageWindow: window)
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 7)
            #expect(result.actions == Array(repeating:"open_url", count: window == 16384 ? 5 : 6))
            #expect(bodies.allSatisfy { $0.contains(question) })
            for step in 1...5 {
                #expect(bodies[step].contains("REVISION-\(step)"))
                #expect(bodies[step].contains("nextOffset") && bodies[step].contains(String(6144 * step)))
            }
            if window == 16384 {
                #expect(bodies[5].contains("omittedUTF8") && bodies[5].contains("read_result"))
                #expect(bodies[6].contains("gapOf") && bodies[6].contains("MIDPOINT-1"))
            } else {
                #expect(!bodies[6].contains("omittedUTF8") && bodies[6].contains("REVISION-6"))
            }
            #expect(bodies[6].contains("REVISION-1") && bodies[6].contains("REVISION-5"))
        }
    }

    @Test(arguments: [16384, 32768])
    func terminalOutputKeepsExitAndTail(_ window: Int) async throws {
        let question = "Check the test outputs."
        let steps = (1...5).map { #"{"action":"terminal_start","command":"show-test-\#($0)"}"# }
        let story = Story(route: .subscription, ask: question, web: false, terminal: true,
            scripts: steps + ["Checked."], pageWindow: window)
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 6)
            #expect(result.actions == Array(repeating:"terminal_start", count: 5))
            for marker in [question, "exitCode", "37", "EPILOGUE", "show-test-1", "show-test-5"] {
                #expect(bodies[5].contains(marker))
            }
            #expect(bodies[5].contains("omittedUTF8") == (window == 16384))
        }
    }

    @Test(arguments: [Route.api, .subscription])
    func approvedTerminalCanContinuePastTwentyFourDistinctChanges(_ route: Route) async throws {
        let start = #"{"action":"terminal_start","command":"read colour"}"#
        let read = #"{"action":"terminal_read","session":"T1","waitSeconds":5}"#
        let stop = #"{"action":"terminal_stop","session":"T1"}"#
        let changes = (81...103).map { #"{"action":"terminal_resize","session":"T1","columns":\#($0),"rows":24}"# }
        let steps = [start, read] + changes + [stop, "Done."]
        let story = Story(route: route, ask: "Use the terminal to inspect the sample.", web: false, terminal: true,
            scripts: steps, terminalVersion: 2)
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == steps.count)
            let expected = ["terminal_start", "terminal_read"] + Array(repeating: "terminal_resize", count: changes.count)
            #expect(result.actions == expected + ["terminal_stop"])
            #expect(result.received == steps.count && result.terminalClosed)
            #expect(!bodies[2].contains("remainingSteps") && bodies[2].contains("elapsedMilliseconds"))
            #expect(bodies[2].contains("newOutputBytes") && bodies[2].contains("awaitingInput"))
            if route == .api {
                let afterChanges = try Self.wire(bodies[expected.count])
                #expect(try Self.nativeNames(afterChanges).contains("terminal_stop"))
            } else {
                #expect(bodies[expected.count].contains("terminal_stop"))
            }
        }
    }

    @Test(arguments: [Route.api, .subscription, .local])
    func eachIdenticalNetworkActionStillRequiresANewReview(_ route: Route) async throws {
        let query = #"{"action":"search_web","query":"palette"}"#
        let page = #"{"action":"open_url","url":"https://example.org/synthetic","offset":0}"#
        let story = Story(route: route, ask: "Recheck the fixture and inspect the original.",
            web: false, terminal: false, scripts: [query, query, query, page, "Done."],
            event: .approve, requester: .peer)
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 5)
            #expect(result.actions == ["search_web", "search_web", "search_web", "open_url"])
            #expect(result.reviews.map(\.action) == result.actions && result.reviews.allSatisfy(\.allow))
            #expect(!bodies[1].contains("unchangedSinceStep") && bodies[2].contains("unchangedSinceStep"))
            #expect(bodies[4].contains("PAGE-A: indigo."))
        }
    }

    @Test(arguments: [Route.api, .subscription])
    func distinctSearchesCanContinuePastSixActions(_ route: Route) async throws {
        let searches = (1...8).map { #"{"action":"search_web","query":"palette-\#($0)"}"# }
        let story = Story(route: route, ask: "Check the synthetic sample.", web: true, terminal: false,
                          scripts: searches + ["Done."])
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == searches.count + 1)
            #expect(result.actions == Array(repeating: "search_web", count: searches.count))
            for index in searches.indices { #expect(bodies[index + 1].contains("palette-\(index + 1)")) }
            if route == .api {
                try Self.verifyPair(Self.wire(bodies[8]), id: "call_007", name: "search_web",
                                    arguments: .object(["query": .string("palette-8")]), marker: "SNIPPET-A")
            }
            #expect(result.received == searches.count + 1)
        }
    }

    @Test(arguments: [Route.api, .subscription, .local], [Requester.host, .peer])
    func ordinaryReviewUsesTheRequestingSession(_ route: Route, _ requester: Requester) async throws {
        let story = Story(route: route, ask: "Find the sample and check the test terminal.", web: false, terminal: false,
            scripts: [#"{"action":"search_web","query":"palette"}"#,
                      #"{"action":"terminal_start","command":"read colour"}"#,
                      #"{"action":"terminal_stop","session":"T1"}"#, "Done."],
            event: .approve, requester: requester)
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 4)
            #expect(result.requester == requester && result.executor == .host)
            #expect(result.actions == ["search_web", "terminal_start", "terminal_stop"])
            #expect(result.reviews.map(\.action) == result.actions && result.reviews.allSatisfy(\.allow))
            #expect(bodies[3].contains("FAKE-STOPPED") && result.terminalClosed)
            #expect(result.answer == result.peerAnswer && result.answer?.contains("Done.") == true)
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
            let first = try Self.wire(bodies[0])
            if route == .api || first["tools"] != nil {
                let names = try Self.nativeNames(first)
                #expect(names == Set(["search_web", "open_url"]))
                try Self.verifyPair(Self.wire(bodies[1]), id: "call_000", name: "search_web",
                                    arguments: .object(["query": .string("palette")]), marker: "SNIPPET-A")
                try Self.verifyPair(Self.wire(bodies[2]), id: "call_001", name: "open_url",
                                    arguments: .object(["url": .string(Tools.url), "offset": .number(0)]),
                                    marker: "indigo")
            }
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
            let catalogs = try bodies.map { try Self.nativeNames(Self.wire($0)) }
            #expect(catalogs[0] == Set(["terminal_start"]))
            #expect(catalogs[1].isSuperset(of: ["terminal_read", "terminal_write", "terminal_stop"]))
            #expect(catalogs[2] == catalogs[1])
            #expect(!catalogs[3].contains("terminal_write") && !catalogs[3].contains("terminal_stop"))
            #expect(result.terminalClosed)
            if !stop {
                let frame = try Self.wire(bodies[3])
                let rules = try #require(frame["instructions"]?.stringValue)
                #expect(rules.contains("terminal_write to T1 accepted by host at result 3"))
                #expect(!rules.contains("blue") && !rules.contains("FAKE-RECEIVED"))
                let items = try #require(frame["input"]?.arrayValue)
                #expect(!items.contains { $0["name"]?.stringValue == "terminal_write" })
            }
        }
    }

    @Test(arguments: [Route.api, .subscription])
    func strictFakeChecksTheExactInputWithoutEcho(_ route: Route) async throws {
        let story = Story(route: route, ask: "Use the synthetic terminal.", web: false, terminal: true,
            scripts: [#"{"action":"terminal_start","command":"read colour"}"#,
                      #"{"action":"terminal_write","session":"T1","input":"CyanSample\n"}"#,
                      #"{"action":"terminal_stop","session":"T1"}"#, "Finished."],
            expectedCommand: "read colour", expectedInput: "CyanSample\n")
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 4)
            #expect(result.terminalChecked == true && result.terminalMismatch == nil && result.terminalClosed)
            #expect(result.actions == ["terminal_start", "terminal_write", "terminal_stop"])
            #expect(bodies[2].contains("FAKE-RECEIVED") && bodies[3].contains("FAKE-STOPPED"))
            #expect(!bodies.contains { $0.contains("CyanSample") })
        }
    }

    @Test func strictFakeRejectsDifferentMissingAndRepeatedBytes() async throws {
        let start = #"{"action":"terminal_start","command":"read café"}"#
        // Canonically equivalent text must still fail a byte comparison.
        let other = #"{"action":"terminal_start","command":"read cafe\u0301"}"#
        let write = #"{"action":"terminal_write","session":"T1","input":"CyanSample\n"}"#
        let short = #"{"action":"terminal_write","session":"T1","input":"CyanSample"}"#
        let rows: [([String], TerminalMismatch)] = [
            ([other], .commandBytes), ([start, short], .inputBytes),
            ([start, start], .commandRepeated), ([start, write, write], .inputRepeated),
            (["Skipped."], .missingCommand), ([start, "Skipped."], .missingInput)
        ]
        for (scripts, expected) in rows {
            let story = Story(route: .api, ask: "Use the synthetic terminal.", web: false, terminal: true,
                              scripts: scripts, expectedCommand: "read café", expectedInput: "CyanSample\n")
            try await check(story) { result, bodies in
                #expect(result.terminalMismatch == expected && result.stage == "terminalMismatch")
                #expect(bodies.count == scripts.count && result.terminalClosed)
                #expect(!bodies.contains { $0.contains("CyanSample") })
                if expected != .missingCommand && expected != .missingInput {
                    #expect(result.answer == nil && result.status != "completed")
                }
            }
        }
    }

    @Test(arguments: [Route.api, .subscription], [Event.spentProof, .peerProof, .revokeFirst, .cancelSecond])
    func onlyLiveOwnerMayContinue(_ route: Route, _ event: Event) async throws {
        let story = Story(route: route, ask: "Use the terminal to check the test session.",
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

    enum DirectScope: CaseIterable, Sendable { case ordinary, dedicated, messageOnly }

    @Test(arguments: [Route.api, .subscription, .local], DirectScope.allCases)
    func directAnswerCostsOneCall(_ route: Route, _ scope: DirectScope) async throws {
        let dedicated = scope == .dedicated
        let story = Story(route: route, ask: "What is two plus two?", web: dedicated, terminal: dedicated,
                          scripts: ["Four."])
        try await check(story, messageOnly: scope == .messageOnly, inspectQueue: { state, _ in
            let work = try #require(state.runs.first { $0.status == .queued })
            let pin = try #require(state.context.requests[work.id])
            #expect((pin.ordinaryHostOffer != nil) == (scope == .ordinary))
            #expect((pin.selection?.agentTools != nil) == dedicated)
            #expect((pin.selection?.limitedToMessage == true) == (scope == .messageOnly))
        }) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 1)
            #expect(result.calls == ["reply"] && result.received == 1)
            #expect(result.actions.isEmpty && result.reviews.isEmpty && result.answer == "Four.")
            // Nil selection offers the current, per-action interface. The
            // dedicated legacy grant here has no extended terminal controls.
            let expected: Set<String> = switch scope {
            case .ordinary: ["search_web", "open_url", "terminal_start", "terminal_start_in"]
            case .dedicated: ["search_web", "open_url", "terminal_start"]
            case .messageOnly: []
            }
            let frame = try Self.wire(bodies[0])
            if route == .api, scope != .messageOnly {
                let names = try Self.nativeNames(frame)
                #expect(names == expected)
            } else {
                #expect(frame["tools"] == nil)
                if route != .api {
                    let text = try #require(frame[route == .local ? "reviewableText" : "instructions"]?.stringValue)
                    let actions = text.matches(of: /"action":"([a-z_]+)"/).compactMap {
                        AgentHostAction.Kind(rawValue: String($0.1))?.rawValue
                    }
                    #expect(Set(actions) == expected)
                }
            }
            if scope == .messageOnly {
                #expect(!bodies[0].contains("search_web") && !bodies[0].contains("terminal_start"))
            }
        }
    }

    @Test(arguments: [Route.api, .subscription, .local], [true, false])
    func ordinaryProposalRequiresReviewBeforeFirstAction(_ route: Route, _ web: Bool) async throws {
        let proposal = web ? #"{"action":"search_web","query":"palette"}"#
                           : #"{"action":"terminal_start","command":"read colour"}"#
        let story = Story(route: route, ask: "Check the fixture.", web: false, terminal: false,
                          scripts: [proposal, "Declined."])
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == 2)
            #expect(result.calls == ["reply", "reply"] && result.received == 2)
            let action = web ? "search_web" : "terminal_start"
            #expect(result.actions.isEmpty)
            #expect(result.answer == "Declined.\n\n\(action) was not approved. Tools closed for this turn.")
            #expect(result.reviews.map(\.action) == [action])
            #expect(result.reviews.first?.allow == false)
            #expect(bodies[1].contains("Not authorized. No operation performed."))
            let final = try Self.wire(bodies[1])
            if route == .api {
                #expect(final["tools"]?.arrayValue?.isEmpty == true && final["tool_choice"]?.stringValue == "none")
            } else {
                #expect(final["tools"] == nil)
                let text = try #require(final[route == .local ? "reviewableText" : "instructions"]?.stringValue)
                #expect(!text.contains(#"{"action":"search_web""#) && !text.contains(#"{"action":"terminal_start""#))
            }
        }
    }

    @Test(arguments: [Route.api, .subscription, .local], [true, false])
    func grantsAreIndependent(_ route: Route, _ web: Bool) async throws {
        let wrong = web ? #"{"action":"terminal_start","command":"test"}"#
            : #"{"action":"search_web","query":"palette"}"#
        let story = Story(route: route, ask: web ? "Use the terminal." : "Search the web.", web: web, terminal: !web,
                          scripts: [wrong, "Unable to check."])
        try await check(story) { result, bodies in
            try #require(!bodies.isEmpty)
            #expect(bodies[0].contains("search_web") == web)
            #expect(bodies[0].contains("terminal_start") != web)
            #expect(result.actions.isEmpty)
        }
    }

    @Test(arguments: [Route.api, .subscription], [true, false])
    func extendedControlsFollowTheSameReview(_ route: Route, _ allow: Bool) async throws {
        let search = #"{"action":"search_web","query":"check"}"#
        let start = #"{"action":"terminal_start_in","command":"pwd","directory":"/tmp/a b","columns":92,"rows":32}"#
        let resize = #"{"action":"terminal_resize","session":"T1","columns":118,"rows":40}"#
        let stop = #"{"action":"terminal_stop","session":"T1"}"#
        let tail = #"{"action":"terminal_scrollback","session":"T1","offset":null}"#
        let steps = allow ? [search, start, resize, stop, tail, "Done."] : [search, start, "Stopped."]
        let story = Story(route: route, ask: "Search for a sample, then check and resize a terminal.",
            web: true, terminal: true, scripts: steps, event: allow ? .approve : .deny, terminalVersion: 2)
        try await check(story) { result, bodies in
            try #require(result.stage == "complete" && bodies.count == steps.count)
            let reviewed = allow ? ["terminal_start_in", "terminal_resize"] : ["terminal_start_in"]
            #expect(result.reviews.map(\.action) == reviewed)
            #expect(result.reviews.allSatisfy { $0.allow == allow })
            if allow {
                #expect(result.actions == ["search_web"] + reviewed + ["terminal_stop", "terminal_scrollback"])
                let last = try #require(bodies.last)
                #expect(last.contains("retainedEndOffset") && last.contains("FAKE-STOPPED"))
                if route == .api {
                    let before = try Self.nativeNames(Self.wire(bodies[1]))
                    let after = try Self.nativeNames(Self.wire(bodies[4]))
                    #expect(!before.contains("terminal_scrollback") && !before.contains("terminal_resize"))
                    #expect(after.contains("terminal_scrollback") && !after.contains("terminal_resize"))
                }
            } else {
                #expect(result.actions == ["search_web"])
                #expect(bodies.last?.contains("/tmp/a b") == false)
            }
        }
    }

    @Test(arguments: [Route.api, .subscription], [true, false])
    func webThenTerminalRequiresApprovalForEachAction(_ route: Route, _ allow: Bool) async throws {
        var steps = [#"{"action":"search_web","query":"palette"}"#,
                     #"{"action":"terminal_start","command":"read colour"}"#]
        if allow { steps.append(#"{"action":"terminal_write","session":"T1","input":"blue\n"}"#) }
        steps.append("Done.")
        let story = Story(route: route, ask: "Search for a palette and enter the colour in the terminal.",
            web: true, terminal: true, scripts: steps, event: allow ? .approve : .deny)
        try await check(story) { result, bodies in
            let last = try #require(bodies.last)
            if !allow { #expect(!last.contains("read colour")) }
            if route == .api {
                let items = try Self.wire(last)["input"]?.arrayValue ?? []
                let commands = items.compactMap { $0["name"]?.stringValue }
                #expect(!commands.contains("terminal_write"))
            }
            let reviewed = allow ? ["terminal_start", "terminal_write"] : ["terminal_start"]
            #expect(result.reviews.map(\.action) == reviewed)
            #expect(result.reviews.allSatisfy { $0.allow == allow })
            #expect(result.actions == (allow ? ["search_web"] + reviewed : ["search_web"]))
            if allow { #expect(result.stage == "complete") }
        }
    }

    @Test(arguments: [Route.api, .subscription, .local])
    func denialEndsAllToolsEvenWithAChangedProposal(_ route: Route) async throws {
        let story = Story(route: route, ask: "Check a palette and a local example.", web: true, terminal: true,
            scripts: [#"{"action":"search_web","query":"palette"}"#,
                      #"{"action":"terminal_start","command":"first-command"}"#,
                      #"{"action":"terminal_start","command":"replacement-command"}"#,
                      "Must not be reached."], event: .deny)
        try await check(story) { report, bodies in
            try #require(bodies.count == 3)
            #expect(report.actions == ["search_web"])
            #expect(report.reviews.map(\.action) == ["terminal_start"])
            #expect(report.terminalClosed)
            #expect(!bodies[2].contains("first-command"))
            #expect(bodies[2].contains("Tools are closed"))
            if route == .api {
                let frame = try Self.wire(bodies[2])
                #expect(frame["tool_choice"]?.stringValue == "none")
                #expect(frame["tools"]?.arrayValue?.isEmpty == true)
            } else {
                #expect(report.stage == "complete")
                #expect(report.answer?.contains("was not approved") == true)
            }
        }
    }

    @Test func denialWithAnOpenSessionClosesBeforeFinalRequest() async throws {
        let story = Story(route: .api, ask: "Check a local example and then search.", web: true, terminal: true,
            scripts: [#"{"action":"terminal_start","command":"read colour"}"#,
                      #"{"action":"search_web","query":"not-approved-search"}"#, "Stopped."], event: .deny)
        try await check(story) { report, bodies in
            try #require(bodies.count == 3 && report.stage == "complete")
            #expect(report.actions == ["terminal_start"] && report.terminalClosed)
            #expect(report.reviews.count == 1)
            #expect(!bodies[2].contains("not-approved-search"))
            #expect(bodies[2].contains("closed active terminal sessions"))
            let frame = try Self.wire(bodies[2])
            #expect(frame["tools"]?.arrayValue?.isEmpty == true)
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

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AGENT_TOOL_PTY"] == "fixed"), arguments: [Route.api, .subscription])
    func fixedTerminal(_ route: Route) async throws {
        let action = try JSONEncoder().encode(["action": "terminal_start", "command": Tools.command])
        let story = Story(route: route, ask: "Run the fixed interactive terminal check.",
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

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AGENT_TOOL_PTY"] == "fixed"),
          arguments: [Route.api, .subscription])
    func fixedQuietCommandAndInFlightRevocation(_ route: Route) async throws {
        for mode in [Fixed.quiet, .revokeWaiting, .cancelWaiting] {
            let command = try #require(mode.command)
            let start = try JSONEncoder().encode(["action": "terminal_start", "command": command])
            let story = Story(route: route, ask: "Run the fixed quiet terminal check.",
                web: false, terminal: true, scripts: [
                    String(decoding: start, as: UTF8.self),
                    #"{"action":"terminal_read","session":"T1","waitSeconds":5}"#,
                    "Checked."])
            let before = ContinuousClock.now
            try await check(story, fixed: mode) { report, bodies in
                #expect(report.actions == ["terminal_start", "terminal_read"])
                #expect(report.terminalClosed)
                if mode == .quiet {
                    try #require(report.stage == "complete" && bodies.count == 3)
                    #expect(!bodies[1].contains("DELAY-READY") && bodies[2].contains("DELAY-READY"))
                    #expect(bodies[2].contains("waitSeconds"))
                } else {
                    #expect(before.duration(to: .now) < .seconds(4))
                    #expect(report.committedStatus == "cancelled")
                    #expect(bodies.count == 2 && report.peerAnswer == nil)
                }
            }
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
