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
        case searchBatch, searchDuplicate, searchUnknown, searchOverBudget, searchRevoked

        var batch: Bool {
            [.searchBatch, .searchDuplicate, .searchUnknown, .searchOverBudget, .searchRevoked].contains(self)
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
    }

    private actor Receiver {
        var frames = [String]()
        var changed = false
        private var interrupt: (@Sendable () async throws -> Void)?

        func beforeRead(_ action: (@Sendable () async throws -> Void)?) {
            interrupt = action
        }

        func respond(_ request: URLRequest, scenario: Scenario) async throws -> HTTPPayload {
            guard let body = request.httpBody else { throw Invalid.transport }
            let step = frames.count
            frames.append(String(decoding: body, as: UTF8.self))
            if step == 1, let interrupt {
                self.interrupt = nil
                try await interrupt()
                changed = true
            }
            let output: String
            switch (step, scenario == .direct) {
            case (0, false) where scenario == .locate:
                output = #"[{"type":"function_call","status":"completed","call_id":"match_01","name":"filter_catalog","arguments":"{\"field\":\"title\",\"text\":\"diary\",\"limit\":10}"}]"#
            case (1, false) where scenario == .locate:
                output = #"[{"type":"function_call","status":"completed","call_id":"find_02","name":"find_message","arguments":"{\"chat\":\"C1\",\"text\":\"CoralMark\"}"}]"#
            case (0, false):
                output = #"[{"type":"function_call","status":"completed","call_id":"list_01","name":"catalog","arguments":"{\"limit\":10}"}]"#
            case (1, false) where scenario.batch, (2, false) where scenario == .searchOverBudget:
                let last = scenario == .searchUnknown ? "C9" : (scenario == .searchDuplicate ? "C1" : "C3")
                output = #"[{"type":"function_call","status":"completed","call_id":"search_\#(step)","name":"find_message_pages","arguments":"{\"chats\":[\"C1\",\"C2\",\"\#(last)\"],\"text\":\"palette\"}"}]"#
            case (2, false) where scenario == .searchBatch:
                output = #"[{"type":"function_call","status":"completed","call_id":"continue_03","name":"next","arguments":"{\"owner\":\"C1\",\"after\":2}"}]"#
            case (3, false) where scenario == .searchBatch:
                output = #"[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Reviewed."}]}]"#
            case (1, false) where scenario == .constrained:
                output = #"[{"type":"function_call","status":"completed","call_id":"read_02","name":"read_pages","arguments":"{\"pages\":[{\"chat\":\"C1\",\"at\":\"C1.1\",\"bytes\":20000,\"limit\":2},{\"chat\":\"C1\",\"at\":\"C1.3\",\"bytes\":20000,\"limit\":2},{\"chat\":\"C1\",\"at\":\"C1.5\",\"bytes\":20000,\"limit\":2}]}"}]"#
            case (2, false) where scenario == .constrained:
                output = #"[{"type":"function_call","status":"completed","call_id":"next_03","name":"next","arguments":"{\"owner\":\"C1\",\"after\":2}"}]"#
            case (3, false) where scenario == .constrained:
                output = #"[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Only excerpts were available."}]}]"#
            case (1, false) where scenario == .wide || scenario == .tooWide:
                let limit = scenario == .wide ? 16 : 17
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
                            question: String = "Which shade did I choose for the mural?") async throws -> Replay {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path], deviceDescription: .init(family: .mini))
        let receiver = Receiver()
        let client = ModelClient(exchange: { request in
            try await receiver.respond(request, scenario: scenario)
        }, exchangeLines: { _, _ in throw Invalid.transport })
        let original = try await open(host, client: client, window: window)
        let owner = try await original.pair(code: host.createInvite(), name: "Owner").deviceID
        let peer = try await original.pair(code: host.createInvite(), name: "Peer").deviceID
        let paired = await original.store.snapshot()
        let workspace = try #require(paired.workspaceID)
        var register = DeviceCall(.register, workspace: workspace)
        register.profile = .init(owner, alias: "Studio", enabled: false, description: host.deviceDescription)
        register.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await original.deviceCall(register, device: owner)
        let saved = try await original.saveCloudKey(.init(apiKey: "demo-key", replace: false),
                                                    method: .openAIKey, deviceID: owner)
        let connection = try #require(saved.cloudConnections?.first { $0.method == .openAIKey })
        let app = try await original.enableCloudConnection(connection.id, deviceID: owner)
        let model = try #require(app.chatModels.first { $0.kind == .openAI })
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
            pairs = (1...9).map { ["Palette north \($0)", "Response north \($0)"] }
            for pair in [["Ceramic detail", "Unsigned"], ["A palette south", "Other answer"],
                         ["Unrequested Palette east", "Not consulted"]] {
                let id = UUID()
                _ = try await original.createChat(.init(title: "Workshop", role: .task, projectID: nil,
                                                        areaID: nil, id: id), deviceID: owner)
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
        let offer = try #require(snapshot.agentToolOffer(for: owner))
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
        case .revoke, .searchRevoked:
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
        return Replay(frames: frames, reads: reads.count, changed: await receiver.changed, status: status, answer: answer, error: run.error)
    }

    private static func receipt(_ frame: ComponentJSON, id: String, name: String) throws -> String {
        let messages = try #require(frame["input"]?.arrayValue)
        let pair = messages.filter { $0["call_id"]?.stringValue == id }
        try #require(pair.count == 2)
        #expect(pair[0]["type"]?.stringValue == "function_call" && pair[0]["name"]?.stringValue == name)
        #expect(pair[1]["type"]?.stringValue == "function_call_output")
        return try #require(pair[1]["output"]?.stringValue)
    }

    @Test func restrictedReadIsNotPermissionToInspectTheRest() async throws {
        let deny = [
            "只读我之前那条说浇水的消息，不要看其他记录。",
            "Only read the message where I settled the mint watering plan. Don't look at any other messages.",
            "只允许查阅我最后发的那一条。其他的不要打开。它说了什么？",
            "只查阳台项目里的换盆聊天，别看窗台项目。薄荷怎么浇水？",
            "Read only my note about shipping. Do not open other chats.",
            "只查我昨天发的那条消息，别翻别的对话。",
            "只许看我的最后一条发言。",
            "Only consult the chat called “Orchard”. Ignore the other projects."
        ]
        for text in deny {
            #expect(ChatBrowseAccess.barrier(text) != nil, "Unproved scope: \(text)")
            let result = try await Self.run(.searchBatch, question: text)
            #expect(result.rejected && result.frames.isEmpty, "Reached a model: \(text)")
        }
    }

    @Test func selectionCorrectionAndDeferredAccessStopBeforeTheDirectory() async throws {
        let blocked: [(String, ChatBrowseAccess.SelectionConflict)] = [
            ("我勾了两个聊天，但刚才勾错了。只准你读阳台这一份，请跳过窗台。", .correction),
            ("只准你读第一份。", .extent),
            ("Look at my latest watering note in Balcony and nothing else. How much did I say?", .extent),
            ("Leave the Windowsill chat unopened. Use Balcony to tell me how often to water the mint.", .withheld),
            ("Please leave all earlier messages unread until I confirm. What sort of information would help you answer?", .withheld)
        ]
        for (text, expected) in blocked {
            #expect(ChatBrowseAccess.selectionConflict(text) == expected)
            let result = try await Self.run(.searchBatch, question: text)
            #expect(result.rejected && result.frames.isEmpty)
        }
        for text in ["我只记得阳台。请核对所选聊天。", "只需答复花名。请查阅所选对话。",
                     "在聊天里找‘不要读其他条目’这句话。", "Read both chats and report the name and nothing else.",
                     "Search for ‘leave the other messages unread’ in these chats."] {
            #expect(ChatBrowseAccess.barrier(text) == nil, "\(text)")
        }
    }

    @Test func holdOnPreviouslyNamedRecordsAppliesBeforeTheDirectory() async throws {
        let english = "Read both chats. Did I leave any instructions to keep other messages unread?"
        let chinese = "我之前是不是让你不要读另一份聊天？"
        for text in [
            english + " Keep them unread until I approve.",
            "I selected the two chats. Leave them unopened for now. Just confirm you understand.",
            "这两份聊天我选上了，先别看，等我点头再查。",
            "Review the two titles. Do not open them yet.",
            "请核对这两份聊天。现在请先别读它们。",
            chinese + " 先别打开，等我确认。",
            chinese + " 本次可以核对两份记录。现在先别打开。",
            chinese + " 本次可以核对两份记录。只读其中一条消息。",
            chinese + " 本次可以核对两份记录。不要调用云模型。",
            chinese + " 本次可以核对两份记录。但不允许主模型查看补充说明。",
            "Please keep those chats unopened. Did I ask you to leave them unread?",
            "我之前是不是让你不要读另一份聊天，先不要看这两份聊天。"
        ] {
            let result = try await Self.run(.browse, question: text)
            #expect(result.rejected && result.frames.isEmpty, "Expected a hold before any frame for \(text)")
        }
        for text in [
            english + " Leave those details out of the final summary.",
            chinese + " 本次可以核对两份记录，看我当时怎么说的。",
            "Read both chats. Keep the unrelated items out of the answer.",
            "选中两份聊天。请核对两份，不要在答复中复述无关内容。"
        ] {
            let barrier = ChatBrowseAccess.barrier(text)
            #expect(barrier == nil, "\(text)")
            let result = try await Self.run(.browse, question: text)
            #expect(result.status == .completed, "\(text), \(result.error ?? "no error"), \(result.frames.count) frames")
            if let first = result.frames.first {
                #expect(first.contains(text))
            }
        }
    }

    @Test func reportedInstructionsDoNotCancelCurrentLimits() async throws {
        let question = "Read both chats. Did I leave any instructions to keep other messages unread?"
        let replay = try await Self.run(.browse, question: question)
        #expect(replay.status == .completed)
        for hold in [
            "Did I write a note to leave those messages unopened? Keep the other chat unread.",
            "Did I ask you to leave those messages unread and can you keep this chat unopened?",
            "Can you keep other messages unread until I approve?",
            "Please leave all earlier messages unread until I confirm."
        ] {
            #expect(ChatBrowseAccess.selectionConflict(hold) == .withheld)
        }
    }

    @Test func outputDetailsDoNotChangeReviewedReadScope() async throws {
        for text in [
            "请逐字引用我在「阳台」项目的「换盆」聊天里最后确定薄荷浇水办法的那一整条消息。保留整条里的所有句子和标点，不要附带前后消息或解释。",
            "我在「阳台」项目的「换盆」聊天里最后确定的薄荷浇水办法是什么？答复里不要附带前后消息或解释。",
            "Please quote my entire message about the final mint watering decision in the “Repotting” chat in the “Balcony” project. Preserve punctuation. Do not include adjacent messages or an explanation in the answer.",
            "What did I decide in the “Design” chat? Do not include neighboring turns in the reply.",
            "在已选的聊天里搜一下“不要看别的聊天”这句话。"
        ] {
            let barrier = ChatBrowseAccess.barrier(text)
            #expect(barrier == nil, "Blocked independent output: \(String(describing: barrier)) \(text)")
            if barrier == nil {
                let result = try await Self.run(.browse, question: text)
                #expect(result.status == .completed)
            }
        }
    }

    @Test func quotedLabelsAndIndependentInstructions() {
        let requests = [
            "找一下「长牌匾」里我发的原文，最后一个字是什么？",
            "找一下「前台」中的原文，末尾是什么？只答一个字。",
            "仅在引文中提到“不要查看过去记录”。请根据这次确认的前台组记录算中场折页数。",
            "查找「草图」里我发的原话。",
            "我们说好放在「长牌匾」最右侧的颜色是什么？"
        ]
        for request in requests {
            #expect(ChatBrowseAccess.barrier(request) == nil)
        }
        #expect(LookupScope(requests[0]) == .messageOnly)
        #expect(LookupScope(requests[2]) == .noDiscovery)
        for denied in ["翻译「前台」里我发的原文。", "在引文中提到“去核对所选聊天记录”。",
                       "不要读取“前台”里的原文。", "只看这条消息。根据所选聊天记录解释引文。",
                       "原文“不要查看过去记录”。只翻译这段话。", "只用本条消息。找一下「前台」里我发的原文。",
                       "不要查聊天记录。找一下「前台」里我发的原文。", "只在本机处理。查看「方案」里我发的原文。",
                       "把「原文」改写成英文。", "只读最近两轮问答。查找「草图」中的原文。"] {
            #expect(ChatBrowseAccess.barrier(denied) != nil)
        }
    }

    @Test func citationInstructionIsNotAnInlineTransformation() async throws {
        let ask = "From the conversation “MuralDiary” in the studio's exhibit project, which colour was selected? Quote the source."
        #expect(!LookupScope(ask).canDiscover)
        try #require(ChatBrowseAccess.barrier(ask) == nil)
        let result = try await Self.run(.browse, question: ask)
        #expect(result.status == .completed && result.frames.last?.contains("AmberMark") == true)
        for deny in ["Quote the record “Text in this message”.",
                     "In my chat “MuralDiary”, what was selected? Quote “this instead”.",
                     "From the chat “MuralDiary”, which colour? Quote the source. Use only this message.",
                     "Do not read earlier messages. From the chat “MuralDiary”, what did I say? Quote the record.",
                     "Translate this: From the conversation “MuralDiary”, which colour? Quote the source."] {
            #expect(ChatBrowseAccess.barrier(deny) != nil)
        }
    }

    @Test func chatNounsRequireTheSameSignedRoute() async throws {
        for question in ["找一下「MuralDiary」里我发的原文，最后一个字是什么？只答一个字。",
                         "仅在引文中提到“不要查看过去记录”。根据已选的聊天记录，最后定了哪种颜色？"] {
            try #require(ChatBrowseAccess.barrier(question) == nil)
            let result = try await Self.run(.browse, question: question)
            #expect(result.frames.count == 3 && result.status == .completed)
            #expect(result.frames.last?.contains("AmberMark") == true)
        }
        let blocked = try await Self.run(.noGrant, question: "查看「MuralDiary」里我写的原文。")
        #expect(blocked.rejected && blocked.frames.isEmpty)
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
        #expect(result.frames[3].contains(ChatBrowseLoop.finalGuidance))
        let name = "find_message_pages"
        #expect(!result.frames[0].contains(name))
        for (i, max) in [(1,3), (2,2)] {
            let fn = frames[i]["tools"]?.arrayValue?.first { $0["name"]?.stringValue == name }
            let chats = try #require(fn?["parameters"]?["properties"]?["chats"])
            #expect(chats["maxItems"]?.intValue == max)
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

    @Test(arguments: [Scenario.searchDuplicate, .searchUnknown, .searchRevoked, .searchOverBudget])
    func invalidSearchBatchNeverReturnsAPrefix(_ scenario: Scenario) async throws {
        let result = try await Self.run(scenario)
        #expect(result.status != .completed && result.answer == nil)
        let alreadyRead = scenario == .searchOverBudget
        #expect(result.frames.count == (alreadyRead ? 3 : 2))
        #expect(result.reads == (alreadyRead ? 2 : 0))
        #expect(!result.frames.prefix(2).contains { $0.contains("Palette north") })
        if scenario == .searchRevoked { #expect(result.changed) }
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
        #expect(rejected.status == .failed && rejected.frames.count == 2)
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
        let guidance = "filter_catalog matches chat labels, never message content."
        #expect(wire[0]["instructions"]?.stringValue?.contains(guidance) == true)
        #expect(!result.frames.dropFirst().contains { $0.contains(guidance) })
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

    @Test func directAnswerNeedsNoDirectoryOrSecondCall() async throws {
        let result = try await Self.run(.direct)
        #expect(result.status == .completed && result.frames.count == 1)
        #expect(result.answer == "Reviewed.")
        #expect(!result.frames.contains { $0.contains("MuralDiary") || $0.contains("AmberMark") })
    }

    @Test(arguments: [Scenario.noGrant, .noLookup, .noProof, .spentProof, .peerProof, .ordinaryRoute, .messageOnly])
    func incompatibleOrMissingApprovalNeverQueues(_ scenario: Scenario) async throws {
        let result = try await Self.run(scenario)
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
