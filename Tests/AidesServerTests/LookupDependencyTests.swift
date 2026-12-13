import AidesCore
import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

/// Records the order of actual document opens, including revalidation on a cache hit.
private final class ReadAudit: DocumentReading {
    let registry: ComponentRegistry
    private let reads = Mutex<[UUID]>([])

    init(_ registry: ComponentRegistry) { self.registry = registry }
    var opened: [UUID] { reads.withLock { $0 } }
    func passages(_ doc: LibraryDocument) throws -> [Passage] {
        reads.withLock { $0.append(doc.id) }
        return try registry.passages(doc)
    }
    func verified(_ doc: LibraryDocument) throws -> Data {
        reads.withLock { $0.append(doc.id) }
        return try registry.verified(doc)
    }
    func indexURL(_ doc: LibraryDocument) -> URL { registry.indexURL(doc) }
}

private struct LookupFixture {
    var state = ServerState()
    let audit: ReadAudit
    let pin: ContextRequest
    let work: WorkItem
    let first: LibraryDocument
    let missing: LibraryDocument
    let model = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
    var registry: ComponentRegistry { audit.registry }

    init(_ root: URL, question: String = "Review the fixture", required: Bool = false,
         note: ContextNote? = nil, selected: Message? = nil) throws {
        let registry = ComponentRegistry(workspace: root)
        audit = ReadAudit(registry)
        let owner = PairedDevice(name: "Fixture")
        let area = Area(name: "Coding", icon: .book, sortOrder: 0)
        state.workspaceID = UUID()
        state.contextRevision = 0
        state.app.devices = [owner]
        state.app.areas = [area]
        state.app.models = [model]
        try registry.install(LocalImport(at: ComponentTests.library), state: &state)
        let connector = ComponentBinding(area: area.id, component: "library", kind: .connector, entry: "documents")
        try state.bind(connector)
        var method = ComponentBinding(area: area.id, component: "library", kind: .skill, entry: "review-spec")
        method.manual = true
        try state.bind(method)
        let bytes = Data("Offline evidence".utf8)
        first = LibraryDocument(binding: connector.id, name: "Standard.md", digest: LocalImport.digest(bytes), version: 1)
        missing = LibraryDocument(binding: connector.id, name: "Broken.md", digest: "missing", version: 1)
        try LocalImport.makeDirectory(registry.file(first.id).deletingLastPathComponent())
        try bytes.write(to: registry.file(first.id))
        state.documents = [first, missing]
        if let note { try state.editMemory(.init(0, .save(note)), device: owner.id) }
        let user = Message(question, role: .user)
        var chat = Chat(title: "Review", role: .task, areaID: area.id)
        if let selected { chat.messages = [selected, Message("Prior answer", role: .assistant)] }
        chat.messages.append(user)
        state.app.chats = [chat]
        var task = WorkItem(title: "Test", instruction: user.text, chatID: chat.id, modelID: model.id, kind: .chat)
        task.status = .running
        work = task
        state.app.tasks = [task]
        state.replyMessages[task.id] = user.id
        var request = ContextRequest(scope: try state.resolve(chat), deviceID: owner.id, taskID: task.id, origin: user.id,
            modelID: model.id, connectionID: nil, credentialRevision: nil, preferenceRevision: 0, cutoff: state.app.revision)
        if required || selected != nil {
            var selection = TurnSelection(revision: 0)
            selection.modelID = model.id
            selection.documents = required ? [missing.id] : []
            selection.reference = selected?.id
            request.selection = selection
        }
        request.attemptID = UUID()
        try request.freeze(work: task, model: model, in: state)
        pin = request
        state.context.requests[task.id] = request
    }

    func session() async throws -> TurnSession {
        let input = try ChatContextPreparation.prepare(work: work, model: model, snapshot: state)
        return try await TurnSession(pin, latest: fixedState(state), work: work, model: model, registry: registry, base: input, reader: audit)
    }
}

extension LookupTests {
    @Test func directoryUsesMetadataOnlyAndCachedHitsCannotSurviveRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        let late = LibraryDocument(binding: f.first.binding, name: "Late.md", digest: "late", version: 1)
        f.state.documents?.append(late)
        var session = try await f.session()
        let directory = try session.plan(.lookup, model: f.model)
        let text = try #require(directory.input.blocks.first?.text)
        #expect(text.contains("Broken.md") && !text.contains("Late.md") && !text.contains("load_skill"))
        try directory.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        #expect(f.audit.opened.isEmpty)
        let search = #"{"requests":[{"op":"search_resources","handle":"r1","query":"Offline"}]}"#
        #expect(try await session.consume(search, latest: fixedState(f.state)))
        #expect(f.audit.opened == [f.first.id])
        let lookup = try session.plan(.lookup, model: f.model)
        try lookup.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        #expect(lookup.dependencies.uses.contains(.document(f.first.id, 1, .excerpt)))
        #expect(lookup.dependencies.uses.contains(.document(f.missing.id, 1, .directory)))
        #expect(!lookup.dependencies.uses.contains(.document(f.missing.id, 1, .excerpt)))
        var final = try session.plan(.reply, model: f.model)
        #expect(try final.trimOptional())
        #expect(final.trace.sources.isEmpty && final.trace.restricted)
        #expect(final.dependencies.uses.contains(.document(f.first.id, 1, .excerpt)))
        let read = #"{"requests":[{"op":"read_resource","handle":"p1"}]}"#
        var stale = f.state
        stale.context.requests[f.work.id]?.attemptID = UUID()
        await #expect(throws: StorageError.self) { try await session.consume(read, latest: fixedState(stale)) }
        let replacement = try #require(stale.context.requests[f.work.id])
        #expect(throws: StorageError.self) { try final.dependencies.validate(replacement, state: stale, registry: f.registry) }
        var revoked = f.state
        revoked.bindings?.removeAll { $0.id == f.first.binding }
        await #expect(throws: StorageError.self) { try await session.consume(read, latest: fixedState(revoked)) }
        await #expect(throws: StorageError.self) { try await session.fallback(latest: fixedState(revoked)) }
        #expect(throws: StorageError.self) { try final.dependencies.validate(f.pin, state: revoked, registry: f.registry) }
        #expect(f.audit.opened == [f.first.id])
        try Data("tampered".utf8).write(to: f.registry.file(f.first.id))
        await #expect(throws: StorageError.self) { try await session.consume(read, latest: fixedState(f.state)) }
        #expect(f.audit.opened == [f.first.id, f.first.id])
        #expect(throws: StorageError.self) { try final.dependencies.validate(f.pin, state: f.state, registry: f.registry) }
        try directory.dependencies.validate(f.pin, state: f.state, registry: f.registry)
    }

    @Test func onlyBrokenOptionalFirstReadCanBeSkipped() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let optional = try LookupFixture(root.appending(path: "a"), question: "Review Broken")
        var session = try await optional.session()
        #expect(optional.audit.opened == [optional.missing.id])
        #expect(session.omissions.contains("An optional document was unreadable."))
        let plan = try session.plan(.lookup, model: optional.model)
        try plan.dependencies.validate(optional.pin, state: optional.state, registry: optional.registry)
        let required = try LookupFixture(root.appending(path: "b"), required: true)
        await #expect(throws: StorageError.self) { try await required.session() }
        #expect(required.audit.opened == [required.missing.id])
        let greeting = try LookupFixture(root.appending(path: "c"), question: "Hello")
        var turn = try await greeting.session()
        #expect(!turn.needsLookup)
        let reply = try turn.plan(.reply, model: greeting.model)
        #expect(reply.dependencies.uses.isEmpty && !reply.trace.restricted)
        #expect(greeting.audit.opened.isEmpty)
    }

    @Test func selectedRecentMessageIsNotRepeatedPlannedOrSilentlyTrimmed() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let selected = Message("ONLY-THIS-REFERENCE", role: .user)
        let f = try LookupFixture(root, selected: selected)
        var session = try await f.session()
        let lookup = try session.plan(.lookup, model: f.model)
        #expect(lookup.input.history.isEmpty)
        let planningText = try lookup.input.reviewableText()
        #expect(!planningText.contains(selected.text))
        var final = try session.plan(.reply, model: f.model)
        let answerText = try final.input.reviewableText()
        #expect(answerText.components(separatedBy: selected.text).count == 2)
        #expect(try !final.trimOptional())
        #expect(final.input.history.count == 2)
        #expect(final.trace.restricted && final.trace.localReplayRevision == nil)
        var changed = f.state
        changed.app.chats[0].messages[0] = Message("Replacement", role: .user, id: selected.id)
        #expect(throws: StorageError.self) { try final.dependencies.validate(f.pin, state: changed, registry: f.registry) }
    }

    @Test func trimmingUnusedMemoryRemovesOnlyItsDependencyAndRestriction() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let note = ContextNote(scope: .global, value: "hello example")
        var f = try LookupFixture(root, question: "hello", note: note)
        var turn = try await f.session()
        #expect(turn.catalog.resources.isEmpty && turn.catalog.skills.isEmpty)
        var reply = try turn.plan(.reply, model: f.model)
        #expect(reply.trace.restricted && reply.trace.sources.count == 1)
        f.state.context.notes[note.id] = nil
        #expect(throws: StorageError.self) { try reply.dependencies.validate(f.pin, state: f.state, registry: f.registry) }
        #expect(try reply.trimOptional())
        #expect(reply.trace.sources.isEmpty && !reply.trace.restricted)
        #expect(reply.dependencies.uses.isEmpty)
        try reply.dependencies.validate(f.pin, state: f.state, registry: f.registry)
    }

    @Test func citationChecksOriginalBindingEvenAfterReenable() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        var turn = try await f.session()
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.consume(#"{"requests":[{"op":"search_resources","handle":"r1","query":"Offline"}]}"#, latest: fixedState(f.state))
        let plan = try turn.plan(.reply, model: f.model)
        f.state.context.traces[f.work.id] = plan.trace
        f.state.app.tasks[0].status = .completed
        let source = try f.state.citation(f.work.id, key: "R1", registry: f.registry)
        #expect(try source.read(using: f.registry) == "Offline evidence")
        var binding = try #require(f.state.bindings?.first)
        binding.enabled = false
        try f.state.bind(binding)
        binding = try #require(f.state.bindings?.last)
        binding.enabled = true
        try f.state.bind(binding)
        #expect(throws: StorageError.self) { try f.state.citation(f.work.id, key: "R1", registry: f.registry) }
    }

    @Test func reopenedRecordEvidenceUsesTheVerifiedDocumentWithoutRetainingTheQuery() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root)
        let data = Data("topic,level\nprivate,5\nother,2\nprivate,7".utf8)
        let doc = LibraryDocument(binding: f.first.binding, name: "A.csv", digest: LocalImport.digest(data), version: 1)
        try data.write(to: f.registry.file(doc.id))
        let binding = try #require(f.state.bindings?.first)
        let source = TurnCatalog.Resource(binding: binding, document: doc, handle: "r1")
        let result = try source.query(.init(operation: .count, field: "topic", equals: "private"), using: f.audit)
        #expect(!result.location.position.contains("private"))
        #expect(result.text == "2")
        #expect(try source.evidence(at: result.location, using: f.audit) == result.text)
        try Data("broken".utf8).write(to: f.registry.file(doc.id))
        #expect(throws: StorageError.self) { try source.evidence(at: result.location, using: f.audit) }
    }
}

extension ComponentTests {
    @Test func nestedSupplementMustMatchAnInstalledPathAndStayLocal() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "fixture")
        try LocalImport.makeDirectory(root)
        try FileManager.default.copyItem(at: Self.library, to: folder)
        let nested = folder.appending(path: "skills/review-spec/references/extra")
        try LocalImport.makeDirectory(nested)
        try Data("Nested guidance".utf8).write(to: nested.appending(path: "checklist.md"))
        let registry = ComponentRegistry(workspace: root)
        var state = ServerState()
        try registry.install(LocalImport(at: folder), state: &state)
        let package = try #require(state.installed?["library"])
        let entry = try #require(package.manifest.skills?.first)
        let binding = ComponentBinding(area: UUID(), component: "library", kind: .skill, entry: entry.id)
        let method = BoundSkill(binding: binding, package: package, entry: entry, handle: "s1")
        let name = "extra/checklist.md"
        #expect(method.supplementNames.contains(name))
        #expect(try method.read(using: registry, supplement: name, local: true) == "Nested guidance")
        #expect(throws: StorageError.self) { try method.read(using: registry, supplement: name, local: false) }
        for invalid in ["../SKILL.md", "extra/../checklist.md", "extra/undeclared.md", "/checklist.md"] {
            #expect(throws: StorageError.self) { try method.read(using: registry, supplement: invalid, local: true) }
        }
        let installed = registry.root.appending(path: "library/skills/review-spec/references/extra/checklist.md")
        try Data("Replaced".utf8).write(to: installed)
        #expect(throws: StorageError.self) { try method.read(using: registry, supplement: name, local: true) }
    }
}

extension LookupTests {
    @Test func revocationBetweenTwoReadsInOneBatchStopsTheSecondOpen() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root)
        var turn = try await f.session()
        _ = try turn.plan(.lookup, model: f.model)
        let batch = #"{"requests":[{"op":"search_resources","handle":"r1","query":"Offline"},{"op":"search_resources","handle":"r2","query":"Another"}]}"#
        @Sendable func latest() -> ServerState {
            var state = f.state
            if !f.audit.opened.isEmpty { state.bindings = [] }
            return state
        }
        await #expect(throws: StorageError.self) { try await turn.consume(batch, latest: latest) }
        #expect(f.audit.opened == [f.first.id])
    }
}
