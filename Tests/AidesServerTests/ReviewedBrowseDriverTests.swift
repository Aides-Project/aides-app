#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Darwin
import Foundation
import Testing
import Vapor

/// Offline Responses handoff for the same explicit chat selection used by the
/// desktop. This test supplies no custom scope, plan, cursor or dispatch policy.
struct ReviewedBrowseDriverTests {
    private enum Stop: String, Error { case input, route, grant, queue, frame, response, ledger }

    private struct Story: Decodable, Sendable {
        struct Grant: Decodable, Sendable {
            let version, reviewedQuestion: String
            let chats: [String]
            // Both endpoints are inclusive, one-based user/assistant pairs.
            let ranges: [String: [Int]]?
        }
        let ask: String
        let chats: [WalkStory.Source]
        let grant: Grant
        let window: Int?
        let lookup, reopen: Bool?
        let scripts: [String]?

        func range(_ source: WalkStory.Source) throws -> ClosedRange<Int> {
            let pair = grant.ranges?[source.key] ?? [1, source.turns.count]
            guard pair.count == 2, pair[0] > 0, pair[0] <= pair[1], pair[1] <= source.turns.count
            else { throw Stop.input }
            return pair[0]...pair[1]
        }

        func validate() throws {
            let keys = Set(chats.map(\.key))
            let checked = Set(grant.chats)
            guard grant.version == "synthetic-reviewed-browse-v1",
                  grant.reviewedQuestion.utf8.elementsEqual(ask.utf8),
                  (1...4096).contains(ask.utf8.count), ask == ask.trimmingCharacters(in: .whitespacesAndNewlines),
                  (1...100).contains(chats.count), keys.count == chats.count,
                  chats.reduce(0, { $0 + $1.turns.count }) <= ChatBrowseGrant.maxTurns,
                  (1...ChatBrowseGrant.maxChats).contains(checked.count), checked.count == grant.chats.count,
                  checked.isSubset(of: keys), grant.ranges?.keys.allSatisfy(checked.contains) != false,
                  [8192, 16384, 32768, 65536, 131072].contains(window ?? 32768),
                  scripts.map({ !$0.isEmpty &&
                      $0.allSatisfy { (1...32768).contains($0.utf8.count) } }) != false else { throw Stop.input }
            for chat in chats {
                guard !chat.turns.isEmpty, chat.project == nil || chat.area != nil,
                      chat.restriction == nil || chat.restriction == "disabled",
                      [chat.key, chat.area, chat.project, chat.title].compactMap({ $0 }).allSatisfy({
                          (1...120).contains($0.utf8.count) && !$0.contains(where: \.isNewline)
                      }), chat.turns.allSatisfy({ pair in
                          pair.count == 2 && pair.allSatisfy { (1...20000).contains($0.utf8.count) }
                      }) else { throw Stop.input }
                _ = try range(chat)
            }
        }
    }

    private struct Frame: Encodable, Sendable {
        let requestSHA256: String
        let requestBytes, receipts, pages, parts: Int
        let allVisibleRead: Bool?
    }

    private struct Report: Encodable {
        var stage = "input"
        var stopped: String?
        var window, inputLimit: Int?
        var reopened = false
        var rejection: Int?
        var frames = [Frame]()
        var calls = 0, received = 0
        var inputTokens = 0, outputTokens = 0
        var answerBytes: Int?
        var answerSHA256: String?
    }

    private actor Receiver {
        let io: ProbeExchange
        let out: URL
        let question: String
        private var privateValues: [String]?
        private(set) var frames = [Frame]()
        private(set) var failure: Stop?

        init(story: Story, session: URL) {
            io = .init(folder: session, scripts: story.scripts)
            out = session.deletingLastPathComponent()
            question = story.ask
        }

        func arm(_ values: [String]) { privateValues = values.filter { !$0.isEmpty } }

        // Fail before publishing if the transport changes shape or includes
        // local identity or authorization material. Never export URLRequest.
        private func statistics(_ body: Data) throws -> Frame {
            let doc = try ComponentJSONDocument.decode(body, path: "request")
            let keys: Set<String> = ["instructions", "input", "tools", "model", "max_output_tokens",
                                      "store", "tool_choice", "parallel_tool_calls"]
            guard let privateValues, let root = doc.objectValue, Set(root.keys) == keys,
                  let items = doc["input"]?.arrayValue, items.first?["role"]?.stringValue == "user",
                  items.first?["content"]?.stringValue?.utf8.elementsEqual(question.utf8) == true,
                  doc["parallel_tool_calls"]?.boolValue == false, doc["store"]?.boolValue == false,
                  doc["tools"]?.arrayValue != nil, items.count <= 1 + frames.count * 2,
                  (items.count - 1).isMultiple(of: 2) else { throw Stop.frame }
            let text = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
            guard !privateValues.contains(where: { text.contains($0) }) else { throw Stop.frame }
            var pages = 0, parts = 0
            var covered: Bool?
            var seen = Set<String>()
            var step: Int?
            for i in stride(from: 1, to: items.count, by: 2) {
                let call = items[i], receipt = items[i + 1]
                guard call["type"]?.stringValue == "function_call", let id = call["call_id"]?.stringValue,
                      seen.insert(id).inserted, receipt["type"]?.stringValue == "function_call_output", receipt["call_id"]?.stringValue == id,
                      let output = receipt["output"]?.stringValue else { throw Stop.frame }
                let pageSet = try ComponentJSONDocument.decode(Data(output.utf8), path: "receipt")
                guard let rows = pageSet["pages"]?.arrayValue else { throw Stop.frame }
                pages += rows.count
                for row in rows {
                    guard let originals = row["originals"]?.arrayValue,
                          let navigation = row["navigation"], let index = navigation["step"]?.intValue,
                          index > 0, step.map({ $0 + 1 == index }) != false,
                          navigation["parts"]?.arrayValue?.count == originals.count else { throw Stop.frame }
                    step = index
                    parts += originals.count
                    covered = row["navigation"]?["allVisibleRead"]?.boolValue
                }
            }
            return .init(requestSHA256: LocalImport.digest(body), requestBytes: body.count,
                         receipts: seen.count, pages: pages, parts: parts, allVisibleRead: covered)
        }

        func exchange(_ data: Data) async throws -> HTTPPayload {
            do {
                let step = frames.count
                let frame = try statistics(data)
                let request = out.appending(path: io.file(step, "request").lastPathComponent)
                frames.append(frame)
                guard io.scripts?.indices.contains(step) != false else {
                    try data.write(to: request, options: .withoutOverwriting)
                    throw Stop.response
                }
                let proposal = try await ProbeExchange.exchange(data: data, request: request,
                    proposal: io.file(step, "proposal"), script: io.scripts?[step])
                let bytes = Data(proposal.text.utf8)
                let wrapped = Data(#"{"value":"#.utf8) + bytes + Data("}".utf8)
                let doc = try ComponentJSONDocument.decode(wrapped, path: "proposal")
                guard doc.objectValue?.count == 1, let value = doc["value"] else { throw Stop.response }
                if value.arrayValue != nil {
                    let usage = try JSONEncoder().encode(["input_tokens": proposal.inputTokens,
                                                          "output_tokens": proposal.outputTokens])
                    return HTTPPayload(statusCode: 200, body: Data(#"{"status":"completed","output":"#.utf8)
                        + bytes + Data(#","usage":"#.utf8) + usage + Data("}".utf8))
                }
                guard value["status"]?.stringValue != nil, value["output"]?.arrayValue != nil else { throw Stop.response }
                for field in ["input_tokens", "output_tokens"] {
                    if let count = value["usage"]?[field], count != .null {
                        guard let n = count.intValue, (0...1_000_000).contains(n) else { throw Stop.response }
                    }
                }
                return HTTPPayload(statusCode: 200, body: bytes)
            } catch {
                failure = error as? Stop ?? .response
                throw error
            }
        }
    }

    private static func seed(_ story: Story, in service: AidesService, owner: UUID, route: ChatModelRoute,
                             model: ModelProfile) async throws -> [String: UUID] {
        var ids = [String: UUID](), areas = [String: UUID](), projects = [UUID: [String: UUID]]()
        for source in story.chats {
            var area: UUID?, project: UUID?
            if let name = source.area {
                if areas[name] == nil {
                    let id = UUID()
                    _ = try await service.createArea(.init(id: id, name: name, icon: .folder, tint: .blue), deviceID: owner)
                    areas[name] = id
                }
                area = areas[name]
            }
            if let name = source.project, let area {
                if projects[area]?[name] == nil {
                    let id = UUID()
                    _ = try await service.createProject(.init(id: id, name: name, areaID: area), deviceID: owner)
                    projects[area, default: [:]][name] = id
                }
                project = projects[area]?[name]
            }
            let id = UUID()
            _ = try await service.createChat(.init(title: source.title, role: .task, projectID: project,
                                                   areaID: area, id: id), deviceID: owner)
            try await SubscriptionHistoryReplayTests.seed(source.turns, in: service, chat: id, owner: owner,
                                                           route: route, model: model)
            if source.restriction == "disabled" {
                try await service.store.update { state in
                    try state.editMemory(.init(state.contextRevision ?? 0, .automatic(.chat(id), false)), device: owner)
                }
            }
            ids[source.key] = id
        }
        return ids
    }

    private static func run(_ story: Story, session: URL, report: inout Report) async throws {
        try story.validate()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        report.stage = "seed"
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path], deviceDescription: .init(family: .mini))
        let receiver = Receiver(story: story, session: session)
        let client = ModelClient(exchange: { request in
            guard let bytes = request.httpBody else { throw Stop.frame }
            return try await receiver.exchange(bytes)
        }, exchangeLines: { _, _ in throw Stop.frame })
        let original = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: client) { "" }
        let owner = try await original.pair(code: host.createInvite(), name: "Owner").deviceID
        let peer = try await original.pair(code: host.createInvite(), name: "Peer").deviceID
        guard let workspace = await original.store.snapshot().workspaceID else { throw Stop.route }
        var register = DeviceCall(.register, workspace: workspace)
        register.profile = .init(owner, alias: "Studio", description: host.deviceDescription)
        register.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await original.deviceCall(register, device: owner)
        let saved = try await original.saveCloudKey(.init(apiKey: "demo-key", replace: false),
                                                    method: .openAIKey, deviceID: owner)
        guard let connection = saved.cloudConnections?.first(where: { $0.method == .openAIKey }) else { throw Stop.route }
        _ = try await original.enableCloudConnection(connection.id, deviceID: owner)
        let window = story.window ?? 32768
        // Set only the synthetic profile's advertised capacity, before any
        // source or authorization exists. Dispatch uses the host's real cap.
        try await original.store.update { state in
            guard let i = state.app.models.firstIndex(where: { $0.kind == .openAI && $0.connectionID == connection.id })
            else { throw Stop.route }
            state.app.models[i].contextLength = window
            state.revise()
        }
        let app = await original.store.snapshot().app
        guard let model = app.chatModels.first(where: { $0.kind == .openAI && $0.connectionID == connection.id }),
              let route = ChatModelRoute(model, in: app), model.contextLength == window else { throw Stop.route }
        report.window = window
        report.inputLimit = ContextBudget(model: model, purpose: .reply).limit
        let ids = try await HistoryClassification.$current.withValue(HistoryClassification()) {
            try await seed(story, in: original, owner: owner, route: route, model: model)
        }
        let target = UUID()
        _ = try await original.createChat(.init(title: "Inquiry", role: .task, projectID: nil, areaID: nil, id: target),
                                          deviceID: owner)
        report.stage = "selection"
        let state = await original.store.snapshot()
        guard let offer = state.agentToolOffer(for: owner) else { throw Stop.grant }
        let selected = try story.grant.chats.map { key -> ChatBrowseSelection in
            guard let id = ids[key], let chat = state.app.chats.first(where: { $0.id == id }),
                  let source = story.chats.first(where: { $0.key == key }),
                  chat.messages.count == source.turns.count * 2,
                  zip(chat.messages, source.turns.joined()).allSatisfy({ $0.0.text.utf8.elementsEqual($0.1.utf8) })
            else { throw Stop.grant }
            let range = try story.range(source)
            guard let item = ChatBrowseSelection(chat: chat, firstUser: chat.messages[2 * (range.lowerBound - 1)].id,
                lastReply: chat.messages[2 * range.upperBound - 1].id, in: state.app) else { throw Stop.grant }
            return item
        }
        let grant = ChatBrowseGrant(offer: offer, chats: selected, reviewer: state.app.settings.reviewModelID)
        var selection = TurnSelection(revision: state.contextRevision ?? 0)
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.lookup = story.lookup ?? true
        selection.chatBrowse = grant
        var input = NewMessage(text: story.ask, modelID: model.id, approveCloud: true, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: selection, expectedRoute: route, requestID: UUID())
        let proof = try host.createDesktopProof(workspace: workspace, device: owner)
        input.agentToolProof = proof
        report.stage = "admission"
        _ = try await original.message(in: target, input: input, deviceID: owner, browseRoute: true)
        report.stage = "queue"
        let service: AidesService
        if story.reopen == true {
            service = try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: client) { "" }
            report.reopened = true
            let restored = await service.store.snapshot()
            guard let task = restored.runs.first(where: { $0.chatID == target }),
                  task.status == .failed, task.error == RunSummary.reselectForNewMessage,
                  !restored.context.calls.values.contains(where: { $0.taskID == task.id })
            else { throw Stop.ledger }
            report.stage = "reselect"
            report.stopped = "expired"
            return
        } else { service = original }
        guard let claim = try await service.store.claimQueuedReply(), claim.chatID == target, claim.run.approvedCloud
        else { throw Stop.queue }
        let loaded = await service.store.snapshot()
        guard let pin = loaded.context.requests[claim.run.id], pin.selection?.chatBrowse == grant,
              pin.deviceID == owner, pin.modelID == model.id, loaded.replyProfile(for: claim.run)?.contextLength == window
        else { throw Stop.queue }
        let privateIDs = [workspace, owner, peer, connection.id, model.id, grant.id, target] + Array(ids.values)
        let credentials = [proof, offer.account, "demo-key", host.directory.path, session.path]
        await receiver.arm(credentials + privateIDs.map(\.uuidString) + selected.map(\.digest))
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        report.stage = "runtime"
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: .init(workspace: host.directory)).run()
        report.frames = await receiver.frames
        let final = await service.store.snapshot()
        let calls = final.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
        report.calls = calls.count
        report.received = calls.filter { $0.receivedAt != nil }.count
        report.inputTokens = calls.reduce(0) { $0 + ($1.inputTokens ?? 0) }
        report.outputTokens = calls.reduce(0) { $0 + ($1.outputTokens ?? 0) }
        if let problem = await receiver.failure { throw problem }
        guard report.calls == report.frames.count, calls.allSatisfy({
            $0.attemptID == claim.owner.attemptID && $0.modelID == model.id && $0.purpose == .reply && $0.subagent == nil
        }) else { throw Stop.ledger }
        guard status == .completed else { report.stopped = status.rawValue; return }
        guard !calls.isEmpty, report.calls == report.received,
              final.runs.first(where: { $0.id == claim.run.id })?.status == .completed,
              let answer = final.chatState(for: peer).chats.first(where: { $0.id == target })?.messages
                .first(where: { $0.id == claim.run.id && $0.role == .assistant })?.text else { throw Stop.ledger }
        report.answerSHA256 = LocalImport.digest(Data(answer.utf8))
        report.answerBytes = answer.utf8.count
        report.stage = "complete"
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_REVIEWED_BROWSE"] == "synthetic"))
    func replay() async throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_REVIEWED_SESSION"],
              path.hasPrefix("/private/tmp/") else { throw Stop.input }
        let session = URL(fileURLWithPath: path, isDirectory: true)
        let out = session.deletingLastPathComponent()
        // Foundation rewrites /private/tmp as /tmp on macOS. Compare the
        // actual canonical filesystem bytes, without accepting symlinks.
        guard session.lastPathComponent.hasPrefix(".reviewed-"), let resolved = realpath(path, nil)
        else { throw Stop.input }
        defer { free(resolved) }
        guard String(cString: resolved).utf8.elementsEqual(path.utf8) else { throw Stop.input }
        for folder in [session, out, out.deletingLastPathComponent()] {
            let info = try FileManager.default.attributesOfItem(atPath: folder.path)
            guard info[.type] as? FileAttributeType == .typeDirectory,
                  (info[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  (info[.posixPermissions] as? NSNumber)?.intValue == 0o700 else { throw Stop.input }
        }
        var report = Report()
        do {
            let input = session.appending(path: "story.json")
            let info = try input.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
                  (1...(16 * 1024 * 1024)).contains(size) else { throw Stop.input }
            let data = try Data(contentsOf: input)
            guard data.count == size else { throw Stop.input }
            _ = try ComponentJSONDocument.decode(data, path: "case")
            let story = try JSONDecoder().decode(Story.self, from: data)
            try await Self.run(story, session: session, report: &report)
        } catch let abort as Abort {
            report.rejection = Int(abort.status.code)
            report.stopped = "rejected"
        } catch let stop as Stop {
            report.stopped = stop.rawValue
        } catch {
            report.stopped = "unavailable"
        }
        try JSONEncoder().encode(report).write(to: out.appending(path: "result.json"), options: .withoutOverwriting)
    }
}
#endif
