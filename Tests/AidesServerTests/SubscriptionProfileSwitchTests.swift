import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Every directory, OAuth action and Responses transport is local to the
/// fixture. Inspect the actual serialized requests without recording headers.
struct SubscriptionProfileSwitchTests {
    private final class Wire: Sendable {
        private let bodies = Mutex<[String]>([])
        var sent: [String] { bodies.withLock { $0 } }

        private func record(_ request: URLRequest) throws -> String {
            let data = try #require(request.httpBody)
            let text = String(decoding: data, as: UTF8.self)
            bodies.withLock { $0.append(text) }
            let lookup = try SubscriptionBudgetTests.declineLookup(data) != nil
            let answer = lookup ? #"{"action":"answer"}"# : (text.contains("WR92") ? "Confirmed NZ41." : "Done.")
            let encoded = String(decoding: try JSONEncoder().encode(answer), as: UTF8.self)
            return #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":\#(encoded)}]}]}"#
        }

        func execute(_ service: AidesService, _ claim: ClaimedReply) async -> WorkStatus {
            let client = ModelClient(exchange: { request in
                HTTPPayload(statusCode: 200, body: Data(try self.record(request).utf8))
            }, exchangeLines: { request, receive in
                let response = try self.record(request)
                let data = Data(#"data: {"type":"response.completed","response":\#(response)}"#.utf8)
                try await receive(data)
                return data.count
            })
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: client)
            return await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: service.host.directory), useLoop: true).run()
        }
    }

    private func send(_ text: String, _ service: AidesService, _ f: OperationFixture,
                      _ route: ChatModelRoute, selection: TurnSelection? = nil) async throws {
        let message = NewMessage(text: text, modelID: route.modelID, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        _ = try await service.message(in: f.chat.id, input: message, deviceID: f.peer)
    }

    @Test(arguments: [false, true])
    func expansionCannotEnlargeAnAcceptedTurn(_ restart: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let initial = restart ? 32768 : 8192
        let fields = Mutex(#","context_window":\#(initial)"#)
        let host = f.service.host
        var service = try await SubscriptionBudgetTests.subscriptionHost(host) { fields.withLock { $0 } }
        let model = try await SubscriptionBudgetTests.authorize(service, device: f.owner)
        let id = try #require(model.connectionID)
        let active = try await service.enableCloudConnection(id, deviceID: f.owner)
        let route = try #require(ChatModelRoute(model, in: active))
        let text = "Summarize PQ81. " + String(repeating: "蓝", count: (initial - 2560) / 2)
        try await send(text, service, f, route)
        let intercepted = Wire()
        if restart {
            let original = try #require(try await service.store.claimQueuedReply())
            service = try await SubscriptionBudgetTests.subscriptionHost(host) { fields.withLock { $0 } }
            let recovered = await service.store.snapshot()
            try #require(recovered.runs.first { $0.id == original.run.id }?.status == .waiting)
            fields.withLock { $0 = #","context_window":65536"# }
            _ = try await service.chatGPT.refreshCatalog(deviceID: f.owner)
            _ = try await service.resumeTask(original.run.id, deviceID: f.peer)
        } else {
            fields.withLock { $0 = #","context_window":65536"# }
            _ = try await service.chatGPT.refreshCatalog(deviceID: f.owner)
        }
        let previous = try #require(try await service.store.claimQueuedReply())
        let saved = await service.store.snapshot()
        #expect(saved.replyProfile(for: previous.run)?.contextLength == initial)
        #expect(saved.app.models.first { $0.id == model.id }?.contextLength == 62260)
        #expect(await intercepted.execute(service, previous) == .failed)
        let failed = await service.store.snapshot()
        #expect(failed.runs.first { $0.id == previous.run.id }?.error == ModelExecutionError.inputLimit.errorDescription)
        #expect(!failed.context.calls.values.contains { $0.taskID == previous.run.id && $0.dispatchedAt != nil })
        #expect(intercepted.sent.isEmpty)

        try await send(text, service, f, route)
        let fresh = try #require(try await service.store.claimQueuedReply())
        #expect(await intercepted.execute(service, fresh) == .completed)
        let requests = intercepted.sent
        try #require(requests.count == 1)
        #expect(requests[0].contains(text))
    }

    enum Change: CaseIterable, Sendable { case catalog, reauthorize, reconnect, apiKey }

    @Test(arguments: Change.allCases, [false, true])
    func queuedApprovalIsBoundToTheRecipientButSavedMessagesRemain(_ change: Change, lookup: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fields = Mutex("")
        let service = try await SubscriptionBudgetTests.subscriptionHost(f.service.host) { fields.withLock { $0 } }
        let model = try await SubscriptionBudgetTests.authorize(service, device: f.owner)
        let id = try #require(model.connectionID)
        let active = try await service.enableCloudConnection(id, deviceID: f.owner)
        let route = try #require(ChatModelRoute(model, in: active))
        let wire = Wire()
        try await send("Write a note about WR92.", service, f, route)
        let original = try #require(try await service.store.claimQueuedReply())
        try #require(await wire.execute(service, original) == .completed)
        func checkCalls(_ claim: ClaimedReply, _ state: ServerState, _ expected: [ContextPurpose]) {
            let calls = state.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
                .sorted { $0.reservedAt < $1.reservedAt }
            #expect(calls.map(\.purpose) == expected)
            #expect(calls.allSatisfy {
                $0.attemptID == claim.owner.attemptID && $0.modelID == claim.run.modelID && $0.receivedAt != nil
            })
        }
        checkCalls(original, await service.store.snapshot(), [.reply])
        try #require(wire.sent.count == 1)
        func selection(_ target: ChatModelRoute) async -> TurnSelection? {
            guard lookup else { return nil }
            let state = await service.store.snapshot()
            var choice = TurnSelection(revision: state.contextRevision ?? 0)
            choice.modelID = target.modelID
            choice.connectionID = target.connectionID
            choice.credentialRevision = target.credentialRevision
            choice.preferenceRevision = state.app.settings.preferenceRevision
            choice.lookup = true
            return choice
        }
        try await send("Make it shorter CF16.", service, f, route, selection: await selection(route))
        let destination: UUID
        switch change {
        case .catalog:
            fields.withLock { $0 = #","context_window":65536"# }
            _ = try await service.chatGPT.refreshCatalog(deviceID: f.owner)
            destination = id
        case .reauthorize:
            let replacement = try await SubscriptionBudgetTests.authorize(service, device: f.owner, replace: true)
            try #require(replacement.id == model.id)
            destination = id
        case .reconnect:
            _ = try await service.chatGPT.disconnect(expectedID: id, deviceID: f.owner)
            let replacement = try await SubscriptionBudgetTests.authorize(service, device: f.owner)
            destination = try #require(replacement.connectionID)
            try #require(destination != id)
        case .apiKey:
            let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false),
                                                       method: .openAIKey, deviceID: f.owner)
            destination = try #require(saved.cloudConnections?.first { $0.method == .openAIKey }?.id)
        }
        let app = try await service.enableCloudConnection(destination, deviceID: f.owner)
        let current = try #require(app.chatModels.first { $0.connectionID == destination })
        let reviewed = try #require(ChatModelRoute(current, in: app))
        let same = change == .catalog
        #expect(current.model == model.model && (route == reviewed) == same)
        let stale = try #require(try await service.store.claimQueuedReply())
        let status = await wire.execute(service, stale)
        #expect(status == (same ? .completed : .waiting))
        let end = await service.store.snapshot()
        // All earlier pairs fit. Only explicit lookup adds a planning
        // request here. A stale recipient may not see even that request.
        let phases: [ContextPurpose] = lookup ? [.lookup, .reply] : [.reply]
        checkCalls(stale, end, same ? phases : [])
        let sentBeforeReview = 1 + (same ? phases.count : 0)
        try #require(wire.sent.count == sentBeforeReview)
        if !same {
            _ = try await service.cancelTask(stale.run.id, deviceID: f.peer)
            await #expect(throws: (any Error).self) { try await send("Stale LF72.", service, f, route) }
        }
        try await send("What did we agree on? ZV68.", service, f, reviewed, selection: await selection(reviewed))
        let fresh = try #require(try await service.store.claimQueuedReply())
        let before = await service.store.snapshot()
        let request = try #require(before.context.requests[fresh.run.id])
        // Only the explicitly reviewed request can go to the new recipient.
        // The cancelled turn has no answer. Its question must stay out.
        let chat = try #require(before.app.chats.first { $0.id == fresh.chatID })
        let cutoff = try #require(chat.messages.firstIndex { $0.id == fresh.origin })
        let history = before.savedChatTurns(in: chat, device: request.deviceID, through: request.historyEnd,
                                            before: cutoff, cloud: true)
        let expected = same ? [original.run.id, stale.run.id] : [original.run.id]
        #expect(history.map(\.reply.id) == expected)
        #expect(history.first?.user.id == original.origin)
        #expect(history.first?.reply.text == "Confirmed NZ41.")
        #expect(await wire.execute(service, fresh) == .completed)
        checkCalls(fresh, await service.store.snapshot(), phases)
        let sent = wire.sent
        try #require(sent.count == sentBeforeReview + phases.count)
        #expect(sent.allSatisfy { !$0.contains("LF72") && (same || !$0.contains("CF16")) })
        #expect(sent.suffix(phases.count).allSatisfy { $0.contains("ZV68") })
        let body = try #require(sent.last)
        #expect(body.contains("ZV68") && !body.contains("LF72"))
        #expect(body.contains("WR92") && body.contains("NZ41"))
        #expect(body.contains("CF16") == same)
    }
}

extension SubscriptionProfileSwitchTests {
    @Test(arguments: [8192, 65536])
    func projectPlanningKeepsItsOwnCeiling(_ window: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let file = f.folder.appending(path: "notes.md")
        let original = Data("Local NK32. Monday".utf8)
        try original.write(to: file)
        let service = try await SubscriptionBudgetTests.subscriptionHost(f.service.host) { #","context_window":\#(window)"# }
        let model = try await SubscriptionBudgetTests.authorize(service, device: f.owner)
        let id = try #require(model.connectionID)
        let app = try await service.enableCloudConnection(id, deviceID: f.owner)
        let route = try #require(ChatModelRoute(model, in: app))
        let revision = try await service.store.update { state in
            try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner, previous: nil,
                root: .choose(f.folder, directory: true), access: .init(mode: .direct, recursive: false),
                workspace: service.host.directory)
            state.revise()
            return state.contextRevision ?? 0
        }
        var selection = TurnSelection(revision: revision)
        selection.modelID = model.id
        selection.connectionID = id
        selection.credentialRevision = route.credentialRevision
        selection.lookup = true
        // Keep the named directive inside the 8 KiB source scan. The edit
        // protocol plus replacement still exceeds the 8K model's input budget.
        let text = "Edit notes.md to replace Monday with " + String(repeating: "蓝", count: 2700) + "."
        try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await send(text, service, f, route, selection: selection)
        }
        try await service.store.update { try $0.restoreSealedEdit(.files(.modify, ["notes.md"])) }
        let claim = try #require(try await service.store.claimQueuedReply())
        let state = await service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        try #require(pin.editIntent != nil && pin.followUpModes(in: state) == [])
        let run = try #require(state.chatState(for: f.peer).tasks.first { $0.id == claim.run.id })
        let update = ChatFollowUpRequest(workspaceID: pin.scope.workspaceID, chatID: f.chat.id, taskID: run.id,
            originMessageID: claim.origin, attemptID: run.followUpAttemptID, requestID: UUID(), mode: .steer,
            text: "Keep the heading BC73.", expectedRoute: route, approveCloud: true,
            cloudPreferenceRevision: state.app.settings.preferenceRevision)
        await #expect(throws: (any Error).self) { try await service.followUp(in: f.chat.id, input: update, deviceID: f.peer) }
        if window == 65536 {
            // Cloud edits cannot accept steering. Exercise both size checks directly
            // on the real offer. Never dispatch a substituted input.
            let operations = OperationGateway(registry: .init(workspace: service.host.directory))
            let offer = try await operations.projectToolOffer(claim: claim, model: model, store: service.store)
            func propose(_ value: String) throws -> ContextPlan {
                try offer.planning(.init(role: .user, text: value, sourceMessageID: claim.origin),
                                   pin: pin, model: model, state: state)
            }
            let regular = try propose(text)
            try #require(regular.purpose == .lookup && regular.dependencies.projectTool != nil)
            let proposal = ContextBudget(model: model, purpose: .lookup, projectProposal: true)
            let lookup = ContextBudget(model: model, purpose: .lookup)
            let reply = ContextBudget(model: model, purpose: .reply)
            try #require(model.contextLength == 62_260 && proposal.limit == 59_700)
            #expect(proposal.limit == reply.limit && lookup.limit == 61_236)
            func atLimit(_ baseline: ModelContext) throws -> String {
                let remaining = proposal.limit - (try ContextBudget.estimatedInput(baseline))
                try #require(remaining > 0)
                // Each "蓝" adds two units and an ASCII pair adds one.
                return text + String(repeating: "蓝", count: remaining / 2) + (remaining.isMultiple(of: 2) ? "" : "xx")
            }
            let near = try atLimit(regular.input)
            #expect(try ContextBudget.estimatedInput(propose(near).input) == proposal.limit)
            #expect(throws: ModelExecutionError.inputLimit) { try propose(near + "xx") }
            let addition = ChatFollowUp(id: UUID(), chatID: f.chat.id, taskID: claim.run.id, originMessageID: claim.origin,
                attemptID: claim.owner.attemptID, mode: .steer, text: "Keep the heading BC73.", sequence: 1,
                status: .received, queuedTaskID: nil)
            let amendments = SteeringSnapshot([.init(deviceID: f.peer, requestID: UUID(), digest: "fixture", display: addition,
                cloudModel: pin.basis?.target, cloudPreferenceRevision: pin.preferenceRevision)])
            let updated = try regular.incorporating(amendments, model: model).input
            #expect(updated.userUpdates == [addition.text])
            let exact = try atLimit(updated)
            let accepted = try propose(exact).incorporating(amendments, model: model).input
            #expect(accepted.userUpdates == [addition.text])
            #expect(try ContextBudget.estimatedInput(accepted) == proposal.limit)
            let over = try propose(exact + "xx")
            let extended = try over.input.addingUserUpdates([addition.text], local: false)
            #expect(try ContextBudget.estimatedInput(extended) == proposal.limit + 1)
            #expect(lookup.accommodates(extended) && !reply.accommodates(extended))
            #expect(throws: StorageError.self) { try over.incorporating(amendments, model: model) }
        }

        // Only the original, accepted text ever enters AgentRuntime. The
        // fake provider returns prose instead of an edit and no file changes.
        let wire = Wire()
        let result = await wire.execute(service, claim)
        let after = await service.store.snapshot()
        let calls = after.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
        if window == 8192 {
            #expect(result == .failed && calls.isEmpty && wire.sent.isEmpty)
        } else {
            try #require(calls.count == 1 && calls.first?.purpose == .lookup && wire.sent.count == 1)
            let body = try #require(wire.sent.first)
            let payload = try #require(try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
            #expect((payload["instructions"] as? String)?.hasPrefix("AIDES-PROJECT-EDITS/1") == true)
            #expect(body.contains(text))
            #expect(!body.contains("NK32") && !body.contains("BC73"))
        }
        #expect(try Data(contentsOf: file) == original)
    }
}
