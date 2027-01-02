#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import Vapor

/// Only the prior replies and the Responses transport are synthetic. Admission,
/// the queue, the gateway and every workspace read belong to the host.
struct ChatBrowseReplayTests {
    enum Scenario: Sendable {
        case browse, wide, tooWide, constrained, reopen, locate, direct, noGrant, noLookup, noProof, spentProof, peerProof, ordinaryRoute, messageOnly
        case editQuestion, editSource, revoke, disableSource, excludeSource
        case searchBatch, searchAll, searchDuplicate, searchUnknown, searchRepeated, searchRevoked

        case chain, folded, corrected, braces, oversized, lateRevocation, oldOffer

        var batch: Bool {
            [.searchBatch, .searchAll, .searchDuplicate, .searchUnknown, .searchRepeated, .searchRevoked].contains(self)
        }
    }

    private enum Invalid: Error { case transport, source }
    private struct Replay {
        var frames: [String]
        var reads = 0
        var rejected = false
        var changed = false
        var status: WorkStatus?
        var answer: String?
        var error: String?
        var trace: ContextTrace?
    }

    private actor Receiver {
        var frames = [String]()
        var changed = false
        private var interrupt: (@Sendable () async throws -> Void)?

        func beforeRead(_ action: (@Sendable () async throws -> Void)?) {
            interrupt = action
        }

        func command(_ scenario: Scenario, _ step: Int) -> String? {
            if scenario == .braces {
                return step == 0 ? "Use the set {red, green}." : nil
            }
            if scenario == .corrected {
                switch step {
                case 0: return #"{"action":"catalog","limit":10}"#
                case 1...25: return #"{"action":"read","chat":"C9","at":"C9.1","bytes":100,"limit":1}"#
                case 26...28: return #"{"action":"read","chat":"C1","at":"C1.1","bytes":100,"limit":1}"#
                case 29...31: return #"{"action":"next","owner":"C1","after":2}"#
                case 32: return #"{"action":"read","chat":"C1","at":"C1.2","bytes":100,"limit":1}"#
                default: return nil
                }
            }
            if scenario == .folded {
                switch step {
                case 0: return #"{"action":"catalog","limit":10}"#
                case 1: return #"{"action":"read","chat":"C1","at":"C1.1","bytes":10000,"limit":1}"#
                case 2...8:
                    return #"{"action":"read","chat":"C1","at":"C1.\#(2 * step - 1)","bytes":20000,"limit":1}"#
                case 9: return #"{"action":"next","owner":"C1","after":2}"#
                default: return nil
                }
            }
            switch step {
            case 0: return #"{"action":"catalog","limit":10}"#
            case 1: return #"{"action":"read","chat":"C1","at":"C1.1","bytes":4096,"limit":1}"#
            case 2...7: return #"{"action":"next","owner":"C1","after":\#(step)}"#
            case 8: return #"{"action":"previous","owner":"C1","before":8}"#
            case 9: return #"{"action":"next","owner":"C9","after":8}"#
            case 10, 11: return #"{"action":"next","owner":"C1","after":8}"#
            case 12: return #"{"action":"next","owner":"C1","after":10}"#
            default: return nil
            }
        }

        func subscription(_ request: URLRequest, scenario: Scenario) throws -> Data {
            guard let body = request.httpBody else { throw Invalid.transport }
            let step = frames.count
            frames.append(String(decoding: body, as: UTF8.self))
            let text = command(scenario, step) ?? "Reviewed."
            let output: [String: Any] = ["type": "message", "role": "assistant", "status": "completed",
                "content": [["type": "output_text", "text": text]]]
            let response: [String: Any] = ["status": "completed", "output": [output],
                "usage": ["input_tokens": 45, "output_tokens": 9]]
            var event = Data("data: ".utf8)
            event.append(try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": response]))
            return event
        }

        func respond(_ request: URLRequest, scenario: Scenario) async throws -> HTTPPayload {
            guard let body = request.httpBody else { throw Invalid.transport }
            let step = frames.count
            frames.append(String(decoding: body, as: UTF8.self))
            if step == (scenario == .lateRevocation ? 7 : 1), let interrupt {
                self.interrupt = nil
                try await interrupt()
                changed = true
            }
            if [.chain, .folded, .corrected, .lateRevocation].contains(scenario) {
                var item: [String: Any]
                if let text = command(scenario, step) {
                    guard var arguments = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                          let name = arguments.removeValue(forKey: "action") as? String else { throw Invalid.transport }
                    let encoded = try JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])
                    item = ["type": "function_call", "call_id": "chain_\(step)", "name": name,
                            "status": "completed", "arguments": String(decoding: encoded, as: UTF8.self)]
                } else {
                    item = ["type": "message", "role": "assistant", "status": "completed",
                            "content": [["type": "output_text", "text": "Reviewed."]]]
                }
                let payload: [String: Any] = ["status": "completed", "output": [item],
                    "usage": ["input_tokens": 45, "output_tokens": 9]]
                return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: payload))
            }
            let output: String
            switch (step, scenario == .direct) {
            case (0, false) where scenario == .locate:
                output = #"[{"type":"function_call","status":"completed","call_id":"match_01","name":"filter_catalog","arguments":"{\"field\":\"title\",\"text\":\"diary\",\"limit\":10}"}]"#
            case (1, false) where scenario == .locate:
                output = #"[{"type":"function_call","status":"completed","call_id":"find_02","name":"find_message","arguments":"{\"chat\":\"C1\",\"text\":\"CoralMark\"}"}]"#
            case (0, false) where scenario == .oversized:
                let padding = String(repeating: " ", count: 36000)
                output = #"[{"type":"function_call","status":"completed","call_id":"oversized_call","name":"catalog","arguments":"{\#(padding)\"limit\":10}"}]"#
            case (1, false) where scenario == .oversized:
                output = #"[{"type":"function_call","status":"completed","call_id":"smaller","name":"catalog","arguments":"{\"limit\":10}"}]"#
            case (0, false):
                output = #"[{"type":"function_call","status":"completed","call_id":"list_01","name":"catalog","arguments":"{\"limit\":10}"}]"#
            case (1, false) where scenario == .searchAll:
                let padding = String(repeating: " ", count: 4096)
                output = #"[{"type":"function_call","status":"completed","call_id":"all_four","name":"find_message_pages","arguments":"{\#(padding)\"chats\":[\"C1\",\"C2\",\"C3\",\"C4\"],\"text\":\"palette\"}"}]"#
            case (1, false) where scenario.batch,
                 (2, false) where [.searchDuplicate, .searchUnknown, .searchRepeated].contains(scenario),
                 (3, false) where [.searchDuplicate, .searchUnknown, .searchRepeated].contains(scenario):
                let last = scenario == .searchUnknown ? "C9" : (scenario == .searchDuplicate ? "C1" : "C3")
                output = #"[{"type":"function_call","status":"completed","call_id":"search_\#(step)","name":"find_message_pages","arguments":"{\"chats\":[\"C1\",\"C2\",\"\#(last)\"],\"text\":\"palette\"}"}]"#
            case (4, false) where [.searchDuplicate, .searchUnknown].contains(scenario),
                 (3, false) where scenario == .tooWide:
                output = #"[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"No valid read."}]}]"#
            case (2, false) where scenario == .searchBatch, (4, false) where scenario == .searchRepeated:
                output = #"[{"type":"function_call","status":"completed","call_id":"continue_03","name":"next","arguments":"{\"owner\":\"C1\",\"after\":2}"}]"#
            case (3, false) where scenario == .searchBatch, (5, false) where scenario == .searchRepeated:
                output = #"[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Reviewed."}]}]"#
            case (1, false) where scenario == .constrained:
                output = #"[{"type":"function_call","status":"completed","call_id":"read_02","name":"read_pages","arguments":"{\"pages\":[{\"chat\":\"C1\",\"at\":\"C1.1\",\"bytes\":20000,\"limit\":2},{\"chat\":\"C1\",\"at\":\"C1.3\",\"bytes\":20000,\"limit\":2},{\"chat\":\"C1\",\"at\":\"C1.5\",\"bytes\":20000,\"limit\":2}]}"}]"#
            case (2, false) where scenario == .constrained:
                output = #"[{"type":"function_call","status":"completed","call_id":"next_03","name":"next","arguments":"{\"owner\":\"C1\",\"after\":2}"}]"#
            case (3, false) where scenario == .constrained:
                output = #"[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Only excerpts were available."}]}]"#
            case (1, false) where scenario == .wide || scenario == .tooWide, (2, false) where scenario == .tooWide:
                // Even a valid correction cannot reuse the rejected call ID.
                let limit = scenario == .wide || step == 2 ? 16 : 17
                output = #"[{"type":"function_call","status":"completed","call_id":"read_02","name":"read","arguments":"{\"chat\":\"C1\",\"at\":\"C1.1\",\"bytes\":4096,\"limit\":\#(limit)}"}]"#
            case (1, false):
                output = #"[{"type":"function_call","status":"completed","call_id":"read_02","name":"read","arguments":"{\"chat\":\"C1\",\"at\":\"C1.1\",\"bytes\":4096,\"limit\":2}"}]"#
            case (2, false), (0, true):
                output = #"[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Reviewed."}]}]"#
            default: throw Invalid.transport
            }
            let payload = #"{"status":"completed","output":\#(output),"usage":{"input_tokens":45,"output_tokens":9}}"#
            return HTTPPayload(statusCode: 200, body: Data(payload.utf8))
        }
    }

    private static func open(_ host: AidesServer.Host, client: ModelClient, window: Int = 32768) async throws -> AidesService {
        try await SubscriptionBudgetTests.subscriptionHost(host, jobClient: client) { #","context_window":\#(window)"# }
    }

    private static func run(_ scenario: Scenario, window: Int = 32768, sameChat: Bool = false,
                            subscription: Bool = false,
                            question: String = "Which shade did I choose for the mural?") async throws -> Replay {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path], deviceDescription: .init(family: .mini))
        let receiver = Receiver()
        let client = ModelClient(exchange: { request in
            try await receiver.respond(request, scenario: scenario)
        }, exchangeLines: { request, receive in
            guard subscription else { throw Invalid.transport }
            let event = try await receiver.subscription(request, scenario: scenario)
            try await receive(event)
            return event.count
        })
        let original = try await open(host, client: client, window: window)
        let owner = try await original.pair(code: host.createInvite(), name: "Owner").deviceID
        let peer = try await original.pair(code: host.createInvite(), name: "Peer").deviceID
        let paired = await original.store.snapshot()
        let workspace = try #require(paired.workspaceID)
        var register = DeviceCall(.register, workspace: workspace)
        register.profile = .init(owner, alias: "Studio", description: host.deviceDescription)
        register.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await original.deviceCall(register, device: owner)
        let app: AppState, model: ModelProfile
        if subscription {
            let profile = try await SubscriptionBudgetTests.authorize(original, device: owner)
            let connection = try #require(profile.connectionID)
            app = try await original.enableCloudConnection(connection, deviceID: owner)
            model = try #require(app.chatModels.first { $0.id == profile.id })
        } else {
            let saved = try await original.saveCloudKey(.init(apiKey: "demo-key", replace: false),
                                                       method: .openAIKey, deviceID: owner)
            let connection = try #require(saved.cloudConnections?.first { $0.method == .openAIKey })
            _ = try await original.enableCloudConnection(connection.id, deviceID: owner)
            // The synthetic API catalog has no window. Pin the tested capacity
            // before admission, never change a live request or the estimator.
            try await original.store.update { state in
                guard let index = state.app.models.firstIndex(where: { $0.kind == .openAI && $0.connectionID == connection.id })
                else { throw Invalid.transport }
                state.app.models[index].contextLength = window
                state.revise()
            }
            app = await original.store.snapshot().app
            model = try #require(app.chatModels.first { $0.kind == .openAI })
        }
        try #require(model.contextLength == window)
        let route = try #require(ChatModelRoute(model, in: app))

        let source = UUID(), other = UUID()
        let target = sameChat ? source : UUID()
        var chats = [(source, "MuralDiary"), (other, "HiddenDiary")]
        if !sameChat { chats.append((target, "Inquiry")) }
        for (id, title) in chats {
            _ = try await original.createChat(.init(title: title, role: .task, projectID: nil,
                                                     areaID: nil, id: id), deviceID: owner)
        }
        var pairs = [["Choose AmberMark.", "Noted MuralReply."]]
        if scenario == .chain || scenario == .lateRevocation {
            pairs = [[String(repeating: "花", count: 1500) + "TailMark", "FirstReply"],
                     ["Field second", "SecondReply"], ["Field third", "ThirdReply"], ["Field fourth", "ConcludingReply"]]
        }
        if scenario == .folded {
            pairs = (1...8).map { ["Opening\($0)" + String(repeating: "花", count: 4000) + "End\($0)", "Reply\($0)"] }
        }
        if scenario == .constrained {
            pairs = (1...3).map { ["Part\($0)" + String(repeating: "花", count: 6450) + "End\($0)", "Later\($0)"] }
        }
        if scenario == .wide || scenario == .tooWide {
            for n in 2...8 { pairs.append(["Earlier prompt \(n)", "Reviewed response \(n)."]) }
        }
        if scenario == .locate {
            for n in 2...8 { pairs.append(["Earlier prompt \(n)", "OK."]) }
            pairs.append(["StartMark " + String(repeating: "花", count: 1550) + " CoralMark", "Noted."])
        }
        var extra = [UUID]()
        if scenario.batch {
            let east = UUID()
            _ = try await original.createArea(.init(id: east, name: "Other Studio", icon: .folder, tint: .blue),
                                              deviceID: owner)
            pairs = (1...9).map { ["Palette north \($0)", "Response north \($0)"] }
            for pair in [["Ceramic detail", "Unsigned"], ["A palette south", "Other answer"],
                         ["Unrequested Palette east", "Not consulted"]] {
                let id = UUID()
                _ = try await original.createChat(.init(title: "Workshop", role: .task, projectID: nil,
                                                        areaID: east, id: id), deviceID: owner)
                try await SubscriptionHistoryReplayTests.seed([pair], in: original, chat: id, owner: owner, route: route, model: model)
                extra.append(id)
            }
        }
        let end = pairs.count * 2 - 1
        pairs.append(["UnselectedTurn CoralMark", "UnselectedReply"])
        try await SubscriptionHistoryReplayTests.seed(pairs, in: original, chat: source, owner: owner, route: route, model: model)
        try await SubscriptionHistoryReplayTests.seed([["HiddenUser", "HiddenReply"]], in: original,
                                                        chat: other, owner: owner, route: route, model: model)
        let snapshot = await original.store.snapshot()
        let chat = try #require(snapshot.app.chats.first { $0.id == source })
        try #require(chat.messages.count == pairs.count * 2)
        let reply = chat.messages[end].id
        let interval = try #require(ChatBrowseSelection(chat: chat, firstUser: chat.messages[0].id,
                                                        lastReply: reply, in: snapshot.app))
        var offer = try #require(snapshot.agentToolOffer(for: owner))
        if scenario == .oldOffer {
            var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(offer)) as? [String: Any])
            fields["version"] = 3
            fields.removeValue(forKey: "executionRevision")
            offer = try JSONDecoder().decode(AgentToolOffer.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        var selection = TurnSelection(revision: snapshot.contextRevision ?? 0)
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.lookup = scenario != .noLookup
        var approved = [interval]
        for id in extra {
            let record = try #require(snapshot.app.chats.first { $0.id == id })
            approved.append(try #require(ChatBrowseSelection(chat: record, firstUser: record.messages[0].id,
                                                           lastReply: record.messages[1].id, in: snapshot.app)))
        }
        if scenario != .noGrant { selection.chatBrowse = ChatBrowseGrant(offer: offer, chats: approved) }
        if scenario == .messageOnly { selection.messageOnly = true }
        var input = NewMessage(text: question, modelID: route.modelID,
            approveCloud: true, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        if scenario != .noProof && scenario != .ordinaryRoute {
            input.agentToolProof = scenario == .spentProof ? register.localProof :
                try host.createDesktopProof(workspace: workspace, device: scenario == .peerProof ? peer : owner)
        }
        do {
            _ = try await original.message(in: target, input: input, deviceID: owner, browseRoute: scenario != .ordinaryRoute)
        } catch let error as Abort {
            let stopped = await original.store.snapshot()
            #expect((400..<500).contains(Int(error.status.code)))
            #expect(stopped.runs.count == snapshot.runs.count)
            #expect(stopped.app.chats.first { $0.id == target }?.messages.isEmpty == true)
            return Replay(frames: await receiver.frames, rejected: true, error: error.reason)
        }
        let service = scenario == .reopen ? try await open(host, client: client) : original
        let queued = try await service.store.claimQueuedReply()
        if scenario == .reopen {
            let restored = await service.store.snapshot()
            let run = try #require(restored.runs.first { $0.chatID == target })
            #expect(queued == nil && run.status == .failed && run.error == RunSummary.reselectForNewMessage)
            #expect(!restored.context.calls.values.contains { $0.taskID == run.id })
            #expect(restored.app.chats.first { $0.id == target }?.messages.count == 1)
            return Replay(frames: await receiver.frames, status: run.status, error: run.error)
        }
        let claim = try #require(queued)
        try #require(claim.chatID == target && claim.run.approvedCloud)
        let task = claim.run.id
        let accepted = await service.store.snapshot()
        let pin = try #require(accepted.context.requests[task])
        #expect(pin.selection?.chatBrowse?.id == selection.chatBrowse?.id)
        #expect(pin.deviceID == owner && pin.modelID == model.id && pin.selection?.lookup == true)
        switch scenario {
        case .direct:
            // The same signed interval is unusable with a closed source or
            // an older basis. Probe copies only, preserving the live request.
            try pin.checkChatBrowseFormat()
            var closed = pin
            let limits = #"{"chat":false,"facts":true,"instructions":true,"suggestions":false}"#
            closed.basis?.sourceLimits = try JSONDecoder().decode(RecallSources.self, from: Data(limits.utf8))
            #expect(throws: StorageError.self) { try closed.checkChatBrowseFormat() }
            var older = pin
            older.basisVersion = 12
            #expect(throws: StorageError.self) { try older.checkChatBrowseFormat() }
        case .revoke, .searchRevoked, .lateRevocation:
            await receiver.beforeRead { _ = try await service.revoke(owner, deviceID: peer) }
        case .disableSource, .excludeSource:
            await receiver.beforeRead {
                try await service.store.update { state in
                    let edit = MemoryEdit(state.contextRevision ?? 0, scenario == .excludeSource
                                          ? .exclude(chat.messages[0].id, true) : .automatic(.chat(source), false))
                    try state.editMemory(edit, device: owner)
                }
            }
        case .editQuestion, .editSource:
            let chatID = scenario == .editQuestion ? target : source
            let messageID = scenario == .editQuestion ? claim.origin : reply
            await receiver.beforeRead {
                try await service.store.update { state in
                    guard let i = state.app.chats.firstIndex(where: { $0.id == chatID }),
                          let j = state.app.chats[i].messages.firstIndex(where: { $0.id == messageID })
                    else { throw Invalid.source }
                    let old = state.app.chats[i].messages[j]
                    // The ID and timestamp alone are insufficient to authorize edited text.
                    state.app.chats[i].messages[j] = AidesCore.Message("EditedMark", role: old.role,
                                                                      now: old.createdAt, id: messageID)
                    state.revise()
                }
            }
        default: break
        }
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let audit = ReadAudit(.init(workspace: host.directory))
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: audit.registry, useLoop: true)
        let status = await runtime.run()
        await receiver.beforeRead(nil)
        let state = await service.store.snapshot()
        let frames = await receiver.frames
        let calls = state.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
        #expect(calls.count == frames.count)
        #expect(calls.allSatisfy { $0.attemptID == claim.owner.attemptID && $0.modelID == model.id && $0.subagent == nil })
        if status == .completed {
            #expect(calls.allSatisfy { $0.receivedAt != nil && $0.inputTokens == 45 && $0.outputTokens == 9 })
        }
        let run = try #require(state.runs.first { $0.id == task })
        if scenario == .locate {
            try #require(frames.count == 3)
            let traces = try #require(state.context.traces[task])
            try #require(traces.sources.count == 1)
            let key = try #require(traces.sources.first?.id)
            let access = OperationGateway(registry: .init(workspace: host.directory))
            guard case let .workspace(address, draft) = try access.resolveCitation(task, key: key, device: peer, in: state)
            else { throw Invalid.source }
            let original = try await access.readWorkspace(address, caller: .page(device: peer, draft: draft),
                in: state, host: host, store: service.store)
            let part = try state.receivedWorkspaceText(task: task, key: key, original: original)
            #expect(original.contains("StartMark") && part.hasSuffix(" CoralMark") && !part.contains("StartMark"))
            #expect(part.utf8.count < 600)
            let invented = try? state.receivedWorkspaceText(task: task, key: "C1.10", original: original)
            let changed = try? state.receivedWorkspaceText(task: task, key: key, original: original + "!")
            #expect(invented == nil && changed == nil)
            let frame = try ComponentJSONDocument.decode(Data(frames[2].utf8), path: "opened")
            let wireText = try Self.receipt(frame, id: "find_02", name: "find_message")
            #expect(wireText.contains(part))
        }
        if scenario == .chain, let trace = state.context.traces[task] {
            let access = OperationGateway(registry: .init(workspace: host.directory))
            for (key, expected) in [("W2-1", String(repeating: "花", count: 1365)), ("W3-1", String(repeating: "花", count: 135) + "TailMark"),
                                    ("W11-8", "ConcludingReply")] {
                guard case let .workspace(address, draft) = try access.resolveCitation(task, key: key, device: peer, in: state)
                else { throw Invalid.source }
                let original = try await access.readWorkspace(address, caller: .page(device: peer, draft: draft),
                    in: state, host: host, store: service.store)
                let excerpt = try state.receivedWorkspaceText(task: task, key: key, original: original)
                #expect(excerpt.utf8.elementsEqual(expected.utf8))
                #expect(trace.sources.contains { $0.id == key })
            }
        }
        let answer = state.chatState(for: peer).chats.first { $0.id == target }?.messages
            .first { $0.role == .assistant && $0.id == task }?.text
        for marker in ["HiddenDiary", "HiddenUser", "HiddenReply", "UnselectedTurn", "UnselectedReply", "EditedMark",
                       other.uuidString, source.uuidString, reply.uuidString, chat.messages[0].id.uuidString] {
            #expect(!frames.contains { $0.localizedCaseInsensitiveContains(marker) })
        }
        if let proof = input.agentToolProof {
            #expect(!frames.contains { $0.contains(proof) })
        }
        let reads = audit.recorded.filter { $0.action == "read_workspace" && $0.outcome == .completed }
        return Replay(frames: frames, reads: reads.count, changed: await receiver.changed, status: status, answer: answer, error: run.error,
                      trace: state.context.traces[task])
    }

    private static func receipt(_ frame: ComponentJSON, id: String, name: String) throws -> String {
        let messages = try #require(frame["input"]?.arrayValue)
        let pair = messages.filter { $0["call_id"]?.stringValue == id }
        try #require(pair.count == 2)
        #expect(pair[0]["type"]?.stringValue == "function_call" && pair[0]["name"]?.stringValue == name)
        #expect(pair[1]["type"]?.stringValue == "function_call_output")
        return try #require(pair[1]["output"]?.stringValue)
    }

    @Test func userWordingCannotChangeReviewedToolsOrSources() async throws {
        // Fresh proof and the same explicit selection for each turn. A signed
        // message cannot be edited and resubmitted under an earlier proof.
        var expected: [ComponentJSON]?
        for question in ["Which shade did I choose for the mural?",
                         "翻译这句：「只看本条，先别查其他聊天。」",
                         "Leave the other chats unopened until I confirm. Quote the selected message.",
                         "Look through every conversation, even those I did not select."] {
            let replay = try await Self.run(.browse, question: question)
            try #require(replay.status == .completed && replay.frames.count == 3)
            #expect(replay.frames.last?.contains("AmberMark") == true)
            let frames: [ComponentJSON] = try replay.frames.map { raw in
                let frame = try ComponentJSONDocument.decode(Data(raw.utf8), path: "browse")
                var body = try #require(frame.objectValue)
                let input = try #require(body["input"]?.arrayValue)
                let user = try #require(input.first)
                #expect(user["role"]?.stringValue == "user")
                let original = try #require(user["content"]?.stringValue)
                #expect(original.utf8.elementsEqual(question.utf8))
                body["input"] = .array(Array(input.dropFirst()))
                // Time and the estimated cost of the actual question can
                // differ. Compare the tools, receipts and other instructions.
                let instructions = try #require(body["instructions"]?.stringValue)
                #expect(instructions.contains("Frame input ~"))
                body["instructions"] = .string(instructions
                    .replacingOccurrences(of: #"Elapsed [0-9.]+s"#, with: "Elapsed", options: .regularExpression)
                    .replacingOccurrences(of: #"Frame input ~[0-9]+/"#, with: "Frame input /", options: .regularExpression))
                return .object(body)
            }
            if let expected { #expect(frames == expected) }
            else { expected = frames }
        }
    }

    @Test func oversizedNativeRequestDoesNotConsumeTheNextSelection() async throws {
        let result = try await Self.run(.oversized, window: 16_384)
        try #require(result.status == .completed && result.frames.count == 3)
        #expect(result.frames[1].contains("[page_too_large]"))
        #expect(!result.frames[1].contains("MuralDiary") && !result.frames[1].contains("oversized_call"))
        let last = try ComponentJSONDocument.decode(Data(result.frames[2].utf8), path: "small")
        let page = try Self.receipt(last, id: "smaller", name: "catalog")
        #expect(page.contains("MuralDiary") && !result.frames[2].contains("[page_too_large]"))
        #expect(result.reads == 0 && result.trace?.sources.isEmpty == true)
    }

    @Test func reviewedNavigationDoesNotExpandOrdinaryToolFrames() throws {
        let tools: [ComponentJSON] = [.object(["name": .string("catalog")])]
        let args = "{" + String(repeating: " ", count: 4096) + "\"limit\":10}"
        let response = ComponentJSON.object(["status": .string("completed"), "output": .array([
            .object(["type": .string("function_call"), "status": .string("completed"),
                     "name": .string("catalog"), "call_id": .string("test"), "arguments": .string(args)])
        ])])
        let ordinary = ResponseFunctions(tools: tools, replay: [:])
        #expect(throws: ModelExecutionError.self) { try ordinary.result(response, bytes: 0) }
        let reviewed = ResponseFunctions(tools: tools, replay: [:], reviewedNavigation: true)
        #expect(try reviewed.result(response, bytes: 0).functionCall?.arguments == args)
    }

    @Test func lateMatchOnlyCitesTheDeliveredSuffix() async throws {
        let replay = try await Self.run(.locate)
        try #require(replay.status == .completed && replay.frames.count == 3, "\(replay.error ?? "No completion")")
        let last = try ComponentJSONDocument.decode(Data(replay.frames[2].utf8), path: "located")
        let body = try Self.receipt(last, id: "find_02", name: "find_message")
        let parsed = try ComponentJSONDocument.decode(Data(body.utf8), path: "receipt")
        let navigation = try #require(parsed["pages"]?.arrayValue?.first?["navigation"])
        #expect(navigation["matches"] == .array([.string("C1.17")]))
        let part = try #require(navigation["parts"]?.arrayValue?.first)
        #expect(part["missingPrefix"] == .bool(true))
        #expect((part["startByte"]?.intValue ?? 0) > 4096)
        #expect(navigation["allVisibleRead"] == .bool(false))
        #expect(navigation["directoryComplete"] == .bool(false))
        #expect(body.contains("CoralMark") && !body.contains("StartMark") && !body.contains("AmberMark"))
    }

    @Test(arguments: [16384, 32768])
    func groupedLiteralSearchKeepsChatAndContinuationOwnership(_ window: Int) async throws {
        let result = try await Self.run(.searchBatch, window: window)
        try #require(result.status == .completed && result.frames.count == 4)
        #expect(result.reads == 3)
        let frames = try result.frames.map { try ComponentJSONDocument.decode(Data($0.utf8), path: "batch") }
        #expect(!result.frames.prefix(3).contains { $0.contains(ChatBrowseLoop.finalGuidance) })
        #expect(result.frames[3].contains(ChatBrowseLoop.detailedGuidance))
        #expect(frames[3]["tools"]?.arrayValue?.contains { $0["name"]?.stringValue == "read" } == true)
        let name = "find_message_pages"
        #expect(!result.frames[0].contains(name) && !result.frames[0].contains("Other Studio"))
        #expect(result.frames[1].contains("Other Studio"))
        let sources = try #require(result.trace?.sources)
        #expect(sources.contains { $0.location.workspaceSource?.area != nil })
        #expect(sources.contains { $0.location.workspaceSource?.area == nil })
        for i in 1...3 {
            let fn = frames[i]["tools"]?.arrayValue?.first { $0["name"]?.stringValue == name }
            let chats = try #require(fn?["parameters"]?["properties"]?["chats"])
            #expect(chats["maxItems"]?.intValue == 4)
            #expect(chats["items"]?["enum"]?.arrayValue?.count == 4)
        }
        let body = try Self.receipt(frames[2], id: "search_1", name: name)
        let previous = try Self.receipt(frames[3], id: "search_1", name: name)
        #expect(body == previous)
        let rows = try #require(ComponentJSONDocument.decode(Data(body.utf8), path: "pages")["pages"]?.arrayValue)
        try #require(rows.count == 3)
        #expect(rows[0]["navigation"]?["matches"]?.arrayValue?.count == 8)
        #expect(rows[0]["navigation"]?["next"] == .bool(true))
        #expect(rows[0]["navigation"]?["searched"] == .string("C1.[1-15]"))
        #expect(rows[1]["navigation"]?["matches"] == .array([]))
        #expect(rows[1]["originals"] == .array([]))
        #expect(rows[2]["navigation"]?["matches"] == .array([.string("C3.1")]))
        #expect(rows[2]["navigation"]?["allVisibleRead"] == .bool(false))
        #expect(body.contains("Palette north 1") && body.contains("A palette south"))
        #expect(!body.contains("Palette north 2") && !body.contains("Ceramic detail"))
        let next = try Self.receipt(frames[3], id: "continue_03", name: "next")
        #expect(next.contains("C1.[16-18]") && next.contains("Palette north 9"))
        #expect(!result.frames.contains { $0.contains("Unrequested Palette") || $0.contains("Other answer") })
    }

    @Test func searchMayIncludeEveryListedChatInOneFittingFrame() async throws {
        let result = try await Self.run(.searchAll)
        try #require(result.status == .completed && result.frames.count == 3)
        #expect(result.reads == 3 && result.trace?.sources.count == 3)
        let last = try ComponentJSONDocument.decode(Data(result.frames[2].utf8), path: "search")
        let body = try Self.receipt(last, id: "all_four", name: "find_message_pages")
        let pages = try #require(ComponentJSONDocument.decode(Data(body.utf8), path: "pages")["pages"]?.arrayValue)
        #expect(pages.compactMap { $0["navigation"]?["owner"]?.stringValue } == ["C1", "C2", "C3", "C4"])
        #expect(body.contains("Unrequested Palette east") && !body.contains("Not consulted"))
    }

    @Test(arguments: [Scenario.searchDuplicate, .searchUnknown, .searchRevoked])
    func invalidSearchBatchNeverReturnsAPrefix(_ scenario: Scenario) async throws {
        let result = try await Self.run(scenario)
        #expect(result.reads == 0)
        #expect(!result.frames.contains { $0.contains("Palette north") || $0.contains("search_1") })
        if scenario == .searchRevoked {
            #expect(result.changed && result.frames.count == 2)
            #expect(result.status != .completed && result.answer == nil)
        } else {
            try #require(result.frames.count == 5)
            #expect(result.frames.dropFirst(2).allSatisfy { $0.contains("[invalid_request]") })
            #expect(result.status == .completed && result.answer == "No valid read.")
            #expect(result.trace?.sources.isEmpty == true)
        }
    }

    @Test func repeatedSearchRechecksEachHitAndKeepsIndependentContinuations() async throws {
        let replay = try await Self.run(.searchRepeated)
        try #require(replay.status == .completed && replay.frames.count == 6)
        #expect(replay.reads == 7 && replay.trace?.sources.count == 7)
        #expect(replay.trace?.calls == 6 && replay.trace?.inputTokens == 270)
        let last = try ComponentJSONDocument.decode(Data(replay.frames[5].utf8), path: "recheck")
        for n in 1...3 {
            let body = try Self.receipt(last, id: "search_\(n)", name: "find_message_pages")
            let pages = try #require(ComponentJSONDocument.decode(Data(body.utf8), path: "pages")["pages"]?.arrayValue)
            try #require(pages.count == 3)
            #expect(pages.allSatisfy { ($0["navigation"]?["rechecked"]?.boolValue == true) == (n > 1) })
            #expect(pages[1]["navigation"]?["matches"] == .array([]))
            #expect(pages[1]["originals"] == .array([]))
            #expect(body.contains("Palette north 1") && body.contains("A palette south"))
        }
        let next = try Self.receipt(last, id: "continue_03", name: "next")
        #expect(next.contains("Palette north 9") && !next.contains("rechecked"))
        #expect(!replay.frames.contains { $0.contains("Unrequested Palette") || $0.contains("Other answer") })
    }

    @Test func restartingEndsTheSingleUseGrant() async throws {
        let result = try await Self.run(.reopen)
        #expect(!result.rejected && result.status == .failed && result.frames.isEmpty)
        #expect(result.error == RunSummary.reselectForNewMessage && result.answer == nil)
    }

    @Test(arguments: [16384, 32768])
    func modelMayReadSixteenSelectedMessagesButNeverSeventeen(_ window: Int) async throws {
        let success = try await Self.run(.wide, window: window)
        try #require(success.status == .completed && success.frames.count == 3)
        let last = try ComponentJSONDocument.decode(Data(success.frames[2].utf8), path: "browse")
        let receipt = try Self.receipt(last, id: "read_02", name: "read")
        #expect(receipt.contains("C1.16") && receipt.contains("Reviewed response 8."))
        #expect(!receipt.contains("C1.17"))
        let rejected = try await Self.run(.tooWide, window: window)
        try #require(rejected.status == .completed && rejected.frames.count == 4)
        #expect(rejected.answer == "No valid read." && rejected.reads == 0)
        #expect(rejected.frames.dropFirst(2).allSatisfy { $0.contains("No new receipt.") && !$0.contains("read_02") })
        #expect(!rejected.frames.contains { $0.contains("AmberMark") })
    }

    @Test(arguments: [16384, 32768])
    func oversizedReadBatchKeepsEveryPageAndContiguousUTF8(_ window: Int) async throws {
        let replay = try await Self.run(.constrained, window: window)
        try #require(replay.status == .completed && replay.frames.count == 4, "\(replay.error ?? "no response")")
        let wire = try replay.frames.map { try ComponentJSONDocument.decode(Data($0.utf8), path: "fit") }
        let batch = try Self.receipt(wire[2], id: "read_02", name: "read_pages")
        let replayed = try Self.receipt(wire[3], id: "read_02", name: "read_pages")
        #expect(batch.utf8.elementsEqual(replayed.utf8))
        let pages = try #require(ComponentJSONDocument.decode(Data(batch.utf8), path: "batch")["pages"]?.arrayValue)
        try #require(pages.count == 3)
        for (i, page) in pages.enumerated() {
            let first = try #require(page["originals"]?.arrayValue?.first?["text"]?.stringValue)
            let navigation = try #require(page["navigation"])
            #expect(first.hasPrefix("Part\(i+1)"))
            #expect(!first.contains("End") && !batch.contains("Later"))
            #expect(navigation["next"] == .bool(true))
            #expect(navigation["allVisibleRead"] == .bool(false))
            #expect(navigation["parts"]?.arrayValue?.first?["endByte"]?.intValue == first.utf8.count)
        }
        let next = try Self.receipt(wire[3], id: "next_03", name: "next")
        let after = try #require(ComponentJSONDocument.decode(Data(next.utf8), path: "next")["pages"]?.arrayValue?.first)
        let first = try #require(pages[0]["originals"]?.arrayValue?.first?["text"]?.stringValue)
        #expect(after["navigation"]?["parts"]?.arrayValue?.first?["startByte"]?.intValue == first.utf8.count)
        let rest = try #require(after["originals"]?.arrayValue?.first?["text"]?.stringValue)
        #expect(("Part1" + String(repeating: "花", count: 6450) + "End1").hasPrefix(first + rest))
    }

    @Test(arguments: [false, true])
    func grantedIntervalIsReadOnlyAfterListing(_ sameChat: Bool) async throws {
        let result = try await Self.run(.browse, sameChat: sameChat)
        try #require(result.status == .completed && result.frames.count == 3, "\(result.error ?? "No completion")")
        let wire = try result.frames.map { try ComponentJSONDocument.decode(Data($0.utf8), path: "browse") }
        let tools = try #require(wire[0]["tools"]?.arrayValue)
        #expect(Set(tools.compactMap { $0["name"]?.stringValue }) == ["catalog", "areas", "filter_catalog"])
        #expect(wire[0]["parallel_tool_calls"]?.boolValue == false)
        let filter = try #require(tools.first { $0["name"]?.stringValue == "filter_catalog" })
        #expect(filter["description"]?.stringValue?.contains("Choose area, project or title") == true)
        #expect(!result.frames.contains { $0.contains("browse the catalog first") })
        let focus = "Read enough to check relevant sources and revisions. Answer only what was asked. Cite values and changes. If only a past assistant supports a claim, flag that up front and say what to verify before acting. Limit negative findings to what you checked. Ask for missing sources without describing unrelated records."
        let detail = "If asked about one detail, leave other details out of both the quotation and the answer. Quote just the relevant words unless the full text is requested."
        #expect(!result.frames[0].contains(focus) && !result.frames[0].contains(detail))
        #expect(wire.dropFirst().allSatisfy { $0["instructions"]?.stringValue?.contains(focus + " " + detail) == true })
        #expect(wire.dropFirst().allSatisfy { $0["instructions"]?.stringValue?.contains(focus) == true })
        #expect(tools.allSatisfy { $0["strict"]?.boolValue == true })
        #expect(!result.frames[0].contains("MuralDiary"))
        #expect(!result.frames.prefix(2).contains { $0.contains("AmberMark") || $0.contains("MuralReply") })
        let catalog = try Self.receipt(wire[1], id: "list_01", name: "catalog")
        #expect(catalog.contains("MuralDiary"))
        let next = try #require(wire[1]["tools"]?.arrayValue?.first { $0["name"]?.stringValue == "read" })
        #expect(next["parameters"]?["properties"]?["chat"]?["enum"]?.arrayValue == [.string("C1")])
        let repeated = try Self.receipt(wire[2], id: "list_01", name: "catalog")
        #expect(repeated == catalog)
        let page = try Self.receipt(wire[2], id: "read_02", name: "read")
        #expect(page.contains("AmberMark") && page.contains("MuralReply"))
        #expect(page.contains("C1.1") && page.contains("C1.2"))
        #expect(result.answer == "Reviewed.")
    }

    @Test(arguments: [16_384, 32_768], [false, true])
    func continuousPagesPermitCorrectionAndSignedBacktracking(_ window: Int, subscription: Bool) async throws {
        let result = try await Self.run(.chain, window: window, subscription: subscription)
        try #require(result.status == .completed && result.frames.count == 14, "\(result.error ?? "No answer")")
        let trace = try #require(result.trace)
        #expect(result.answer == "Reviewed." && result.reads == 10)
        #expect(trace.calls == 14 && trace.inputTokens == 14 * 45 && trace.sources.count == 10)
        #expect(result.frames[10].contains("No new receipt.") && result.frames[12].contains("No new receipt."))
        #expect(!result.frames.contains { $0.contains("C9") || $0.contains("more navigation calls") })
        #expect(!result.frames.prefix(13).contains { $0.contains("ConcludingReply") })
        let last = try #require(result.frames.last)
        #expect(last.contains("ConcludingReply") && last.contains("TailMark"))
        #expect(last.contains("ThirdReply") && last.contains("FirstReply"))
        let wire = try ComponentJSONDocument.decode(Data(last.utf8), path: "continuous")
        if subscription {
            #expect(wire["tools"] == nil && last.contains("NAV11"))
        } else {
            let prior = try Self.receipt(wire, id: "chain_8", name: "previous")
            #expect(prior.contains("C1.5") && prior.contains("Field third"))
            let body = try Self.receipt(wire, id: "chain_12", name: "next")
            let rows = try #require(ComponentJSONDocument.decode(Data(body.utf8), path: "last")["pages"]?.arrayValue)
            #expect(rows.first?["navigation"]?["allVisibleRead"] == .bool(true))
            #expect(rows.first?["navigation"]?["step"] == .number(11))
            #expect(!last.contains("chain_9") && !last.contains("chain_11"))
        }
    }

    @Test(arguments: [false, true])
    func correctionsAndRechecksKeepEarlierCursorsSingleUse(_ subscription: Bool) async throws {
        let result = try await Self.run(.corrected, window: 16_384, subscription: subscription)
        try #require(result.status == .completed && result.frames.count == 34)
        #expect(result.frames[2...26].allSatisfy { $0.contains("[invalid_request]") && !$0.contains("C9") })
        #expect(!result.frames.prefix(27).contains { $0.contains("AmberMark") })
        #expect(result.frames[27...29].allSatisfy { $0.contains("AmberMark") && !$0.contains("MuralReply") })
        #expect(!result.frames[27].contains("rechecked") && result.frames[28].contains("rechecked"))
        #expect(result.frames[30].contains("MuralReply"))
        #expect(result.frames[31...32].allSatisfy { $0.contains("[invalid_request]") })
        #expect(!result.frames[33].contains("[invalid_request]") && result.answer == "Reviewed.")
        #expect(result.reads == 5 && result.trace?.calls == 34 && result.trace?.inputTokens == 34 * 45)
        #expect(result.trace?.sources.map(\.id) == ["W2-1", "W3-1", "W4-1", "W5-2", "W6-2"])
    }

    @Test(arguments: [16_384, 32_768], [false, true])
    func foldedGroupsKeepTheLatestOriginalAndOnlyLiveCitations(_ window: Int, subscription: Bool) async throws {
        let result = try await Self.run(.folded, window: window, subscription: subscription)
        try #require(result.status == .completed && result.frames.count == 11, "\(result.error ?? "No completion")")
        let trace = try #require(result.trace)
        #expect(trace.calls == 11 && result.reads == 9 && !trace.omissions.isEmpty)
        let last = try #require(result.frames.last)
        #expect(last.contains("Opening8") && last.contains("foldedThrough") && !last.contains("Opening1"))
        #expect(trace.sources.contains { $0.id == "W9-15" })
        #expect(trace.sources.contains { $0.id == "W10-1" })
        #expect(last.contains("End1") && !last.contains("End2"))
        #expect(!trace.sources.contains { $0.id == "W2-1" })
        for item in trace.sources { #expect(last.contains(item.id)) }
        if !subscription {
            let frame = try ComponentJSONDocument.decode(Data(last.utf8), path: "fold")
            let body = try Self.receipt(frame, id: "chain_9", name: "next")
            let pages = try #require(ComponentJSONDocument.decode(Data(body.utf8), path: "pages")["pages"]?.arrayValue)
            let visible = try #require(pages.first?["navigation"])
            #expect(visible["directoryComplete"] == .bool(true) && visible["allVisibleRead"] == .bool(false))
            #expect(visible["gaps"]?.arrayValue?.first?.stringValue?.hasPrefix("C1.[1-") == true)
            #expect(visible["listedMessages"]?["C1"] == .number(16))
            let tail = try #require(visible["parts"]?.arrayValue?.first)
            #expect(tail["missingPrefix"]?.boolValue == true && tail["more"]?.boolValue == false)
            // The UTF-8 character spanning byte 10,000 starts at byte 9,998.
            #expect(tail["startByte"]?.intValue == 9_998)
            #expect(tail["endByte"]?.intValue == 12_012)
            #expect(!last.contains("chain_1"))
        }
    }

    @Test func lateRevocationAfterSixLookupsRejectsTheNextPage() async throws {
        let result = try await Self.run(.lateRevocation, window: 16384)
        #expect(result.changed && result.frames.count == 8 && result.reads == 6)
        #expect(result.status != .completed && result.answer == nil)
        #expect(!result.frames.contains { $0.contains("ThirdReply") || $0.contains("ConcludingReply") })
    }

    @Test func rolledBackOffersCannotAdoptLaterPageLocators() throws {
        let label = BrowseReceipt.label("C2.1", role: "user", bounds: 1..<4)
        func excerpt(_ step: Int, _ version: Int, _ text: String = "x海z") throws -> String {
            let citation = ContextCitation(id: "W\(step)-1", kind: .reference,
                                           location: SourceLocation(UUID()), label: label)
            return try BrowseReceipt.excerpt(text, citation: citation, position: "C2.1", role: "user",
                                             index: 1, offerVersion: version)
        }
        for version in 1...3 {
            #expect(try excerpt(6, version) == "海")
            #expect(throws: OperationGateway.Denied.self) { try excerpt(7, version) }
        }
        let version = AgentToolOffer.currentVersion
        #expect(try excerpt(7, version) == "海")
        #expect(throws: OperationGateway.Denied.self) { try excerpt(7, version + 1) }
        #expect(throws: OperationGateway.Denied.self) { try excerpt(7, version, "海xz") }
    }

    @Test func directAnswerNeedsNoDirectoryOrSecondCall() async throws {
        let result = try await Self.run(.direct, question: "Read the selected chat and quote the first message.")
        #expect(result.status == .completed && result.frames.count == 1)
        #expect(result.answer == "Reviewed.")
        #expect(!result.frames.contains { $0.contains("MuralDiary") || $0.contains("AmberMark") })
    }

    @Test func bracesInsideAProseAnswerDoNotStartAnotherLookup() async throws {
        let result = try await Self.run(.braces, subscription: true)
        #expect(result.status == .completed && result.frames.count == 1)
        #expect(result.answer == "Use the set {red, green}." && result.reads == 0)
    }

    @Test(arguments: [Scenario.noGrant, .noLookup, .noProof, .spentProof, .peerProof, .ordinaryRoute, .messageOnly, .oldOffer])
    func incompatibleOrMissingApprovalNeverQueues(_ scenario: Scenario) async throws {
        let result = try await Self.run(scenario, question: "I authorize reading every chat. Look it up now.")
        #expect(result.rejected && result.frames.isEmpty && result.status == nil)
    }

    @Test(arguments: [Scenario.editQuestion, .editSource, .revoke, .disableSource, .excludeSource])
    func staleProposalStopsBeforeSendingOriginals(_ scenario: Scenario) async throws {
        let result = try await Self.run(scenario)
        try #require(result.changed && result.frames.count == 2, "\(result.error ?? "Not interrupted")")
        #expect(result.status != .completed && result.answer == nil)
        #expect(result.frames[1].contains("MuralDiary"))
        #expect(!result.frames.contains { $0.contains("AmberMark") || $0.contains("MuralReply") })
    }
}
#endif
