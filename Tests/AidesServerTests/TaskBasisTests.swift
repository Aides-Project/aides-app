import AidesCore
import Foundation
import Testing
@testable import AidesServer

private struct TurnFixture {
    let owner = PairedDevice(name: "Fixture")
    let model = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: "local", downloadAvailable: true)
    let coding = Area(name: "Coding", icon: .book, sortOrder: 0)
    let learning = Area(name: "Learning", icon: .book, sortOrder: 1)
    var state = ServerState()

    init() {
        state.workspaceID = UUID()
        state.contextRevision = 0
        state.app.devices = [owner]
        state.app.models = [model]
        state.app.areas = [coding, learning]
        state.app.chats = [Chat(title: "Fixture", role: .task, areaID: coding.id)]
    }

    @discardableResult
    mutating func add(_ text: String, legacy: Bool = false, lookup: Bool = false) throws -> Run {
        let message = Message(text, role: .user)
        state.app.chats[0].messages.append(message)
        let chat = state.app.chats[0]
        let cutoff = state.app.revision
        var task = Run(chatID: chat.id, input: message, modelID: model.id,
                       authority: legacy ? .revision(cutoff: cutoff) : .frozen(cutoff: cutoff))
        task.status = .running
        state.runs.append(task)

        var request = ContextRequest(scope: try state.resolve(chat), deviceID: owner.id, taskID: task.id,
            origin: message.id, modelID: model.id, connectionID: nil, credentialRevision: nil,
            preferenceRevision: 0, cutoff: cutoff)
        request.attemptID = UUID()
        if lookup {
            var grant = TurnSelection(revision: state.contextRevision ?? 0)
            grant.lookup = true
            grant.modelID = model.id
            request.selection = grant
        }
        if !legacy { try request.freeze(work: task, model: model, in: state) }
        state.context.requests[task.id] = request
        state.revise()
        return task
    }

    mutating func complete(_ task: Run, standing: ContextNote? = nil) throws {
        let index = try #require(state.runs.firstIndex { $0.id == task.id })
        state.runs[index].status = .completed
        state.app.chats[0].messages.append(Message("Offline plan", role: .assistant, id: task.id))
        var trace = ContextTrace()
        trace.completedAtRevision = state.app.revision + 1
        if let note = standing {
            trace.restricted = true
            trace.sources = [.init(id: "R1", kind: .instruction, location: .init(note.id, version: note.version), label: "Default")]
        }
        state.context.traces[task.id] = trace
        state.revise()
    }
}

extension ContextScopeTests {
    @Test func legacyRequestsStayConservativeAndDamagedNewRowsCannotDowngrade() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var fixture = TurnFixture()
        let legacy = try fixture.add("old", legacy: true)
        let task = try fixture.add("new")
        // A revision-only pin remains readable. Even before a revision change
        // it cannot prove which capabilities the old host would have offered.
        #expect(throws: StorageError.self) { try fixture.state.validateRequest(legacy, model: fixture.model) }
        try fixture.state.validateRequest(task, model: fixture.model)
        let rows = try fixture.state.workspaceRows()
        let key = "request:" + task.id.uuidString
        let row = try #require(rows[key])
        let object = try JSONSerialization.jsonObject(with: row)
        var payload = try #require(object as? [String: Any])
        #expect(payload["basisVersion"] as? Int == 1)
        let snapshot = String(decoding: try AppJSON.encoder().encode(fixture.state.chatState), as: UTF8.self)
        #expect(!snapshot.contains("basisVersion") && !snapshot.contains("originDigest"))
        var invalid = ServerState()
        payload["basisVersion"] = 99
        let unsupported = try JSONSerialization.data(withJSONObject: payload)
        #expect(throws: StorageError.self) { try invalid.restoreRows([key: unsupported]) }
        payload["basisVersion"] = 1
        payload.removeValue(forKey: "basis")
        let incomplete = try JSONSerialization.data(withJSONObject: payload)
        #expect(throws: StorageError.self) { try invalid.restoreRows([key: incomplete]) }

        _ = try StateStore(directory: root, defaultState: fixture.state)
        let restored = try StateStore<ServerState>.readExisting(directory: root)
        var reopened = try #require(restored)
        try reopened.editContext(0, device: fixture.owner.id)
        #expect(throws: StorageError.self) { try reopened.validateRequest(legacy, model: fixture.model) }
        try reopened.validateRequest(task, model: fixture.model)
        reopened.workspaceID = UUID()
        #expect(throws: StorageError.self) { try reopened.validateRequest(task, model: fixture.model) }

        let damaged = root.appending(path: "damaged")
        fixture.state.context.requests[task.id]?.basis = nil
        _ = try StateStore(directory: damaged, defaultState: fixture.state)
        for _ in 0..<2 {
            #expect(throws: StorageError.self) { _ = try StateStore(directory: damaged, defaultState: ServerState()) }
        }
    }

    @Test func projectAdoptionAndChangedSelectionCannotExpandAnAcceptedTask() throws {
        var f = TurnFixture()
        let project = Project(name: "Legacy")
        f.state.app.projects = [project]
        f.state.app.chats = [Chat(title: "Legacy", role: .task, projectID: project.id)]
        let task = try f.add("Check the project")
        var changed = f.state
        changed.context.requests[task.id]?.selection = TurnSelection(revision: 0)
        #expect(throws: StorageError.self) { try changed.validateRequest(task, model: f.model) }
        f.state.app.projects[0].areaID = f.coding.id
        #expect(throws: StorageError.self) { try f.state.validateRequest(task, model: f.model) }
    }

    @Test func completingAnOrdinaryTurnDoesNotCaptureAMemory() throws {
        var f = TurnFixture()
        f.state.refinementModelID = f.model.id
        let task = try f.add("Remember to keep offline support.")
        try f.complete(task)
        #expect(f.state.memorySettings.notes.isEmpty && f.state.context.summaries.isEmpty)
    }
}

extension ChatContextPreparationTests {
    @Test func losingAStandingInstructionDoesNotEraseSavedChatText() throws {
        var f = TurnFixture()
        let rule = ContextNote(scope: .area(f.coding.id), type: .instruction, value: "Keep answers short")
        try f.state.editMemory(.init(0, .save(rule)), device: f.owner.id)
        let standing = try #require(f.state.context.notes[rule.id])
        let first = try f.add("Draft a plan")
        try f.complete(first, standing: standing)
        try f.state.editMemory(.init(1, .save(.init(scope: .area(f.learning.id), value: "Other"))), device: f.owner.id)
        let next = try f.add("What was the plan?")
        f.state.app.chats[0].messages.append(Message("Future", role: .user))
        let context = try ChatContextPreparation.prepare(work: next, model: f.model, snapshot: f.state)
        #expect(context.history.map(\.text) == ["Draft a plan", "Offline plan"])
        let pin = try #require(f.state.context.requests[next.id])
        #expect(pin.basis?.allows(standing) == true)
        let chat = f.state.app.chats[0]
        let cutoff = try #require(chat.messages.firstIndex { $0.id == pin.origin })
        let turns = f.state.savedChatTurns(in: chat, device: pin.deviceID, through: pin.historyEnd, before: cutoff)
        #expect(turns.map(\.user.id) == [first.inputMessageID])
        #expect(turns.map(\.reply.id) == [first.id])
        var expired = f.state
        expired.context.notes[rule.id]?.expires = .distantPast
        let expiredRule = try #require(expired.context.notes[rule.id])
        #expect(pin.basis?.allows(expiredRule) == false)
        let afterExpiry = try ChatContextPreparation.prepare(work: next, model: f.model, snapshot: expired)
        #expect(afterExpiry.history.map(\.text) == ["Draft a plan", "Offline plan"])
        try f.state.editMemory(.init(2, .forget(rule.id)), device: f.owner.id)
        try f.state.editMemory(.init(3, .save(rule)), device: f.owner.id)
        let recreated = try #require(f.state.context.notes[rule.id])
        #expect(recreated.id == standing.id && recreated.version == standing.version)
        #expect(recreated.generation != standing.generation)
        #expect(pin.basis?.allows(recreated) == false)
        let afterReplacement = try ChatContextPreparation.prepare(work: next, model: f.model, snapshot: f.state)
        #expect(afterReplacement.history.map(\.text) == ["Draft a plan", "Offline plan"])
    }
}

extension ComponentTests {
    @Test func recreatedOrReenabledSourcesCannotReviveOldAuthority() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ComponentRegistry(workspace: root)
        var f = TurnFixture()
        let package = try LocalImport(at: Self.library)
        try registry.install(package, state: &f.state)
        let proposal = ComponentBinding(area: f.coding.id, component: try #require(f.state.installed?.keys.first), kind: .connector, entry: "documents")
        try f.state.bind(proposal)
        let installed = try #require(f.state.installed?.values.first)
        let original = try #require(f.state.bindings?.first)
        let doc = LibraryDocument(binding: original.id, name: "Private.md", digest: "digest", version: 1)
        f.state.documents = [doc] // No file exists. Freezing the directory must not try to open it.
        var generic = f
        let plain = try generic.add("Check")
        let ordinary = try #require(generic.state.context.requests[plain.id]?.basis)
        #expect(ordinary.defaultTools && ordinary.allows(doc))
        #expect(Set(ordinary.documents.keys) == [doc.id.uuidString])
        let nameAlone = try generic.add("Open Private.md")
        #expect(generic.state.context.requests[nameAlone.id]?.basis?.documents == ordinary.documents)
        let task = try f.add("Check the library", lookup: true)
        let basis = try #require(f.state.context.requests[task.id]?.basis)
        #expect(basis.allows(original, package: installed))
        #expect(basis.allows(doc))
        #expect(!basis.allows(LibraryDocument(id: doc.id, binding: doc.binding, name: doc.name, digest: doc.digest, version: doc.version)))
        #expect(!basis.allows(LibraryDocument(binding: doc.binding, name: "Added.md", digest: "new", version: 1)))
        var ambiguous = f
        let sibling = LibraryDocument(binding: doc.binding, name: "PRIVATE.md", digest: "new", version: 1)
        ambiguous.state.documents?.append(sibling)
        let requested = try ambiguous.add("Open Private.md")
        let both = try #require(ambiguous.state.context.requests[requested.id]?.basis)
        #expect(Set(both.documents.keys) == [doc.id.uuidString, sibling.id.uuidString])
        #expect(both.allows(doc) && both.allows(sibling))
        #expect(!ordinary.allows(sibling))
        let unique = try f.add("Open Private.md", lookup: true)
        #expect(f.state.context.requests[unique.id]?.basis?.allows(doc) == true)
        var off = original
        off.enabled = false
        try f.state.bind(off)
        var enabled = try #require(f.state.bindings?.first)
        enabled.enabled = true
        try f.state.bind(enabled)
        let rebound = try #require(f.state.bindings?.first)
        #expect(!basis.allows(rebound, package: installed))
        #expect(!ordinary.allows(rebound, package: installed))
        f.state.bindings = []
        try f.state.bind(proposal)
        let recreated = try #require(f.state.bindings?.first)
        #expect(original.version == recreated.version && original.id == recreated.id)
        #expect(!basis.allows(recreated, package: installed))
        try registry.install(package, state: &f.state)
        let updated = try #require(f.state.installed?.values.first { $0.storageKey != installed.storageKey })
        #expect(!basis.allows(original, package: updated))
    }
}
