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
        case open, answer, repeatedMiss, continuous, lateRevoke, revokeDuringLookup, revokeDuringReply, differentChat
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
        register.profile = .init(owner, alias: "Fixture", description: host.deviceDescription)
        register.localProof = try host.createDesktopProof(workspace: workspace, device: owner)
        _ = try await service.deviceCall(register, device: owner)
        let model = try await SubscriptionBudgetTests.authorize(service, device: owner)
        let connection = try #require(model.connectionID)
        let app = try await service.enableCloudConnection(connection, deviceID: owner)
        let route = try #require(ChatModelRoute(model, in: app))
        let created = try await service.createChat(
            .init(title: "Prints", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: owner)
        let id = try #require(created.chats.first?.id)
        let paged = scenario == .continuous || scenario == .lateRevoke
        var turns = [["Outside HG17", "Outside ST72"], ["The print label was PQ83.", "Noted PQ83."],
                     ["印样改成 VK61。", "已记录 VK61。"]]
        if paged {
            for n in 1...6 {
                let mention = "Shelf-\(n) · aside \(n)"
                let other = "Unrelated print run \(n)."
                turns.append(n.isMultiple(of: 2) ? [mention, other] : [other, mention])
            }
            turns.append(["这款的印样暂时先别印。", "Shelf-7. Print run paused."])
            turns.append(["换成青色，记作 JZ27。", "Updated the label to cyan."])
        }
        turns.append(["Outside MC90", "Outside ND88"])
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
                                                        lastReply: chat.messages[turns.count * 2 - 3].id, in: state.app))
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
        case .open:
            commands = [#"{"action":"browse"}"#, #"{"action":"open","positions":[2,1]}"#,
                        #"{"action":"open","positions":[1,2]}"#, #"{"action":"open","positions":[1,2]}"#,
                        #"{"action":"answer"}"#]
        case .answer: commands = [#"{"action":"answer"}"#]
        case .repeatedMiss:
            commands = [#"{"action":"search","terms":["absent"]}"#,
                        #"{"startAt":1,"terms":["ABSENT","absent"],"action":"search"}"#,
                        #"{"action":"search","terms":["absent"]}"#,
                        #"{"action":"open","positions":[2]}"#, #"{"action":"open","positions":[2]}"#,
                        #"{"action":"range","start":1,"end":3}"#,
                        #"{"action":"search","terms":["VK61"]}"#, #"{"action":"answer"}"#]
        case .continuous, .lateRevoke:
            // A malformed action can be corrected. Directory positions can
            // guide a read, but cannot authorize a citation in the answer.
            var pages = [#"{"action":"browse"}{"action":"browse"}"#, #"{"action":"browse"}"#,
                         #"{"action":"answer","positions":[9]}"#]
            for start in [1,4,5,6,7,8,9] {
                pages.append(#"{"action":"search","terms":["Shelf-"],"maxHits":1,"startAt":\#(start)}"#)
            }
            if scenario == .continuous {
                pages.append(#"{"action":"around","positions":[9],"precedingPairs":0,"followingPairs":1}"#)
                pages.append(#"{"action":"answer","positions":[10,9]}"#)
            }
            commands = pages
        case .revokeDuringLookup: commands = [#"{"action":"all"}"#]
        case .revokeDuringReply: commands = [#"{"action":"all"}"#, #"{"action":"answer"}"#]
        }
        let answer = scenario == .answer ? "Insufficient evidence." :
            (paged ? "JZ27 [R19]" : (scenario == .differentChat ? "VK61." : "VK61 [R3]"))
        let bodies = Mutex<[String]>([])
        let start = ContinuousClock.now
        let elapsed = Mutex(Duration.zero)
        let measure = scenario == .continuous && ProcessInfo.processInfo.environment["AIDES_MEASURE_CURRENT_CHAT"] == "1"
        let clock = measure ? LookupClock() : LookupClock(now: { start + elapsed.withLock { $0 } })
        let client = ModelClient(exchange: { _ in throw ProbeFailure.payload }, exchangeLines: { request, receive in
            let data = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            guard json["store"] as? Bool == false, json["tools"] == nil,
                  json["previous_response_id"] == nil else { throw ProbeFailure.payload }
            let step = bodies.withLock { $0.append(String(decoding: data, as: UTF8.self)); return $0.count - 1 }
            guard step <= commands.count else { throw ProbeFailure.payload }
            // Inspect each dispatched request, including the final answer.
            // The allowance comes from a selected, signed chat interval.
            let instructions = try #require(json["instructions"] as? String)
            #expect(instructions.components(separatedBy: "Frame input ~").count == 2)
            #expect(instructions.contains("Pre-review snapshot. Elapsed ") && instructions.contains("subscription cost unknown"))
            if step == 0 {
                #expect(instructions.contains("Task: 0 prior calls."))
            } else {
                #expect(instructions.contains("Task usage before this call: \(step) sent,"))
            }
            if measure {
                // Leave the production clock and each request's timeout intact.
                // The last navigation request must start after the old cutoff.
                if step < commands.count - 1 { try await Task.sleep(for: .milliseconds(3300)) }
                if step == commands.count - 1 {
                    let wall = start.duration(to: .now)
                    #expect(wall > .seconds(35))
                    print("currentChat navigation=\(step + 1) elapsed=\(wall)")
                }
            } else if scenario == .continuous {
                elapsed.withLock { $0 += .seconds(5) }
            }
            if (scenario == .revokeDuringLookup && step == 0) || (scenario == .revokeDuringReply && step == commands.count) ||
                (scenario == .lateRevoke && step == commands.count - 1) {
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
        let audit = ReadAudit(ComponentRegistry(workspace: host.directory))
        let registry = audit.registry
        let status: WorkStatus
        if scenario == .continuous {
            let live = await service.store.snapshot()
            let pin = try #require(live.context.requests[claim.run.id])
            let grant = try #require(pin.selection?.chatBrowse)
            let loop = ChatBrowseLoop(claim: claim, model: model, gateway: gateway, registry: registry)
            var old = pin
            old.basis?.selectionPolicy = AppState.currentInputPolicy - 1
            await #expect(throws: (any Error).self) { try await loop.currentChat(old, in: live, grant: grant) }
            let offer = try ChatReadAccess.offer(task: pin.taskID, firstUser: approved.firstUser,
                                                 lastReply: approved.lastReply, in: live)
            let staleID = ChatReadAccess.Approval(version: 1, id: UUID(), offer: offer)
            #expect(throws: (any Error).self) {
                try ChatReadAccess.resolve(staleID, in: .init(state: live, approval: staleID))
            }
            #expect(bodies.withLock { $0.isEmpty })
            try await loop.currentChat(pin, in: live, grant: grant, clock: clock)
            let finished = await service.store.snapshot()
            status = try #require(finished.runs.first(where: { $0.id == claim.run.id })?.status)
            if measure {
                #expect(start.duration(to: .now) > .seconds(35))
            } else {
                #expect(elapsed.withLock { $0 } > .seconds(35))
            }
            // A second invocation cannot replay a charged or completed run.
            await #expect(throws: (any Error).self) { try await loop.currentChat(pin, in: live, grant: grant) }
        } else {
            status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: registry, useLoop: true).run()
        }
        let end = await service.store.snapshot()
        let sent = bodies.withLock { $0 }
        let expected = commands.count + (scenario == .revokeDuringLookup || scenario == .lateRevoke ? 0 : 1)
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
        if scenario == .revokeDuringLookup || scenario == .revokeDuringReply || scenario == .lateRevoke {
            #expect(status != .completed && message == nil)
            if scenario == .lateRevoke { #expect(records.allSatisfy { $0.purpose == .lookup }) }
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
        } else if scenario == .continuous {
            #expect(sent.count == 13 && records.filter { $0.purpose == .lookup }.count == 12)
            #expect(sent[1].contains("invalid") && sent[2].contains("Navigation only"))
            #expect(sent[3].contains("invalid") && !sent[3].contains("Shelf-7"))
            for n in 1...7 {
                let after = sent[3+n]
                #expect(after.contains("Shelf-\(n)"))
                if n < 7 { #expect(after.contains("startAt=\(n+3)")) }
            }
            let body = try #require(sent.last)
            #expect(body.contains("JZ27") && body.contains("Shelf-7") && !body.contains("aside"))
            #expect(!body.contains("PQ83") && !body.contains("VK61") && !body.contains("Navigation only"))
            #expect(trace.sources.map(\.id) == ["R17","R18","R19","R20"])
            #expect(trace.sources.map(\.location.id) == chat.messages[18...21].map(\.id))
            #expect(!sent.contains { $0.contains("lookup calls left") })
        } else if scenario == .open {
            // One preview and three explicit reopens. Each goes back to both
            // sides of both signed pairs, including after the full span fit.
            let reads = audit.recorded.filter { $0.action == "read_workspace" && $0.outcome == .completed }
            let ids = chat.messages[2...5].map(\.id)
            let expectedReads = Array(repeating: ids, count: 4).flatMap { $0 }
            #expect(reads.compactMap(\.target) == expectedReads)
            #expect(!sent[1].contains(note) && !sent[1].contains(ChatBrowseLoop.finalGuidance))
            #expect(sent[3...4].allSatisfy { $0.contains("Rechecked unchanged originals at pairs 1–2.") })
            #expect(sent[5].contains(ChatBrowseLoop.finalGuidance))
            #expect(sent[5].contains("Cite [R#]") && sent[5].contains("Use only supplied originals"))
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
        } else if scenario == .repeatedMiss {
            #expect(sent[1...3].allSatisfy { $0.contains("Last host result: empty") })
            #expect(sent[2...3].allSatisfy { $0.contains("no new evidence") })
            #expect(sent[4...6].allSatisfy { $0.contains("Last host result: invalid") })
            #expect(sent[5].contains("no new evidence"))
            #expect(!sent.prefix(7).contains { $0.contains("VK61") || $0.contains("PQ83") })
            #expect(sent[7...8].allSatisfy { $0.contains("VK61") && !$0.contains("PQ83") })
            #expect(trace.sources.map(\.location.id) == chat.messages[4...5].map(\.id))
        } else {
            #expect(!sent.contains { $0.contains(note) })
            #expect(trace.sources.isEmpty && !sent.contains { $0.contains("VK61") || $0.contains("PQ83") })
        }
    }
}
#endif
