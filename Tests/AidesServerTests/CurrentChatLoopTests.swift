#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Exercise the dedicated submission and ordinary scheduler with a synthetic
/// subscription. The first and last pairs are valid history but not selected.
struct CurrentChatLoopTests {
    @Test func followUpOnlyUsesSlackAfterTheOriginalFits() throws {
        var model = ModelProfile(name: "Cloud", kind: .openAI, endpoint: "", model: "test")
        model.contextLength = 16384
        let budget = ContextBudget(model: model, purpose: .reply)
        func plan(_ count: Int) -> ModelContext {
            ModelContext(applicationInstructions: "Host", currentMessage:
                .init(role: .user, text: String(repeating: "x", count: count), sourceMessageID: UUID()))
        }
        // Fit the previous guidance right at the actual encoded cost boundary.
        #expect(ChatBrowseLoop.finalGuidance.utf8.count == 595)
        #expect(ChatBrowseLoop.detailedGuidance.utf8.count == 466)
        let small = plan(32)
        let final = ChatBrowseLoop.advised(small, within: budget, finalOnly: true)
        #expect(final.applicationInstructions == "Host\n" + ChatBrowseLoop.finalGuidance)
        #expect(ChatBrowseLoop.advised(small, within: budget).applicationInstructions == "Host\n" + ChatBrowseLoop.detailedGuidance)
        for note in [ChatBrowseLoop.detailedGuidance, ChatBrowseLoop.followUpGuidance] {
            var lo = 0, hi = budget.limit * 8
            while hi - lo > 1 {
                let mid = (lo + hi)/2
                if budget.accommodates(try plan(mid).appendingInstructions(note)) { lo = mid } else { hi = mid }
            }
            let original = plan(lo)
            let optional = ChatBrowseLoop.advised(original, within: budget, finalOnly: true)
            #expect(optional.applicationInstructions == "Host\n" + note)
            #expect(optional.currentMessage.text == original.currentMessage.text)
            let full = plan(hi)
            #expect(budget.accommodates(full))
            let plain = ChatBrowseLoop.advised(full, within: budget, finalOnly: true)
            let fallback = note == ChatBrowseLoop.detailedGuidance ? "Host\n" + ChatBrowseLoop.followUpGuidance : "Host"
            #expect(plain.applicationInstructions == fallback)
            #expect(plain.currentMessage.text == full.currentMessage.text)
        }
    }

    enum Scenario: CaseIterable, Sendable {
        case open, answer, limit, revokeDuringLookup, revokeDuringReply, differentChat
    }

    @Test(arguments: Scenario.allCases)
    func onlyTheApprovedPairsCanReachTheSubscription(_ scenario: Scenario) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "data").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path], deviceDescription: .init(family: .mini))
        let service = try await SubscriptionBudgetTests.subscriptionHost(host) { #","context_window":32768"# }
        let owner = try await service.pair(code: host.createInvite(), name: "Fixture").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let workspace = try #require(await service.store.snapshot().workspaceID)
        var register = DeviceCall(.register, workspace: workspace)
        register.profile = .init(owner, alias: "Fixture", enabled: false, description: host.deviceDescription)
        register.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.deviceCall(register, device: owner)
        let model = try await SubscriptionBudgetTests.authorize(service, device: owner)
        let connection = try #require(model.connectionID)
        let app = try await service.enableCloudConnection(connection, deviceID: owner)
        let route = try #require(ChatModelRoute(model, in: app))
        let created = try await service.createChat(
            .init(title: "Prints", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: owner)
        let id = try #require(created.chats.first?.id)
        let turns = [["Outside HG17", "Outside ST72"], ["The print label was PQ83.", "Noted PQ83."],
                     ["印样改成 VK61。", "已记录 VK61。"], ["Outside MC90", "Outside ND88"]]
        try await SubscriptionHistoryReplayTests.seed(turns, in: service, chat: id, owner: owner,
                                                      route: route, model: model)
        let target: UUID
        if scenario == .differentChat {
            target = UUID()
            _ = try await service.createChat(.init(title: "New question", role: .task, projectID: nil,
                                                   areaID: nil, id: target), deviceID: owner)
        } else { target = id }
        let state = await service.store.snapshot()
        let chat = try #require(state.app.chats.first { $0.id == id })
        let approved = try #require(ChatBrowseSelection(chat: chat, firstUser: chat.messages[2].id,
                                                        lastReply: chat.messages[5].id, in: state.app))
        let offer = try #require(state.agentToolOffer(for: owner))
        var selection = TurnSelection(revision: state.contextRevision ?? 0)
        selection.lookup = true
        selection.modelID = model.id
        selection.connectionID = connection
        selection.credentialRevision = route.credentialRevision
        selection.chatBrowse = ChatBrowseGrant(offer: offer, chats: [approved])
        var input = NewMessage(text: "What is the latest print label in our conversation?", modelID: model.id,
            approveCloud: true, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        input.agentToolProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.message(in: target, input: input, deviceID: owner, browseRoute: true)
        let claim = try #require(try await service.store.claimQueuedReply())

        let commands: [String]
        switch scenario {
        case .differentChat:
            commands = [#"{"action":"catalog"}"#, #"{"action":"read","chat":"C1","at":"C1.1","limit":16,"bytes":4096}"#]
        case .open: commands = [#"{"action":"browse"}"#, #"{"action":"open","positions":[2,1]}"#]
        case .answer: commands = [#"{"action":"answer"}"#]
        case .limit: commands = Array(repeating: #"{"action":"search","terms":["absent"]}"#, count: LookupLimits.callsPerRun)
        case .revokeDuringLookup, .revokeDuringReply: commands = [#"{"action":"all"}"#]
        }
        let answer = scenario == .answer || scenario == .limit ? "Insufficient evidence." :
            (scenario == .differentChat ? "VK61." : "VK61 [R3]")
        let bodies = Mutex<[String]>([])
        let client = ModelClient(exchange: { _ in throw ProbeFailure.payload }, exchangeLines: { request, receive in
            let data = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            guard json["store"] as? Bool == false, json["tools"] == nil,
                  json["previous_response_id"] == nil else { throw ProbeFailure.payload }
            let step = bodies.withLock { $0.append(String(decoding: data, as: UTF8.self)); return $0.count - 1 }
            guard step <= commands.count else { throw ProbeFailure.payload }
            if (scenario == .revokeDuringLookup && step == 0) || (scenario == .revokeDuringReply && step == 1) {
                try await service.store.update { live in
                    try live.editMemory(.init(live.memorySettings.revision, .exclude(approved.firstUser, true)), device: peer)
                }
            }
            let text = step < commands.count ? commands[step] : answer
            let response: [String: Any] = ["status": "completed",
                "output": [["type": "message", "role": "assistant", "status": "completed",
                            "content": [["type": "output_text", "text": text]]]],
                "usage": ["input_tokens": 27, "output_tokens": 4]]
            var event = Data("data: ".utf8)
            event.append(try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": response]))
            try await receive(event)
            return event.count
        })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let registry = ComponentRegistry(workspace: host.directory)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: registry, useLoop: true).run()
        let end = await service.store.snapshot()
        let sent = bodies.withLock { $0 }
        let expected = commands.count + (scenario == .revokeDuringLookup ? 0 : 1)
        try #require(sent.count == expected)
        #expect(!sent[0].contains("PQ83") && !sent[0].contains("VK61"))
        for marker in ["HG17", "ST72", "MC90", "ND88"] {
            #expect(!sent.contains { $0.contains(marker) })
        }
        let task = claim.run.id
        let records = end.context.calls.values.filter { $0.taskID == task }
        #expect(records.count == sent.count)
        if scenario == .differentChat {
            #expect(records.allSatisfy { $0.purpose == .reply })
        } else { #expect(end.consumedLookups(for: task) == commands.count) }
        #expect(records.allSatisfy { $0.receivedAt != nil && $0.inputTokens == 27 && $0.outputTokens == 4 })
        let message = end.app.chats.first { $0.id == target }?.messages.first { $0.id == task }
        if scenario == .revokeDuringLookup || scenario == .revokeDuringReply {
            #expect(status != .completed && message == nil)
            return
        }
        #expect(status == .completed && message?.text == answer)
        let trace = try #require(end.context.traces[task])
        #expect(trace.restricted && trace.approved && trace.calls == sent.count && trace.inputTokens == 27 * sent.count)
        let note = ChatBrowseLoop.followUpGuidance + " " + ChatBrowseLoop.detailGuidance
        #expect(!sent[0].contains(note))
        if scenario == .differentChat {
            #expect(sent.dropFirst().allSatisfy { $0.contains(note) })
            #expect(!sent[0].contains("Prints") && sent[1].contains("Prints"))
            #expect(!sent[1].contains("PQ83") && !sent[1].contains("VK61"))
            #expect(sent[2].contains("PQ83") && sent[2].contains("VK61"))
            #expect(trace.sources.map(\.location.id) == chat.messages[2...5].map(\.id))
        } else if scenario == .open {
            #expect(!sent[1].contains(note) && !sent[1].contains(ChatBrowseLoop.finalGuidance))
            #expect(sent[2].contains(ChatBrowseLoop.finalGuidance))
            #expect(sent[2].contains("Cite [R#]") && sent[2].contains("Use only supplied originals"))
            #expect(sent[1].contains("Navigation only") && sent[1].contains("PQ83"))
            #expect(!sent[2].contains("Navigation only") && sent[2].contains("VK61") && sent[2].contains("PQ83"))
            #expect(trace.sources.map(\.location.id) == chat.messages[2...5].map(\.id))
            let operations = OperationGateway(registry: registry)
            for (index, source) in trace.sources.enumerated() {
                guard case let .workspace(address, draft) = try operations.resolveCitation(
                    task, key: source.id, device: owner, in: end) else { throw ProbeFailure.receipt }
                let original = try await operations.readWorkspace(address, caller: .page(device: owner, draft: draft), in: end)
                #expect(original == chat.messages[2 + index].text)
            }
        } else {
            #expect(!sent.contains { $0.contains(note) })
            #expect(trace.sources.isEmpty && !sent.contains { $0.contains("VK61") || $0.contains("PQ83") })
        }
    }
}
#endif
