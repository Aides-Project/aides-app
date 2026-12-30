import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct HandoffSteeringTests {
    private func message(_ text: String, _ model: ModelProfile) -> NewMessage {
        NewMessage(text: text, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
                   computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil)
    }

    private func run(_ claim: ClaimedReply, on service: AidesService) async -> WorkStatus {
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        return await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                  registry: .init(workspace: service.host.directory), useLoop: true).run()
    }

    @Test(arguments: ["禁止修改", "更改时间", "进度", "排队"])
    func pairedUpdateWhileAnotherChatHoldsWorker(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let work = Area(name: "工作", icon: .briefcase, sortOrder: 1)
        let other = Chat(title: "Busy", role: .task)
        let event = CalendarHandoffTests().event(time: "14:00")
        let calendar = try await store.update { state -> UUID in
            state.app.areas.append(work)
            state.app.chats.append(other)
            state.app.settings.defaultModelID = f.model.id
            let manager = UUID()
            var connector = ComponentBinding(area: work.id, component: manager.uuidString, kind: .connector, entry: "calendar")
            connector.generation = UUID()
            state.bindings = [connector]
            let fields = Dictionary(uniqueKeysWithValues: ["id", "title", "date", "time", "timeZone"].map {
                ($0, CJ.object(["type": .string("string")]))
            })
            let schema = CJ.object(["type": .string("object"), "properties": .object(fields)])
            let events = CJ.object(["id": .string("events"), "schema": schema])
            let definition = CJ.object(["id": .string("calendar"), "collections": .array([events]), "version": .int(2)])
            var set = ComponentDataset(area: work.id, name: "Synthetic", definition: definition, manager: manager)
            set.records["events"] = [event]
            state.components.datasets[set.id] = set
            state.components.settings[connector.id] = .object(["dataset": .id(set.id)])
            state.revise()
            return set.id
        }
        _ = try await f.service.message(in: other.id, input: message("Hold the worker.", f.model), deviceID: f.owner)
        let blocker = try #require(try await store.claimQueuedReply())
        let input = message("把工作日历里的例会推迟半小时", f.model)
        let sent = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let task = try #require(sent.tasks.first { $0.chatID == f.chat.id })
        try #require(task.status == .queued && task.followUpAttemptID == nil)
        let update = ChatFollowUpRequest(workspaceID: blocker.owner.workspaceID, chatID: f.chat.id, taskID: task.id,
            originMessageID: try #require(task.inputMessageID), attemptID: nil, requestID: UUID(),
            mode: scenario == "排队" ? .queue : .steer,
            text: scenario == "进度" ? "进度怎么样？" : (scenario == "更改时间" ? "改为推迟一小时。" : "不要修改"),
            expectedRoute: try #require(ChatModelRoute(f.model, in: sent)), approveCloud: false)
        let accepted = try await f.service.followUp(in: f.chat.id, input: update, deviceID: f.peer)
        let receipt = try #require(accepted.chatFollowUps.first)
        #expect(receipt.mode == update.mode && receipt.answer == nil)
        #expect(receipt.text == update.text)
        #expect(try await store.claimQueuedReply() == nil)
        _ = try await f.service.cancelTask(blocker.run.id, deviceID: f.owner)
        let source = try #require(try await store.claimQueuedReply())
        try #require(source.run.id == task.id)
        try #require(await run(source, on: f.service) == .completed)
        let result = await store.snapshot()
        #expect(result.components.datasets[calendar]?.records["events"] == [event])
        #expect(result.components.receipts.isEmpty && result.handoffs == nil)
        #expect(!result.app.chats.contains { $0.areaID == work.id })
        let messages = try #require(result.app.chats.first { $0.id == f.chat.id }?.messages)
        let origin = try #require(messages.firstIndex { $0.id == source.origin })
        let reply = try #require(messages.dropFirst(origin + 1).first)
        #expect(reply.id == source.run.id && reply.role == .assistant && reply.handoff == nil)
        let entry = try #require(result.context.requests[task.id]?.followUps?.first)
        #expect(entry.display.text == update.text && entry.independentQuestion == nil)
        #expect(entry.display.answer == nil && entry.sideDispatchID == nil)
        if update.mode == .queue {
            // The second user message was already appended while blocked.
            // The first answer must be inserted before it, not at the tail.
            let nextID = try #require(entry.display.queuedTaskID)
            #expect(entry.display.status == .queued && nextID == receipt.queuedTaskID)
            #expect(messages.dropFirst(origin + 2).map(\.id) == [receipt.id])
            #expect(messages.last?.role == .user && messages.last?.text == update.text)
            #expect(result.context.requests[nextID]?.queuedAfter == task.id)
            #expect(result.runs.first { $0.id == nextID }?.status == .queued)
            let next = try #require(try await store.claimQueuedReply())
            #expect(next.run.id == nextID && next.origin == receipt.id)
            try #require(await run(next, on: f.service) == .completed)
            let finished = await store.snapshot()
            let final = try #require(finished.app.chats.first { $0.id == f.chat.id }?.messages)
            #expect(final.dropFirst(origin).map(\.id) == [source.origin, source.run.id, receipt.id, nextID])
            #expect(finished.handoffs == nil && finished.components.receipts.isEmpty)
            #expect(finished.components.datasets[calendar]?.records["events"] == [event])
        } else {
            #expect(messages.last?.id == reply.id)
            #expect(result.context.requests[task.id]?.permitsOriginalHandoff == false)
        }
    }

    @Test func currentRevisionAloneCannotAuthorizeDeliveryAfterSteer() async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        let store = f.service.store
        let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "fixture")
        let chat = Chat(title: "Another area", role: .task)
        try await store.update { state in
            try state.editAutomation(.object(f.request), device: f.host.id)
            state.app.chats.append(chat)
            state.app.models = [model]
            state.app.settings.defaultModelID = model.id
            state.revise()
        }
        var input = message("Pause rule Test", model)
        input.selection = .legacyLookup(model, in: await store.snapshot())
        let sent = try await f.service.message(in: chat.id, input: input, deviceID: f.creator.id)
        let claim = try #require(try await store.claimQueuedReply())
        let operations = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        let initial = await store.snapshot()
        var proposal = try await operations.ruleHandoff(claim: claim, in: initial)
        let steer = ChatFollowUpRequest(workspaceID: f.workspace, chatID: chat.id, taskID: claim.run.id,
            originMessageID: claim.origin, attemptID: claim.owner.attemptID, requestID: UUID(),
            mode: .steer, text: "Do not make changes. Read only.",
            expectedRoute: try #require(ChatModelRoute(model, in: sent)), approveCloud: false)
        _ = try await f.service.followUp(in: chat.id, input: steer, deviceID: f.manager.id)
        let narrowed = await store.snapshot()
        try #require(narrowed.context.requests[claim.run.id]?.steering.readOnly == true)
        let original = try #require(initial.context.requests[claim.run.id])
        #expect(throws: (any Error).self) { try narrowed.validateHandoffSource(proposal, for: original) }
        // A pre-upgrade handoff could have closed its source with the
        // update still unapplied. The owner cannot use that old grant.
        var legacy = narrowed
        legacy.context.requests[claim.run.id]?.followUps?[0].display.status = .unapplied
        #expect(throws: (any Error).self) { try legacy.validateHandoffSource(proposal, for: original) }
        // Exercise the decision made by a worker starting from the *new*
        // revision. A stale search version alone would mask a missing check.
        proposal.searchRevision = narrowed.app.revision
        let candidate = proposal
        await #expect(throws: (any Error).self) {
            _ = try await operations.deliverHandoff(candidate, claim: claim, store: store)
        }
        let result = await store.snapshot()
        #expect(result.handoffs == nil && result.runs.count == 1)
        #expect(result.components.rules == initial.components.rules && result.components.receipts.isEmpty)
    }
}
