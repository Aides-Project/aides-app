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
             explicit: Bool = false, archived: Bool = false, change: AreaChange? = nil) async throws {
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
            var choice = TurnSelection.legacyLookup(fixture.model, in: snapshot)
            if explicit { choice.handoffChatID = target.id }
            if let change {
                let draft = OptionsRequest(fixture.chat)
                let request = WorkspaceSearchRequest(workspace: try #require(snapshot.workspaceID), draft: draft,
                    query: "项目例会", area: work.id, kind: .record)
                let operations = OperationGateway(registry: .init(workspace: fixture.service.host.directory))
                let page = try await operations.searchWorkspace(request, caller: .page(device: fixture.peer, draft: draft),
                                                                in: snapshot)
                let source = try #require(page.hits.first { $0.source.position == "row:0:1" }?.source)
                try #require(snapshot.areaChangeAction(for: source) == .shiftEvent)
                choice.workspaceSources = [source]
                choice.areaChange = change
            }
            let input = NewMessage(text: text, modelID: fixture.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice,
                expectedRoute: ChatModelRoute(fixture.model, in: snapshot.app), requestID: UUID())
            if explicit && change == nil {
                // A destination without an action cannot silently become a
                // normal submission. A separate ordinary request still can.
                await #expect(throws: (any Error).self) {
                    _ = try await fixture.service.message(in: fixture.chat.id, input: input, deviceID: fixture.peer)
                }
                var ordinary = input
                ordinary.selection?.handoffChatID = nil
                _ = try await fixture.service.message(in: fixture.chat.id, input: ordinary, deviceID: fixture.peer)
            } else {
                _ = try await fixture.service.message(in: fixture.chat.id, input: input, deviceID: fixture.peer,
                                                       areaChangeRoute: change != nil)
            }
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

    @Test(arguments: [true, false], ["A plain note.", "把另一项任务推迟一分钟。"])
    func signedRowDeliversToExplicitOrDedicatedChatWithoutSourceWrites(_ explicit: Bool, text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let scenario = try await Scenario(f, text: text, times: ["09:00","14:00"], explicit: explicit,
                                          change: .shiftEvent(minutes: 30))
        let before = await f.service.store.snapshot()
        let choice = try #require(before.context.requests[scenario.claim.run.id]?.selection)
        try #require(await scenario.run() == .completed)
        let state = await f.service.store.snapshot()
        let record = try #require(state.handoffs?.records.values.first)
        #expect(record.targetAreaID == scenario.work.id)
        #expect(record.proposal.source == choice.workspaceSources?.first)
        #expect(record.proposal.source.position == "row:0:1")
        #expect(record.proposal.action == .shiftEvent(minutes: 30))
        #expect(record.deviceID == f.peer)
        let destination = try #require(state.app.chats.first(where: { $0.id == record.targetChatID }))
        #expect(!destination.messages.contains { $0.text.contains(text) })
        #expect(record.status == .needsModel)
        #expect((record.targetChatID == scenario.target.id) == explicit)
        #expect(state.handoffs?.records.count == 1)
        #expect(state.app.chats.first(where: { $0.id == record.targetChatID })?.messages.count == 1)
        #expect(state.app.chats.first(where: { $0.id == f.chat.id })?.messages.count == 2)
        #expect(state.components.datasets[scenario.dataset]?.records == before.components.datasets[scenario.dataset]?.records)
        #expect(state.context.calls.isEmpty && state.components.receipts.isEmpty)
        await #expect(throws: (any Error).self) {
            try await scenario.operations.deliverAreaChange(scenario.claim, model: f.model, store: f.service.store)
        }
        // A source accepted under an old policy cannot start a destination
        // task, even with the original source signature and receipt.
        var old = state
        old.context.requests[record.sourceTaskID]?.basis?.selectionPolicy = nil
        #expect(throws: (any Error).self) { try old.validateHandoffEndpoints(record) }
        #expect(await f.service.store.snapshot().handoffs?.records.count == 1)
    }

    @Test(arguments: [true, false], [true, false])
    func noTransferForUnsourcedActionEvenWithDestinationHint(_ archived: Bool, _ explicit: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let scenario = try await Scenario(f, text: "把工作日历里的例会推迟半小时",
                                          times: ["09:00","14:00"], explicit: explicit, archived: archived)
        let before = await f.service.store.snapshot()
        let status = await scenario.run()
        if !archived { #expect(status == .completed) }
        let state = await f.service.store.snapshot()
        #expect(state.handoffs == nil && state.components.receipts.isEmpty)
        #expect(state.app.chats.first { $0.id == scenario.target.id }?.messages.isEmpty == true)
        #expect(state.components.datasets[scenario.dataset]?.records == before.components.datasets[scenario.dataset]?.records)
    }

    @Test func oneSignedSourceDoesNotAuthorizeAnUnselectedOrConflictingAction() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let scenario = try await Scenario(f, text: "Synthetic", times: ["09:00", "14:00"], explicit: true,
                                          change: .shiftEvent(minutes: 15))
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[scenario.claim.run.id])
        let choice = try #require(pin.selection)
        let source = try #require(choice.workspaceSources?.first)
        try state.validateAreaChange(choice, scope: pin.scope, model: f.model)
        var invalid = source
        invalid.signature = ""
        #expect(state.areaChangeAction(for: invalid) == nil)
        func denied(_ update: (inout TurnSelection) -> Void) {
            var copy = choice
            update(&copy)
            #expect(throws: (any Error).self) { try state.validateAreaChange(copy, scope: pin.scope, model: f.model) }
        }
        denied { $0.lookup = false }
        denied { $0.handoffChatID = f.chat.id }
        denied { $0.areaChange = nil }
        denied { $0.areaChange = .pauseRule }
        denied { $0.areaChange = .markRead }
        denied { $0.workspaceSources = nil }
        denied { $0.workspaceSources = [invalid] }
        denied { $0.workspaceSources = [source, source] }
        denied { $0.approved = [UUID()] }
        denied { $0.subagents = true }
        denied { $0.messageOnly = true }
        denied { $0.modelID = UUID() }
        #expect(state.handoffs == nil && state.components.receipts.isEmpty && state.context.calls.isEmpty)
    }

    @Test(arguments: ["source", "device", "destination", "command", "policy"])
    func changedApprovalDoesNotCreateAnInboxOrSendAModelRequest(_ change: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let scenario = try await Scenario(f, text: "Synthetic", times: ["09:00", "14:00"], explicit: true,
                                          change: .shiftEvent(minutes: -15))
        let before = await f.service.store.snapshot()
        let task = scenario.claim.run.id
        let device = f.peer
        let dataset = scenario.dataset
        let target = scenario.target.id
        // A real store change for externally mutable inputs. Test corruption
        // of a pin against an isolated state so invalid rows are never saved.
        if change == "command" || change == "policy" {
            var copy = before
            if change == "command" { copy.context.requests[task]?.selection?.areaChange = .shiftEvent(minutes: -60) }
            else { copy.context.requests[task]?.basis?.selectionPolicy = nil }
            #expect(throws: (any Error).self) {
                try scenario.claim.validate(in: copy, model: f.model)
            }
        } else {
            try await f.service.store.update { state in
                switch change {
                case "source": state.components.datasets[dataset]?.revision += 1
                case "device": state.app.devices.removeAll { $0.id == device }
                default:
                    let index = try #require(state.app.chats.firstIndex(where: { $0.id == target }))
                    state.app.chats[index].archivedAt = .now
                }
                state.revise()
            }
            await #expect(throws: (any Error).self) {
                try await scenario.operations.deliverAreaChange(scenario.claim, model: f.model, store: f.service.store)
            }
        }
        let after = await f.service.store.snapshot()
        #expect(after.app.chats.count == before.app.chats.count && after.runs.count == before.runs.count)
        #expect(after.handoffs == nil && after.context.calls.isEmpty && after.components.receipts.isEmpty)
    }

    @Test func replayCannotReplaceCurrentCommandOrCandidate() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let scenario = try await Scenario(f, text: "把工作日历里的例会推迟半小时")
        let state = await f.service.store.snapshot()
        let gateway = scenario.operations
        let claim = scenario.claim
        let proposal = try await gateway.calendarHandoff(claim: claim, in: state, dataset: scenario.dataset)
        let pin = try #require(state.context.requests[claim.run.id])
        try AreaHandoffProposal.checkLocalAction(pin, in: state)
        var foreign = pin
        foreign.selection?.workspaceSources = [proposal.source]
        #expect(throws: (any Error).self) { try AreaHandoffProposal.checkLocalAction(foreign, in: state) }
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
        _ = try await gateway.deliverHandoff(proposal, claim: claim, store: f.service.store)
        await #expect(throws: (any Error).self) {
            _ = try await gateway.deliverHandoff(modified, claim: claim, store: f.service.store)
        }
        let delivered = await f.service.store.snapshot()
        #expect(delivered.handoffs?.records.count == 1)
        #expect(delivered.handoffs?.records.values.first?.proposal == proposal)
    }

    @Test func signedDateIsNotInferredAgainFromAWeekday() throws {
        let row = CalendarHandoffTests().event(day: "2035-03-02", time: "14:00", zone: "America/Los_Angeles")
        let move = try CalendarHandoff(event: row, revision: 1, minutes: 30)
        #expect(move.schedule["date"] == .string("2035-03-02"))
        #expect(move.schedule["time"] == .string("14:30"))
        let nextWeek = CalendarHandoffTests().event(day: "2035-03-09", time: "14:30", zone: "America/Los_Angeles")
        #expect(throws: (any Error).self) { try move.check(operation: "schedule", input: nextWeek) }
    }
}
