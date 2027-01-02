#if DEBUG
import AidesCore
import Foundation
import Testing
import struct Vapor.Abort
@testable import AidesServer

struct WorkspaceOriginalReadTests {
    @Test func continuationRequiresAnIssuedForwardOffsetWithinTheListingContract() {
        let open: CJ = .object(["additionalProperties": .bool(true)])
        func page(_ offset: Int, more: Bool = true) -> CJ {
            .object(["more": .bool(more), "offset": .int(offset)])
        }
        var listing = WorkspaceOriginals.Listing(nil, schema: open)
        #expect(listing.advance(page(0)) == false)
        #expect(listing.advance(page(100, more: false)) == false)
        #expect(listing.advance(.object(["more": .bool(true)])) == false)
        #expect(listing.advance(page(100)) == true)
        #expect(listing.advance(page(99)) == false)
        #expect(listing.advance(page(10_000)) == true)
        #expect(listing.advance(page(10_001)) == false)
        #expect(listing.offset == 10_000)
        let bounded: CJ = .object(["properties": .object(["offset": .object(["maximum": .int(100)])])])
        var limited = WorkspaceOriginals.Listing(nil, schema: bounded)
        #expect(limited.advance(page(100)) == true)
        #expect(limited.advance(page(101)) == false)
        var noOffset = WorkspaceOriginals.Listing(nil, schema: .object(["additionalProperties": .bool(false)]))
        #expect(noOffset.advance(page(1)) == false)
    }

    @Test func listingAloneIsNotPreviewOrAgentAccess() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await FileSaveFixture.make(root, grants: ["list"])
        let service = fixture.service
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
        let state = await service.store.snapshot()
        let draft = OptionsRequest(Chat(title: "Home", role: .task))
        let caller = WorkspaceCaller.page(device: fixture.second, draft: draft)
        let query = WorkspaceSearchRequest(workspace: try #require(state.workspaceID), draft: draft,
                                           query: "A.TXT", kind: .file)
        let page = try await gateway.searchWorkspace(query, caller: caller, in: state,
                                                     host: service.host, store: service.store)
        let hit = try #require(page.hits.first)
        #expect(page.total == 1 && hit.title == "a.txt" && hit.source.localOnly)
        #expect(hit.source.area == fixture.page.area && hit.source.device == fixture.first)
        let wire = String(decoding: try JSONEncoder().encode(hit.source), as: UTF8.self)
        #expect(!wire.contains("a.txt") && !wire.contains(root.lastPathComponent) && !wire.contains("handle"))
        let adapter = DocumentWorkspaceAdapter()
        let frozen = try adapter.freeze(in: state)
        #expect(!adapter.allows(hit.source, frozen: frozen, in: state))
        let metadata = try await gateway.readWorkspace(hit.source, caller: caller, in: state,
                                                       host: service.host, store: service.store)
        #expect(metadata.contains("a.txt") && !metadata.contains("abd"))
        let file = fixture.folder.appending(path: "a.txt")
        let before = try ComponentFilePin.choose(file, directory: false)
        #expect(try DocumentWorkspaceAdapter.matchesHostFile(hit.source, pin: before))
        let folder = try ComponentFilePin.choose(fixture.folder, directory: true)
        let listed = try folder.withParent { try folder.child("a.txt", at: $0) }
        #expect(try DocumentWorkspaceAdapter.hostFileVersion(listed) == DocumentWorkspaceAdapter.hostFileVersion(before))
        let elsewhere = fixture.output.appending(path: "a.txt")
        try Data("abd".utf8).write(to: elsewhere)
        let other = try ComponentFilePin.choose(elsewhere, directory: false)
        #expect(try !DocumentWorkspaceAdapter.matchesHostFile(hit.source, pin: other))
        try Data("abd".utf8).write(to: file, options: .atomic)
        let after = try ComponentFilePin.choose(file, directory: false)
        #expect(try !DocumentWorkspaceAdapter.matchesHostFile(hit.source, pin: after))
        await #expect(throws: (any Error).self) {
            try await gateway.readWorkspace(hit.source, caller: caller, in: state,
                                            host: service.host, store: service.store)
        }
        let replacement = try await gateway.searchWorkspace(query, caller: caller, in: state,
                                                            host: service.host, store: service.store)
        #expect(replacement.hits.first?.source.fingerprint != hit.source.fingerprint)
        try await fixture.disableFileSource()
        let latest = try #require(replacement.hits.first?.source)
        await #expect(throws: (any Error).self) {
            try await gateway.readWorkspace(latest, caller: caller, in: state,
                                            host: service.host, store: service.store)
        }
    }

    private var files: LocalImport {
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let connector = #"""
        {"resources":[{"id":"files","type":"directory"}],"operations":[
         {"id":"list","name":"List","effects":["read"],"availability":["agent","view"],
          "resources":["files"],"input":{"type":"object","additionalProperties":true},
          "output":{"type":"object","additionalProperties":true},
          "execution":{"adapter":"host","capability":"file","action":"list","version":1}},
         {"id":"preview","name":"Preview","effects":["read"],"availability":["view"],
          "resources":["files"],"input":{"type":"object","additionalProperties":true},
          "output":{"type":"object","additionalProperties":true},
          "execution":{"adapter":"host","capability":"file","action":"preview","version":1}}
        ]}
        """#
        let page = #"""
        {"title":"Panel","dataSources":[{"id":"rows","operation":"list"}],
         "actions":[{"id":"show","operation":"preview"}],"layout":[{"type":"text","text":"Files"}]}
        """#
        return LocalImport(source: "fixture", files: ["component.json": Data(manifest.utf8),
            "connector/source.json": Data(connector.utf8), "views/panel.json": Data(page.utf8)])
    }

    enum FileChoice: CaseIterable, Sendable { case ordinary, lookupOff, messageOnly, selectedOnly, lookup, fifthPage }

    @Test(arguments: FileChoice.allCases)
    func authenticatedPeerCanPreviewButLocalAgentOnlyLists(_ choice: FileChoice) async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let folder = fixture.root.appending(path: "source")
        try LocalImport.makeDirectory(folder)
        try LocalImport.makeDirectory(registry.data)
        try Data("Synthetic private preview".utf8).write(to: folder.appending(path: "Voucher.txt"))
        try Data("password: blocked-fixture".utf8).write(to: folder.appending(path: "Secret.txt"))
        if choice == .fifthPage || choice == .selectedOnly {
            // 100 per host page. Only the signed file may be returned to a
            // selected-only run, even with 400 earlier visible siblings.
            for i in 1...400 { try Data().write(to: folder.appending(path: "Earlier-\(i).txt")) }
        }
        let area = Area(name: "Expenses", icon: .book, sortOrder: 1)
        let archive = files
        let binding = try await service.store.update { state -> UUID in
            var board = DeviceBoard()
            board.host = fixture.owner
            board.profiles = [DeviceProfile(fixture.owner, alias: "Test Mac")]
            state.devices = board
            state.app.areas.append(area)
            try registry.install(archive, state: &state)
            let key = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area.id: [key]]
            let grant = ComponentFileGrant(pin: try ComponentFilePin.choose(folder, directory: true),
                actions: ["list", "read"], resource: "files", installation: key,
                area: area.id, entry: "source", binding: nil)
            let token = UUID()
            try JSONEncoder().encode(grant).write(to: registry.data.appending(path: token.uuidString + ".file-grant"))
            try state.saveBinding(.object(["installation": .string(key), "area": .id(area.id), "kind": .string("connector"),
                "entry": .string("source"), "resources": .array([.string("files")]),
                "fileTokens": .object(["source": .id(token)]),
                "operations": .array([.string("list"), .string("preview")])]), registry: registry)
            let source = try #require(state.bindings?.last?.id)
            try state.saveBinding(.object(["installation": .string(key), "area": .id(area.id), "kind": .string("view"),
                "entry": .string("panel"), "connector": .id(source)]), registry: registry)
            return source
        }
        let initial = await service.store.snapshot()
        let draft = OptionsRequest(fixture.chat)
        let gateway = OperationGateway(registry: registry)
        let user = WorkspaceCaller.page(device: fixture.peer, draft: draft)
        let workspace = try #require(initial.workspaceID)
        func search(_ text: String, _ caller: WorkspaceCaller, in state: ServerState) async throws -> WorkspaceSource {
            let query = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: text, kind: .file)
            let results = try await gateway.searchWorkspace(query, caller: caller, in: state,
                                                             host: service.host, store: service.store)
            return try #require(results.hits.first?.source)
        }
        let source = try await search("Voucher", user, in: initial)
        let preview = try await gateway.readWorkspace(source, caller: user, in: initial,
                                                       host: service.host, store: service.store)
        #expect(preview == "Synthetic private preview")
        let blocked = try await search("Secret", user, in: initial)
        await #expect(throws: (any Error).self) {
            try await gateway.readWorkspace(blocked, caller: user, in: initial, host: service.host, store: service.store)
        }

        // Page preview never transfers to the model. An ordinary run
        // may list metadata only, regardless of the question or checkbox.
        let reviewed = await service.store.snapshot()
        var selection = TurnSelection(revision: try #require(reviewed.contextRevision))
        selection.modelID = fixture.model.id
        selection.preferenceRevision = reviewed.app.settings.preferenceRevision
        if choice == .messageOnly { selection.messageOnly = true }
        if choice == .selectedOnly {
            selection.workspaceSources = [source]
            selection.selectedOnly = true
        }
        selection.lookup = choice == .lookup
        let message = NewMessage(text: "Find Voucher.txt in Expenses", modelID: fixture.model.id,
            approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice == .ordinary ? nil : selection,
            expectedRoute: try #require(ChatModelRoute(fixture.model, in: reviewed.app)), requestID: UUID())
        _ = try await service.message(in: fixture.chat.id, input: message, deviceID: fixture.peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let state = await service.store.snapshot()
        let request = try #require(state.context.requests[claim.run.id])
        try request.validateFormat()
        #expect(request.basis?.operationGrants == nil && request.basis?.documents.isEmpty == true)
        let all = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: ".txt", kind: .file)
        #expect(state.components.receipts.isEmpty && state.context.fileLocationTickets.isEmpty)
        let agentSource: WorkspaceSource
        switch choice {
        case .messageOnly:
            #expect(request.basis?.workspaceRead == nil)
            await #expect(throws: OperationGateway.Denied.self) {
                try await gateway.searchWorkspace(all, caller: .run(request), in: state,
                                                  host: service.host, store: service.store)
            }
            await #expect(throws: OperationGateway.Denied.self) {
                try await gateway.readWorkspace(source, caller: .run(request), in: state,
                                                host: service.host, store: service.store)
            }
            let denied = await service.store.snapshot()
            #expect(denied.components.receipts.isEmpty && denied.context.fileLocationTickets.isEmpty)
            return
        case .selectedOnly:
            #expect(request.basis?.recall == .selectedOnly && request.basis?.workspaceRead?.hasSearchTargets == false)
            // Neither broadening the search nor replaying a signed but
            // unselected hit can access another file, even its metadata.
            await #expect(throws: Abort.self) {
                try await gateway.searchWorkspace(all, caller: .run(request), in: state,
                                                  host: service.host, store: service.store)
            }
            await #expect(throws: StorageError.self) {
                try await gateway.readWorkspace(blocked, caller: .run(request), in: state,
                                                host: service.host, store: service.store)
            }
            #expect(request.selection?.workspaceSources == [source])
            agentSource = source
        case .ordinary, .lookupOff, .lookup, .fifthPage:
            #expect((request.selection == nil) == (choice == .ordinary))
            #expect((request.selection?.lookup == true) == (choice == .lookup))
            #expect(request.basis?.defaultTools == true && request.basis?.workspaceRead?.hasSearchTargets == true)
            agentSource = try await search("Voucher", .run(request), in: state)
        }
        #expect(agentSource == source && agentSource.binding == binding)
        let summary = try await gateway.readWorkspace(agentSource, caller: .run(request), in: state,
                                                       host: service.host, store: service.store)
        #expect(summary.contains("Voucher.txt") && !summary.contains("private preview") && !summary.contains("blocked-fixture"))
        if choice == .fifthPage {
            #expect(!summary.contains("Earlier-"))
            var old = request
            old.basis?.selectionPolicy = AppState.currentInputPolicy - 1
            let schema: CJ = .object(["additionalProperties": .bool(true)])
            var legacy = WorkspaceOriginals.Listing(old, schema: schema)
            var current = WorkspaceOriginals.Listing(request, schema: schema)
            for i in 1...4 {
                let output: CJ = .object(["more": .bool(true), "offset": .int(i * 100)])
                #expect(legacy.advance(output) == (i < 4))
                #expect(current.advance(output) == true)
            }
            #expect(legacy.offset == 300 && current.offset == 400)
        }
        try await service.store.update { current in
            let index = try #require(current.bindings?.firstIndex { $0.id == binding })
            current.bindings?[index].generation = UUID()
        }
        await #expect(throws: (any Error).self) {
            try await gateway.readWorkspace(agentSource, caller: .run(request), in: state,
                                            host: service.host, store: service.store)
        }
        let final = await service.store.snapshot()
        #expect(final.components.receipts.isEmpty && final.context.fileLocationTickets.isEmpty)
    }
}
#endif
