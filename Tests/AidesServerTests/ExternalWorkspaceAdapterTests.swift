#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ExternalWorkspaceAdapterTests {
    private struct Fixture {
        let f: AccountFixture
        let binding: ComponentBinding
        let account: HostAccount
        let chat: Chat
        let gateway: OperationGateway

        init(_ root: URL, drive: Bool = false) async throws {
            let f = try await AccountFixture(root.appending(path: "isolated"))
            self.f = f
            chat = Chat(title: "Travel", role: .task, areaID: f.second.id)
            let registry = ComponentRegistry(workspace: f.service.host.directory)
            gateway = OperationGateway(registry: registry)
            let entry = drive ? "webdav" : "imap"
            let name = drive ? "browse" : "inbox"
            let resources = drive ? #""resources":[{"id":"dav","type":"resource"}],"# : ""
            let selected = drive ? #""resources":["dav"],"# : ""
            let manifest = #"""
            {"id":"external","name":"External","schemaVersion":1,"minAidesVersion":"0.8.1","version":"1.0.0",
             "connectors":[{"id":"\#(entry)","name":"Source","entry":"connector/source.json"}],
             "views":[{"id":"listing","name":"List","entry":"views/list.json","requires":["connector:\#(entry)"]}]}
            """#
            let body = #"""
            {\#(resources)"connections":[{"id":"\#(entry)","origin":"https://\#(entry).invalid"}],
             "operations":[{\#(selected)"id":"\#(name)","name":"List","connection":"\#(entry)","effects":["read","outbound"],
             "availability":["view"],"execution":{"adapter":"host","version":1,"capability":"service",
             "action":"read","profile":{"id":"\#(entry)"}},"input":{"type":"object"},"output":{"type":"object"}}]}
            """#
            let page = #"""
            {"title":"Panel","dataSources":[{"id":"rows","operation":"\#(name)"}],"layout":[{"type":"text","text":"Test"}]}
            """#
            let files = ["component.json":Data(manifest.utf8), "connector/source.json":Data(body.utf8),
                         "views/list.json":Data(page.utf8)]
            let installation = try await f.service.store.update { state -> UUID in
                try registry.install(LocalImport(source: "fixture", files: files), state: &state)
                let installation = try #require(state.installed?.values.first(where: { $0.manifest.id == "external" })?.installation)
                state.components.areaMembers?[f.area.id]?.append(installation.uuidString)
                return installation
            }
            let connection = try await f.connect([
                "installation":.id(installation), "entry":.string(entry), "declaration":.string(entry),
                "subject":.string("user"), "name":.string("Private alias"), "secret":.string("fixture"),
                "origin":.string("https://\(entry).invalid"), "method":.string("appPassword"),
                "endpoint":.string(drive ? "https://origin.test/dav/" : "imaps://origin.test:993"),
                "scopes":.array([.string(drive ? "dav.list" : "mail.list")])
            ])
            account = connection
            binding = try await f.service.store.update { state in
                try state.bind(ComponentBinding(area: f.area.id, component: installation.uuidString,
                                                kind: .connector, entry: entry))
                let binding = try #require(state.bindings?.last)
                state.components.settings[binding.id] = .object(["connection":.id(connection.id),
                    "operations":.array([.string(name)]), "resources":drive ? .array([.string("dav")]) : .array([])])
                try state.saveBinding(.object(["installation":.id(installation), "area":.id(f.area.id),
                    "kind":.string("view"), "entry":.string("listing"), "connector":.id(binding.id)]), registry:registry)
                return binding
            }
        }

        var caller: WorkspaceCaller { .page(device: f.remote.id, draft: OptionsRequest(chat)) }

        func search(_ query: String, area: UUID? = nil) async throws -> WorkspaceSearchPage {
            let state = await f.service.store.snapshot()
            let input = WorkspaceSearchRequest(workspace: account.workspace, draft: OptionsRequest(chat),
                query: query, area: area, kind: .external)
            return try await gateway.searchWorkspace(input, caller: caller, in: state, host: f.service.host, store: f.service.store)
        }

        func read(_ source: WorkspaceSource) async throws -> String {
            try await gateway.readWorkspace(source, caller: caller, in: await f.service.store.snapshot(),
                                            host: f.service.host, store: f.service.store)
        }
    }

    @Test func realIMAPMetadataIsReadOnlyAndNeverReceivesTheQuery() async throws {
        try await IMAPTests().loopback { peer in
            try peer.mode("agent")
            let fixture = try await Fixture(peer.root)
            let remote = fixture.f.remote.id, transport = peer.transport
            try await ExternalWorkspaceAdapter.$testService.withValue({ request in
                #expect(request.device == remote)
                #expect(request.operation["id"] == .string("inbox"))
                #expect(request.input == .object([:]))
                return try await ServiceHost.execute(request, transport: transport)
            }) {
                let filtered = try await fixture.search("Agenda", area: fixture.f.second.id)
                #expect(filtered.hits.isEmpty && peer.calls.isEmpty)
                let page = try await fixture.search("Agenda", area: fixture.f.area.id)
                #expect(page.issues.isEmpty)
                #expect(page.total == 3)
                #expect(Set(page.hits.map { $0.source.id }).count == 3)
                #expect(page.hits.filter { ExternalWorkspaceAdapter.isMail($0.source) }.count == 2)
                let source = try #require(page.hits.first?.source)
                #expect(source.localOnly && source.account == fixture.account.id && source.area == fixture.f.area.id)
                let text = try await fixture.read(source)
                #expect(text.contains("Agenda") && !text.contains("Private alias") && !text.contains("Safe message"))
                let absent = try await fixture.search("private unrelated search phrase")
                #expect(absent.issues.isEmpty && absent.total == 0)
                try peer.mode("reset")
                await #expect(throws: (any Error).self) { try await fixture.read(source) }
                #expect(peer.calls.contains("EXAMINE") && peer.calls.contains("FETCH"))
                #expect(Set(peer.calls).isDisjoint(with: ["STORE","SELECT","COPY","MOVE","APPEND","EXPUNGE"]))
                let before = peer.calls.count
                try await fixture.f.service.store.update { state in
                    state.components.settings[fixture.binding.id] = .object([
                        "connection":.id(fixture.account.id), "operations":.array([])])
                }
                let revoked = try await fixture.search("Agenda")
                #expect(revoked.hits.isEmpty && revoked.issues.first?.reason == .unauthorized)
                await #expect(throws: (any Error).self) { try await fixture.read(source) }
                #expect(before == peer.calls.count)
            }
        }
    }

    @Test func driveOmitsPathsChecksExactETagAndRejectsReplacedAuthority() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await Fixture(root, drive: true)
        let initial = await fixture.f.service.store.snapshot()
        let frozen = try ExternalWorkspaceAdapter().freeze(in: initial)
        @Sendable func page(_ revision: String) -> CJ {
            .object(["status":.string("partial"), "items":.array([
                .object(["path":.string("secret-parent/Budget"), "kind":.string("file"),
                         "name":.string("Budget"), "etag":.string(revision)]),
                .object(["path":.string("other"), "name":.string("Budget password: test-only"),
                         "etag":.string("restricted")])
            ])])
        }
        let result = try await ExternalWorkspaceAdapter.$testService.withValue({ request in
            #expect(request.operation["id"] == .string("browse"))
            #expect(request.input == .object(["resource": .string("dav")]))
            return page("1")
        }) { try await fixture.search("Budget") }
        #expect(result.total == 1 && result.issues.first?.reason == .partial)
        let hit = try #require(result.hits.first)
        #expect(!ExternalWorkspaceAdapter.isMail(hit.source))
        let encoded = String(decoding: try JSONEncoder().encode(hit), as: UTF8.self)
        #expect(!encoded.contains("secret-parent"))
        #expect(ExternalWorkspaceAdapter().allows(hit.source, frozen: frozen, in: initial))
        await ExternalWorkspaceAdapter.$testService.withValue({ _ in page("2") }) {
            await #expect(throws: (any Error).self) { try await fixture.read(hit.source) }
        }
        let lost = try await ExternalWorkspaceAdapter.$testService.withValue({ _ in throw ServiceTransportError.connection }) {
            try await fixture.search("Budget")
        }
        #expect(lost.hits.isEmpty && lost.issues.first?.reason == .offline)
        var changed = initial
        var row = try #require(changed.components.connections[fixture.account.id]?.objectValue)
        row["generation"] = .id(UUID())
        changed.components.connections[fixture.account.id] = .object(row)
        #expect(!ExternalWorkspaceAdapter().allows(hit.source, frozen: frozen, in: changed))
        #expect(throws: (any Error).self) { try changed.validateWorkspaceSource(hit.source) }
    }

    enum InboxScope: CaseIterable { case ordinary, lookup, messageOnly }

    @Test(arguments: InboxScope.allCases)
    func localModelCannotBorrowAnInboxOrReuseARevokedDevice(_ scope: InboxScope) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await Fixture(root)
        let store = fixture.f.service.store
        let model = ModelProfile(name: "Local fixture", kind: .mock, endpoint: "", model: "test")
        try await store.update { state in
            state.app.chats = [fixture.chat]
            state.app.models = [model]
            state.revise()
        }
        let initial = await store.snapshot()
        var choice = TurnSelection(revision: try #require(initial.contextRevision))
        choice.modelID = model.id
        choice.lookup = scope == .lookup
        choice.preferenceRevision = initial.app.settings.preferenceRevision
        if scope == .messageOnly { choice.messageOnly = true }
        let route = try #require(ChatModelRoute(model, in: initial.app))
        let input = NewMessage(text: "Find Agenda", modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: scope == .ordinary ? nil : choice,
            expectedRoute: route, requestID: UUID())
        let device = fixture.f.remote.id
        _ = try await fixture.f.service.message(in: fixture.chat.id, input: input, deviceID: device)
        let claim = try #require(try await store.claimQueuedReply())
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let basis = try #require(pin.basis)
        #expect(basis.defaultTools == (scope != .messageOnly))
        #expect((basis.workspaceRead != nil) == (scope != .messageOnly))
        let search = WorkspaceSearchRequest(workspace: fixture.account.workspace, draft: OptionsRequest(fixture.chat),
                                           query: "Agenda", area: fixture.f.area.id, kind: .external)
        func searchInbox() async throws -> WorkspaceSearchPage {
            try await fixture.gateway.searchWorkspace(search, caller: .run(pin), in: await store.snapshot(),
                                                       host: fixture.f.service.host, store: store)
        }
        try await ExternalWorkspaceAdapter.$testService.withValue({ _ in
            Issue.record("A workspace query cannot spend the view's inbox permission.")
            throw ServiceTransportError.connection
        }) {
            if scope != .messageOnly {
                // Discovery cannot spend the inbox view's own authority.
                let result = try await searchInbox()
                #expect(result.total == 0 && result.hits.isEmpty && result.issues.first?.reason == .unauthorized)
            } else {
                await #expect(throws: OperationGateway.Denied.self) { try await searchInbox() }
            }
            try await store.update { state in
                state.app.devices.removeAll { $0.id == device }
                state.revise()
            }
            await #expect(throws: (any Error).self) { try await searchInbox() }
        }
    }

    @Test func privatePinsAreNotPortableAcrossTasksOrVersions() throws {
        let first = WorkspaceMailIndex(), second = WorkspaceMailIndex()
        let row: CJ = .object(["id":.string("view"),"version":.string("a")])
        let next: CJ = .object(["id":.string("task"),"version":.string("b")])
        try first.record(row: row, object: "1", revision: "x")
        #expect(throws: (any Error).self) { try second.stamp(row) }
        try second.record(row: next, object: "1", revision: "x")
        #expect(try first.stamp(row) == second.stamp(next))
        #expect(throws: (any Error).self) { try second.record(row: next, object: "2", revision: "x") }
        let third = WorkspaceMailIndex()
        try third.record(row: next, object: "1", revision: "y")
        #expect(try first.stamp(row) != third.stamp(next))
    }

    @Test func neverDispatchActionsOrBodyPreviewsEvenWithAReadEffect() {
        for name in ["extract", "open", "change", "compose", "refresh", "thread", "find"] {
            let op: CJ = .object(["id":.string(name), "effects":.array([.string("read"),.string("outbound")]),
                "availability":.array([.string("view")]),"execution":.object(["adapter":.string("host"),
                "capability":.string("service"),"action":.string("read"),"version":.int(1),
                "profile":.object(["id":.string("imap")])])])
            #expect(WorkspaceListProfile(op) == nil)
        }
    }
}
#endif
