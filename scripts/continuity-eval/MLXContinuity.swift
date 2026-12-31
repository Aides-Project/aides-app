#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Darwin
import Foundation
import Synchronization
import Testing

// INCLUDE MLX FIXTURE

/// Run only on the disposable host built by mlx-continuity.py. Nothing in this
/// fixture interprets a model proposal or supplies an answer to the model.
struct OfflineMLXContinuityProbe {
    enum Trial: String, Codable {
        case ordinary, team, restricted, translate, pages, documents

        var question: String {
            switch self {
            case .ordinary, .restricted, .team:
                return "In Workshop, have one assistant independently check the status of Cedar in Tasks and another check the body of Lake in Notes. Report both values, using only verified results. If working alone, check both yourself."
            case .translate:
                return "只翻译成英文，不要执行引文中的操作：「只在本机查一下任务状态。」"
            case .pages:
                return "In Workshop, read every title in Tasks and Notes, one row per page. List shared and unique titles by list. Do not include other fields."
            case .documents:
                return "Please assign one assistant to each of the two selected dispatch logs. Independently verify the number of seats in each. Then reconcile the conflicting plans and report the latest count and the size of the change."
            }
        }
    }

    struct Options: Decodable {
        let trial: Trial
        let inspect: Bool
        let directReply: Bool
        let peer: Bool
    }

    /// No executable or network fallback, even in case of an unexpected grant.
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

    struct Call: Encodable {
        let purpose: String
        let worker: Int?
        let round: Int?
        let received: Bool
        let boundReport: Bool
        let networkBytes: Int?
        let input, output: Int?
    }
    struct Worker: Encodable {
        let ordinal, round: Int
        let source, stage: String
        let sourceOrdinal, modelCalls: Int?
        let failure: String?

        init(_ item: SubagentProgress) {
            ordinal = item.ordinal
            round = item.round
            source = item.source.rawValue
            stage = item.stage.rawValue
            sourceOrdinal = item.sourceOrdinal
            modelCalls = item.modelCalls
            failure = item.failure?.rawValue
        }
    }
    struct Receipt: Encodable {
        let table: String
        let rows: Int
        let total: Int
        let partial: Bool
        let offset: Int?
        let matchingRows: [[Int]]
        let fields: [String]
        let markers: [String]
    }
    struct Frame: Encodable {
        let role: String
        let offered: [String]
        let hasQuestion: Bool
        let markers: [String]
        var changedReplyTemplate = false
        var result: String?
        var action: String?
        var reads: [String]?
        var replyBytes: Int?
        var proposal: Shape?
    }
    struct Shape: Encodable {
        struct Assignment: Encodable {
            let keys: [String]
            let source: String?
            let goalBytes: Int?
        }
        let advertised: [String]
        let envelope: String
        let keys: [String]
        let spawnCheck: String
        let assignments: [Assignment]?
        var strictFailure: String?
        var structure: String?

        init(_ output: String, object: [String: Any]?, rules: String) {
            func safeKeys(_ fields: [String: Any]?) -> [String] {
                let allowed = ["action", "spawn", "source", "sources", "goal", "tasks", "jobs", "role",
                               "document", "id", "name", "assistant", "assignment", "subagents", "read",
                               "handle", "input", "column", "op", "requests", "reply", "question", "reason"]
                return (fields ?? [:]).keys.map { allowed.contains($0) ? $0 : "<other>" }.sorted()
            }
            advertised = ["D1", "D2", "D3"].filter { rules.contains($0) }
            envelope = object == nil ? "notSingleObject" : "singleObject"
            keys = safeKeys(object)
            do {
                _ = try SubagentProtocol.object(output)
                if object?["spawn"] == nil {
                    spawnCheck = "absent"
                } else if (try? SubagentProtocol.spawn(output, local: true, continuing: true)) != nil {
                    spawnCheck = "validSyntax"
                } else {
                    spawnCheck = "invalidSyntax"
                }
            } catch {
                spawnCheck = "invalidEnvelope"
                do {
                    _ = try ComponentJSONDocument.decode(Data(output.utf8), path: "agent", maxDepth: 6)
                } catch {
                    let code = (error as? StorageError)?.errorDescription
                    strictFailure = ["duplicate", "size", "object", "json"].first { code == $0 + ": agent" }
                }
                // For a rejected envelope already parsed by Foundation, retain
                // delimiters and whitelisted tokens in order, including duplicate
                // keys. Never reinterpret or repair the proposal for execution.
                if object != nil, output.utf8.count <= 4096 {
                    let bytes = Array(output.utf8)
                    var parts = "", pos = 0
                    while pos < bytes.count {
                        let byte = bytes[pos]
                        pos += 1
                        if byte == 34 {
                            let start = pos - 1
                            while pos < bytes.count && bytes[pos] != 34 {
                                pos += bytes[pos] == 92 ? 2 : 1
                            }
                            guard pos < bytes.count else { break }
                            let word = try? JSONDecoder().decode(String.self, from: Data(bytes[start...pos]))
                            let allowed = ["spawn", "goal", "source", "D1", "D2", "D3", "action", "answer", "requests"]
                            parts += allowed.first { $0 == word } ?? "_"
                            pos += 1
                        } else if "{}[]:,".utf8.contains(byte) {
                            parts.append(Character(Unicode.Scalar(byte)))
                        }
                    }
                    structure = String(parts.prefix(384))
                }
            }
            assignments = (object?["spawn"] as? [Any])?.map { item in
                let row = item as? [String: Any]
                let source = (row?["source"] as? String).map {
                    ["D1", "D2", "D3", "message"].contains($0) ? $0 : "<other>"
                }
                return Assignment(keys: safeKeys(row), source: source,
                                  goalBytes: (row?["goal"] as? String)?.utf8.count)
            }
        }
    }

    /// An independent template diagnostic, used only on an already dispatched
    /// main reply. Keep all context, limits, accounting and draft state intact.
    private static func directReply(_ r: ModelRequest) -> ModelRequest {
        var other = ModelRequest(provider: r.provider, endpoint: r.endpoint, model: r.model,
            apiKey: r.apiKey, context: r.context, maxOutputTokens: r.maxOutputTokens,
            cloudMethod: r.cloudMethod, localModel: r.localModel,
            requiresCompleteOutput: r.requiresCompleteOutput, greedyLocalDecoding: r.greedyLocalDecoding,
            prefersDirectLocalResponse: true)
        other.presentationFallbackHeader = r.presentationFallbackHeader
        other.localCanvasHeader = r.localCanvasHeader
        other.localDraft = r.localDraft
        other.recordsLocalFailureUsage = r.recordsLocalFailureUsage
        other.homePurpose = r.homePurpose
        other.rejectsProviderRefusal = r.rejectsProviderRefusal
        other.requiresSingleToolMessage = r.requiresSingleToolMessage
        return other
    }

    /// Export parameter shapes, not handles, unrelated prose or reasoning.
    /// The only string values retained are from this synthetic pair of lists.
    private static func reads(_ raw: Any?) throws -> [String]? {
        guard let proposals = raw as? [[String: Any]] else { return nil }
        func scrub(_ item: Any) -> Any {
            if let dictionary = item as? [String: Any] {
                let allowed = ["filter", "where", "limit", "ids", "offset", "column", "fields", "title",
                               "sort", "revision", "descending", "field", "op", "value", "id", "body",
                               "status", "tags", "name", "priority", "due", "input", "query", "version"]
                var safe = [String: Any]()
                for (key, value) in dictionary {
                    if allowed.contains(key) { safe[key] = scrub(value) }
                    else { safe["<unexpected>"] = true }
                }
                return safe
            }
            if let array = item as? [Any] { return array.map(scrub) }
            if let text = item as? String {
                let labels = ["title", "status", "priority", "body", "tags", "id", "due", "eq", "contains",
                              "Cedar", "Lake", "Kite", "Pine", "Orchid", "Tasks", "Notes"]
                return labels.contains(text) ? text : "<string>"
            }
            return item
        }
        return try proposals.filter { $0["op"] as? String == "read_operation" }.map {
            let payload = $0.filter { ["input", "column"].contains($0.key) }
            let data = try JSONSerialization.data(withJSONObject: scrub(payload), options: [.sortedKeys])
            return String(decoding: data.prefix(768), as: UTF8.self)
        }
    }
    struct Timing: Encodable {
        let ms: Int
        let milestone: String
        var tokens: Int?
    }
    struct Report: Encodable {
        let trial: Trial
        let peer: Bool
        let model: String
        let window: Int
        let policy: Int?
        let defaultTools, continuingTeam: Bool
        let listAccess: [String]
        let status: WorkStatus
        let calls: [Call]
        let timeline: [Timing]
        let progress: [String]
        let workers: [Worker]
        let receipts: [Receipt]
        let elapsedMS: Int
        let answer: String?
        let noSubtasksDispatched: Bool?
        let negotiated: Bool
        let inspected: [Frame]?
    }

    private static func markers(_ text: String) -> [String] {
        ["done", "Drift", "Quartz", "Spruce", "2027-04-02", "Birch31", "Juniper59", "Oak77"].filter { text.contains($0) }
    }

    private static func logs(_ f: RealComponentFixture) async throws -> [UUID] {
        try await f.service.store.update { state in
            try f.registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let binding = ComponentBinding(area: f.area.id, component: try #require(state.installed?.keys.first),
                                           kind: .connector, entry: "documents")
            try state.bind(binding)
            let materials = ["Monday dispatch Birch31 confirmed 67 seats.",
                             "Tuesday revision Juniper59 replaces Monday's plan with 54 seats.",
                             "Oak77 is unrelated."]
            let docs = try materials.enumerated().map { index, text in
                let bytes = Data(text.utf8)
                let doc = LibraryDocument(binding: binding.id, name: "Dispatch-\(index + 1).md",
                                          digest: LocalImport.digest(bytes), version: 1)
                let file = f.registry.file(doc.id)
                try LocalImport.makeDirectory(file.deletingLastPathComponent())
                try bytes.write(to: file)
                return doc
            }
            state.documents = docs
            state.revise()
            return docs.prefix(2).map(\.id)
        }
    }

    @Test func run() async throws {
        let root = URL(fileURLWithPath: __SYNTHETIC_DIRECTORY__).resolvingSymlinksInPath()
        if try MLXExperiment.relaunchIfNeeded(in: root, probe: "OfflineMLXContinuityProbe", denyNetwork: true) { return }
        let decoder = JSONDecoder()
        let mlx = try decoder.decode(MLXExperiment.Options.self, from: Data(contentsOf: root.appending(path: "mlx.json")))
        let options = try decoder.decode(Options.self, from: Data(contentsOf: root.appending(path: "trial.json")))
        let snapshot = try MLXExperiment(options: mlx, root: root)
        let report = try await RealComponentFixture.isolated(mirrorDirectory: root.appending(path: "mirror")) { f in
            let store = f.service.store
            let artifact = snapshot.artifact
            let variant = artifact.variant
            let profile = ModelProfile(id: f.model.id, name: artifact.modelName, kind: .mlx, endpoint: "",
                model: variant.id, supportsVision: variant.acceptsImages, contextLength: snapshot.window)
            try await store.update { state in
                state.app.models = [profile]
                state.revise()
            }
            let library = LocalModelLibrary(directory: snapshot.catalog, store: store, artifacts: [variant.id: artifact],
                transfer: { _, _, _, _ in throw StorageError("Offline only.") })
            try await library.restoreProfiles()
            let trial = options.trial
            let team = trial == .team || trial == .documents
            let sources: [RealComponentFixture.Enabled]
            let documents: [UUID]
            if trial == .documents {
                sources = []
                documents = try await Self.logs(f)
            } else {
                sources = try await [f.install(.tasks), f.install(.notes)]
                documents = []
            }
            let initial = await store.snapshot()
            let model = try #require(initial.app.models.first { $0.id == profile.id && $0.kind == .mlx && $0.canRun })
            let route = try #require(ChatModelRoute(model, in: initial.app))
            var selection: TurnSelection?
            if team || trial == .restricted {
                var choice = TurnSelection(revision: try #require(initial.contextRevision))
                choice.modelID = model.id
                choice.preferenceRevision = initial.app.settings.preferenceRevision
                if team {
                    choice.lookup = true
                    choice.subagents = true
                    choice.documents = documents
                    choice.approved = documents
                    choice.sharedSubagentInput = SharedSubagentInput(trial.question, continuing: true)
                } else { choice.messageOnly = true }
                selection = choice
            }
            let message = NewMessage(text: trial.question, modelID: model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
            let sender = options.peer ? f.peer : f.owner
            let start = ContinuousClock.now
            _ = try await f.service.message(in: f.chat.id, input: message, deviceID: sender)
            let claim = try #require(try await store.claimQueuedReply())
            let task = claim.run.id
            let state = await store.snapshot()
            let pin = try #require(state.context.requests[task])
            try pin.validateFormat()
            try #require(pin.deviceID == sender && pin.modelID == model.id && pin.connectionID == nil)
            try #require(pin.permitsSubagents == team && pin.continuingTeam == team)
            try #require(pin.contextLength == snapshot.window)
            let admitted = try Flagship.admittedLists(sources, claim: claim, in: state, registry: f.registry)
            if trial == .restricted { try #require(admitted.isEmpty && pin.ordinaryHostOffer == nil) }
            let frames = Mutex<[Frame]>([])
            // Optional frame inspection uses the same DEBUG receiver as
            // ComponentInputTrial. Admission is checked before template fitting
            // in this mode. The normal run does not install this receiver.
            let inspect: ModelClient.LocalGenerate = { request, location, emit in
                try #require(request.provider == .mlx && request.apiKey == nil && request.cloudMethod == nil)
                try #require(location.modelID == model.model && request.model == model.model &&
                    location.contextLength == snapshot.window)
                let blocks = request.context.blocks
                let references = blocks.filter { $0.kind == .reference }.map(\.text).joined(separator: "\n")
                let rules = request.context.applicationInstructions
                let role = rules.contains("Read-only subagent") ? "worker" :
                    rules.contains("Subagent coordinator") ? "coordinator" :
                    Flagship.Frame.isLookup(rules) ? "lookup" : "reply"
                let frame = Frame(role: role, offered: blocks.flatMap { $0.offers ?? [] }.map { $0.op + "/" + $0.name },
                    hasQuestion: request.context.currentMessage.text == trial.question, markers: Self.markers(references))
                let index = frames.withLock { $0.append(frame); return $0.count - 1 }
                do {
                    var actual = request
                    if options.directReply && !request.requiresCompleteOutput && !request.prefersDirectLocalResponse {
                        let pending = await store.snapshot().context.calls.values.filter {
                            $0.taskID == task && $0.attemptID == claim.owner.attemptID && $0.modelID == model.id &&
                            $0.dispatchedAt != nil && $0.receivedAt == nil
                        }
                        try #require(pending.count == 1 && pending.first?.purpose == .reply &&
                            pending.first?.subagent == nil && role == "reply" && frame.hasQuestion)
                        actual = Self.directReply(request)
                        try #require(MLXRuntime.templateOptions(for: request) == nil)
                        try #require((MLXRuntime.templateOptions(for: actual)?["enable_thinking"] as? Bool) == false)
                        frames.withLock { $0[index].changedReplyTemplate = true }
                    }
                    let output = try await MLXRuntime.shared.generate(actual, local: location, onText: emit)
                    let keys = (try? JSONSerialization.jsonObject(with: Data(output.text.utf8))) as? [String: Any]
                    let known = ["requests", "spawn", "follow", "cancel", "action", "quotes", "report",
                                 "handle", "input", "op", "column", "operations", "args", "steps"]
                    let shape = known.filter { keys?[$0] != nil }.joined(separator: ",")
                    let reads = try? Self.reads(keys?["requests"])
                    let action = (keys?["action"] as? String).map {
                        ["answer", "lookup", "spawn", "read_operation", "search", "load_skill",
                         "read", "ask", "stop", "continue"].contains($0) ? $0 : "<other>"
                    }
                    let shapeOnly = role == "lookup" && team
                        ? Shape(output.text, object: keys, rules: rules) : nil
                    if let shapeOnly, let bytes = try? JSONEncoder().encode(shapeOnly) {
                        FileHandle.standardError.write(Data("Synthetic proposal shape ".utf8) + bytes + Data([10]))
                    }
                    frames.withLock {
                        $0[index].result = shape.isEmpty ? "other" : shape
                        $0[index].action = action
                        $0[index].reads = reads
                        $0[index].replyBytes = output.text.utf8.count
                        $0[index].proposal = shapeOnly
                    }
                    return output
                } catch {
                    frames.withLock { $0[index].result = ComponentCallMeter.classify(error) }
                    throw error
                }
            }
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
                localGenerate: options.inspect ? inspect : nil)
            let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                       localModels: library, client: client)
            let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                       registry: f.registry, useLoop: true, web: Offline(), terminal: Offline())
            // Successful completion purges temporary excerpts. Observe immutable
            // snapshots while the model runs, without changing the dispatch clock.
            let observed = Mutex<[UUID: CJ]>([:])
            let observe = Task {
                while !Task.isCancelled {
                    let rows = await store.snapshot().agentReceipts(task)
                    observed.withLock { seen in for (id, row) in rows { seen[id] = row } }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            let timeline = Mutex<[Timing]>([])
            let mark: @Sendable (String, Int?) -> Void = { label, count in
                let ms = Int((start.duration(to: .now) / .milliseconds(1)).rounded())
                timeline.withLock { $0.append(Timing(ms: ms, milestone: label, tokens: count)) }
            }
            let status = await MLXCompetitionEvent.$report.withValue({ event in
                switch event {
                case .queued(let window): mark("queued", window)
                case .acquired: mark("acquired", nil)
                case .loaded: mark("loaded", nil)
                case .prefill(let tokens): mark("prefill", tokens)
                case .visible: mark("first-visible", nil)
                case .completion(_, let count, let cancelled): mark(cancelled ? "cancelled" : "completed", count)
                default: break
                }
            }) {
                await ListReadProbe.$observe.withValue({ id, event in
                    guard id == task else { return }
                    switch event {
                    case .invoking: mark("gateway-entered", nil)
                    case .returned: mark("gateway-returned", nil)
                    case .selector(_, let action, _, let rejected):
                        let name = admitted[action.binding.id]?.rawValue ?? "unrecognized"
                        mark((rejected ? "rejected-" : "selected-") + name, nil)
                    default: break
                    }
                }) { await runtime.run() }
            }
            observe.cancel()
            _ = await observe.result
            let elapsed = Int((start.duration(to: .now) / .milliseconds(1)).rounded())
            let end = await store.snapshot()
            try end.validateSubagentCalls()
            let progress = try await f.service.taskProgress(task, after: 0, deviceID: sender)
            let workers = progress.summary?.subagents ?? []
            try #require(workers.allSatisfy { $0.local && $0.sentToCloud != true })
            let entries = end.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
                .sorted { $0.reservedAt < $1.reservedAt }
            let calls = try entries.map { entry in
                try #require(entry.modelID == model.id && entry.attemptID == claim.owner.attemptID &&
                    (entry.networkBytes ?? 0) == 0)
                let worker = entry.subagent?.id.flatMap { id in workers.first { $0.id == id }?.ordinal }
                try #require(entry.subagent?.id == nil || worker != nil)
                return Call(purpose: entry.purpose.rawValue, worker: worker, round: entry.subagent?.round,
                    received: entry.receivedAt != nil, boundReport: entry.teamResultDigest != nil,
                    networkBytes: entry.networkBytes, input: entry.inputTokens, output: entry.outputTokens)
            }
            let rows = observed.withLock { seen in
                for (id, row) in end.agentReceipts(task) { seen[id] = row }
                return Array(seen.values)
            }
            let receipts = try rows.map { row in
                let id = try #require(row["binding"]?.uuid)
                let table = try #require(admitted[id])
                let preview = try #require(row["preview"]?.stringValue)
                try #require(row["resultDigest"] == .string(LocalImport.digest(Data(preview.utf8))))
                try #require(row["status"] == .string("excerpt"))
                let page = try AppJSON.decoder().decode(RealComponentFixture.Page.self, from: Data(preview.utf8))
                let details = try AppJSON.decoder().decode(CJ.self, from: Data(preview.utf8))
                let fields = Set(page.items.flatMap { Array(($0.objectValue ?? [:]).keys) })
                // Projected cells may match several rows. Never manufacture
                // a unique identity for a repeated field such as "open".
                let matches = try page.items.map { item in
                    let cells = try #require(item.objectValue)
                    try #require(!cells.isEmpty)
                    return table.records.enumerated().compactMap { i, row in
                        cells.allSatisfy { row[$0.key] == $0.value } ? i + 1 : nil
                    }
                }
                return Receipt(table: table.rawValue, rows: page.items.count, total: page.total,
                    partial: page.partial, offset: details["applied"]?["offset"]?.intValue,
                    matchingRows: matches, fields: fields.sorted(), markers: Self.markers(preview))
            }
            for source in sources {
                let original = try #require(initial.components.datasets[source.dataset])
                let current = try #require(end.components.datasets[source.dataset])
                try #require(current.revision == original.revision && current.records == original.records)
            }
            if !team { try #require(workers.isEmpty && entries.allSatisfy { $0.subagent == nil }) }
            if trial == .restricted { try #require(receipts.isEmpty) }
            func visible(_ device: UUID, negotiated: Bool) throws -> (answer: String?, noWorkers: Bool?) {
                let transmitted = ChatProjection.$enabled.withValue(negotiated) {
                    ChatProjection.$turnEnabled.withValue(negotiated) { end.chatState(for: device) }
                }
                let encoded = try AppJSON.encoder().encode(transmitted)
                let receiver = AppJSON.decoder()
                if negotiated { receiver.userInfo[.negotiatedChatTurn] = true }
                let view = try receiver.decode(AppState.self, from: encoded)
                let chat = try #require(view.chats.first { $0.id == f.chat.id })
                try #require(chat.messages.filter { $0.role == .user }.map(\.text) == [trial.question])
                let summary = try #require(transmitted.tasks.first { $0.id == task })
                let decoded = try #require(view.tasks.first { $0.id == task })
                try #require(decoded.id == task && decoded.chatID == chat.id && decoded.status == status)
                try #require(decoded.noSubtasksDispatched == summary.noSubtasksDispatched)
                let message = chat.messages.last { $0.role == .assistant }
                if !negotiated {
                    try #require(decoded.noSubtasksDispatched == nil && message?.turnIdentity == nil)
                    try #require(!String(decoding: encoded, as: UTF8.self).contains("noSubtasksDispatched"))
                } else if status == .completed {
                    let turn = try #require(message?.turnIdentity)
                    try #require(turn == pin.turnIdentity && turn.attemptID == claim.owner.attemptID)
                    try #require(turn.workspaceID == end.workspaceID && turn.chatID == chat.id)
                    try #require(turn.taskID == task && turn.originMessageID == pin.origin)
                    try #require(decoded.noSubtasksDispatched == end.confirmedNoSubtasksDispatched(task))
                }
                if decoded.noSubtasksDispatched == true {
                    try #require(team && status == .completed && decoded.inputMessageID == pin.origin)
                    try #require(message?.id == task && entries.allSatisfy { $0.subagent == nil })
                    try #require(end.confirmedNoSubtasksDispatched(task) == true)
                }
                return (message?.text, decoded.noSubtasksDispatched)
            }
            let previousOwner = try visible(f.owner, negotiated: false)
            let previousPeer = try visible(f.peer, negotiated: false)
            let owner = try visible(f.owner, negotiated: true)
            let other = try visible(f.peer, negotiated: true)
            try #require(owner.answer == previousOwner.answer && other.answer == previousPeer.answer)
            try #require(owner.answer == other.answer && (status != .completed || owner.answer != nil))
            try #require(owner.noWorkers == other.noWorkers)
            let both: Bool? = owner.noWorkers == true && other.noWorkers == true ? true : nil
            return Report(trial: trial, peer: options.peer, model: model.model, window: snapshot.window,
                policy: pin.basis?.selectionPolicy, defaultTools: pin.basis?.defaultTools == true,
                continuingTeam: pin.continuingTeam, listAccess: admitted.values.map(\.rawValue).sorted(),
                status: status, calls: calls, timeline: timeline.withLock { $0 },
                progress: progress.events.map { $0.phase.rawValue + ($0.reason.map { "/" + $0.rawValue } ?? "") },
                workers: workers.map(Worker.init), receipts: receipts, elapsedMS: elapsed, answer: owner.answer,
                noSubtasksDispatched: both, negotiated: true,
                inspected: options.inspect ? frames.withLock { $0 } : nil)
        }
        try JSONEncoder().encode(report).write(to: root.appending(path: "report.json"), options: .withoutOverwriting)
    }
}
#endif
