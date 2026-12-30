import AidesCore
import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import struct Vapor.Abort

/// Real selection, queue and dispatch validation in a temporary workspace.
/// No provider calls. Simulate clock passage by moving only the expiry.
struct PickedFactAdmissionTests {
    private struct Picks: Sendable {
        let model: ModelProfile
        let first: UUID
        let second: UUID
        let instruction: UUID

        func input(_ state: ServerState, ids: [UUID], lookup: Bool = false) throws -> NewMessage {
            let route = try #require(ChatModelRoute(model, in: state.app))
            var choice = TurnSelection(revision: try #require(state.contextRevision))
            choice.modelID = route.modelID
            choice.connectionID = route.connectionID
            choice.credentialRevision = route.credentialRevision
            choice.preferenceRevision = state.app.settings.preferenceRevision
            choice.approved = ids
            choice.lookup = lookup
            return NewMessage(text: "Draft an invitation.", modelID: model.id, approveCloud: true,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice, expectedRoute: route,
                requestID: UUID())
        }
    }

    private func prepare(_ f: OperationFixture) async throws -> Picks {
        let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
        let model = ModelProfile(name: "Test", kind: .openAI, endpoint: "", model: "fixture",
                                 hasCredential: true, connectionID: connection.id)
        let picks = try await f.service.store.update { state -> Picks in
            state.app.models.append(model)
            state.app.cloudConnections = [connection]
            let scope = ContextScope.project(f.project.id)
            let first = ContextNote(scope: scope, topic: "Paper", value: "Paper QV17")
            let second = ContextNote(scope: scope, type: .decision, topic: "Ink", value: "Ink DL28")
            let instruction = ContextNote(scope: scope, type: .instruction, value: "Use heading BG19.")
            let extra = ContextNote(scope: scope, topic: "Border", value: "Omitted SV86")
            for var note in [first, second, instruction, extra] {
                note.eligible = true
                try state.editMemory(.init(state.memorySettings.revision, .save(note)), device: f.owner)
            }
            return Picks(model: model, first: first.id, second: second.id, instruction: instruction.id)
        }
        let state = await f.service.store.snapshot()
        let key = try state.keyFiles(for: connection).id(for: model)
        try f.service.host.saveAPIKey("synthetic-only", for: key)
        _ = try await f.service.selectChatModel(model.id, in: f.chat.id, deviceID: f.peer)
        return picks
    }

    enum Loss: CaseIterable, Sendable {
        case expired, withdrawn, localOnly, moved, replaced
    }

    @Test(arguments: Loss.allCases, [false, true])
    func admissionCannotSilentlyDropAChosenNote(_ loss: Loss, _ mixed: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let picks = try await prepare(f)
        let store = f.service.store
        let initial = await store.snapshot()
        let ids = mixed ? [picks.first, picks.instruction, picks.second] : [picks.second]
        let selection = try #require(try picks.input(initial, ids: ids).selection)
        try initial.validateSelection(selection, chat: f.chat, model: picks.model)
        try await store.update { state in
            var note = try #require(state.context.notes[picks.second])
            let revision = state.memorySettings.revision
            switch loss {
            case .expired:
                state.context.notes[picks.second]?.expires = .distantPast
                state.revise()
            case .withdrawn:
                try state.editMemory(.init(revision, .forget(picks.second)), device: f.owner)
            case .localOnly:
                note.eligible = false
                try state.editMemory(.init(revision, .save(note)), device: f.owner)
            case .moved:
                let other = Area(name: "Elsewhere", icon: .book, sortOrder: 1)
                state.app.areas.append(other)
                note.scope = .area(other.id)
                try state.editMemory(.init(revision, .save(note)), device: f.owner)
            case .replaced:
                var newer = ContextNote(scope: note.scope, type: note.type, topic: note.topic, value: "Ink HM67")
                newer.eligible = true
                try state.editMemory(.init(revision, .save(newer)), device: f.owner)
            }
        }
        // A current revision isolates the per-ID check from a stale form.
        let before = await store.snapshot()
        if loss == .expired { #expect(initial.contextRevision == before.contextRevision) }
        let input = try picks.input(before, ids: ids)
        do {
            _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
            Issue.record("A stale note was silently dropped")
        } catch let abort as Abort {
            #expect(abort.status.code == 409 && abort.reason == "Context changed. Review this selection again.")
        }
        let live = await store.snapshot()
        let stored = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        for state in [live, stored] {
            #expect(state.runs.isEmpty && state.context.requests.isEmpty && state.context.calls.isEmpty)
            #expect(state.app.chats.first?.messages.isEmpty == true)
            #expect(state.app.revision == before.app.revision)
        }
    }

    @Test(arguments: [false, true])
    func dispatchRequiresTheWholeFrozenSelection(_ components: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let picks = try await prepare(f)
        let store = f.service.store
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let ids = [picks.first, picks.second, picks.instruction]
        var approved = ids
        if components {
            let others = try await store.update { state -> [UUID] in
                let area = try #require(f.project.areaID)
                try registry.install(LocalImport(at: ComponentTests.library), state: &state)
                let key = try #require(state.installed?.keys.first)
                state.components.areaMembers = [area: [key]]
                var binder = ComponentBinding(area: area, component: key, kind: .connector, entry: "documents")
                var method = ComponentBinding(area: area, component: key, kind: .skill, entry: "review-spec")
                binder.eligible = true
                method.eligible = true
                try state.bind(binder)
                try state.bind(method)
                let bytes = Data("Optional document NS93".utf8)
                let doc = LibraryDocument(binding: binder.id, name: "Offer.md", digest: LocalImport.digest(bytes), version: 1)
                try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
                try bytes.write(to: registry.file(doc.id))
                state.documents = [doc]
                state.revise()
                return [binder.id, method.id, doc.id]
            }
            approved += others
        }
        let input = try picks.input(await store.snapshot(), ids: approved, lookup: components)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let state = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let pin = try #require(state.context.requests[claim.run.id])
        let basis = try #require(pin.basis)
        #expect(Set(basis.notes.keys) == Set(ids.map(\.uuidString)))
        let base = try ChatContextPreparation.prepare(work: claim.run, model: picks.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                         model: picks.model, registry: registry, base: base)
        let plan = try turn.plan(.reply, model: picks.model)
        let text = try plan.input.reviewableText()
        #expect(text.contains("QV17") && text.contains("DL28") && text.contains("BG19"))
        #expect(!text.contains("SV86") && !text.contains("NS93"))
        #expect(Set(plan.trace.sources.map(\.location.id)) == Set(ids))
        let policy = DispatchPolicy(claim: claim, model: picks.model, plan: plan, registry: registry)
        try policy.validate(state)
        var expired = state
        expired.context.notes[picks.second]?.expires = .distantPast
        #expect(throws: ApprovalExpired.self) { try policy.validate(expired) }
        // This fresh candidate uses the same selection and cutoff. A clock
        // change after validation must not create a smaller frozen grant.
        var candidate = ContextRequest(scope: pin.scope, deviceID: pin.deviceID,
            taskID: pin.taskID, origin: pin.origin, modelID: pin.modelID, connectionID: pin.connectionID,
            credentialRevision: pin.credentialRevision, preferenceRevision: pin.preferenceRevision,
            cutoff: pin.cutoff, selection: pin.selection)
        do {
            try candidate.freeze(work: claim.run, model: picks.model, in: expired)
            Issue.record("An expired grant made it through freeze")
        } catch let abort as Abort {
            #expect(abort.status.code == 409 && candidate.basis == nil)
        }
        let latest = fixedState(expired)
        await #expect(throws: StorageError.self) {
            try await TurnSession(pin, latest: latest, work: claim.run, model: picks.model, registry: registry, base: base)
        }
        #expect(expired.context.calls.isEmpty)
    }
}
