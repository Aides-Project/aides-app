import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct WorkspaceBasisAreaReadTests {
    private struct Fixture {
        let device = PairedDevice(name: "Synthetic")
        let area = Area(name: "Finance", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Home", role: .task)
        let workspace = UUID()
        let gateway = OperationGateway(registry: .init(workspace: FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString)))
        var state = ServerState()

        init() {
            state.workspaceID = workspace
            state.contextRevision = 0
            state.app.devices = [device]
            state.app.areas = [area]
            state.app.chats = [chat]
            for label in ["unsubmitted train receipt", "unsubmitted hotel receipt"] {
                let note = ContextNote(scope: .area(area.id), topic: "Expenses", value: label)
                state.context.notes[note.id] = note
            }
        }

        func search(for pin: ContextRequest? = nil) async throws -> [WorkspaceSource] {
            let draft = OptionsRequest(chat)
            let input = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: "unsubmitted", kind: .memory)
            let caller = pin.map { WorkspaceCaller.run($0) } ?? .page(device: device.id, draft: draft)
            let result = try await gateway.searchWorkspace(input, caller: caller, in: state)
            return result.hits.map(\.source)
        }

        mutating func run(selecting source: WorkspaceSource? = nil, lookup: Bool = false, messageOnly: Bool = false) throws -> ContextRequest {
            let model = ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "fixture")
            state.app.models = [model]
            let message = Message("Find expenses for this trip", role: .user)
            state.app.chats[0].messages.append(message)
            var task = Run(chatID: chat.id, input: message, modelID: model.id, authority: .frozen(cutoff: 0))
            task.status = .running
            state.runs = [task]
            var pin = ContextRequest(scope: try state.resolve(chat), deviceID: device.id, taskID: task.id,
                origin: message.id, modelID: model.id, connectionID: nil, credentialRevision: nil,
                preferenceRevision: 0, cutoff: 0)
            if source != nil || lookup || messageOnly {
                var choice = TurnSelection(revision: 0)
                choice.modelID = model.id
                choice.lookup = lookup
                if messageOnly { choice.messageOnly = true; choice.preferenceRevision = 0 }
                choice.workspaceSources = source.map { [$0] }
                try state.validateSelection(choice, chat: chat, model: model)
                pin.selection = choice
            }
            pin.attemptID = UUID()
            try pin.freeze(work: task, model: model, in: state)
            state.context.requests[task.id] = pin
            return pin
        }

        func plan(_ pin: ContextRequest) -> PlanDependencies {
            PlanDependencies(local: true, scopeRevision: pin.scope.revision, taskID: pin.taskID, attemptID: pin.attemptID)
        }
    }

    @Test(arguments: [false, true])
    func ordinaryDiscoveryUsesTheFrozenAreaWhetherOrNotOneSourceWasPicked(_ selected: Bool) async throws {
        var f = Fixture()
        let page = try await f.search()
        try #require(page.count == 2)
        #expect(page.allSatisfy { $0.area == f.area.id && $0.area != f.chat.areaID })
        let pin = try f.run(selecting: selected ? page[0] : nil)
        #expect(pin.basis?.defaultTools == true)
        #expect((pin.selection?.workspaceSources ?? []) == (selected ? [page[0]] : []))
        let matches = try await f.search(for: pin)
        #expect(Set(matches) == Set(page))
        for source in matches {
            let body = try await f.gateway.readWorkspace(source, caller: .run(pin), in: f.state)
            #expect(body == f.state.context.notes[source.id]?.value)
            var used = f.plan(pin)
            used.lookup = [.workspace(source)]
            try used.validate(pin, state: f.state, registry: f.gateway.registry)
            var revoked = f.state
            revoked.context.notes[source.id]?.status = .superseded
            await #expect(throws: (any Error).self) {
                try await f.gateway.readWorkspace(source, caller: .run(pin), in: revoked)
            }
            #expect(throws: (any Error).self) {
                try used.validate(pin, state: revoked, registry: f.gateway.registry)
            }
        }
    }

    @Test func pageSignaturesCannotEnableDiscoveryForAnIsolatedTurn() async throws {
        var f = Fixture()
        let page = try await f.search()
        try #require(page.count == 2)
        let pin = try f.run(messageOnly: true)
        await #expect(throws: (any Error).self) { try await f.search(for: pin) }
        for source in page {
            await #expect(throws: (any Error).self) {
                try await f.gateway.readWorkspace(source, caller: .run(pin), in: f.state)
            }
            var widened = f.plan(pin)
            widened.lookup = [.workspace(source)]
            #expect(throws: (any Error).self) {
                try widened.validate(pin, state: f.state, registry: f.gateway.registry)
            }
        }
    }

    @Test func fittingKeepsOnlyVisibleCitationsButRechecksEveryConsultedDependency() async throws {
        var f = Fixture()
        let sources = try await f.search()
        try #require(sources.count == 2)
        let visible = sources[0], trimmed = sources[1]
        let pin = try f.run(selecting: visible, lookup: true)
        let discovered = try await f.search(for: pin)
        #expect(Set(discovered) == Set(sources))
        let value = try await f.gateway.readWorkspace(visible, caller: .run(pin), in: f.state)
        var plan = f.plan(pin)
        plan.mandatory = [.workspace(visible)]
        plan.lookup = [.workspace(trimmed)]
        plan.blocks = ["R1": [.workspace(visible)], "R2": [.workspace(trimmed)]]
        var trace = ContextTrace()
        trace.sources = [
            .init(id: "R1", kind: .reference, location: visible.location, label: "Expense"),
            .init(id: "R2", kind: .reference, location: trimmed.location, label: "Expense")
        ]
        let empty = ModelContext(applicationInstructions: "", currentMessage: .init(role: .user, text: "Trip"))
        let fitted = empty.including([.init(.reference, citation: "R1", label: "Expense", text: value)],
                                     localOnly: true, removalOrder: [])
        #expect(!plan.keepsReference(in: empty))
        #expect(plan.keepsReference(in: fitted))
        try plan.fit(fitted, trace: &trace)
        #expect(trace.sources.map(\.location) == [visible.location])
        #expect(trace.restricted && trace.localReplayRevision == nil)
        #expect(plan.blocks["R2"] == nil && plan.uses.contains(.workspace(trimmed)))
        try plan.validate(pin, state: f.state, registry: f.gateway.registry)
        f.state.context.notes[trimmed.id]?.generation = UUID()
        #expect(throws: (any Error).self) {
            try plan.validate(pin, state: f.state, registry: f.gateway.registry, verifyFiles: false)
        }
        plan.lookup.removeAll()
        try plan.validate(pin, state: f.state, registry: f.gateway.registry)
        f.state.context.notes[visible.id]?.status = .superseded
        #expect(throws: (any Error).self) { try plan.validate(pin, state: f.state, registry: f.gateway.registry) }
    }

    @Test func checkpointBindsExactLocatorsWithoutPersistingQueryContentOrHandle() async throws {
        var f = Fixture()
        var pin = try f.run(lookup: true)
        let sources = try await f.search(for: pin)
        let source = try #require(sources.first)
        let body = try await f.gateway.readWorkspace(source, caller: .run(pin), in: f.state)
        let query = "unsubmitted"
        let handle = "w112233445566"
        let op = Lookup(op: .search_workspace, handle: nil, query: query, filter: nil)
        let open = Lookup(op: .read_workspace, handle: handle, query: nil, filter: nil)
        let point = VerifiedEvidence.Point(source.location, body)
        let reads = [
            VerifiedEvidence.Read(operation: op.op, target: nil, fingerprint: try VerifiedEvidence.Read.key(op, target: nil),
                                  outcome: .hit, points: [point]),
            VerifiedEvidence.Read(operation: open.op, target: source.location, fingerprint: try VerifiedEvidence.Read.key(open, target: source.location),
                                  outcome: .hit, points: [point])
        ]
        let evidence = try VerifiedEvidence(pin, consulted: [.workspace(source)], operations: reads)
        let data = try AppJSON.encoder().encode(evidence)
        let json = String(decoding: data, as: UTF8.self)
        #expect(!json.contains(query) && !json.contains(body) && !json.contains(handle))
        let restored = try AppJSON.decoder().decode(VerifiedEvidence.self, from: data)
        pin.attemptID = UUID()
        f.state.context.requests[pin.taskID] = pin
        let access = try TurnAccess(pin, state: f.state, registry: f.gateway.registry, local: true)
        let record = try restored.checked(for: pin)
        let uses = try Set(record.dependencies.map { try $0.resolve(in: access) })
        #expect(uses == [.workspace(source)])
        try access.validate(uses, verifyFiles: false, in: f.state)
        #expect(throws: (any Error).self) { try access.validate(uses, verifyFiles: false) }
        f.state.context.notes[source.id]?.value = "Edited without incrementing the version"
        #expect(throws: (any Error).self) { try access.validate(uses, verifyFiles: false, in: f.state) }
        #expect(throws: (any Error).self) { try VerifiedEvidence(pin, consulted: [], operations: reads) }
        pin.basis?.workspaceRead = nil
        #expect(throws: (any Error).self) { try restored.checked(for: pin) }
        #expect(throws: (any Error).self) { try VerifiedEvidence(pin, consulted: [.workspace(source)], operations: reads) }
    }

    @Test func laterGrantsAndNewAttemptsCannotBroadenOrReuseAnEarlierPlan() async throws {
        var f = Fixture()
        var pin = try f.run(lookup: true)
        let before = try await f.search(for: pin)
        let source = try #require(before.first)
        let later = ContextNote(scope: .area(f.area.id), value: "unsubmitted new item")
        f.state.context.notes[later.id] = later
        let after = try await f.search()
        let newer = try #require(after.first(where: { $0.id == later.id }))
        let frozen = try await f.search(for: pin)
        #expect(Set(frozen) == Set(before))
        var plan = f.plan(pin)
        for denied in [source.unsigned, newer] {
            plan.lookup = [.workspace(denied)]
            #expect(throws: (any Error).self) { try plan.validate(pin, state: f.state, registry: f.gateway.registry) }
        }
        plan.lookup = [.workspace(source)]
        try plan.validate(pin, state: f.state, registry: f.gateway.registry)
        pin.attemptID = UUID()
        f.state.context.requests[pin.taskID] = pin
        #expect(throws: (any Error).self) { try plan.validate(pin, state: f.state, registry: f.gateway.registry) }
        plan.attemptID = pin.attemptID
        try plan.validate(pin, state: f.state, registry: f.gateway.registry)
        f.state.app.devices.removeAll()
        #expect(throws: (any Error).self) { try plan.validate(pin, state: f.state, registry: f.gateway.registry) }
    }

    @Test func fullyTrimmedLookupStillBlocksHistoryReplayAndAutomaticSummaries() async throws {
        var f = Fixture()
        let pin = try f.run(lookup: true)
        let sources = try await f.search(for: pin)
        let source = try #require(sources.first)
        var dependencies = f.plan(pin)
        dependencies.lookup = [.workspace(source)]
        dependencies.blocks = ["R1": [.workspace(source)]]
        var trace = ContextTrace()
        trace.sources = [.init(id: "R1", kind: .reference, location: source.location, label: "Expense")]
        let empty = ModelContext(applicationInstructions: "", currentMessage: .init(role: .user, text: "Trip"))
        try dependencies.fit(empty, trace: &trace)
        #expect(trace.sources.isEmpty && trace.restricted && trace.localReplayRevision == nil)
        #expect(dependencies.uses == [.workspace(source)])
        try dependencies.validate(pin, state: f.state, registry: f.gateway.registry)
        trace.completedAtRevision = 0
        f.state.context.traces[pin.taskID] = trace
        f.state.runs[0].status = .completed
        let prior = f.state.runs[0]
        let next = ContextRequest(scope: pin.scope, deviceID: pin.deviceID, taskID: UUID(), origin: UUID(),
            modelID: pin.modelID, connectionID: nil, credentialRevision: nil, preferenceRevision: 0, cutoff: 1)
        #expect(!f.state.canReplay(prior, for: next, local: true))
        #expect(f.state.context.summaries[prior.id] == nil)
        f.state.context.traces[prior.id]?.restricted = false
        #expect(f.state.canReplay(prior, for: next, local: true))
    }
}
