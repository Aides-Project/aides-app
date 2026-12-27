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
        if scenario != "排队" { #expect(receipt.progress?.phase == .queued) }
        #expect(try await store.claimQueuedReply() == nil)
        _ = try await f.service.cancelTask(blocker.run.id, deviceID: f.owner)
        let source = try #require(try await store.claimQueuedReply())
        try #require(source.run.id == task.id)
        try #require(await run(source, on: f.service) == .completed)
        let result = await store.snapshot()
        #expect(result.components.datasets[calendar]?.records["events"] == [event])
        #expect(result.components.receipts.isEmpty && result.context.calls.isEmpty)
        if scenario == "排队" || scenario == "进度" {
            let record = try #require(result.handoffs?.records.values.first)
            #expect(record.proposal.action == .shiftEvent(minutes: 30) && record.targetAreaID == work.id)
            #expect(receipt.status == (scenario == "排队" ? .queued : .applied))
        } else {
            #expect(result.handoffs == nil)
            #expect(!result.app.chats.contains { $0.areaID == work.id })
            let reply = try #require(result.app.chats.first { $0.id == f.chat.id }?.messages.last)
            #expect(reply.id == source.run.id && reply.text.contains("未发送"))
            let status = result.chatState(for: f.peer).chatFollowUps.first?.status
            #expect(status == (scenario == "禁止修改" ? .applied : .unapplied))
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
        let sent = try await f.service.message(in: chat.id, input: message("Pause rule Test", model), deviceID: f.creator.id)
        let claim = try #require(try await store.claimQueuedReply())
        let operations = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        let initial = await store.snapshot()
        var proposal = try #require(try await operations.proposeHandoff(claim: claim, in: initial))
        let steer = ChatFollowUpRequest(workspaceID: f.workspace, chatID: chat.id, taskID: claim.run.id,
            originMessageID: claim.origin, attemptID: claim.owner.attemptID, requestID: UUID(),
            mode: .steer, text: "Do not make changes. Read only.",
            expectedRoute: try #require(ChatModelRoute(model, in: sent)), approveCloud: false)
        _ = try await f.service.followUp(in: chat.id, input: steer, deviceID: f.manager.id)
        let narrowed = await store.snapshot()
        try #require(narrowed.context.requests[claim.run.id]?.steering.readOnly == true)
        let original = try #require(initial.context.requests[claim.run.id])
        #expect(throws: (any Error).self) { try narrowed.workspaceHandoffIntent(original) }
        // A pre-upgrade handoff could have closed its source with the
        // update still unapplied. The owner cannot use that old grant.
        var legacy = narrowed
        legacy.context.requests[claim.run.id]?.followUps?[0].display.status = .unapplied
        #expect(throws: (any Error).self) { try legacy.workspaceHandoffIntent(original) }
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
