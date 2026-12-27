#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WorkspaceOriginalReadTests {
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

    @Test func authenticatedPeerCanPreviewButLocalAgentOnlyLists() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let folder = fixture.root.appending(path: "source")
        try LocalImport.makeDirectory(folder)
        try LocalImport.makeDirectory(registry.data)
        try Data("Synthetic private preview".utf8).write(to: folder.appending(path: "Voucher.txt"))
        try Data("password: blocked-fixture".utf8).write(to: folder.appending(path: "Secret.txt"))
        let area = Area(name: "Expenses", icon: .book, sortOrder: 1)
        let archive = files
        let binding = try await service.store.update { state -> UUID in
            var board = DeviceBoard()
            board.host = fixture.owner
            board.profiles = [DeviceProfile(fixture.owner, alias: "Test Mac", enabled: true)]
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
        let message = NewMessage(text: "Find Voucher.txt in Expenses", modelID: fixture.model.id,
            approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: nil)
        _ = try await service.message(in: fixture.chat.id, input: message, deviceID: fixture.peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let state = await service.store.snapshot()
        let request = try #require(state.context.requests[claim.run.id])
        let draft = OptionsRequest(fixture.chat)
        let gateway = OperationGateway(registry: registry)
        let user = WorkspaceCaller.page(device: fixture.peer, draft: draft)
        let workspace = try #require(state.workspaceID)
        func search(_ text: String, _ caller: WorkspaceCaller) async throws -> WorkspaceSource {
            let query = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: text, kind: .file)
            let results = try await gateway.searchWorkspace(query, caller: caller, in: state,
                                                             host: service.host, store: service.store)
            return try #require(results.hits.first?.source)
        }
        let source = try await search("Voucher", user)
        let preview = try await gateway.readWorkspace(source, caller: user, in: state,
                                                       host: service.host, store: service.store)
        #expect(preview == "Synthetic private preview")
        let blocked = try await search("Secret", user)
        await #expect(throws: (any Error).self) {
            try await gateway.readWorkspace(blocked, caller: user, in: state, host: service.host, store: service.store)
        }
        let agentSource = try await search("Voucher", .run(request))
        #expect(agentSource == source && agentSource.binding == binding)
        // Even a valid signed page reference must stay outside the named
        // original. Neither broadening the query nor reading an old hit works.
        let all = WorkspaceSearchRequest(workspace:workspace,draft:draft,query:".txt")
        let listing = try await gateway.searchWorkspace(all, caller:.run(request), in:state,
                                                         host:service.host,store:service.store)
        #expect(listing.hits.map(\.source) == [source])
        await #expect(throws:(any Error).self) {
            try await gateway.readWorkspace(blocked,caller:.run(request),in:state,
                                            host:service.host,store:service.store)
        }
        #expect(request.basis?.operationGrants == nil && request.basis?.documents.isEmpty == true)
        let summary = try await gateway.readWorkspace(agentSource, caller: .run(request), in: state,
                                                       host: service.host, store: service.store)
        #expect(summary.contains("Voucher.txt") && !summary.contains("private preview"))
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
