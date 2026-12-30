import AidesCore
import AidesExecution
import Foundation
import Testing
import struct Vapor.Abort
@testable import AidesServer

struct WorkspaceDocumentReadTests {
    private func fixture(_ root: URL, text: String = "Synthetic airline invoice", outbound: Bool = false,
                         reference: Bool = true, question: String = "Review the fixture") throws -> (LookupFixture, ServerState, LibraryDocument) {
        let fixture = try LookupFixture(root, question: question, contents: text, lookup: false)
        var state = fixture.state
        let reader = fixture.first.binding
        let index = try #require(state.bindings?.firstIndex { $0.id == reader })
        state.bindings?[index].eligible = true
        let area = try #require(state.bindings?[index].area)
        var collection = ComponentDataset(area: area, name: "Imported", definition: ComponentDataset.documents)
        var document = fixture.first
        document.binding = collection.id
        collection.documentIDs = [document.id]
        collection.copiesVerified = true
        state.components.datasets[collection.id] = collection
        state.documents = [document]
        let grants = ["read", "search"] + (reference ? ["reference"] : []) + (outbound ? ["outbound"] : [])
        state.components.settings[reader] = .object(["slots": .object(["documents": .object([
            "dataset": .id(collection.id), "permissions": .array(grants.map(CJ.string))
        ])])])
        return (fixture, state, document)
    }

    @Test(arguments: [false, true], [
        "Do not use Standard.md.", "Do not use Index.md. Summarize the selected file.", "Find and use Standard.md."
    ])
    func signedSelectionPinsTheDocumentAndOnlyExclusiveUseBlocksDiscovery(_ only: Bool, _ question: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (f, initial, doc) = try fixture(root, question: question)
        let chat = initial.app.chats[0]
        let draft = OptionsRequest(chat)
        let search = WorkspaceSearchRequest(workspace: try #require(initial.workspaceID), draft: draft,
                                            query: "invoice", kind: .document)
        let gateway = OperationGateway(registry: f.registry)
        let hit = try await gateway.searchWorkspace(search, caller: .page(device: f.pin.deviceID, draft: draft), in: initial)
        let source = try #require(hit.hits.first?.source)
        try #require(source.id == doc.id)
        // The task predates this grant. A later page signature cannot refresh its frozen catalog.
        #expect(f.pin.selection == nil && f.pin.basis?.defaultTools == true)
        #expect(f.pin.basis?.workspaceRead != nil)
        #expect(throws: StorageError.self) { try initial.validateWorkspaceSource(source, for: f.pin) }
        await #expect(throws: StorageError.self) {
            try await gateway.readWorkspace(source, caller: .run(f.pin), in: initial)
        }

        var choice = TurnSelection(revision: try #require(initial.contextRevision))
        choice.modelID = f.model.id
        choice.preferenceRevision = initial.app.settings.preferenceRevision
        choice.workspaceSources = [source]
        if only { choice.selectedOnly = true }
        try initial.validateSelection(choice, chat: chat, model: f.model)
        var pin = ContextRequest(scope: try initial.resolve(chat), deviceID: f.pin.deviceID, taskID: f.work.id,
            origin: f.work.inputMessageID, modelID: f.model.id, connectionID: nil, credentialRevision: nil,
            preferenceRevision: initial.app.settings.preferenceRevision, cutoff: initial.app.revision,
            selection: choice, contextLength: f.model.contextLength, attemptID: UUID())
        try pin.freeze(work: f.work, model: f.model, in: initial)
        try pin.validateFormat()
        #expect(pin.basis?.recall == (only ? .selectedOnly : .standard))
        #expect(pin.basis?.blocksDiscovery == only)
        #expect(pin.basis?.workspaceRead?.hasSearchTargets == !only)
        try initial.validateWorkspaceSource(source, for: pin)

        var state = initial
        state.context.requests[f.work.id] = pin
        let base = try ChatContextPreparation.prepare(work: f.work, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: f.work, model: f.model,
                                            registry: f.registry, base: base)
        #expect(session.needsLookup == !only)
        if only {
            let blocked = await #expect(throws: Abort.self) {
                try await gateway.searchWorkspace(search, caller: .run(pin), in: state)
            }
            #expect(blocked?.status.code == 403)
        }
        let plan = try session.plan(.reply, model: f.model)
        #expect(plan.input.currentMessage.text == question)
        #expect(plan.dependencies.mandatory.contains(.workspace(source)))
        #expect(plan.trace.sources.compactMap(\.location.workspaceSource) == [source])
        #expect(try plan.input.reviewableText().contains("Synthetic airline invoice"))
        try plan.dependencies.validate(pin, state: state, registry: f.registry)

        let events = f.audit.recorded.filter { $0.scope.run == f.work.id }
        #expect(events.filter { $0.action == "read_workspace" }.count == 1)
        #expect(!events.contains { $0.action == "search_workspace" })
        let reads = f.audit.physicalReads
        state.components.datasets[doc.binding]?.revision += 1
        #expect(throws: (any Error).self) { try plan.dependencies.validate(pin, state: state, registry: f.registry) }
        await #expect(throws: (any Error).self) {
            try await gateway.readWorkspace(source, caller: .run(pin), in: state)
        }
        #expect(f.audit.physicalReads == reads)
    }

    @Test func ordinaryDirectoryRequiresAnExplicitSearchAndOpenOfTheFrozenDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (f, initial, doc) = try fixture(root)
        var state = initial
        var pin = ContextRequest(scope: try state.resolve(state.app.chats[0]), deviceID: f.pin.deviceID, taskID: f.work.id,
            origin: f.work.inputMessageID, modelID: f.model.id, connectionID: nil, credentialRevision: nil,
            preferenceRevision: state.app.settings.preferenceRevision, cutoff: state.app.revision,
            selection: nil, contextLength: f.model.contextLength, attemptID: UUID())
        try pin.freeze(work: f.work, model: f.model, in: state)
        try pin.validateFormat()
        state.context.requests[f.work.id] = pin
        let base = try ChatContextPreparation.prepare(work: f.work, model: f.model, snapshot: state)
        let live = fixedState(state)
        var turn = try await TurnSession(pin, latest: live, work: f.work, model: f.model, registry: f.registry, base: base)
        let menu = try turn.plan(.lookup, model: f.model).input.reviewableText()
        #expect(menu.contains("search_workspace(query)") && !menu.contains("Synthetic airline invoice"))
        #expect(f.audit.physicalReads.isEmpty && turn.reads == 0)
        let result = try await turn.evaluate(#"{"requests":[{"op":"search_workspace","query":"invoice"}]}"#, latest: live)
        #expect(result.gained && result.verified == 0)
        let unopened = try turn.plan(.reply, model: f.model)
        #expect(unopened.trace.sources.isEmpty && unopened.verifiedIDs.isEmpty)
        #expect(try !unopened.input.reviewableText().contains("Synthetic airline invoice"))
        let directory = try turn.plan(.lookup, model: f.model).input.reviewableText()
        let handle = try #require(directory.firstMatch(of: /w[0-9a-f]{12}/)?.output)
        let read = #"{"requests":[{"op":"read_workspace","handle":"\#(handle)"}]}"#
        let opened = try await turn.evaluate(read, latest: live)
        #expect(opened.verified == 1 && turn.reads == 2)
        let plan = try turn.plan(.reply, model: f.model)
        let source = try #require(plan.trace.sources.first?.location.workspaceSource)
        #expect(source.id == doc.id && source.kind == .document && !source.signature.isEmpty)
        #expect(try plan.input.reviewableText().contains("Synthetic airline invoice"))
        try plan.dependencies.validate(pin, state: state, registry: f.registry)
        state.components.datasets[doc.binding]?.revision += 1
        #expect(throws: (any Error).self) { try plan.dependencies.validate(pin, state: state, registry: f.registry) }
        #expect(Set(f.audit.physicalReads) == [doc.id])
    }

    @Test func homeAndOtherAreaUseTheImportedVersionOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (f, initial, doc) = try fixture(root, text: String(repeating: "a ", count: 900) + "flight voucher")
        var state = initial
        let destination = Area(name: "Travel", icon: .book, sortOrder: 1)
        state.app.areas.append(destination)
        let gateway = OperationGateway(registry: f.registry)
        let grant = try DocumentWorkspaceAdapter().freeze(in: state)
        #expect(f.audit.physicalReads.isEmpty)
        for area: UUID? in [nil, destination.id] {
            let draft = OptionsRequest(Chat(title: "Draft", role: .task, areaID: area))
            let caller = WorkspaceCaller.page(device: f.pin.deviceID, draft: draft)
            let query = WorkspaceSearchRequest(workspace: try #require(state.workspaceID), draft: draft,
                                               query: "voucher", kind: .document)
            let page = try await gateway.searchWorkspace(query, caller: caller, in: state)
            let hit = try #require(page.hits.first)
            #expect(hit.source.area == f.pin.scope.areaID && hit.source.binding == f.first.binding)
            #expect(hit.source.id == doc.id && hit.source.version == doc.version && hit.source.localOnly)
            #expect(hit.source.position.hasSuffix("· 2"))
            #expect(DocumentWorkspaceAdapter().allows(hit.source, frozen: grant, in: state))
            #expect(!DocumentWorkspaceAdapter().allows(hit.source, frozen: [:], in: state))
            let text = try await gateway.readWorkspace(hit.source, caller: caller, in: state)
            #expect(text.contains("flight voucher") && text.count < 1500)
            var moved = state
            moved.components.datasets[doc.binding]?.documentIDs = []
            await #expect(throws: (any Error).self) {
                try await gateway.readWorkspace(hit.source, caller: caller, in: moved)
            }
            var changed = state
            changed.components.datasets[doc.binding]?.revision += 1
            #expect(throws: (any Error).self) { try changed.validateWorkspaceSource(hit.source) }
            changed = state
            changed.components.settings[f.first.binding] = nil
            #expect(throws: (any Error).self) { try changed.validateWorkspaceSource(hit.source) }
            changed = state
            changed.documents?.append(doc)
            #expect(throws: (any Error).self) { try changed.validateWorkspaceSource(hit.source) }
        }
        #expect(Set(f.audit.physicalReads) == [doc.id])
    }

    @Test func quarantineAndTamperingCannotBorrowTheIndex() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (f, initial, doc) = try fixture(root)
        var state = initial
        let gateway = OperationGateway(registry: f.registry)
        let draft = OptionsRequest(Chat(title: "Draft", role: .task))
        let caller = WorkspaceCaller.page(device: f.pin.deviceID, draft: draft)
        let query = WorkspaceSearchRequest(workspace: try #require(state.workspaceID), draft: draft,
                                           query: "invoice", kind: .document)
        state.components.datasets[doc.binding]?.copiesVerified = false
        let denied = try await gateway.searchWorkspace(query, caller: caller, in: state)
        #expect(denied.hits.isEmpty && f.audit.physicalReads.isEmpty)
        let page = try await gateway.searchWorkspace(query, caller: caller, in: initial)
        let source = try #require(page.hits.first?.source)
        try Data("Replacement invoice".utf8).write(to: f.registry.file(doc.id), options: .atomic)
        await #expect(throws: (any Error).self) {
            try await gateway.readWorkspace(source, caller: caller, in: initial)
        }
        let replay = try await gateway.searchWorkspace(query, caller: caller, in: initial)
        #expect(replay.hits.isEmpty && replay.issues.contains { $0.reason == .unavailable })
    }

    @Test func documentPermissionsAndClassificationPrecedeClipping() async throws {
        for (suffix, outbound, reference, local, excluded) in [
            ("", true, true, false, false), ("", false, true, true, false),
            ("", true, false, true, false), ("medical history", true, true, false, false),
            ("诊断：测试", true, true, false, false), ("password", true, true, false, false),
            ("SSN 000-12-3456", true, true, true, false),
            ("password: fixture-value", true, true, true, true)
        ] {
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let (f, state, _) = try fixture(root, text: "voucher " + String(repeating: "x ", count: 1000) + suffix,
                                            outbound: outbound, reference: reference)
            let gateway = OperationGateway(registry: f.registry)
            let draft = OptionsRequest(Chat(title: "Draft", role: .task))
            let query = WorkspaceSearchRequest(workspace: try #require(state.workspaceID), draft: draft,
                                               query: "voucher", kind: .document)
            let page = try await gateway.searchWorkspace(query, caller: .page(device: f.pin.deviceID, draft: draft), in: state)
            if excluded {
                #expect(page.hits.isEmpty && page.total == 0)
                #expect(page.issues.contains { $0.kind == .document && $0.reason == .unauthorized })
                continue
            }
            let source = try #require(page.hits.first?.source)
            #expect(source.localOnly == local)
            let adapter = DocumentWorkspaceAdapter()
            let frozen = try adapter.freeze(in: state)
            #expect(adapter.allows(source, frozen: frozen, in: state) == reference)
            #expect(!String(decoding: try JSONEncoder().encode(frozen), as: UTF8.self).contains("voucher"))
        }
    }
}
