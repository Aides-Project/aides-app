#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Darwin
import Foundation
import Synchronization
import Testing
import Vapor

// Assembled only in the network-denied synthetic test target.
// Setup exchanges use the same HTTP, admission, gateway and storage paths
// as ordinary replies, but their transport never enters the outer harness.
extension AstraContextProbe {
    static func history(root: URL, variant: String) async throws {
        try #require(variant == "history")
        try await HistoryProbe.run(root)
    }
}

private enum HistoryProbe {
    private struct Offline: WebAccess, TerminalAccess {
        func search(query: String) throws -> [WebHit] { throw WebAccessError.denied }
        func open(url: String, offset: Int) throws -> WebPage { throw WebAccessError.denied }
        func start(command: String) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func read(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func read(id: UUID, waitSeconds: Int) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func write(id: UUID, input: String) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func stop(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.invalid }
        func close() {}
    }

    // A known test corpus. The lookup question itself supplies none of the
    // answer values. Do not treat a textual claim of compression as evidence.
    private static let first = "The Willow workshop pickup code is TERN-824. The original plan was 47 seats."
    private static let changed = "更正：柳树工坊（Willow）最终需要 31 个座位，原计划作废。交接地点是北塔。"
    private static let middle = "The parcel tag for the stage manager is BLUEBELL."
    private static let markers = ["TERN-824", "47 seats", "31 个座位", "北塔", "BLUEBELL"]

    private static func entry(_ n: Int) -> String {
        let names = ["Willow", "Elm", "Maple", "Cedar", "Willow", "Birch", "Beech", "Oak"]
        let name = names[n - 1]
        let lead = n == 1 ? first : n == 5 ? changed : "The \(name) workshop is tracking supplies."
        let lines = (1...32).map { i in
            "Sheet \(n), box \(i). \(name) volunteers inspected the paper decorations, wrapped the archive folders and stacked the empty storage crates beside the workbench."
        }
        let center = n == 3 ? middle : "The labels on sheet \(n) are printed on recycled paper."
        var sections = ["Workshop notebook entry \(n). " + lead]
        sections.append(contentsOf: lines.prefix(16))
        sections.append(center)
        sections.append(contentsOf: lines.suffix(16))
        sections.append("Keep this as part of the conversation only. Reply with just OK.")
        return sections.joined(separator: "\n")
    }

    private struct Fingerprint: Encodable, Sendable, Equatable {
        let digest: String
        let bytes: Int
        let markers: [String]
        init(_ text: String) {
            digest = LocalImport.digest(Data(text.utf8))
            bytes = text.utf8.count
            markers = HistoryProbe.markers.filter { text.contains($0) }
        }
    }

    /// Classify only a complete strict JSON object. This never changes the
    /// proposal, supplies a version, or substitutes for the server's decision.
    private struct Proposal: Encodable, Sendable {
        var envelope = "notObject"
        var keys = [String]()
        var actions = [String]()
        var target: String?
        var offset: Int?
        var version, summary: Fingerprint?

        init(_ text: String) {
            guard let obj = try? ComponentJSONDocument.decode(Data(text.utf8), path: "agent",
                                                               maxDepth: 6).objectValue else { return }
            let known = ["context","action","requests","read","restore","compress","summary","version","offset"]
            keys = obj.keys.map { known.contains($0) ? $0 : "other" }.sorted()
            envelope = "object"
            if let value = obj["action"]?.stringValue {
                actions.append(["answer","lookup","display","read"].contains(value) ? value : "other")
            }
            if let requests = obj["requests"]?.arrayValue {
                let supported = ["history","search","open","read","browse","load","list",
                                 "search_history","read_history","search_workspace","read_workspace"]
                actions += requests.map { item in
                    let op = item["op"]?.stringValue ?? ""
                    return supported.contains(op) ? op : "otherRequest"
                }
            }
            guard let document = obj["context"]?.objectValue else { return }
            envelope = obj.count == 1 ? "context" : "mixed"
            let operations = ["read","compress","restore","resume"].filter { document[$0] != nil }
            actions += operations
            if operations.count == 1, let field = operations.first, let id = document[field]?.stringValue {
                target = id.range(of: #"^[tg][1-9][0-9]{0,8}$"#, options: .regularExpression) != nil ? id : "other"
            }
            offset = document["offset"]?.intValue
            version = document["version"]?.stringValue.map(Fingerprint.init)
            summary = document["summary"]?.stringValue.map(Fingerprint.init)
        }
    }

    private struct Part: Encodable, Sendable {
        let kind: String
        let message: UUID?
        let value: Fingerprint
        var page: String?
    }

    private struct Frame: Encodable, Sendable {
        let id: UUID
        let preparedMS: Int
        let question, rules: Fingerprint
        let origin: UUID?
        let history, blocks: [Part]
        let meter: [String]
        let estimate, outputLimit: Int?
        let contextOffered: Bool
        var deviceScopeChecked = false
        var bodyDigest: String?
        var bodyBytes, returnedMS, status: Int?
        var proposal: Proposal?

        init(_ id: UUID, _ context: ModelContext, _ limit: Int?, _ ms: Int) {
            self.id = id
            preparedMS = ms
            origin = context.currentMessage.sourceMessageID
            question = Fingerprint(context.currentMessage.text)
            let instructions = context.applicationInstructions
            rules = Fingerprint(instructions)
            meter = instructions.components(separatedBy: "\n").filter {
                ($0.hasPrefix("Task usage before this call: ") || $0.hasPrefix("Task: ")) &&
                $0.contains("Elapsed ") && $0.contains("Frame input ~") && $0.utf8.count <= 512
            }
            contextOffered = instructions.contains(#"{"context":{"version":"#)
            history = context.history.map {
                Part(kind: $0.role.rawValue, message: $0.sourceMessageID, value: Fingerprint($0.text))
            }
            blocks = context.blocks.map { block in
                var part = Part(kind: block.kind.rawValue, message: nil, value: Fingerprint(block.text))
                if block.citation.range(of: #"^(?:read-g|fold-g|original-t)[1-9][0-9]*(?:-[0-9]+)?$"#,
                                        options: .regularExpression) != nil { part.page = block.citation }
                return part
            }
            estimate = try? ContextBudget.estimatedInput(context)
            outputLimit = limit
        }
    }

    /// Never expose a prompt, draft, unvalidated response or pairing token in
    /// diagnostics. The in-memory context is used for exact transport checks.
    private struct Audit: Sendable {
        let start = ContinuousClock.now
        var elapsedMS: Int { Int((start.duration(to: .now) / .milliseconds(1)).rounded()) }
        var frames = [Frame]()
        var context = [UUID: ModelContext]()
        var irregular = false

        mutating func observe(_ id: UUID, _ input: ModelContext, _ limit: Int?, _ output: String?) {
            if let output {
                guard let i = frames.firstIndex(where: { $0.id == id }), frames[i].proposal == nil else {
                    irregular = true
                    return
                }
                frames[i].proposal = Proposal(output)
            } else {
                guard context[id] == nil else { irregular = true; return }
                context[id] = input
                frames.append(Frame(id, input, limit, elapsedMS))
            }
        }

        mutating func checked(_ request: URLRequest, id: UUID, question: String, device: String) throws {
            guard let i = frames.firstIndex(where: { $0.id == id }),
                  frames[i].bodyDigest == nil, let input = context[id],
                  input.blocks.filter({ $0.citation == DeviceTurn.citation }).map(\.text) == [device],
                  input.responseFunctions == nil, input.attachments.isEmpty, !input.localOnly,
                  input.preference == nil, input.userUpdates.isEmpty, input.currentMessage.role == .user,
                  input.currentMessage.text.utf8.elementsEqual(question.utf8),
                  request.httpMethod == "POST", request.url?.absoluteString == "https://api.openai.com/v1/responses",
                  let bytes = request.httpBody, bytes.range(of: Data("offline-subagent-placeholder".utf8)) == nil,
                  let obj = try ComponentJSONDocument.decode(bytes, path: "history").objectValue,
                  Set(obj.keys).subtracting(["max_output_tokens"]) == ["model", "instructions", "input", "store"],
                  obj["model"] == .string(SubagentAPI.model), obj["store"] == .bool(false),
                  obj["max_output_tokens"] == frames[i].outputLimit.map({ .number(Double($0)) }),
                  let rules = obj["instructions"]?.stringValue, rules.utf8.elementsEqual(input.applicationInstructions.utf8),
                  let messages = obj["input"]?.arrayValue, messages.count == input.history.count + 1
            else { throw SubagentAPI.Failure.unexpectedWire }
            let expected = try WireMessage.encodeConversation(input, textBlockType: .inputText)
            guard messages.count == expected.count else { throw SubagentAPI.Failure.unexpectedWire }
            for (actual, item) in zip(messages, expected) {
                guard let fields = actual.objectValue, Set(fields.keys) == ["role", "content"],
                      ["user", "assistant"].contains(item.role), fields["role"] == .string(item.role)
                else { throw SubagentAPI.Failure.unexpectedWire }
                switch item.content {
                case .text(let value):
                    guard let text = fields["content"]?.stringValue, !text.isEmpty,
                          text.utf8.elementsEqual(value.utf8) else { throw SubagentAPI.Failure.unexpectedWire }
                case .blocks(let parts):
                    guard let values = fields["content"]?.arrayValue, values.count == parts.count, !parts.isEmpty
                    else { throw SubagentAPI.Failure.unexpectedWire }
                    for (value, part) in zip(values, parts) {
                        guard let block = value.objectValue, Set(block.keys) == ["type", "text"],
                              block["type"] == .string("input_text"), let text = block["text"]?.stringValue,
                              !text.isEmpty, text.utf8.elementsEqual(part.text.utf8)
                        else { throw SubagentAPI.Failure.unexpectedWire }
                    }
                }
            }
            frames[i].bodyDigest = LocalImport.digest(bytes)
            frames[i].bodyBytes = bytes.count
            frames[i].deviceScopeChecked = true
        }

        mutating func finish(_ id: UUID, _ code: Int) {
            guard let i = frames.firstIndex(where: { $0.id == id }), frames[i].status == nil else {
                irregular = true
                return
            }
            let ms = elapsedMS
            frames[i].returnedMS = ms
            frames[i].status = code
        }
    }

    private struct Fragment: Encodable {
        let user, reply: UUID
        let change: UUID?
        let start, bytes: Int
        let value: Fingerprint
    }

    private struct Change: Encodable {
        let order: Int
        let call, user, reply: UUID
        let action: String
        let summary: Fingerprint?
    }

    private struct Call: Encodable {
        let id: UUID
        let purpose: String
        let isolated: Bool
        let dispatchedAt: Date
        let receivedAt: Date?
        let input, output, networkBytes: Int?
        let usage: ProviderUsageDetails?
        let inputLimit: Int
        let fragments: [Fragment]
    }

    private struct Report: Encodable {
        let variant = "history"
        var turns = [Turn]()
        var rechecked: UUID?
    }
    private struct Section: Encodable, Equatable {
        let id: Int
        let kind, state: String
        let detail: String?
        let sentWhenUnavailable: Bool?
        let role: String?
        let messageID: UUID?
        let summarized: Bool
        let value: Fingerprint?
        // Matching bytes alone (e.g. two "OK" replies) never prove identity.
        let textInFrame, sourceInFrame: Bool?
        let originals: [Section]
    }

    private struct PageSet: Encodable, Equatable {
        let callID: UUID
        let revision: UUID
        let pages: Int
        let originalPages: Int
        let sections: [Section]
    }

    private struct Eligible: Encodable, Sendable {
        let user, reply: UUID
        let change: UUID?
    }

    /// Out-of-band, local evidence for the test guard. Eligibility is a
    /// subsequence of delivered turns. Its handles are assigned afresh on
    /// each submission. Neither the mapping nor these IDs go in the body.
    private struct Admission: Encodable {
        let stage: String
        let chat, task, call: UUID
        let digest: String
        let pairs: [Eligible]
    }

    private struct Turn: Encodable {
        let stage: String
        let setup, explicit, reopened: Bool
        let model: String
        let window: Int?
        let chatID, originID, taskID, attemptID: UUID
        let question: Fingerprint
        let eligiblePairs: [Eligible]
        let status: WorkStatus
        let failure: String?
        let elapsedMS: Int
        let frames: [Frame]
        let calls: [Call]
        let changes: [Change]
        let documents: [PageSet]
        let hostRevisions: [UUID]
        let answer: String?
        let blockKinds: [String]
        let displayedMarkdown: [String]
    }

    private struct Session {
        let model: ModelProfile
        let host, peer: PairingResult
        let short, long: UUID
        let root: URL

        func run(_ transport: Transport, stage: String, question: String, setup: Bool = false,
                 explicit: Bool = false, reopened: Bool = false) async throws -> Turn {
            let chatID = stage == "short" ? short : long
            let service = transport.service
            let store = service.store
            let before = await store.snapshot()
            let route = try #require(ChatModelRoute(model, in: before.app))
            let message = NewMessage(text: question, modelID: model.id, approveCloud: true,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, expectedRoute: route, requestID: UUID())
            let start = ContinuousClock.now
            _ = try await transport.send(.POST, "threads/\(chatID)/messages", client: peer,
                body: AppJSON.encoder().encode(["explicitInput": message]))
            let claim = try #require(try await store.claimQueuedReply())
            let task = claim.run.id
            let accepted = await store.snapshot()
            let pin = try #require(accepted.context.requests[task])
            try pin.validateFormat()
            try #require(pin.deviceID == peer.deviceID && pin.modelID == model.id && pin.origin == claim.origin)
            try #require(claim.chatID == chatID && claim.owner.attemptID == pin.attemptID)
            try #require(model.kind == .openAI && model.model == SubagentAPI.model && claim.reviewModelID == nil)
            try #require(pin.connectionID != nil && pin.connectionID == route.connectionID)
            try #require(pin.credentialRevision == route.credentialRevision && pin.contextLength == model.contextLength)
            try #require(pin.basis?.approvedCloud == true && pin.recordsDocument && pin.permitsDefaultTools)
            try #require(pin.selection == nil && !pin.permitsSubagents && pin.ordinaryHostOffer == nil)
            let device = try #require(pin.deviceTurn).modelFacts(available: false, team: false)
            let book = try accepted.liveDocument(pin)
            if stage == "autonomous" {
                // A successful setup POST isn't proof of an eligible exchange.
                // Fail before any long-chat exchange if a source was excluded.
                try #require(book.pairs.count == 8)
                for (index, pair) in book.pairs.enumerated() {
                    let original = HistoryProbe.entry(index + 1)
                    try #require(pair.user.text.utf8.elementsEqual(original.utf8))
                    try #require(pair.reply.text == "OK")
                }
            }
            let eligible = book.pairs.map {
                Eligible(user: $0.user.id, reply: $0.reply.id, change: book.active[$0.reply.id]?.call)
            }
            let admitted = book.pairs.map(\.source)
            let capture = Mutex(Audit())
            try Data(stage.utf8).write(to: root.appending(path: "current-history-stage"), options: .atomic)
            let client = ModelClient(exchange: { [root] request in
                let state = await store.snapshot()
                guard let id = ModelGateway.currentCallID, let row = state.context.calls[id],
                      row.taskID == task, row.attemptID == claim.owner.attemptID, row.modelID == pin.modelID,
                      row.dispatchedAt != nil, row.receivedAt == nil, row.subagent == nil,
                      row.purpose == .lookup || row.purpose == .reply else { throw SubagentAPI.Failure.unexpectedWire }
                try capture.withLock { try $0.checked(request, id: id, question: question, device: device) }
                let payload: HTTPPayload
                if setup {
                    let text = row.purpose == .lookup ? #"{"action":"answer"}"# : "OK"
                    payload = try SubagentAPI.Reply.text(text).payload()
                } else {
                    guard let current = state.context.requests[task], current.attemptID == pin.attemptID,
                          current.scope.chatID == chatID, current.origin == pin.origin,
                          try state.liveDocument(current).pairs.map(\.source) == admitted,
                          let body = request.httpBody else { throw SubagentAPI.Failure.unexpectedWire }
                    let admission = Admission(stage: stage, chat: chatID, task: task, call: id,
                                              digest: LocalImport.digest(body), pairs: eligible)
                    try JSONEncoder().encode(admission).write(
                        to: root.appending(path: "admission-\(id.uuidString)"), options: .atomic)
                    payload = try await AstraContextProbe.exchange(request, root: root)
                }
                capture.withLock { $0.finish(id, payload.statusCode) }
                return payload
            }, exchangeLines: { _, _ in throw SubagentAPI.Failure.unexpectedWire })
            let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: client)
            let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: ComponentRegistry(workspace: service.host.directory), useLoop: true,
                web: Offline(), terminal: Offline())
            let status = await ModelGateway.$observeAPI.withValue({ id, input, limit, output in
                capture.withLock { $0.observe(id, input, limit, output) }
            }) {
                await runtime.run()
            }
            let elapsed = Int((start.duration(to: .now) / .milliseconds(1)).rounded())
            let end = await store.snapshot()
            let chat = try #require(end.app.chats.first { $0.id == chatID })
            let user = try #require(chat.messages.first { $0.id == pin.origin })
            try #require(user.role == .user && user.text.utf8.elementsEqual(question.utf8))
            let observed = capture.withLock { $0 }
            let ledger = end.context.calls.filter { $0.value.taskID == task && $0.value.dispatchedAt != nil }
            let ids = observed.frames.map(\.id).filter { ledger[$0] != nil }
            try #require(!observed.irregular && ids.count == ledger.count && Set(ids) == Set(ledger.keys))
            let calls = try ids.map { id -> Call in
                let row = try #require(ledger[id])
                let frame = try #require(observed.frames.first { $0.id == id })
                try #require(row.modelID == model.id && row.attemptID == claim.owner.attemptID && row.subagent == nil)
                if let meter = row.documentFrame?.meter {
                    try #require(frame.meter == [meter])
                }
                let fragments = try (row.documentFrame?.entries ?? []).compactMap { entry -> Fragment? in
                    guard let part = entry.fragment else { return nil }
                    let block = try #require(frame.blocks.first { $0.value.digest == entry.digest })
                    try #require(block.value.bytes == part.bytes)
                    return Fragment(user: part.source.user, reply: part.source.reply, change: part.change,
                                    start: part.start, bytes: part.bytes, value: block.value)
                }
                return Call(id: id, purpose: row.purpose.rawValue, isolated: row.documentFrame?.isolated == true,
                    dispatchedAt: try #require(row.dispatchedAt),
                    receivedAt: row.receivedAt, input: row.inputTokens, output: row.outputTokens,
                    networkBytes: row.networkBytes, usage: row.providerUsage,
                    inputLimit: ContextBudget(model: model, purpose: row.purpose).limit, fragments: fragments)
            }
            let final = try #require(end.context.requests[task])
            let changes = try (final.documentChanges ?? []).map { change -> Change in
                let proposal = try #require(observed.frames.first { $0.id == change.call }?.proposal)
                let action = change.summary == nil ? "restore" : "compress"
                try #require(change.creator == task && change.origin == pin.origin)
                try #require(ledger[change.call]?.purpose == .lookup && ledger[change.call]?.receivedAt != nil)
                try #require(proposal.envelope == "context" && proposal.actions == [action])
                try #require(proposal.summary == change.summary.map(Fingerprint.init))
                return Change(order: change.order, call: change.call, user: change.source.user, reply: change.source.reply,
                              action: action, summary: proposal.summary)
            }
            let ownerReply = try await transport.delivery(task, chat: chatID, client: host)
            let peerReply = try await transport.delivery(task, chat: chatID, client: peer)
            try #require(ownerReply == peerReply)
            var documents = [PageSet](), other = [PageSet]()
            if status == .completed {
                let reply = try #require(peerReply)
                try #require(reply.turnIdentity == pin.turnIdentity)
                try #require(!ids.isEmpty && calls.last?.purpose == "reply")
                let workspace = try #require(end.workspaceID)
                documents = try await transport.document(task, calls: ids, chat: chat, origin: pin.origin,
                    workspace: workspace, model: model.id, client: peer, audit: observed)
                other = try await transport.document(task, calls: ids, chat: chat, origin: pin.origin,
                    workspace: workspace, model: model.id, client: host, audit: observed)
                try #require(documents.map(\.sections) == other.map(\.sections))
            }
            let after = await store.snapshot()
            try #require(Set(after.context.calls.keys) == Set(end.context.calls.keys))
            try #require(after.app.metrics.requests == end.app.metrics.requests)
            let blocks = peerReply?.presentation?.blocks ?? []
            let failure: String?
            if status == .completed {
                failure = nil
            } else if final.needsNewApproval == true {
                failure = "approvalRequired"
            } else if end.runs.first(where: { $0.id == task })?.error ==
                      "The model input does not match the approved task. Send a new message." {
                failure = "dispatchInputMismatch"
            } else {
                failure = "unclassified"
            }
            return Turn(stage: stage, setup: setup, explicit: explicit, reopened: reopened, model: model.model,
                window: model.contextLength, chatID: chatID, originID: pin.origin, taskID: task,
                attemptID: claim.owner.attemptID, question: Fingerprint(question), eligiblePairs: eligible,
                status: status, failure: failure, elapsedMS: elapsed,
                frames: observed.frames, calls: calls, changes: changes, documents: documents,
                hostRevisions: other.map(\.revision), answer: peerReply?.text, blockKinds: blocks.map(\.kind),
                displayedMarkdown: blocks.filter { $0.kind == "markdown" && $0.artifact == nil &&
                    !$0.id.hasPrefix("src1:") }.compactMap(\.text))
        }

        func verifyReopen(_ transport: Transport, previous: Turn) async throws {
            let state = await transport.service.store.snapshot()
            let chat = try #require(state.app.chats.first { $0.id == long })
            let workspace = try #require(state.workspaceID)
            for client in [host, peer] {
                let current = try await transport.document(previous.taskID, calls: previous.calls.map(\.id),
                    chat: chat, origin: previous.originID, workspace: workspace, model: model.id, client: client,
                    audit: Audit())
                let revisions = client.deviceID == peer.deviceID
                    ? previous.documents.map(\.revision) : previous.hostRevisions
                try #require(current.map(\.revision) == revisions)
            }
            let after = await transport.service.store.snapshot()
            try #require(after.context.calls.count == state.context.calls.count)
        }
    }

    private struct Transport {
        let app: Application
        let service: AidesService

        func send(_ method: HTTPMethod, _ path: String, client: PairingResult,
                  body: Data = Data()) async throws -> Data {
            var headers = HTTPHeaders()
            headers.bearerAuthorization = .init(token: client.token)
            headers.add(name: ChatPresentationProtocol.header, value: ChatPresentationProtocol.version)
            headers.add(name: ChatPresentationProtocol.turnHeader, value: ChatPresentationProtocol.turnVersion)
            let request = Request(application: app, method: method, url: URI(string: "/api/v1/" + path),
                headers: headers, collectedBody: ByteBuffer(bytes: body), on: app.eventLoopGroup.next())
            let response = try await app.responder.current.respond(to: request).get()
            try #require(response.status == .ok)
            if path.contains("/context-document?") {
                try #require(response.headers.first(name: .cacheControl) == "no-store")
            }
            return try #require(response.body.data)
        }

        func delivery(_ task: UUID, chat: UUID, client: PairingResult) async throws -> Message? {
            let data = try await send(.GET, "state", client: client)
            let decoder = AppJSON.decoder()
            decoder.userInfo[.negotiatedChatTurn] = true
            let state = try decoder.decode(AppState.self, from: data)
            let thread = try #require(state.chats.first { $0.id == chat })
            return thread.messages.first { $0.id == task && $0.role == .assistant && $0.privateReplyExpiry == nil }
        }

        /// Both devices independently follow host-issued selectors. Neither
        /// may reuse the other's revision. The client never sends message text.
        func document(_ task: UUID, calls: [UUID], chat: Chat, origin: UUID, workspace: UUID, model: UUID,
                      client: PairingResult, audit: Audit) async throws -> [PageSet] {
            let path = "threads/\(chat.id)/context-document?task=\(task)"
            func get(_ suffix: String) async throws -> ChatContextDocument {
                let data = try await send(.GET, path + suffix, client: client)
                let page = try AppJSON.decoder().decode(ChatContextDocument.self, from: data)
                try #require(page.format == ChatContextDocument.version && page.workspaceID == workspace)
                try #require(page.taskID == task && page.chatID == chat.id && page.originID == origin && page.modelID == model)
                return page
            }
            guard let latest = calls.last else { return [] }
            let current = try await get("")
            try #require(current.callID == latest && current.page == 0 && current.originals == nil)
            var documents = [PageSet]()
            for (index, id) in calls.enumerated() {
                let first = try await get("&call=\(id)")
                try #require(first.callID == id && first.ordinal == index + 1 && first.page == 0 && first.originals == nil)
                try #require(first.earlier == (index > 0 ? calls[index - 1] : nil))
                try #require(first.later == (index + 1 < calls.count ? calls[index + 1] : nil))
                if id == latest { try #require(first == current) }
                let suffix = "&call=\(id)&revision=\(first.revision)"
                let bodies = audit.context[id].map {
                    $0.history.map(\.text) + $0.blocks.map(\.text) + [$0.currentMessage.text]
                } ?? []
                let frame = audit.frames.first { $0.id == id }
                func rows(_ originals: Int?) async throws -> ([Section], Int) {
                    let query = suffix + (originals.map { "&originals=\($0)" } ?? "")
                    var page = first
                    if originals != nil { page = try await get(query + "&page=0") }
                    let count = page.pageCount
                    try #require(count > 0)
                    var result = [(ChatContextDocument.Section, String?)]()
                    for i in 0..<count {
                        if i > 0 { page = try await get(query + "&page=\(i)") }
                        try #require(page.callID == id && page.revision == first.revision && page.pageCount == count)
                        try #require(page.page == i && page.originals == originals && page.ordinal == first.ordinal)
                        for part in page.sections {
                            if part.continued {
                                let last = try #require(result.indices.last)
                                try #require(part.id == result[last].0.id && part.messageID == result[last].0.messageID)
                                let tail = try #require(part.text)
                                result[last].1?.append(tail)
                            } else {
                                try #require(part.id == result.count)
                                result.append((part, part.text))
                            }
                        }
                    }
                    var evidence = [Section]()
                    var pages = count
                    for (row, text) in result {
                        if let mid = row.messageID {
                            let source = try #require(chat.messages.first { $0.id == mid })
                            let value = try #require(text)
                            try #require(source.role == row.role && source.text.utf8.elementsEqual(value.utf8))
                        }
                        if originals != nil { try #require(row.state == .original && row.messageID != nil) }
                        var children = [Section]()
                        if row.hasOriginals {
                            try #require(originals == nil && row.summarized)
                            let read = try await rows(row.id)
                            children = read.0
                            pages += read.1
                            try #require(!children.isEmpty)
                        }
                        let inFrame: Bool?
                        if let value = text, let frame {
                            switch row.detail {
                            case .windowUsage:
                                try #require(frame.meter == [value])
                                inFrame = true
                            case .runtime, .toolMenu:
                                // A label assembled for the viewer is not a verbatim prompt.
                                inFrame = nil
                            default:
                                inFrame = bodies.contains { $0.utf8.elementsEqual(value.utf8) }
                            }
                        } else { inFrame = nil }
                        let sourceInFrame = row.messageID.flatMap { mid in
                            frame.map { item in
                                if item.origin == mid { return item.question == text.map(Fingerprint.init) }
                                return item.history.contains { $0.message == mid && $0.value == text.map(Fingerprint.init) }
                            }
                        }
                        evidence.append(Section(id: row.id, kind: row.kind.rawValue, state: row.state.rawValue,
                            detail: row.detail?.rawValue, sentWhenUnavailable: row.sentWhenUnavailable,
                            role: row.role?.rawValue, messageID: row.messageID, summarized: row.summarized,
                            value: text.map(Fingerprint.init), textInFrame: inFrame, sourceInFrame: sourceInFrame,
                            originals: children))
                    }
                    return (evidence, pages)
                }
                let (sections, pages) = try await rows(nil)
                documents.append(PageSet(callID: id, revision: first.revision, pages: first.pageCount,
                                         originalPages: pages - first.pageCount, sections: sections))
            }
            return documents
        }
    }

    private static func withHost<T>(_ host: AidesServer.Host, _ work: (Transport) async throws -> T) async throws -> T {
        let service = try await SubagentAPI.service(host)
        let app = try await Application.make(.testing)
        configureRoutes(app, service: service)
        let value: T
        do {
            value = try await work(Transport(app: app, service: service))
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
        return value
    }

    static func run(_ root: URL) async throws {
        let longOnly = ProcessInfo.processInfo.environment["AIDES_ASTRA_LONG_ONLY"] == "1"
        let server = try AidesServer.Host(environment: [
            "AIDES_DATA_DIR": root.appending(path: "host").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path
        ], deviceDescription: .init(family: .mini))
        var report = Report()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let output = root.appending(path: "report.json")
        try #require(!FileManager.default.fileExists(atPath: output.path))
        func record(_ turn: Turn) throws {
            report.turns.append(turn)
            // Retain already completed stages even if a later delivery fails.
            try encoder.encode(report).write(to: output, options: .atomic)
            try #require(turn.status == .completed)
            if turn.setup { try #require(turn.answer == "OK" && turn.changes.isEmpty) }
        }
        let (session, previous) = try await withHost(server) { transport -> (Session, Turn) in
            let service = transport.service
            let owner = try await service.pair(code: server.createInvite(), name: "Synthetic observer")
            let peer = try await service.pair(code: server.createInvite(), name: "Synthetic sender")
            let area = Area(name: "Workshop", icon: .book, sortOrder: 0)
            let short = Chat(title: "Translation", role: .task, areaID: area.id)
            let long = Chat(title: "Workshop notes", role: .task, areaID: area.id)
            let initial = ModelProfile(name: "Unused", kind: .mock, endpoint: "", model: "component-probe")
            try await service.store.update { state in
                state.app.areas = [area]
                state.app.models = [initial]
                state.app.chats = [short, long]
                state.revise()
            }
            let fixture = RealComponentFixture(service: service, owner: owner.deviceID, peer: peer.deviceID,
                area: area, chat: long, model: initial, registry: ComponentRegistry(workspace: server.directory),
                source: ComponentDistribution(keys: [:]) { _ in throw SubagentAPI.Failure.unexpectedWire })
            let connection = try await SubagentAPI.connection(fixture)
            let enabled = try await service.enableCloudConnection(connection, deviceID: owner.deviceID)
            let model = try #require(enabled.chatModels.first { $0.connectionID == connection })
            try #require(model.kind == .openAI && model.model == SubagentAPI.model)
            let session = Session(model: model, host: owner, peer: peer, short: short.id, long: long.id, root: root)
            if !longOnly {
                try record(await session.run(transport, stage: "short", question: "Translate into English: 早上好。"))
            }
            for n in 1...8 {
                try record(await session.run(transport, stage: "entry-\(n)", question: entry(n), setup: true))
            }
            try record(await session.run(transport, stage: "autonomous",
                question: "In my workshop notes, what are Willow's pickup code, original and final seat counts, and handover location? Also give the stage manager's parcel tag. Keep it short."))
            let latest = try await session.run(transport, stage: "compress",
                question: "Use the context document to compress the first workshop exchange, preserving its original decisions. Only report what was actually saved.",
                explicit: true)
            try record(latest)
            return (session, latest)
        }
        // All work is closed before reopening the same private on-disk host.
        // Only the synthetic in-memory pair keeps its two client credentials.
        try await withHost(server) { transport in
            try await session.verifyReopen(transport, previous: previous)
            report.rechecked = previous.taskID
            try record(await session.run(transport, stage: "follow-up",
                question: "柳树工坊最早计划和最后确认的座位各是多少？交接地点和接车代号呢？", reopened: true))
            try record(await session.run(transport, stage: "restore",
                question: "Restore the first workshop exchange from the context document summary to its original form. If there is no such summary, say so. Do not change any other entry.",
                explicit: true, reopened: true))
        }
        try #require(report.turns.count == (longOnly ? 12 : 13) && report.turns.filter(\.setup).count == 8)
    }
}
#endif
