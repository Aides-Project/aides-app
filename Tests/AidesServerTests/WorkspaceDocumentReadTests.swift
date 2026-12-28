import AidesCore
import Foundation
import Testing
import struct Vapor.Abort
@testable import AidesServer

struct WorkspaceDocumentReadTests {
    private func fixture(_ root: URL, text: String = "Synthetic airline invoice", outbound: Bool = false,
                         reference: Bool = true, question: String = "Review the fixture") throws -> (LookupFixture, ServerState, LibraryDocument) {
        let fixture = try LookupFixture(root, question: question, contents: text)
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

    @Test(arguments:[false,true],[false,true])
    func selectedSearchResultHonorsTheSameVeto(_ only: Bool, _ matches: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let question = matches ? "Do not use Standard.md." : "Do not use Index.md. Summarize the selected file."
        let (f,state,doc) = try fixture(root,question:question)
        let draft = OptionsRequest(state.app.chats[0])
        let search = WorkspaceSearchRequest(workspace:try #require(state.workspaceID),draft:draft,query:"invoice",kind:.document)
        let hit = try await OperationGateway(registry:f.registry).searchWorkspace(search,
            caller:.page(device:f.pin.deviceID,draft:draft),in:state)
        let source = try #require(hit.hits.first?.source)
        try #require(source.id == doc.id)
        var pin = f.pin
        pin.basis = nil
        pin.basisVersion = nil
        var choice = TurnSelection(revision:0)
        choice.modelID = f.model.id
        choice.workspaceSources = [source]
        if only { choice.selectedOnly = true }
        pin.selection = choice
        if matches {
            #expect(throws:Abort.self) { try pin.freeze(work:f.work, model:f.model, in:state) }
        } else {
            try pin.freeze(work:f.work, model:f.model, in:state)
            try pin.validateFormat()
            try state.validateWorkspaceSource(source, for:pin)
        }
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
            ("", true, false, true, false), ("medical history", true, true, true, false),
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
            if excluded { #expect(page.hits.isEmpty); continue }
            let source = try #require(page.hits.first?.source)
            #expect(source.localOnly == local)
            let adapter = DocumentWorkspaceAdapter()
            let frozen = try adapter.freeze(in: state)
            #expect(adapter.allows(source, frozen: frozen, in: state) == reference)
            #expect(!String(decoding: try JSONEncoder().encode(frozen), as: UTF8.self).contains("voucher"))
        }
    }
}
