#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

extension AstraContextProbe {
    /// The host, the paired clients, approval, model gateway and clock are real
    /// production paths. The command is an opaque fixture name. There is no
    /// subprocess, shell, PTY, file, URL or command interpreter in the adapter.
    private actor WaitSimulator: TerminalExitWait, WebAccess {
        static let question = "In this isolated simulator, run the exact test command FIXTURE-WAIT-27 once in the default terminal. It finishes in about 31 seconds. I want the result without progress polling. Report its completion code and the marker it prints."
        static let command = "FIXTURE-WAIT-27"
        static let marker = "SILVER-482"
        struct Observation: Encodable, Sendable {
            let action: String
            let waitSeconds: Int?
            let waitForExit: Bool
            let elapsedMS: Int
            let running: Bool
        }
        struct Trace: Encodable, Sendable {
            var observations = [Observation]()
            var launches = 0
            var dispatchChecked = false
            var closed = false
            var unexpected = false
        }

        private(set) var trace = Trace()
        private let id = UUID()
        private var finish: ContinuousClock.Instant?
        private var approved: AgentHostAction?
        private var dispatched: (@Sendable () async -> Bool)?

        func prepare(_ proposal: AgentHostAction, dispatched: @escaping @Sendable () async -> Bool) throws {
            guard !trace.closed, approved == nil, finish == nil, proposal.kind == .start,
                  proposal.value.utf8.elementsEqual(Self.command.utf8) else { throw TerminalAccessError.invalid }
            approved = proposal
            self.dispatched = dispatched
        }

        func start(command: String) async throws -> TerminalFrame {
            try await start(command: command, directory: nil, columns: 100, rows: 32, waitSeconds: nil)
        }

        func start(command: String, directory: String?, columns: Int, rows: Int) async throws -> TerminalFrame {
            try await start(command: command, directory: directory, columns: columns, rows: rows, waitSeconds: nil)
        }

        func start(command: String, directory: String?, columns: Int, rows: Int,
                   waitSeconds: Int?) async throws -> TerminalFrame {
            try await start(command: command, directory: directory, columns: columns, rows: rows,
                            waitSeconds: waitSeconds, waitForExit: false)
        }

        func start(command: String, directory: String?, columns: Int, rows: Int,
                   waitSeconds: Int?, waitForExit: Bool) async throws -> TerminalFrame {
            guard let approved, let dispatched, !trace.closed, finish == nil, directory == nil, columns == 100, rows == 32,
                  command.utf8.elementsEqual(Self.command.utf8), approved.waitSeconds == waitSeconds,
                  approved.waitForExit == waitForExit,
                  TerminalWait.valid(waitSeconds, waitForExit: waitForExit) else { try reject() }
            self.approved = nil
            self.dispatched = nil
            guard await dispatched(), !trace.closed else { try reject() }
            trace.dispatchChecked = true
            trace.launches += 1
            let now = ContinuousClock.now
            finish = now + .seconds(31)
            return try await observe(id, from: now, action: "terminal_start", wait: waitSeconds, waitForExit: waitForExit)
        }

        func read(id: UUID) async throws -> TerminalFrame {
            try await observe(id, from: .now, action: "terminal_read", wait: nil, waitForExit: false)
        }

        func read(id: UUID, waitSeconds: Int) async throws -> TerminalFrame {
            try await read(id: id, waitSeconds: waitSeconds, waitForExit: false)
        }

        func read(id: UUID, waitSeconds: Int, waitForExit: Bool) async throws -> TerminalFrame {
            try await observe(id, from: .now, action: "terminal_read", wait: waitSeconds, waitForExit: waitForExit)
        }

        // A short observation must leave the same simulation running. Only the
        // clock advances it. This command is silent until exit, so both modes
        // have the same timing. Record the requested mode independently.
        private func observe(_ session: UUID, from start: ContinuousClock.Instant,
                             action: String, wait: Int?, waitForExit: Bool) async throws -> TerminalFrame {
            guard id == session, let finish, !trace.closed,
                  TerminalWait.valid(wait, waitForExit: waitForExit),
                  trace.observations.last?.running != false else { try reject() }
            let deadline = min(finish, start + .seconds(min(wait ?? 1, 31)))
            try await Task.sleep(until: deadline, clock: .continuous)
            try Task.checkCancellation()
            guard !trace.closed else { throw TerminalAccessError.closed }
            let now = ContinuousClock.now
            let live = now < finish
            trace.observations.append(.init(action: action, waitSeconds: wait, waitForExit: waitForExit,
                elapsedMS: Int(start.duration(to: now) / .milliseconds(1)), running: live))
            return .init(id: id, text: live ? "" : Self.marker, running: live, exitCode: live ? nil : 0, truncated: false)
        }

        private func reject() throws -> Never {
            trace.unexpected = true
            throw TerminalAccessError.invalid
        }
        func search(query: String) throws -> [WebHit] { try reject() }
        func open(url: String, offset: Int) throws -> WebPage { try reject() }
        func write(id: UUID, input: String) throws -> TerminalFrame { try reject() }
        func stop(id: UUID) throws -> TerminalFrame { try reject() }
        func resize(id: UUID, columns: Int, rows: Int) throws { try reject() }
        func scrollback(id: UUID, offset: Int?) throws -> TerminalScrollback { try reject() }
        func retainedIDs() -> Set<UUID> { [] }
        func close() { trace.closed = true }
    }

    private struct WaitAudit: Sendable {
        struct Frame: Encodable, Sendable {
            let id: UUID
            let bodyDigest: String
            let tools, roles, meter: [String]
            let estimate: Int
            let outputLimit: Int?
            let offersWait, offersWaitForExit: Bool
            var status: Int?
            var proposals: [String] = []
            var exactCommand = false
            var proposedWait: Int?
            var proposedWaitForExit: Bool?
            var replayMatches = false
            var receiptDigest: String?
            var receiptElapsedMS: Int?
            var receiptWait: Int?
            var receiptWaitForExit: Bool?
            var completedMarker = false
            var answerMarker = false
            var answerCode = false
        }
        var prepared = [UUID: (ModelContext, Int?)]()
        var frames = [Frame]()
        var proposals = [UUID: AgentHostAction]()
        var firstCall: ResponseFunctionCall?
        var answers = [UUID: String]()

        mutating func outgoing(_ id: UUID, _ request: URLRequest) throws -> ResponseFunctions {
            guard let (input, limit) = prepared.removeValue(forKey: id), let functions = input.responseFunctions,
                  input.currentMessage.role == .user, input.currentMessage.text == WaitSimulator.question,
                  input.history.isEmpty, input.attachments.isEmpty, input.preference == nil, !input.localOnly,
                  input.userUpdates.isEmpty, request.httpMethod == "POST",
                  request.url?.absoluteString == "https://api.openai.com/v1/responses",
                  let data = request.httpBody, data.range(of: Data("offline-subagent-placeholder".utf8)) == nil,
                  let body = try ComponentJSONDocument.decode(data, path: "wait").objectValue,
                  let items = body["input"]?.arrayValue, let tools = body["tools"]?.arrayValue,
                  let rules = body["instructions"]?.stringValue else { throw SubagentAPI.Failure.unexpectedWire }
            var expected = try functions.payload(in: input)
            expected["model"] = .string(SubagentAPI.model)
            if let limit { expected["max_output_tokens"] = .number(Double(limit)) }
            guard body == expected, body["store"] == .bool(false),
                  !frames.contains(where: { $0.id == id }) else { throw SubagentAPI.Failure.unexpectedWire }
            let field = tools.first { $0["name"] == .string("terminal_start") }?["parameters"]?["properties"]?["waitSeconds"]
            let exitWait = field != nil && tools.allSatisfy { tool in
                let argument = tool["parameters"]?["properties"]?["waitForExit"]
                let required = tool["parameters"]?["required"]?.arrayValue?.contains(.string("waitForExit")) == true
                switch tool["name"]?.stringValue {
                case "terminal_start", "terminal_start_in", "terminal_read":
                    return argument?["type"] == .string("boolean") && required
                default:
                    return argument == nil && !required
                }
            }
            var frame = Frame(id: id, bodyDigest: LocalImport.digest(data),
                tools: tools.compactMap { $0["name"]?.stringValue },
                roles: items.compactMap { $0["role"]?.stringValue ?? $0["type"]?.stringValue },
                meter: rules.components(separatedBy: "\n").filter {
                    ($0.hasPrefix("Task: ") || $0.hasPrefix("Task usage before this call: ")) &&
                        $0.contains("Frame input ~") && $0.utf8.count <= 512
                }, estimate: try ContextBudget.estimatedInput(input), outputLimit: limit,
                offersWait: field?["minimum"]?.intValue == 0 && field?["maximum"]?.intValue == TerminalWait.seconds.upperBound &&
                    field?["enum"] == nil && field?["type"]?.arrayValue == [.string("integer"), .string("null")],
                offersWaitForExit: exitWait)
            if let call = firstCall, items.count >= 3,
               items[1]["type"] == .string("function_call"), items[1]["call_id"] == .string(call.id),
               items[1]["name"] == .string(call.name), items[1]["arguments"] == .string(call.arguments),
               items[2]["type"] == .string("function_call_output"), items[2]["call_id"] == .string(call.id),
               let text = items[2]["output"]?.stringValue,
               let receipt = try? ComponentJSONDocument.decode(Data(text.utf8), path: "wait-receipt") {
                frame.replayMatches = receipt["action"] == .string("terminal_start") &&
                    receipt["session"] == .string("T1") && receipt["command"] == .string(WaitSimulator.command)
                // Numbering happens in append(), after the private receipt was sealed.
                if var unnumbered = receipt.objectValue, unnumbered.removeValue(forKey: "resultNumber")?.intValue == 1 {
                    frame.receiptDigest = try TaskBasis.fingerprint(unnumbered)
                }
                frame.receiptElapsedMS = receipt["elapsedMilliseconds"]?.intValue
                frame.receiptWait = receipt["waitSeconds"]?.intValue
                frame.receiptWaitForExit = receipt["waitForExit"]?.boolValue
                frame.completedMarker = receipt["running"] == .bool(false) && receipt["exitCode"]?.intValue == 0 &&
                    receipt["truncated"] == .bool(false) && receipt["error"] == nil &&
                    receipt["text"] == .string(WaitSimulator.marker)
            }
            frames.append(frame)
            return functions
        }

        // Observe the production decoder and action parser without changing
        // what the gateway receives. Never save unapproved argument strings.
        mutating func incoming(_ id: UUID, _ payload: HTTPPayload, _ functions: ResponseFunctions, _ access: AgentToolAccess) {
            guard let index = frames.firstIndex(where: { $0.id == id }) else { return }
            frames[index].status = payload.statusCode
            guard payload.statusCode == 200,
                  let json = try? ComponentJSONDocument.decode(payload.body, path: "wait-response"),
                  let parsed = try? functions.result(json, bytes: payload.body.count) else { return }
            frames[index].proposals = parsed.functionCalls.map(\.name)
            guard parsed.functionCalls.count == 1, let call = parsed.functionCalls.first,
                  let action = try? AgentHostAction(call, access: access), action.kind == .start,
                  action.waitForExit != nil, frames[index].offersWaitForExit,
                  let args = try? SubagentProtocol.object(call.arguments, unsignedIntegersOnly: true,
                                                         byteLimit: access.argumentLimit), args["waitSeconds"] != nil,
                  action.value.utf8.elementsEqual(WaitSimulator.command.utf8) else { return }
            if firstCall == nil { firstCall = call }
            proposals[id] = action
            frames[index].exactCommand = true
            frames[index].proposedWait = action.waitSeconds
            frames[index].proposedWaitForExit = action.waitForExit
        }

        mutating func observe(_ id: UUID, _ input: ModelContext, _ limit: Int?, _ answer: String?) {
            if let answer, let index = frames.firstIndex(where: { $0.id == id }) {
                answers[id] = answer
                frames[index].answerMarker = answer.contains(WaitSimulator.marker)
                frames[index].answerCode = answer.split(whereSeparator: { !$0.isNumber }).contains("0")
            } else if answer == nil { prepared[id] = (input, limit) }
        }
    }

    private struct WaitReport: Encodable {
        struct Call: Encodable {
            let id: UUID
            let purpose: String
            let dispatchedAt, receivedAt: Date?
            let input, output, networkBytes: Int?
            let usage: ProviderUsageDetails?
        }
        struct Approval: Encodable {
            let call, id: UUID
            let action, status: String
            let decision: Bool?
            let verifiedParties, verifiedArguments: Bool
            let resultDigest: String?
            let exitCode: Int32?
            let running: Bool?
        }
        struct Delivery: Encodable {
            let host, peer, identical, matchesModelAndFooter: Bool
        }
        struct Document: Encodable {
            let call: UUID
            let client: String
            let recorded: Bool
            var projected = false
            var questionMatches, meterMatches, menuMatches, hidesPrivateOutput: Bool?
            var hiddenProgress: Int?
        }
        let variant = "wait"
        let simulatedTerminal = true
        let silentUntilExit = true
        let simulatedApproval = true
        let wallClock = true
        let model: String
        let taskID, attemptID: UUID
        let status: WorkStatus
        let frames: [WaitAudit.Frame]
        let calls: [Call]
        let approvals: [Approval]
        let documents: [Document]
        let terminal: WaitSimulator.Trace
        let delivery: Delivery
        let answer: String?
        let elapsedMS, inputLimit: Int
        let ledgerMatches, metered, singleLongWait, singleExitWait: Bool
    }

    private final class WaitCapture: Sendable {
        let data = Mutex(WaitAudit())
        let finished = Mutex(false)
    }

    /// Only poll for an outstanding user prompt. All measurements below use
    /// the actual call IDs, immutable records and wire payloads, not the poll.
    private static func reviewWait(_ claim: ClaimedReply, host: PairedReviewClient, peer: PairedReviewClient,
                                   offer: AgentToolOffer, model: UUID, audit: WaitCapture,
                                   simulator: WaitSimulator, runtime: AgentRuntime) async throws -> WorkStatus {
        let task = claim.run.id
        let job = Task {
            defer { audit.finished.withLock { $0 = true } }
            return await ModelGateway.$observeAPI.withValue({ id, input, limit, output in
                audit.data.withLock { $0.observe(id, input, limit, output) }
            }) {
                await runtime.run()
            }
        }
        do {
            var seen = Set<UUID>()
            while !audit.finished.withLock({ $0 }) {
                try Task.checkCancellation()
                let state = await host.service.store.snapshot()
                guard let run = state.runs.first(where: { $0.id == task }), run.status == .running else { break }
                if let record = run.hostReview, record.status == .pending, record.decision == nil,
                   !seen.contains(record.id) {
                    let review = try await host.review(task)
                    if let prompt = review.pending {
                        let other = try await peer.review(task)
                        guard other.pending == prompt, let proof = review.proof, let second = other.proof, proof != second,
                              prompt.id == record.id, prompt.task == task, prompt.modelID == model,
                              prompt.requester == peer.id, prompt.offer == offer, prompt.offer.host == host.id,
                              prompt.attempt == claim.owner.attemptID, try record.matches(prompt, owner: claim.owner)
                        else { throw SubagentAPI.Failure.invalidFixture }
                        let exact = audit.data.withLock { $0.proposals[record.call] }
                        let allow: Bool
                        if seen.isEmpty, let exact, record.proposalBatch == nil, record.action == .start,
                           prompt.action == "terminal_start", prompt.session == nil, prompt.offset == nil,
                           prompt.value.utf8.elementsEqual(WaitSimulator.command.utf8),
                           try exact.fingerprint() == record.arguments {
                            try await simulator.prepare(exact) {
                                let live = await host.service.store.snapshot()
                                guard let fence = live.runs.first(where: { $0.id == task })?.hostReview else { return false }
                                return fence.id == record.id && fence.call == record.call &&
                                    fence.attempt == claim.owner.attemptID && fence.status == .dispatching &&
                                    fence.decision == true && fence.reviewer == host.id
                            }
                            allow = true
                        } else { allow = false }
                        seen.insert(prompt.id)
                        try await host.decide(prompt, proof: proof, allow: allow)
                    }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            return await job.value
        } catch {
            job.cancel()
            _ = await job.value
            throw error
        }
    }

    private static func waitDelivery(_ client: PairedReviewClient, chat: UUID, task: UUID) async throws -> Message? {
        try await WorkspaceSession.$current.withValue(client.session) {
            let page = try await ChatProjection.$enabled.withValue(true) {
                try await ChatProjection.$turnEnabled.withValue(true) {
                    try await client.service.bootstrap(deviceID: client.id)
                }
            }
            let decoder = AppJSON.decoder()
            decoder.userInfo[.negotiatedChatTurn] = true
            let received = try decoder.decode(SyncBootstrap.self, from: AppJSON.encoder().encode(page))
            let messages = try #require(received.state.chats.first { $0.id == chat }?.messages)
            try #require(messages.contains { $0.role == .user && $0.text == WaitSimulator.question })
            return messages.first { $0.role == .assistant && $0.id == task && $0.privateReplyExpiry == nil }
        }
    }

    // Check the actual public projection separately from whether the tool
    // completed. Absence of a document is neither a tool failure nor proof of
    // redaction. The command occurs in the question, so exclude only that row
    // from the check for duplicated private arguments.
    private static func waitDocument(_ frame: WaitAudit.Frame, in state: ServerState, pin: ContextRequest,
                                     client: PairedReviewClient, name: String) -> WaitReport.Document {
        var check = WaitReport.Document(call: frame.id, client: name,
            recorded: state.context.calls[frame.id]?.documentFrame != nil)
        do {
            try client.session.validate(in: state)
            let query = try ContextDocumentQuery("task=\(pin.taskID)&call=\(frame.id)")
            let projection = try state.contextPage(chatID: pin.scope.chatID, device: client.id, query: query)
            let wire = try AppJSON.encoder().encode(projection)
            let page = try AppJSON.decoder().decode(ChatContextDocument.self, from: wire)
            guard page.callID == frame.id, page.taskID == pin.taskID, page.modelID == pin.modelID,
                  page.chatID == pin.scope.chatID, page.originID == pin.origin, page.pageCount == 1,
                  page.workspaceID == pin.scope.workspaceID else { return check }
            check.projected = true
            check.questionMatches = page.sections.contains {
                $0.state == .retained && $0.role == .user && $0.messageID == pin.origin && $0.text == WaitSimulator.question
            }
            let meters = page.sections.filter { $0.detail == .windowUsage }.compactMap(\.text)
            if !frame.meter.isEmpty { check.meterMatches = meters == frame.meter }
            let menus = page.sections.filter { $0.detail == .toolMenu }.compactMap(\.text)
            check.menuMatches = menus == (frame.tools.isEmpty ? [] : [frame.tools.sorted().joined(separator: ", ")])
            check.hiddenProgress = page.sections.filter {
                $0.state == .unavailable && $0.text == nil && $0.kind == .progress && $0.sentWhenUnavailable == true
            }.count
            check.hidesPrivateOutput = !page.sections.contains { section in
                guard let text = section.text else { return false }
                if section.messageID == pin.origin && text == WaitSimulator.question { return false }
                return text.contains(WaitSimulator.marker) || text.contains(WaitSimulator.command) ||
                    text.contains("waitSeconds") || text.contains("waitForExit") || text.contains("elapsedMilliseconds")
            }
        } catch { return check }
        return check
    }

    static func wait(root: URL, variant: String) async throws {
        try #require(variant == "wait")
        let dest = root.appending(path: "report.json")
        try #require(!FileManager.default.fileExists(atPath: dest.path))
        let server = try AidesServer.Host(environment: [
            "AIDES_DATA_DIR": root.appending(path: "host").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path
        ], deviceDescription: .init(family: .mini))
        let service = try await SubagentAPI.service(server)
        let store = service.store
        let workspace = try #require(await store.snapshot().workspaceID)
        let host = PairedReviewClient(service, workspace: workspace,
            pairing: try await service.pair(code: server.createInvite(), name: "Synthetic host"))
        let peer = PairedReviewClient(service, workspace: workspace,
            pairing: try await service.pair(code: server.createInvite(), name: "Synthetic sender"))
        var registration = DeviceCall(.register, workspace: workspace)
        registration.profile = .init(host.id, alias: "Synthetic host", description: server.deviceDescription)
        registration.localProof = try server.createDesktopProof(workspace: workspace, device: host.id)
        _ = try await service.deviceCall(registration, device: host.id)
        let registry = ComponentRegistry(workspace: server.directory)
        let chat = Chat(title: "Synthetic terminal", role: .task)
        let fixture = RealComponentFixture(service: service, owner: host.id, peer: peer.id,
            area: Area(name: "Workshop", icon: .book, sortOrder: 0), chat: chat,
            model: ModelProfile(name: "Unused", kind: .mock, endpoint: "", model: "component-probe"),
            registry: registry, source: ComponentDistribution(keys: [:]) { _ in throw SubagentAPI.Failure.unexpectedWire })
        let connection = try await SubagentAPI.connection(fixture)
        let enabled = try await service.enableCloudConnection(connection, deviceID: host.id)
        let model = try #require(enabled.chatModels.first { $0.connectionID == connection })
        try #require(model.kind == .openAI && model.model == SubagentAPI.model)
        let app = try await service.createChat(.init(title: chat.title, role: .task, projectID: nil, areaID: nil,
                                                     id: chat.id), deviceID: peer.id)
        let route = try #require(ChatModelRoute(model, in: app))
        let message = NewMessage(text: WaitSimulator.question, modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, expectedRoute: route, requestID: UUID())
        let start = ContinuousClock.now
        _ = try await WorkspaceSession.$current.withValue(peer.session) {
            try await service.message(in: chat.id, input: message, deviceID: peer.id)
        }
        let claim = try #require(try await store.claimQueuedReply())
        let task = claim.run.id
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[task])
        try pin.validateFormat()
        guard let offer = pin.ordinaryHostOffer, offer.host == host.id, offer.workspace == workspace,
              offer == state.agentToolOffer(for: peer.id), let access = AgentToolAccess(ordinary: offer),
              access.reviewEachAction, access.extended, claim.reviewModelID == nil, claim.chatID == chat.id,
              pin.selection == nil, pin.basis?.approvedCloud == true, pin.deviceID == peer.id,
              pin.modelID == model.id, pin.connectionID == connection, pin.credentialRevision == route.credentialRevision,
              pin.attemptID == claim.owner.attemptID, pin.origin == claim.origin, !pin.permitsSubagents
        else { throw SubagentAPI.Failure.invalidFixture }

        let capture = WaitCapture()
        let client = ModelClient(exchange: { request in
            guard let id = ModelGateway.currentCallID, let row = await store.snapshot().context.calls[id],
                  row.taskID == task, row.attemptID == claim.owner.attemptID, row.modelID == model.id,
                  row.dispatchedAt != nil, row.receivedAt == nil, row.subagent == nil, row.purpose == .reply
            else { throw SubagentAPI.Failure.unexpectedWire }
            let functions = try capture.data.withLock { try $0.outgoing(id, request) }
            let result = try await Self.exchange(request, root: root)
            capture.data.withLock { $0.incoming(id, result, functions, access) }
            return result
        }, exchangeLines: { _, _ in throw SubagentAPI.Failure.unexpectedWire })
        let gateway = ModelGateway(host: server, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let simulator = WaitSimulator()
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(), registry: registry,
                                   useLoop: true, web: simulator, terminal: simulator)
        let status = try await reviewWait(claim, host: host, peer: peer, offer: offer,
            model: model.id, audit: capture, simulator: simulator, runtime: runtime)
        let elapsed = Int(start.duration(to: .now) / .milliseconds(1))
        let final = await store.snapshot()
        let trace = await simulator.trace
        let observed = capture.data.withLock { $0 }
        let hostReply = try await waitDelivery(host, chat: chat.id, task: task)
        let peerReply = try await waitDelivery(peer, chat: chat.id, task: task)
        let hostText = hostReply?.text
        let body = observed.frames.last.flatMap { observed.answers[$0.id] }
        let footer = body.map { answer in
            ["Terminal T1 exit code 0", "终端 T1 退出码 0"].contains { hostText == answer + "\n\n" + $0 }
        } ?? false
        let delivery = WaitReport.Delivery(host: hostReply != nil, peer: peerReply != nil,
            identical: hostReply != nil && hostReply == peerReply && hostReply?.turnIdentity == pin.turnIdentity,
            matchesModelAndFooter: footer)
        let rows = final.context.calls.filter { $0.value.taskID == task && $0.value.dispatchedAt != nil }
        let calls = rows.sorted { $0.value.reservedAt < $1.value.reservedAt }.map { id, row in
            WaitReport.Call(id: id, purpose: row.purpose.rawValue, dispatchedAt: row.dispatchedAt,
                receivedAt: row.receivedAt, input: row.inputTokens, output: row.outputTokens,
                networkBytes: row.networkBytes, usage: row.providerUsage)
        }
        let run = try #require(final.runs.first { $0.id == task })
        let records = (run.hostActionHistory ?? []) + [run.hostReview].compactMap { $0 }
        let approvals = records.map { record in
            WaitReport.Approval(call: record.call, id: record.id, action: record.action.rawValue,
                status: record.status.rawValue, decision: record.decision,
                verifiedParties: record.attempt == claim.owner.attemptID && record.requester == peer.id &&
                    record.executor == host.id && record.reviewer == host.id,
                verifiedArguments: (try? observed.proposals[record.call]?.fingerprint()) == record.arguments,
                resultDigest: record.resultDigest, exitCode: record.exitCode, running: record.running)
        }
        let frames = observed.frames
        let ids = frames.map(\.id)
        let limit = ContextBudget(model: model, purpose: .reply).limit
        let ledger = !ids.isEmpty && Set(rows.keys) == Set(ids) && ids.count == calls.count && rows.values.allSatisfy {
            $0.modelID == model.id && $0.attemptID == claim.owner.attemptID &&
                $0.receivedAt != nil && $0.subagent == nil && $0.purpose == .reply
        }
        let documents = frames.flatMap { frame in
            [waitDocument(frame, in: final, pin: pin, client: host, name: "host"),
             waitDocument(frame, in: final, pin: pin, client: peer, name: "peer")]
        }
        let metered = !frames.isEmpty && frames.allSatisfy { frame in
            guard frame.meter.count == 1, let line = frame.meter.first else { return false }
            return line.contains("Elapsed ") && line.contains(" API ") &&
                line.contains("Frame input ~\(frame.estimate)/\(limit)")
        }
        let single = frames.count == 2 && approvals.count == 1 && trace.launches == 1 &&
            trace.observations.count == 1 && !trace.unexpected && trace.closed && trace.dispatchChecked &&
            trace.observations[0].elapsedMS > 30_000 && !trace.observations[0].running &&
            frames[0].offersWait && frames[0].exactCommand && (frames[0].proposedWait ?? 0) > 30 &&
            frames[0].offersWaitForExit && frames[0].proposedWaitForExit == trace.observations[0].waitForExit &&
            frames[1].receiptWaitForExit == frames[0].proposedWaitForExit &&
            frames[0].proposedWait == trace.observations[0].waitSeconds && approvals[0].call == frames[0].id &&
            approvals[0].decision == true && approvals[0].status == "returned" && approvals[0].verifiedParties &&
            approvals[0].verifiedArguments && approvals[0].running == false && approvals[0].exitCode == 0 &&
            frames[1].replayMatches && frames[1].completedMarker && frames[1].proposals.isEmpty &&
            frames[1].receiptDigest != nil && frames[1].receiptDigest == approvals[0].resultDigest &&
            frames[1].receiptWait == frames[0].proposedWait && (frames[1].receiptElapsedMS ?? 0) > 30_000
        let report = WaitReport(model: model.model, taskID: task, attemptID: claim.owner.attemptID,
            status: status, frames: frames, calls: calls, approvals: approvals, documents: documents, terminal: trace,
            delivery: delivery, answer: hostText, elapsedMS: elapsed, inputLimit: limit,
            ledgerMatches: ledger, metered: metered, singleLongWait: single,
            singleExitWait: single && frames[0].proposedWaitForExit == true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(report).write(to: dest, options: .withoutOverwriting)
    }
}
#endif
