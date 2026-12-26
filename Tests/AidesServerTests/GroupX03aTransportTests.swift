#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension GroupX03aLoginTests {
    /// Real management login, one resource binding, page approval, network
    /// command and read-back. The fixture rejects calls outside its own root.
    @Test func selectedRootVersionsAndConditionalCopy() async throws {
        try await isolatedNextcloud { root, transport in
            let fixture = try await AccountFixture(root.appending(path: "workspace"))
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport: transport)) {
                try await exerciseFiles(fixture, transport: transport)
            }
        }
    }

    private func exerciseFiles(_ f: AccountFixture, transport: ServiceTransport) async throws {
        let manifest = """
        {"id":"webdav","name":"Demo","schemaVersion":1,"version":"1.3.0","minAidesVersion":"0.8.3",
         "connectors":[{"id":"nextcloud","name":"Nextcloud","entry":"connector/nextcloud.json"}],
         "views":[{"id":"files","name":"Files","entry":"views/files.json","requires":["connector:nextcloud"]}]}
        """
        let routes = GroupX03a.routes.filter { ["browse","versions","download","copy","move"].contains($0.operation) }
        let definitions = routes.map { route in
            """
            {"id":"\(route.operation)","name":"File","effects":["\(route.action)","outbound"],"availability":["view"],
             "resources":["dav"],"connection":"nextcloud","input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"service","action":"\(route.action)","version":1,
             "profile":{"id":"nextcloud"}}}
            """
        }
        let connector = """
        {"connections":[{"id":"nextcloud","origin":"https://nextcloud.invalid"}],
         "resources":[{"id":"dav","type":"resource"}],"operations":[\(definitions.joined(separator: ","))]}
        """
        let actions = routes.dropFirst().map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let view = """
        {"title":"Files","layout":[{"type":"text","text":"Files"}],
         "dataSources":[{"id":"browse","operation":"browse"}],"actions":[\(actions.joined(separator: ","))]}
        """
        let full = try ProcessInfo.processInfo.environment["AIDES_TEST_NEXTCLOUD_ARCHIVE"].map {
            try ComponentArchive.unpack(Data(contentsOf: URL(filePath: $0)))
        }
        let entry = full == nil ? "files" : "nextcloud"
        let archive = full ?? LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
            "connector/nextcloud.json": Data(connector.utf8), "views/files.json": Data(view.utf8)])
        let registry = ComponentRegistry(workspace: f.service.host.directory, testImports: true)
        let token = UUID()
        try archive.stage(in: f.service.host.directory, id: token)
        let before = await f.service.store.snapshot()
        let installed = try await OperationGateway(registry: registry).manage(
            .object(["action": .string("install"), "token": .id(token), "revision": .int(before.contextRevision ?? 0),
                     "hostCapabilities": HostCapability.advertisement]), device: f.owner.id, service: f.service)
        let id = try installed.identifier("installation")
        try await f.service.store.update { state in
            state.components.areaMembers = [f.area.id: [id.uuidString]]
        }
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        let scopes = Set(routes.flatMap(\.scopes))
        let start = try await f.manage("nextcloudBegin", [
            "workspaceID": .id(workspace), "entry": .string("nextcloud"), "installation": .id(id),
            "name": .string("Work"), "endpoint": .string("https://origin.test:8443/cloud"),
            "privateNetwork": .bool(false), "confirmed": .bool(true), "scopes": .array(scopes.sorted().map(CJ.string))])
        let poll = ["workspaceID": CJ.id(workspace), "flow": try #require(start["flow"])]
        _ = try await f.manage("nextcloudPoll", poll)
        let connected = try await f.manage("nextcloudPoll", poll)
        let account = try connected.identifier("connection")
        let page = try await f.service.store.update { state -> ComponentBinding in
            try state.saveBinding(.object(["installation": .id(id), "area": .id(f.area.id), "kind": .string("connector"),
                "entry": .string("nextcloud"), "resources": .array([.string("/Work Space")]), "connection": .id(account),
                "dataPurposes": .array([.string("display")]),
                "operations": .array(routes.map { .string($0.operation) })]), registry: registry, device: f.owner.id)
            let connector = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation": .id(id), "area": .id(f.area.id), "kind": .string("view"),
                "entry": .string(entry), "connector": .id(connector.id)]), registry: registry, device: f.owner.id)
            return try #require(state.bindings?.last)
        }
        let delivery = ComponentDelivery(testHostHandler: { try await ServiceHost.execute($0, transport: transport) })
        func invoke(_ name: String, input: [String:CJ] = [:]) async throws -> CJ {
            let key = UUID()
            var fields: [String:CJ] = ["action": .string("invoke"), "hostCapabilities": HostCapability.advertisement,
                "binding": .id(page.id), "version": .int(page.version), "area": .id(page.area), "operation": .string(name),
                "requestID": .id(key), "presentationVersion": .int(4), "readOnly": .bool(name == "browse"),
                "input": .object(input)]
            let result = try await f.service.invokePage(.object(fields), device: f.remote.id, delivery: delivery)
            if result["status"] != .string("waiting") {
                #expect(name == "browse")
                return result
            }
            fields["action"] = .string("approve")
            fields["approval"] = .id(key)
            fields["allow"] = .bool(true)
            let state = await f.service.store.snapshot()
            fields["reviewDigest"] = try state.reviewPage(key, payload: .object(fields), device: f.remote.id)["reviewDigest"]
            return try await f.service.invokePage(.object(fields), device: f.remote.id, delivery: delivery)
        }
        // A failed folder lookup must still produce a page state and a
        // matching summary. Only rate limits should expose a retry delay.
        for (code, status) in [(401, "restricted"), (403, "restricted"), (404, "unavailable"),
                               (405, "unsupported"), (501, "unsupported"), (429, "rateLimited"), (503, "rateLimited")] {
            let response = try await invoke("browse", input: ["path": .string("status-\(code)")])
            let data = try #require(response["data"])
            let summary = try #require(data["summary"]?.list.first)
            let retry: CJ? = status == "rateLimited" ? .int(37) : nil
            #expect(data["items"] == .array([]))
            for output in [data, summary] {
                #expect(output["status"] == .string(status))
                #expect(output["retryAfter"] == retry)
            }
        }
        let listing = try await invoke("browse")
        let selected = try #require(listing["data"]?["items"]?.list.first)
        let item = ["path": try #require(selected["path"]), "etag": try #require(selected["etag"])]
        #expect(item == ["path": .string("notes.txt"), "etag": .string("\"file-v2\"")])
        let versions = try await invoke("versions", input: item)
        #expect(versions["data"]?["items"]?.list.first?["name"] == .string("1740000000"))
        let download = try await invoke("download", input: item)
        let expected = ComponentAdapterHost.digest(Data("file-body".utf8))
        #expect(download["data"]?["file"]?["digest"] == .string(expected))
        #expect(download["data"]?["file"]?["kind"] == .string("staged"))
        for (action, destination) in [("copy","copy.txt"), ("move","moved.txt")] {
            let result = try await invoke(action, input: item.merging(["destination": .string(destination)]) { _,v in v })
            #expect(result["data"]?["status"] == .string("verified"))
        }
        let updated = try await invoke("browse")
        #expect(updated["data"]?["items"]?.list.compactMap { $0["name"]?.stringValue } == ["copy.txt","moved.txt"])
        let stale = try await invoke("versions", input: item)
        #expect(stale["data"]?["status"] == .string("unavailable"))
    }
}
#endif
