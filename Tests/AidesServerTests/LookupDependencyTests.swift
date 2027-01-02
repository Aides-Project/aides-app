import AidesCore
import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

/// Observe real reads and gateway results independently. No test can
/// substitute an executor or use a raw registry to read arbitrary files.
final class ReadAudit: Sendable {
    private let events = Mutex<[OperationAudit]>([])
    private let physical = Mutex<[UUID]>([])
    private let source: ComponentRegistry

    init(_ source: ComponentRegistry) { self.source = source }
    var registry: ComponentRegistry {
        var registry = source
        registry.onDocumentRead = { [self] id in physical.withLock { $0.append(id) } }
        registry.onOperation = { [self] audit in events.withLock { $0.append(audit) } }
        return registry
    }
    var recorded: [OperationAudit] { events.withLock { $0 } }
    var physicalReads: [UUID] { physical.withLock { $0 } }
    var opened: [UUID] {
        recorded.filter { ["search_resources", "read_resource", "query_records", "selected_document"].contains($0.action) }
            .compactMap(\.target)
    }
}

struct LookupFixture {
    var state: ServerState
    let audit: ReadAudit
    let pin: ContextRequest
    let work: Run
    let first: LibraryDocument
    let missing: LibraryDocument
    let model = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
    var registry: ComponentRegistry { audit.registry }

    init(_ root: URL, question: String = "Review the fixture", required: Bool = false,
         note: ContextNote? = nil, selected: Message? = nil,
         file: String = "Standard.md", contents: String = "Offline evidence",
         library: URL = ComponentTests.library, manual: Bool = true, chooseBoth: Bool = false,
         initialState: ServerState = ServerState(), lookup: Bool? = nil,
         selectedOnly: Bool = false, selectSkill: Bool = false, messageOnly: Bool = false) throws {
        // Live-store tests seed the fixture from their host before freezing
        // grants. Standalone fixtures also exercise historical snapshots.
        state = initialState
        let registry = ComponentRegistry(workspace: root)
        audit = ReadAudit(registry)
        let owner = PairedDevice(name: "Fixture")
        let area = Area(name: "Coding", icon: .book, sortOrder: 0)
        if state.workspaceID == nil { state.workspaceID = UUID() }
        if state.contextRevision == nil { state.contextRevision = 0 }
        state.app.devices = [owner]
        state.app.areas = [area]
        state.app.models = [model]
        try registry.install(LocalImport(at: library), state: &state)
        let connector = ComponentBinding(area: area.id, component: try #require(state.installed?.keys.first), kind: .connector, entry: "documents")
        try state.bind(connector)
        var method = ComponentBinding(area: area.id, component: try #require(state.installed?.keys.first), kind: .skill, entry: "review-spec")
        method.manual = manual
        try state.bind(method)
        let bytes = Data(contents.utf8)
        first = LibraryDocument(binding: connector.id, name: file, digest: LocalImport.digest(bytes), version: 1)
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
        var task = Run(chatID: chat.id, input: user, modelID: model.id, authority: .frozen(cutoff: state.app.revision))
        task.status = .running
        work = task
        state.runs = [task]

        var request = ContextRequest(scope: try state.resolve(chat), deviceID: owner.id, taskID: task.id, origin: user.id,
            modelID: model.id, connectionID: nil, credentialRevision: nil, preferenceRevision: 0, cutoff: state.app.revision)
        // Ordinary discovery is independent of the legacy lookup flag.
        // Only explicit isolation should remove the default directory.
        let picked = required || selected != nil || chooseBoth || selectedOnly || selectSkill || messageOnly
        let discover = lookup ?? !picked
        if discover || picked {
            var selection = TurnSelection(revision: state.contextRevision ?? 0)
            selection.modelID = model.id
            selection.preferenceRevision = state.app.settings.preferenceRevision
            selection.lookup = discover
            selection.documents = required ? [missing.id] : (chooseBoth || selectedOnly ? [first.id] : [])
            if selectedOnly { selection.selectedOnly = true }
            if messageOnly { selection.messageOnly = true }
            if chooseBoth || selectSkill { selection.skill = method.id }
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
        return try await TurnSession(pin, latest: fixedState(state), work: work, model: model, registry: registry, base: input)
    }
}

extension LookupTests {
    @Test func legacyAndLoopPreserveDistinctLookupOutcomes() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root)
        let latest = fixedState(f.state)
        var legacy = try await f.session()
        _ = try legacy.plan(.lookup, model: f.model)
        var loop = legacy
        let malformed = #"{"requests":[]}"#
        let unknown = #"{"requests":[{"op":"read_resource","handle":"p9"}]}"#
        await #expect(throws: LookupFailure.self) { try await legacy.consume(malformed, latest: latest) }
        await #expect(throws: LookupFailure.self) { try await loop.evaluate(malformed, latest: latest) }
        await #expect(throws: StorageError.self) { try await legacy.consume(unknown, latest: latest) }
        await #expect(throws: LookupFailure.self) { try await loop.evaluate(unknown, latest: latest) }
        let directory = #"{"requests":[{"op":"list_resources"}]}"#
        #expect(try await legacy.consume(directory, latest: latest))
        let observation = try await loop.evaluate(directory, latest: latest)
        #expect(!observation.gained && observation.verified == 0)
        #expect(try await !legacy.consume(directory, latest: latest))
        #expect(try await !legacy.consume(#"{"action":"answer"}"#, latest: latest))
        #expect(legacy.reads == 1 && loop.reads == 1 && f.audit.opened.isEmpty)
    }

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
        let before = f.audit.recorded.count
        try await session.fallback(latest: fixedState(revoked))
        #expect(f.audit.recorded.count == before)
        let fallback = try session.plan(.reply, model: f.model)
        #expect(throws: StorageError.self) { try fallback.dependencies.validate(f.pin, state: revoked, registry: f.registry) }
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
        #expect(optional.audit.opened.isEmpty)
        let plan = try session.plan(.lookup, model: optional.model)
        try plan.dependencies.validate(optional.pin, state: optional.state, registry: optional.registry)
        let missing = try #require(session.catalog.resources.first { $0.document.id == optional.missing.id })
        let search = #"{"requests":[{"op":"search_resources","handle":"\#(missing.handle)","query":"Broken"}]}"#
        _ = try await session.evaluate(search, latest: fixedState(optional.state))
        #expect(optional.audit.opened == [optional.missing.id])
        #expect(session.omissions.contains("An optional document was unreadable."))
        let partial = try session.plan(.reply, model: optional.model)
        #expect(!partial.trace.sources.contains { $0.location.id == optional.missing.id })
        let required = try LookupFixture(root.appending(path: "b"), required: true)
        await #expect(throws: StorageError.self) { try await required.session() }
        #expect(required.audit.opened == [required.missing.id])
        let greeting = try LookupFixture(root.appending(path: "c"), question: "Hello", lookup: false)
        var turn = try await greeting.session()
        #expect(greeting.pin.selection == nil && turn.needsLookup)
        _ = try turn.plan(.lookup, model: greeting.model)
        let answer = try await turn.evaluate(#"{"action":"answer"}"#, latest: fixedState(greeting.state))
        #expect(answer.answer && turn.reads == 0)
        let reply = try turn.plan(.reply, model: greeting.model)
        let menu = Set(turn.catalog.skills.map { $0.use(.directory) } +
                       turn.catalog.resources.map { $0.use(.directory) })
        #expect(!menu.isEmpty && reply.dependencies.uses == menu)
        #expect(reply.trace.restricted && reply.trace.sources.isEmpty)
        #expect(greeting.audit.opened.isEmpty && greeting.audit.physicalReads.isEmpty)
        let isolated = try LookupFixture(root.appending(path: "d"), question: "Hello", messageOnly: true)
        var direct = try await isolated.session()
        #expect(!direct.needsLookup)
        let plain = try direct.plan(.reply, model: isolated.model)
        #expect(plain.dependencies.uses.isEmpty && plain.trace.sources.isEmpty)
    }

    @Test func selectedRecentMessageIsNotRepeatedPlannedOrSilentlyTrimmed() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let selected = Message("ONLY-THIS-REFERENCE", role: .user)
        let f = try LookupFixture(root, selected: selected, lookup: true)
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

    @Test(arguments: [false, true])
    func onlyAnActualMemoryReadSurvivesAsADependency(_ search: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let note = ContextNote(scope: .global, value: "hello example MK51")
        var f = try LookupFixture(root, question: "hello", note: note, lookup: search)
        var turn = try await f.session()
        if search {
            _ = try turn.plan(.lookup, model: f.model)
            let request = #"{"requests":[{"op":"search_memory","query":"hello"}]}"#
            _ = try await turn.evaluate(request, latest: fixedState(f.state))
        }
        var reply = try turn.plan(.reply, model: f.model)
        #expect(reply.trace.sources.map(\.location.id) == (search ? [note.id] : []))
        #expect(try reply.input.reviewableText().contains("MK51") == search)
        if search {
            #expect(try reply.trimOptional())
            #expect(reply.trace.sources.isEmpty && reply.trace.restricted)
            #expect(try !reply.input.reviewableText().contains("MK51"))
        }
        try reply.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        try f.state.editMemory(.init(f.state.memorySettings.revision, .forget(note.id)), device: f.pin.deviceID)
        if search {
            #expect(throws: StorageError.self) {
                try reply.dependencies.validate(f.pin, state: f.state, registry: f.registry)
            }
        } else {
            #expect(reply.dependencies.uses.isEmpty && !reply.trace.restricted)
            try reply.dependencies.validate(f.pin, state: f.state, registry: f.registry)
        }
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
        f.state.runs[0].status = .completed
        f.state.app.chats[0].messages.append(Message("Result [R1]", role: .assistant, id: f.work.id))
        let gateway = OperationGateway(registry: f.registry)
        #expect(try gateway.citation(f.work.id, key: "R1", device: f.pin.deviceID, in: f.state) == "Offline evidence")
        var binding = try #require(f.state.bindings?.first)
        binding.enabled = false
        try f.state.bind(binding)
        binding = try #require(f.state.bindings?.last)
        binding.enabled = true
        try f.state.bind(binding)
        #expect(throws: StorageError.self) { try gateway.citation(f.work.id, key: "R1", device: f.pin.deviceID, in: f.state) }
    }

    @Test func reopenedRecordEvidenceUsesTheVerifiedDocumentWithoutRetainingTheQuery() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root, file: "A.csv", contents: "topic,level\nprivate,5\nother,2\nprivate,7")
        var turn = try await f.session()
        _ = try turn.plan(.lookup, model: f.model)
        let batch = #"{"requests":[{"op":"query_records","handle":"r1","filter":{"operation":"count","field":"topic","equals":"private"}}]}"#
        #expect(try await turn.consume(batch, latest: fixedState(f.state)))
        let plan = try turn.plan(.reply, model: f.model)
        let source = try #require(plan.trace.sources.first)
        #expect(!source.location.position.contains("private"))
        f.state.context.traces[f.work.id] = plan.trace
        f.state.runs[0].status = .completed
        let gateway = OperationGateway(registry: f.registry)
        #expect(try gateway.citation(f.work.id, key: source.id, device: f.pin.deviceID, in: f.state) == "2")
        try Data("broken".utf8).write(to: f.registry.file(f.first.id))
        #expect(throws: StorageError.self) {
            try gateway.citation(f.work.id, key: source.id, device: f.pin.deviceID, in: f.state)
        }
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
        let fixture = try LookupFixture(root, library: folder, manual: false, lookup: true, selectSkill: true)
        let gateway = OperationGateway(registry: fixture.registry)
        let method = try #require(fixture.state.bindings?.first { $0.kind == .skill })
        let name = "extra/checklist.md"
        func read(_ reference: String, local: Bool = true) throws -> String {
            var state = fixture.state
            var trace = ContextTrace()
            let location = SourceLocation(method.id, version: method.version, position: reference)
            trace.sources = [.init(id: "R1", kind: .reference, location: location, label: "Supplement")]
            state.context.traces[fixture.work.id] = trace
            state.runs[0].status = .completed
            if !local {
                let target = ModelProfile(id: fixture.model.id, name: "Cloud", kind: .openAI, endpoint: "", model: "fixture")
                state.app.models = [target]
                state.context.requests[fixture.work.id]?.basis = nil
                state.context.requests[fixture.work.id]?.basisVersion = nil
            }
            return try gateway.citation(fixture.work.id, key: "R1", device: fixture.pin.deviceID, in: state)
        }
        #expect(try read(name) == "Nested guidance")
        #expect(throws: StorageError.self) { try read(name, local: false) }
        for invalid in ["../SKILL.md", "extra/../checklist.md", "extra/undeclared.md", "/checklist.md"] {
            #expect(throws: StorageError.self) { try read(invalid) }
        }
        let installed = fixture.registry.root.appending(path: try #require(fixture.state.installed?.values.first).directoryName + "/skills/review-spec/references/extra/checklist.md")
        try Data("Replaced".utf8).write(to: installed)
        #expect(throws: StorageError.self) { try read(name) }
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

extension LookupFixture {
    func retry(from evidence: VerifiedEvidence, consumed: Int, current: ServerState? = nil) async throws -> TurnSession {
        var active = current ?? state
        var newPin = pin
        newPin.attemptID = UUID()
        newPin.lookupCount = consumed
        active.context.requests[work.id] = newPin
        let input = try ChatContextPreparation.prepare(work: work, model: model, snapshot: active)
        var turn = try await TurnSession(newPin, latest: fixedState(active), work: work, model: model,
                                         registry: registry, base: input, recovering: true)
        try await turn.restore(evidence, latest: fixedState(active))
        return turn
    }
}

extension LookupTests {
    @Test func aGapChangesTheNextPlanAndDuplicateParametersDoNotReopenTheSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root)
        var turn = try await f.session()
        let latest = fixedState(f.state)
        _ = try turn.plan(.lookup, model: f.model)
        let miss = #"{"requests":[{"op":"search_resources","handle":"r1","query":"AbsentWord"}]}"#
        let first = try await turn.evaluate(miss, latest: latest)
        #expect(!first.gained && !first.adjusted && first.missing == 1 && first.verified == 0)
        let second = try turn.plan(.lookup, model: f.model)
        let text = try second.input.reviewableText()
        #expect(text.contains("search_resources r1: noMatch") && text.contains("Missing evidence: r1"))
        #expect(!text.contains("AbsentWord"))
        #expect(second.dependencies.uses.contains(.document(f.first.id, 1, .excerpt)))
        let match = #"{"requests":[{"op":"search_resources","handle":"r1","query":"Offline"}]}"#
        let changed = try await turn.evaluate(match, latest: latest)
        #expect(changed.adjusted && changed.gained && changed.missing == 0 && changed.verified == 1)
        _ = try turn.plan(.lookup, model: f.model)
        let again = try await turn.evaluate(match.replacingOccurrences(of: "Offline", with: "  oFFLine "), latest: latest)
        #expect(again.duplicateOnly && !again.gained && !again.adjusted)
        #expect(turn.reads == 2 && f.audit.opened == [f.first.id, f.first.id])
        let archive = try AppJSON.encoder().encode(turn.evidence())
        let data = String(decoding: archive, as: UTF8.self)
        for secret in ["AbsentWord", "Offline", "Standard.md", "Review the fixture", "\"r1\"", "\"p1\""] {
            #expect(!data.contains(secret))
        }
        let evidence = try AppJSON.decoder().decode(VerifiedEvidence.self, from: archive)
        var resumed = try await f.retry(from: evidence, consumed: 3)
        #expect(resumed.needsLookup && resumed.reads == 2)
        var active = f.state
        active.context.requests[f.work.id] = resumed.request
        _ = try resumed.plan(.lookup, model: f.model)
        let handle = try #require(resumed.offers.first { $0.op == "search_resources" && $0.name == "Standard.md" })
        let beforeRetry = f.audit.opened
        await #expect(throws: LookupFailure.self) { try await resumed.evaluate(match, latest: fixedState(active)) }
        let repeated = try await resumed.evaluate(match.replacingOccurrences(of: "r1", with: handle.handle),
                                                   latest: fixedState(active))
        #expect(repeated.duplicateOnly && resumed.reads == 2 && f.audit.opened == beforeRetry)
        let final = try resumed.plan(.reply, model: f.model)
        #expect(try final.input.reviewableText().contains("Offline evidence"))
        #expect(final.dependencies.uses.contains(.document(f.missing.id, 1, .directory)))
        var revoked = f.state
        revoked.documents?.removeAll { $0.id == f.missing.id }
        let before = f.audit.opened
        await #expect(throws: StorageError.self) { try await f.retry(from: evidence, consumed: 2, current: revoked) }
        #expect(f.audit.opened == before)
    }

    @Test func restoringHistoryReissuesHandlesAndExpandingOneExcerptCountsAsEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        let source = Message("HISTORYSECRET " + String(repeating: "a", count: 500) + " footnote", role: .user)
        f.state.app.chats[0].messages.insert(source, at: 0)
        var turn = try await f.session()
        let search = #"{"requests":[{"op":"search_history","query":"HISTORYSECRET"}]}"#
        _ = try turn.plan(.lookup, model: f.model)
        let hit = try await turn.evaluate(search, latest: fixedState(f.state))
        #expect(hit.gained && turn.verifiedIDs == [source.id])
        let saved = try turn.evidence()
        let archive = String(decoding: try AppJSON.encoder().encode(saved), as: UTF8.self)
        #expect(!archive.contains("HISTORYSECRET") && !archive.contains("footnote") && !archive.contains("\"h1\""))
        var resumed = try await f.retry(from: saved, consumed: 1)
        var state = f.state
        state.context.requests[f.work.id] = resumed.request
        let plan = try resumed.plan(.lookup, model: f.model)
        let catalog = try #require(plan.input.blocks.first?.text)
        let handle = try #require(catalog.split(separator: "\n").first(where: { $0.hasPrefix("h1-") })?.split(separator: " ").first)
        let old = #"{"requests":[{"op":"read_history","handle":"h1"}]}"#
        await #expect(throws: LookupFailure.self) { try await resumed.evaluate(old, latest: fixedState(state)) }
        let count = resumed.items.count
        let expand = try await resumed.evaluate(old.replacingOccurrences(of: "h1", with: String(handle)), latest: fixedState(state))
        #expect(expand.gained && resumed.reads == 2 && resumed.items.count == count)
        #expect(resumed.items.contains { $0.source.id == source.id && $0.text.contains("footnote") })
        let restored = try await f.retry(from: resumed.evidence(), consumed: 2)
        #expect(restored.items.contains { $0.source.id == source.id && $0.text.contains("footnote") })
        var changed = f.state
        changed.app.chats[0].messages[0] = Message("other", role: .user, id: source.id)
        await #expect(throws: StorageError.self) { try await f.retry(from: saved, consumed: 1, current: changed) }
    }

    @Test func tableCalculationRestoresFromCheckedRowAndColumnWithoutFilterText() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, file: "A.csv", contents: "topic,level\nprivate,5\nother,2\nprivate,7")
        var turn = try await f.session()
        _ = try turn.plan(.lookup, model: f.model)
        let count = #"{"requests":[{"op":"query_records","handle":"r1","filter":{"operation":"count","field":"topic","equals":"private"}}]}"#
        let hit = try await turn.evaluate(count, latest: fixedState(f.state))
        #expect(hit.gained && hit.verified == 1)
        let saved = try turn.evidence()
        let archive = String(decoding: try AppJSON.encoder().encode(saved), as: UTF8.self)
        #expect(!archive.contains("private") && !archive.contains("topic"))
        var resumed = try await f.retry(from: saved, consumed: 1)
        let plan = try resumed.plan(.reply, model: f.model)
        #expect(plan.input.blocks.contains { $0.text == "2" })
        #expect(plan.trace.sources.contains { $0.location.position == "records:count:0:1" })
        try Data("tampered".utf8).write(to: f.registry.file(f.first.id))
        await #expect(throws: StorageError.self) { try await f.retry(from: saved, consumed: 1) }
    }

    @Test func guessedHandleAndIllegalOperationsCannotTriggerEvenTheFirstRead() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root)
        var turn = try await f.session()
        _ = try turn.plan(.lookup, model: f.model)
        for output in [
            #"{"requests":[{"op":"search_resources","handle":"r1","query":"Offline"},{"op":"read_resource","handle":"p1"}]}"#,
            #"{"requests":[{"op":"search_resources","handle":"r99","query":"unknown"}]}"#,
            #"{"requests":[{"op":"query_records","handle":"r1","filter":{"field":"amount","operation":"sum"}}]}"#,
            #"{"requests":[{"op":"delete","path":"untrusted"}]}"#
        ] {
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(output, latest: fixedState(f.state)) }
        }
        #expect(turn.reads == 0 && f.audit.opened.isEmpty)
        let only = try await turn.evaluate(#"{"requests":[{"op":"list_resources"}]}"#, latest: fixedState(f.state))
        #expect(!only.gained && only.verified == 0 && only.missing > 0)
    }
}

extension LookupTests {
    @Test func replacingUsedBytesBetweenReadsPreventsTheNextOpen() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root)
        var turn = try await f.session()
        _ = try turn.plan(.lookup, model: f.model)
        let batch = #"{"requests":[{"op":"search_resources","handle":"r1","query":"Offline"},{"op":"search_resources","handle":"r2","query":"Another"}]}"#
        @Sendable func latest() -> ServerState {
            if !f.audit.opened.isEmpty { try? Data("tampered".utf8).write(to: f.registry.file(f.first.id)) }
            return f.state
        }
        await #expect(throws: StorageError.self) { try await turn.evaluate(batch, latest: latest) }
        #expect(f.audit.opened == [f.first.id])
    }

    @Test func lateReadDiscardsOnlyItsOwnHitAndTheNextReadGetsAFreshWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root)
        let input = try ChatContextPreparation.prepare(work: f.work, model: f.model, snapshot: f.state)
        let start = ContinuousClock.now
        var turn = try await TurnSession(f.pin, latest: fixedState(f.state), work: f.work, model: f.model,
            registry: f.registry, base: input, now: { f.audit.opened.isEmpty ? start : start + .seconds(36) })
        _ = try turn.plan(.lookup, model: f.model)
        let batch = #"{"requests":[{"op":"search_resources","handle":"r1","query":"Offline"},{"op":"search_resources","handle":"r2","query":"Another"}]}"#
        let observed = try await turn.evaluate(batch, latest: fixedState(f.state))
        #expect(!observed.gained && observed.missing == 2 && observed.verified == 0)
        // The second document is deliberately unreadable, but the first
        // timeout does not consume its independent opportunity to run.
        #expect(turn.needsLookup && turn.reads == 2 && f.audit.opened == [f.first.id, f.missing.id])
        let final = try turn.plan(.reply, model: f.model)
        #expect(try !final.input.reviewableText().contains("Offline evidence"))
        _ = try turn.plan(.lookup, model: f.model)
        let corrected = #"{"requests":[{"op":"search_resources","handle":"r1","query":"evidence"}]}"#
        let fresh = try await turn.evaluate(corrected, latest: fixedState(f.state))
        #expect(fresh.gained && fresh.verified == 1 && fresh.missing == 1)
        #expect(f.audit.opened == [f.first.id, f.missing.id, f.first.id])
    }
}

extension LookupTests {
    @Test func twoFullBatchesKeepTheirReceiptsAndPermitASeventhRead() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: "Review Standard")
        let latest = fixedState(f.state)
        var turn = try await f.session()
        #expect(turn.reads == 0 && f.audit.opened.isEmpty)
        for start in [1, 4] {
            _ = try turn.plan(.lookup, model: f.model)
            let ops = (start..<(start + 3)).map {
                Lookup(op: .search_resources, handle: "r1", query: "probe\($0)", filter: nil)
            }
            let batch = String(decoding: try AppJSON.encoder().encode(["requests": ops]), as: UTF8.self)
            _ = try await turn.evaluate(batch, latest: latest)
        }
        try await turn.fallback(latest: latest)
        #expect(turn.needsLookup && turn.reads == 6)
        #expect(f.audit.opened == Array(repeating: f.first.id, count: 6))
        #expect(turn.missingCount > 0)
        var recovered = try await f.retry(from: turn.evidence(), consumed: 2)
        #expect(recovered.needsLookup && recovered.reads == 6)
        var active = f.state
        active.context.requests[f.work.id] = recovered.request
        _ = try recovered.plan(.lookup, model: f.model)
        let offer = try #require(recovered.offers.first { $0.op == "search_resources" && $0.name == "Standard.md" })
        let next = #"{"requests":[{"op":"search_resources","handle":"\#(offer.handle)","query":"Offline"}]}"#
        let hit = try await recovered.evaluate(next, latest: fixedState(active))
        #expect(hit.gained && hit.adjusted && recovered.reads == 7)
        #expect(try recovered.evidence().checked(for: recovered.request).operations.count == 7)
    }
}

extension LookupTests {
    @Test func templateTrimDropsCitationsAndCoverageWithoutForgettingConsultedEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try LookupFixture(root)
        var turn = try await fixture.session()
        _ = try turn.plan(.lookup, model: fixture.model)
        let batch = #"{"requests":[{"op":"search_resources","handle":"r1","query":"Offline"}]}"#
        let seen = try await turn.evaluate(batch, latest: fixedState(fixture.state))
        #expect(seen.verified == 1)
        var final = try turn.plan(.reply, model: fixture.model)
        #expect(final.coverage.verified == 1 && final.coverage.missing == 0)
        let reduced = try final.trimOptional()
        #expect(reduced && final.coverage.verified == 0 && final.coverage.missing == 1)
        #expect(final.trace.sources.isEmpty && final.trace.restricted)
        let text = try final.input.reviewableText()
        #expect(!text.contains("Offline evidence") && text.components(separatedBy: "Review the fixture").count == 2)
        var revoked = fixture.state
        revoked.documents = []
        #expect(throws: StorageError.self) {
            try final.dependencies.validate(fixture.pin, state: revoked, registry: fixture.registry)
        }
    }
}
