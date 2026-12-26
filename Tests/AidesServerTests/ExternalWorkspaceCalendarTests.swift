#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension ExternalWorkspaceAdapterTests {
    @Test func brokerChecksApplePermissionBeforeAndAfterAnAuthorizedList() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let store = f.service.store
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let gateway = OperationGateway(registry: registry)
        let manifest = #"""
        {"id":"schedule","name":"Calendar","schemaVersion":1,"minAidesVersion":"0.8.1","version":"1.0.0",
         "connectors":[{"id":"events","name":"Events","entry":"connector/events.json"}],
         "views":[{"id":"calendar","name":"Calendar","entry":"views/calendar.json","requires":["connector:events"]}]}
        """#
        let operation = #"""
        {"resources":[{"id":"apple","type":"resource"}],"operations":[{"id":"list","name":"List",
         "availability":["view","agent"],"resources":["apple"],"effects":["read"],
         "execution":{"adapter":"host","capability":"apple","version":1,"profile":{"id":"apple.calendar"},"action":"read"},
         "input":{"type":"object","additionalProperties":false,"properties":{"start":{"type":"string"},"end":{"type":"string"}}},
         "output":{"type":"object"}}]}
        """#
        let page = #"""
        {"title":"Calendar","dataSources":[{"id":"events","operation":"list"}],"layout":[{"type":"text","text":"Test"}]}
        """#
        let source = LocalImport(source: "fixture", files: ["component.json":Data(manifest.utf8),
            "connector/events.json":Data(operation.utf8), "views/calendar.json":Data(page.utf8)])
        let (workspace, binding) = try await store.update { state -> (UUID, UUID) in
            try registry.install(source, state: &state)
            let id = try #require(state.installed?.values.first(where: { $0.manifest.id == "schedule" })?.installation)
            state.components.areaMembers?[f.area.id]?.append(id.uuidString)
            try state.bind(ComponentBinding(area: f.area.id, component: id.uuidString, kind: .connector, entry: "events"))
            let binding = try #require(state.bindings?.last)
            let operations = CJ.array([.string("list")])
            state.components.settings[binding.id] = .object(["operations":operations, "resources":.array([.string("apple")]),
                "apple":.object(["device":.id(f.owner.id), "label":.string("Test"), "actions":operations,
                    "profile":.string("apple.calendar"), "revision":.int(binding.version), "cloud":.bool(false),
                    "grant":.id(UUID()), "resource":.string("test-calendar")])])
            try state.saveBinding(.object(["installation":.id(id), "area":.id(f.area.id), "kind":.string("view"),
                "entry":.string("calendar"), "connector":.id(binding.id)]), registry: registry)
            return (try #require(state.workspaceID), binding.id)
        }
        let session = UUID()
        let draft = OptionsRequest(Chat(title: "Travel", role: .task, areaID: f.second.id))
        let caller = WorkspaceCaller.page(device: f.remote.id, draft: draft)
        let input = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: "Meeting",
                                           area: f.area.id, kind: .external)
        @Sendable func search() async throws -> WorkspaceSearchPage {
            try await gateway.searchWorkspace(input, caller: caller, in: await store.snapshot(), store: store)
        }
        func receive(_ action: AppleBridgeCall.Action, ticket: AppleBridgeReply? = nil,
                     value: CJ? = nil, access: AppleAccess? = nil) async throws -> AppleBridgeReply {
            let caps = access.map { AppleCapabilities(os:"fixture", version:"0.8.1", session:.interactive,
                services:[AppleServiceStatus(profile:"apple.calendar", access:$0, operations:["list"])]) }
            return try await AppleBroker.shared.receive(AppleBridgeCall(action, workspace:workspace, session:session,
                capabilities:caps, ticket:ticket?.ticket, lease:ticket?.lease, result:value.map { AppleResult(value:$0) }),
                from:f.owner.id, in:store)
        }
        #expect(try await search().issues.first?.reason == .offline)
        _ = try await receive(.register, access:.denied)
        #expect(try await search().issues.first?.reason == .unauthorized)
        _ = try await receive(.register, access:.authorized)
        let task = Task { try await search() }
        defer { task.cancel() }
        var pending: AppleBridgeReply?
        for _ in 0..<120 {
            let reply = try await receive(.poll)
            if reply.ticket != nil { pending = reply; break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let offer = try #require(pending)
        let ticket = try await receive(.claim, ticket: offer)
        let invocation = try #require(ticket.invocation)
        #expect(invocation.origin == f.remote.id && invocation.target == f.owner.id)
        #expect(invocation.area == f.area.id && invocation.binding == binding)
        #expect(!invocation.mutation && invocation.input["query"] == nil && invocation.operation == "list")
        _ = try await receive(.check, ticket: ticket)
        _ = try await receive(.complete, ticket: ticket, value: .object(["items":.array([
            .object(["title":.string("Meeting"), "id":.string("event"), "revision":.string("v1"),
                     "start":.string("2026-12-26T10:00:00Z")])
        ])]))
        let result = try await task.value
        let reference = try #require(result.hits.first?.source)
        #expect(result.total == 1 && reference.localOnly && reference.device == f.owner.id)
        #expect(!ExternalWorkspaceAdapter.isMail(reference))
        var revoked = await store.snapshot()
        revoked.app.devices.removeAll { $0.id == f.owner.id }
        #expect(throws: (any Error).self) { try revoked.validateWorkspaceSource(reference) }
    }
}
#endif
