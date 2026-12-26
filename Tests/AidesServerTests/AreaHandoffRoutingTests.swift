import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct AreaHandoffRoutingTests {
    private struct Scenario {
        let fixture: OperationFixture
        let work: Area
        let target: Chat
        let dataset: UUID
        let claim: ClaimedReply
        let registry: ComponentRegistry
        var operations: OperationGateway { .init(registry: registry) }

        init(_ fixture: OperationFixture, text: String, times: [String] = ["14:00"],
             explicit: Bool = false, archived: Bool = false) async throws {
            let work = Area(name: "工作", icon: .briefcase, sortOrder: 1)
            var chat = Chat(title: "Requested destination", role: .task, areaID: work.id)
            if archived { chat.archivedAt = .now }
            let target = chat
            let dataset = try await fixture.service.store.update { state -> UUID in
                state.app.areas.append(work)
                state.app.chats.append(target)
                state.app.settings.defaultModelID = nil
                let manager = UUID()
                var connector = ComponentBinding(area: work.id, component: manager.uuidString, kind: .connector, entry: "calendar")
                connector.generation = UUID()
                state.bindings = [connector]
                let properties = Dictionary(uniqueKeysWithValues: ["id","title","date","time","timeZone"].map {
                    ($0, CJ.object(["type":.string("string")]))
                })
                let schema = CJ.object(["type":.string("object"),"properties":.object(properties)])
                let events = CJ.object(["id":.string("events"),"schema":schema])
                let definition = CJ.object(["id":.string("calendar"),"collections":.array([events]),"version":.int(2)])
                var set = ComponentDataset(area: work.id, name: "Synthetic", definition: definition, manager: manager)
                set.records["events"] = times.enumerated().map { index, time in
                    .object(["id":.string("event-\(index)"),"version":.int(1),"title":.string("项目例会"),
                             "date":.string("2035-03-02"),"time":.string(time),"timeZone":.string("UTC")])
                }
                state.components.datasets[set.id] = set
                state.components.settings[connector.id] = .object(["dataset":.id(set.id)])
                state.revise()
                return set.id
            }
            let snapshot = await fixture.service.store.snapshot()
            var choice = TurnSelection(revision: snapshot.contextRevision ?? 0)
            choice.modelID = fixture.model.id
            choice.handoffChatID = target.id
            let input = NewMessage(text: text, modelID: fixture.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: explicit ? choice : nil)
            _ = try await fixture.service.message(in: fixture.chat.id, input: input, deviceID: fixture.peer)
            self.fixture = fixture
            self.work = work
            self.target = target
            self.dataset = dataset
            self.claim = try #require(try await fixture.service.store.claimQueuedReply())
            self.registry = ComponentRegistry(workspace: fixture.service.host.directory)
        }

        func run() async -> WorkStatus {
            let service = fixture.service
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: ModelClient())
            return await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                      registry: registry, useLoop: true).run()
        }
    }

    @Test(arguments: [true, false])
    func uniqueTimeDeliversToExplicitOrDedicatedChatWithoutSourceWrites(_ explicit: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let scenario = try await Scenario(f, text: "把下午两点的项目例会推迟半小时", times: ["09:00","14:00"], explicit: explicit)
        let before = await f.service.store.snapshot()
        let proposal = try #require(try await scenario.operations.proposeHandoff(claim: scenario.claim, in: before))
        #expect(proposal.targetAreaID == scenario.work.id)
        #expect(proposal.source.position == "row:0:1")
        #expect(proposal.action == .shiftEvent(minutes: 30))
        #expect(proposal.device == f.peer)
        try #require(await scenario.run() == .completed)
        let state = await f.service.store.snapshot()
        let record = try #require(state.handoffs?.records.values.first)
        #expect(record.proposal == proposal)
        #expect(record.status == .needsModel)
        #expect((record.targetChatID == scenario.target.id) == explicit)
        #expect(state.handoffs?.records.count == 1)
        #expect(state.app.chats.first(where: { $0.id == record.targetChatID })?.messages.count == 1)
        #expect(state.app.chats.first(where: { $0.id == f.chat.id })?.messages.count == 2)
        #expect(state.components.datasets[scenario.dataset]?.records == before.components.datasets[scenario.dataset]?.records)
        #expect(state.context.calls.isEmpty && state.components.receipts.isEmpty)
        let replay = try await scenario.operations.deliverHandoff(proposal, claim: scenario.claim, store: f.service.store)
        #expect(replay == record.id)
        #expect(await f.service.store.snapshot().handoffs?.records.count == 1)
    }

    @Test(arguments: [true,false])
    func ambiguousOrArchivedAsksLocallyWithoutDispatch(_ archived: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let scenario = try await Scenario(f, text: "把工作日历里的例会推迟半小时",
                                          times: ["09:00","14:00"], explicit: archived, archived: archived)
        try #require(await scenario.run() == .completed)
        let state = await f.service.store.snapshot()
        let message = try #require(state.app.chats.first(where: { $0.id == f.chat.id })?.messages.last)
        #expect(message.text.contains(archived ? "目标对话" : "多个匹配项"))
        #expect(state.handoffs == nil && state.context.calls.isEmpty && state.components.receipts.isEmpty)
    }

    @Test func replayCannotReplaceCurrentCommandOrCandidate() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let scenario = try await Scenario(f, text: "把工作日历里的例会推迟半小时")
        let state = await f.service.store.snapshot()
        let gateway = scenario.operations
        let claim = scenario.claim
        let proposal = try #require(try await gateway.proposeHandoff(claim: claim, in: state))
        let pin = try #require(state.context.requests[claim.run.id])
        #expect(throws: (any Error).self) { try AreaHandoffIntent.checkLocalAction(pin, in: state) }
        var moved = state
        moved.components.datasets[scenario.dataset]?.revision += 1
        #expect(throws: (any Error).self) { try proposal.validate(claim: claim, in: moved, gateway: gateway) }
        var advanced = state
        advanced.revise()
        #expect(throws: (any Error).self) { try proposal.validate(claim: claim, in: advanced, gateway: gateway) }
        var revoked = state
        revoked.app.devices.removeAll { $0.id == f.peer }
        #expect(throws: (any Error).self) { try proposal.validate(claim: claim, in: revoked, gateway: gateway) }
        var tampered = state
        tampered.app.chats[0].messages[0] = Message("周五几点开会？", role: .user, id: claim.origin)
        #expect(throws: (any Error).self) { try proposal.validate(claim: claim, in: tampered, gateway: gateway) }
        let modified = AreaHandoffProposal(source: proposal.source, targetAreaID: proposal.targetAreaID,
            projectID: nil, targetChatID: nil, ordinal: 0, action: .shiftEvent(minutes: 60), origin: claim.origin,
            device: f.peer, taskID: claim.run.id, attemptID: claim.owner.attemptID, searchRevision: state.app.revision)
        await #expect(throws: (any Error).self) {
            _ = try await gateway.deliverHandoff(modified, claim: claim, store: f.service.store)
        }
        #expect(await f.service.store.snapshot().handoffs == nil)
    }

    @Test func fridayIsRelativeToTheAcceptedMessageAndEventZone() throws {
        let command = try #require(try AreaHandoffIntent.parse("把周五的例会推迟半小时", areas: []))
        let row = CJ.object(["date":.string("2035-03-02"),"time":.string("14:00"),
                             "timeZone":.string("America/Los_Angeles"),"title":.string("项目例会")])
        let friday = try Date("2035-03-03T01:00:00Z", strategy: .iso8601)
        #expect(command.matchesCalendarEvent(row, reference: friday))
        #expect(!command.matchesCalendarEvent(row, reference: friday.addingTimeInterval(86400)))
    }
}
