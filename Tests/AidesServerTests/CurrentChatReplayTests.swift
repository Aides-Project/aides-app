#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Isolated subscription replay. Only the seeded turns and provider are
/// synthetic. The desktop proof, queue, deadlines and call ledger are real.
struct CurrentChatReplayTests {
    private struct Story: Decodable, Sendable {
        let ask: String
        let turns: [[String]]
        let window: Int
        let scripts: [String]?
        let grant: Grant?
        let direct: Bool?
        struct Grant: Decodable, Sendable {
            let version: String
            let first, last: Int
            let approved: Bool
        }
    }

    private struct Frame: Encodable, Sendable {
        let sentMS: Int
        var returnedMS: Int?
    }

    private final class Timeline: Sendable {
        let frames = Mutex<[Frame]>([])
    }

    private struct Record: Encodable {
        let purpose: String
        let dispatched, received: Bool
        let inputTokens, outputTokens: Int?
    }

    private struct Report: Encodable {
        var stage = "input"
        var stopped, status, answer: String?
        var seedMS, admissionMS, runtimeMS, verifyMS, lookups: Int?
        var frames = [Frame]()
        var records = [Record]()
        var citations = [String]()
        var verifiedSources = 0
    }

    private static func elapsed(_ start: ContinuousClock.Instant) -> Int {
        Int((start.duration(to: .now) / .milliseconds(1)).rounded())
    }

    /// Retain only the request body. The raw proposal must refer to that
    /// exact body, even when the provider takes longer than the lookup limit.
    private static func client(_ exchange: ProbeExchange, start: ContinuousClock.Instant,
                               timeline: Timeline) -> ModelClient {
        ModelClient(exchange: { _ in throw ProbeFailure.payload }, exchangeLines: { request, receive in
            guard let body = request.httpBody,
                  let data = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  data["store"] as? Bool == false, data["tools"] == nil,
                  data["previous_response_id"] == nil,
                  let items = data["input"] as? [[String: Any]], items.count == 1,
                  items[0]["role"] as? String == "user" else { throw ProbeFailure.payload }
            let step = timeline.frames.withLock { rows in
                rows.append(.init(sentMS: elapsed(start)))
                return rows.count - 1
            }
            let script = exchange.scripts.flatMap { $0.indices.contains(step) ? $0[step] : nil }
            if exchange.scripts != nil && script == nil { throw ProbeFailure.proposal }
            let output = try await ProbeExchange.exchange(data: body, request: exchange.file(step, "request"),
                proposal: exchange.file(step, "proposal"), script: script)
            let response: [String: Any] = ["status": "completed",
                "output": [["type": "message", "role": "assistant", "status": "completed",
                            "content": [["type": "output_text", "text": output.text]]]],
                "usage": ["input_tokens": output.inputTokens, "output_tokens": output.outputTokens]]
            var event = Data("data: ".utf8)
            event.append(try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": response]))
            try await receive(event)
            timeline.frames.withLock { $0[step].returnedMS = elapsed(start) }
            return event.count
        })
    }

    /// Check the original bytes in the actual final request against the
    /// paired-device readback. A directory preview is never an original.
    private static func references(_ data: Data) throws -> [ContextBlock] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let turns = object["input"] as? [[String: Any]], let content = turns.last?["content"]
        else { throw ProbeFailure.payload }
        if content is String { return [] }
        guard let parts = content as? [[String: Any]], !parts.isEmpty else { throw ProbeFailure.payload }
        let prefix = "Context data (use only for its stated purpose):\n"
        let blocks: [ContextBlock] = try parts.dropLast().map { item in
            guard let text = item["text"] as? String, text.hasPrefix(prefix) else { throw ProbeFailure.payload }
            return try JSONDecoder().decode(ContextBlock.self, from: Data(text.dropFirst(prefix.count).utf8))
        }
        guard !blocks.contains(where: { $0.citation == "directory" }) else { throw ProbeFailure.receipt }
        return blocks.filter { $0.kind == .reference }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SYNTHETIC_CURRENT"] != nil))
    func replayCurrentChat() async throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_SYNTHETIC_CURRENT"]))
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        var report = Report()
        do {
            let story = try JSONDecoder().decode(Story.self, from: Data(contentsOf: folder.appending(path: "story.json")))
            try await Self.run(story, scratch: scratch, folder: folder, report: &report)
        } catch is CancellationError { throw CancellationError() }
        catch { report.stopped = ScopeComparison.failure(error) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(report).write(to: folder.appending(path: "result.json"), options: .withoutOverwriting)
    }

    private static func run(_ story: Story, scratch: URL, folder: URL, report: inout Report) async throws {
        guard [16384, 32768].contains(story.window), !story.ask.isEmpty, story.direct != true,
              (1...(2 * ChatBrowseGrant.maxTurns)).contains(story.turns.count),
              story.turns.allSatisfy({ $0.count == 2 && !$0[0].isEmpty && !$0[1].isEmpty })
        else { throw ProbeFailure.input }
        if let grant = story.grant {
            guard grant.version == "synthetic-current-v13", (1...story.turns.count).contains(grant.first),
                  (grant.first...story.turns.count).contains(grant.last),
                  grant.last - grant.first < ChatBrowseGrant.maxTurns else { throw ProbeFailure.approval }
        }
        report.stage = "seed"
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": scratch.appending(path: "data").path,
            "AIDES_MODEL_CACHE_DIR": scratch.appending(path: "models").path], deviceDescription: .init(family: .mini))
        let service = try await SubscriptionBudgetTests.subscriptionHost(host) { #","context_window":\#(story.window)"# }
        let owner = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let workspace = try #require(await service.store.snapshot().workspaceID)
        var register = DeviceCall(.register, workspace: workspace)
        register.profile = .init(owner, alias: "Fixture", description: host.deviceDescription)
        register.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.deviceCall(register, device: owner)
        let model = try await SubscriptionBudgetTests.authorize(service, device: owner)
        let connection = try #require(model.connectionID)
        let app = try await service.enableCloudConnection(connection, deviceID: owner)
        let route = try #require(ChatModelRoute(model, in: app))
        let created = try await service.createChat(
            .init(title: "Museum", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: owner)
        let id = try #require(created.chats.first?.id)
        // Use the original navigation harness's field-free classification
        // for synthetic history construction only. No hits can carry over
        // to admission, the real lookup clock, or the independent readback.
        let seed = ContinuousClock.now
        try await HistoryClassification.$current.withValue(HistoryClassification()) {
            try await SubscriptionHistoryReplayTests.seed(story.turns, in: service, chat: id, owner: owner,
                                                          route: route, model: model)
        }
        report.seedMS = elapsed(seed)
        let start = ContinuousClock.now
        report.stage = "admission"
        let state = await service.store.snapshot()
        guard let chat = state.app.chats.first(where: { $0.id == id }), chat.messages.count == story.turns.count * 2
        else { throw ProbeFailure.input }
        var selection = TurnSelection(revision: state.contextRevision ?? 0)
        selection.lookup = true
        selection.modelID = model.id
        selection.connectionID = connection
        selection.credentialRevision = route.credentialRevision
        if let grant = story.grant, grant.approved {
            guard let approved = ChatBrowseSelection(chat: chat, firstUser: chat.messages[grant.first * 2 - 2].id,
                    lastReply: chat.messages[grant.last * 2 - 1].id, in: state.app),
                  let offer = state.agentToolOffer(for: owner) else { throw ProbeFailure.approval }
            selection.chatBrowse = ChatBrowseGrant(offer: offer, chats: [approved])
        }
        var input = NewMessage(text: story.ask, modelID: model.id, approveCloud: true, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: selection, expectedRoute: route, requestID: UUID())
        if selection.chatBrowse != nil {
            input.agentToolProof = try host.createDesktopProof(workspace: workspace, device: owner)
        }
        _ = try await service.message(in: id, input: input, deviceID: owner, browseRoute: true)
        guard let grant = story.grant, grant.approved, let claim = try await service.store.claimQueuedReply()
        else { throw ProbeFailure.approval }
        let task = claim.run.id
        let pin = await service.store.snapshot().context.requests[task]
        guard pin?.basisVersion == 13, pin?.selection?.chatBrowse == selection.chatBrowse
        else { throw ProbeFailure.approval }
        report.admissionMS = elapsed(start)
        report.stage = "runtime"
        let exchange = ProbeExchange(folder: folder, scripts: story.scripts)
        let timeline = Timeline()
        let registry = ComponentRegistry(workspace: host.directory)
        let begin = ContinuousClock.now
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
            localModels: service.localModels, client: client(exchange, start: begin, timeline: timeline))
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, useLoop: true).run()
        report.runtimeMS = elapsed(begin)
        report.frames = timeline.frames.withLock { $0 }
        report.status = status.rawValue
        let end = await service.store.snapshot()
        report.lookups = end.consumedLookups(for: task)
        report.records = end.context.calls.values.filter { $0.taskID == task }.sorted { $0.reservedAt < $1.reservedAt }.map {
            Record(purpose: $0.purpose.rawValue, dispatched: $0.dispatchedAt != nil, received: $0.receivedAt != nil,
                   inputTokens: $0.inputTokens, outputTokens: $0.outputTokens)
        }
        guard status == .completed else { report.stopped = status.rawValue; return }
        report.stage = "verify"
        let verify = ContinuousClock.now
        guard let trace = end.context.traces[task], trace.approved, trace.restricted,
              let message = end.app.chats.first(where: { $0.id == id })?.messages.first(where: { $0.id == task }),
              trace.calls == report.frames.count, !report.frames.isEmpty else { throw ProbeFailure.receipt }
        let references = try Self.references(Data(contentsOf: exchange.file(report.frames.count - 1, "request")))
        report.citations = trace.sources.map(\.id)
        guard references.map(\.citation) == report.citations else { throw ProbeFailure.receipt }
        let operations = OperationGateway(registry: registry)
        for (source, block) in zip(trace.sources, references) {
            guard source.id.hasPrefix("R"), let number = Int(source.id.dropFirst()),
                  (1...((grant.last - grant.first + 1) * 2)).contains(number),
                  source.location.id == chat.messages[grant.first * 2 - 3 + number].id,
                  case let .workspace(address, draft) = try operations.resolveCitation(
                    task, key: source.id, device: owner, in: end), address.location == source.location
            else { throw ProbeFailure.receipt }
            let text = try await operations.readWorkspace(address, caller: .page(device: owner, draft: draft), in: end)
            guard text.utf8.elementsEqual(block.text.utf8) else { throw ProbeFailure.receipt }
            report.verifiedSources += 1
        }
        report.verifyMS = elapsed(verify)
        report.answer = message.text
        report.stage = "complete"
    }
}
#endif
