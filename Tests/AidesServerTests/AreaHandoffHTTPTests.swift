#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Two isolated client processes. The reviewer has no task identifier until
/// it follows the receipt in the authenticated state response.
struct AreaHandoffHTTPTests {
    private func state(_ client: DecisionPeer) async throws -> AppState {
        let result = try await client.send("state")
        try #require(result["status"] == .int(200))
        let data = try JSONEncoder().encode(#require(result["value"]))
        return try AppJSON.decoder().decode(AppState.self, from: data)
    }

    private func run(_ service: AidesService) async throws -> WorkStatus {
        let claim = try #require(try await service.store.claimQueuedReply())
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: .init())
        let registry = ComponentRegistry(workspace: service.host.directory)
        return await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(), registry: registry).run()
    }

    @Test(arguments: [true, false], [true, false])
    func pairedClientsDiscoverAndDecide(_ reverse: Bool, _ approve: Bool) async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        let service = f.service
        let home = Chat(title: "Home", role: .task)
        let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "test")
        let id = try await service.store.update { state in
            try state.editAutomation(.object(f.request), device: f.creator.id)
            state.app.chats.append(home)
            state.app.models = [model]
            state.app.settings.defaultModelID = model.id
            state.revise()
            return try #require(state.components.rules.keys.first)
        }
        try await PairedDecisionHTTPTests().exchange(service) { left, right, first, second in
            let (sender, reviewer) = reverse ? (right, left) : (left, right)
            let search = WorkspaceSearchRequest(workspace: f.workspace, draft: OptionsRequest(home),
                                                query: "Test", area: f.binding.area, kind: .rule)
            var signed: WorkspaceSource?
            for client in [sender, reviewer] {
                let found = try await client.send("context/search", .encoding(search))
                try #require(found["status"] == .int(200))
                let hit = try #require(found["value"]?["hits"]?.list.first?["source"])
                #expect(hit["id"] == .id(id))
                if signed == nil {
                    signed = try AppJSON.decoder().decode(WorkspaceSource.self, from: JSONEncoder().encode(hit))
                }
                let body = CJ.object(["source": hit, "draft": try .encoding(search.draft)])
                let preview = try await client.send("context/preview/" + id.uuidString + "/1", body)
                #expect(preview["status"] == .int(200))
            }

            let before = await service.store.snapshot()
            var choice = TurnSelection.legacyLookup(model, in: before)
            choice.workspaceSources = [try #require(signed)]
            choice.areaChange = .pauseRule
            let binding = try #require(ChatModelRoute(model, in: before.app))
            var fields: [String: CJ] = ["text": .string("Synthetic request"), "modelID": .id(model.id),
                "approveCloud": .bool(false), "selection": try .encoding(choice),
                "expectedRoute": try .encoding(binding), "requestID": .id(UUID())]
            let prefix = "chats/" + home.id.uuidString
            let route = prefix + "/area-change-v1"
            // Reuse the same request ID and signed selection. The old bare
            // message has no input policy, even at the correct endpoint.
            let previous = CJ.object(fields)
            #expect(try await sender.send(route, previous)["status"] == .int(409))
            fields["inputPolicyVersion"] = .int(AppState.currentInputPolicy)
            let message = CJ.object(["explicitInput": .object(fields)])
            let mixed = CJ.object(["explicitInput": .object(fields), "text": .string("Second payload")])
            #expect(try await sender.send(route, mixed)["status"] == .int(400))
            #expect(try await sender.send(prefix + "/messages", message)["status"] == .int(400))
            let untouched = await service.store.snapshot()
            #expect(untouched.context.calls.isEmpty && untouched.handoffs == nil)
            #expect(untouched.runs.count == before.runs.count)
            #expect(untouched.app.chats.first { $0.id == home.id }?.messages.isEmpty == true)
            try #require(try await sender.send(route, message)["status"] == .int(200))
            try #require(try await run(service) == .completed)
            let delivered = await service.store.snapshot()
            #expect(delivered.context.calls.isEmpty && delivered.handoffs?.records.count == 1)
            try #require(try await run(service) == .waiting)
            let app = try await state(reviewer)
            let source = try #require(app.chats.first { $0.id == home.id })
            let receipt = try #require(source.messages.last?.handoff)
            let link = try #require(receipt.destination)
            let target = try #require(app.chats.first { $0.id == link.chat })
            #expect(receipt.status == .awaitingApproval && target.areaID == f.binding.area)
            #expect(target.messages.first?.id == link.message && target.messages.first?.handoff?.action == .pauseRule)
            let task = try #require(app.tasks.first { $0.chatID == target.id && $0.status == .waiting })
            let path = "tasks/" + task.id.uuidString + "/operations"
            let summary = try await reviewer.send(path + "?pending=1")
            #expect(summary["status"] == .int(200) && summary["value"]?["componentReview"] == nil)
            #expect(summary["value"]?["originDevice"] == .id(reverse ? second : first))
            let review = try await reviewer.send(path + "?review=1")
            let item = try #require(review["value"]?["componentReview"])
            #expect(item["review"]?["management"] == .string("pauseRule"))
            let vote = OperationDecision(id: try item.identifier("operationID"), fingerprint: try item.field("digest"),
                                         sequence: try #require(review["value"]?["sequence"]?.intValue), approve: approve)
            let request = try CJ.encoding(vote)
            let decision = path + "/decision"
            try #require(try await reviewer.send(decision, request)["status"] == .int(200))
            #expect(try await sender.send(decision, request)["status"] == .int(409))
            if approve { try #require(try await run(service) == .completed) }
            #expect(try await sender.send(route, message)["status"] == .int(200))
            #expect(try await service.store.claimQueuedReply() == nil)
            let status: HandoffNotice.Status = approve ? .completed : .declined
            for client in [sender, reviewer] {
                let result = try await state(client)
                #expect(result.chats.first { $0.id == home.id }?.messages.last?.handoff?.status == status)
                #expect(result.chats.first { $0.id == target.id }?.messages.first?.handoff?.status == status)
            }
            let saved = try #require(try StateStore<ServerState>.readExisting(directory: service.host.directory))
            let rule = try saved.automation(#require(saved.components.rules[id]))
            #expect(rule.enabled != approve && rule.version == (approve ? 2 : 1))
            if approve { #expect(rule.editedBy == (reverse ? first : second)) }
            #expect(rule.events.isEmpty && rule.spent == 0)
            #expect(saved.handoffs?.records.count == 1 && saved.runs.count == 2 && saved.context.calls.isEmpty)
            #expect(saved.agentReceipts(task.id).count == 1)
            let originID = try #require(saved.handoffs?.records.values.first?.sourceTaskID)
            #expect(saved.agentReceipts(originID).isEmpty)
        }
    }
}
#endif
