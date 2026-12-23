#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HTTPAccountTests {
    private func install(_ f: AccountFixture) async throws -> UUID {
        let manifest = #"""
        {"id":"legacy","name":"Legacy","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"web","name":"Web","entry":"connector/web.json"}],
         "views":[{"id":"results","name":"Results","entry":"views/results.json","requires":["connector:web"]}]}
        """#
        let connector = #"""
        {"connections":[{"id":"account","origin":"https://example.org"}],
         "operations":[{"id":"list","connection":"account","name":"List","input":{"type":"object"},"output":{"type":"object"},
             "availability":["agent","view"],"effects":["read","outbound"],"execution":{"adapter":"http","method":"GET","url":"https://example.org/list"}}]}
        """#
        let view = #"{"title":"Results","dataSources":[{"id":"items","operation":"list"}],"layout":[{"type":"text","text":"Results"}]}"#
        let files = ["component.json":Data(manifest.utf8),"connector/web.json":Data(connector.utf8),
                     "views/results.json":Data(view.utf8)]
        return try await f.service.store.update { state in
            try ComponentRegistry(workspace:f.service.host.directory).install(LocalImport(source:"test",files:files),state:&state)
            return try #require(state.installed?.values.first { $0.manifest.id == "legacy" }?.installation)
        }
    }

    @Test func oldAndNewCredentialsUseOnlyTheirOwnStorage() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let component = try await install(f)
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        let fields: [String:CJ] = ["installation":.id(component),"entry":.string("web"),
            "origin":.string("https://example.org"),"name":.string("Example")]
        // Simulate an existing pre-upgrade API-key reference.
        let old = UUID()
        try f.service.host.saveAPIKey("previous",for:old)
        let row = CJ.object(fields.merging(["id":.id(old)]) { _,v in v })
        try await f.service.store.update { $0.components.connections[old] = row }
        #expect(try f.vault.httpKey(for:old,in:await f.service.store.snapshot()) == "previous")
        let fresh = fields.merging(["workspaceID":.id(workspace),"secret":.string("new-key")]) { _,v in v }
        for field in [["owner":CJ.id(f.owner.id)],["workspaceID":.id(UUID())],
                      ["secret":.string("invalid\r\nkey")],["origin":.string("https://example.net")]] {
            let invalid = fresh.merging(field) { _,v in v }
            await #expect(throws:(any Error).self) { try await f.manage("connect",invalid,as:f.remote.id) }
        }
        let reply = try await f.manage("connect",fresh,as:f.remote.id)
        let id = try reply.identifier("connection")
        #expect(reply == .object(["connection":.id(id)]))
        let current = await f.service.store.snapshot()
        #expect(current.components.connections[id]?["owner"]?.uuid == f.owner.id)
        #expect(current.components.connections[id]?["authorizedBy"]?.uuid == f.remote.id)
        #expect(try f.vault.httpKey(for:id,in:current) == "new-key")
        #expect(throws:StorageError.self) { try f.service.host.apiKey(for:id) }
        let status = try await f.manage("accountStatus",["workspaceID":.id(workspace),"connection":.id(id)],as:f.remote.id)
        #expect(status == .object(["status":.string("connected"),"canRotate":.bool(true)]))
        let rotation: [String:CJ] = ["workspaceID":.id(workspace),"connection":.id(old),"secret":.string("renovated")]
        let updated = try await f.manage("rotateAccount",rotation,as:f.remote.id).identifier("connection")
        #expect(updated != old)
        #expect(throws:StorageError.self) { try f.service.host.apiKey(for:old) }
        await #expect(throws:(any Error).self) { try await f.manage("rotateAccount",rotation) }
        _ = try await f.service.revoke(f.remote.id)
        let latest = await f.service.store.snapshot()
        try f.vault.reconcile(latest)
        #expect(try f.vault.httpKey(for:updated,in:latest) == "renovated")
        #expect(try f.vault.httpKey(for:id,in:latest) == "new-key")
        let serialized = try JSONEncoder().encode(latest)
        #expect(serialized.range(of:Data("renovated".utf8)) == nil)
        #expect(serialized.range(of:Data("new-key".utf8)) == nil)
        _ = try await f.manage("disconnect",["connection":.id(updated)])
        #expect(throws:ComponentAdapterError.self) { try f.vault.httpKey(for:updated,in:latest) }
        #expect(try f.vault.httpKey(for:id,in:latest) == "new-key")
        _ = try await f.manage("uninstall",["installation":.id(component)])
        #expect(throws:ComponentAdapterError.self) { try f.vault.httpKey(for:id,in:latest) }
    }

    @Test func remoteRegistrationSupportsBoundReadsAndInvalidatesBeforeSecondUse() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let component = try await install(f)
        let fields: [String:CJ] = ["installation":.id(component),"entry":.string("web"),"origin":.string("https://example.org"),
            "name":.string("Example"),"secret":.string("private-key")]
        let id = try await f.manage("connect",fields,as:f.remote.id).identifier("connection")
        try await f.service.store.update { state in
            state.components.areaMembers?[f.area.id,default:[]].append(component.uuidString)
        }
        let source = CJ.object(["installation":.id(component),"entry":.string("web"),"kind":.string("connector"),
            "connection":.id(id),"area":.id(f.area.id),"operations":.array([.string("list")])])
        _ = try await f.manage("bind",["binding":source],as:f.remote.id)
        let connector = try #require(await f.service.store.snapshot().bindings?.last)
        let view = CJ.object(["installation":.id(component),"kind":.string("view"),"area":.id(f.area.id),
            "entry":.string("results"),"connector":.id(connector.id)])
        _ = try await f.manage("bind",["binding":view],as:f.remote.id)
        let page = try #require(await f.service.store.snapshot().bindings?.last)
        let transport = ComponentDelivery(transport:{ request in
            let url = try #require(request.url)
            #expect(url.absoluteString == "https://example.org/list")
            #expect(request.value(forHTTPHeaderField:"Authorization") == "Bearer private-key")
            let response = try #require(HTTPURLResponse(url:url,statusCode:200,httpVersion:"HTTP/1.1",
                headerFields:["Content-Type":"application/json"]))
            return (Data("{}".utf8),response)
        })
        let result = try await f.call(page,"list",using:transport)
        #expect(result["status"] == .string("ok"))
        #expect(try JSONEncoder().encode(result).range(of:Data("private-key".utf8)) == nil)
        let catalog = try await f.manage("catalog",[:],as:f.remote.id)
        let visible = try #require(catalog["connections"]?.list.first { $0["id"]?.uuid == id })
        #expect(Set(visible.objectValue?.keys.map { $0 } ?? []) == ["name","entry","origin","installation","id"])
        _ = try await f.manage("rotateAccount",["connection":.id(id),"secret":.string("new-key")])
        await #expect(throws:(any Error).self) { try await f.call(page,"list",using:transport) }
    }

    @Test func legacyFilesCannotRedirectReadsOrRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let component = try await install(f)
        let id = UUID()
        let row = CJ.object(["installation":.id(component),"entry":.string("web"),"id":.id(id),
                             "origin":.string("https://example.org"),"name":.string("Previous")])
        try await f.service.store.update { $0.components.connections[id] = row }
        let state = await f.service.store.snapshot()
        let unrelated = root.appending(path:"unrelated")
        try FileManager.default.createDirectory(at:unrelated,withIntermediateDirectories:false,
            attributes:[.posixPermissions:0o700])
        let item = unrelated.appending(path:id.uuidString)
        try Data("unrelated".utf8).write(to:item)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:item.path)
        let credentials = root.appending(path:"credentials")
        try FileManager.default.createSymbolicLink(at:credentials,withDestinationURL:unrelated)
        #expect(throws:ComponentAdapterError.self) { try f.vault.httpKey(for:id,in:state) }
        #expect(throws:ComponentAdapterError.self) { try f.service.host.deleteComponentSecrets([id:row]) }
        #expect(FileManager.default.fileExists(atPath:item.path))
        try FileManager.default.removeItem(at:credentials)
        try FileManager.default.createDirectory(at:credentials,withIntermediateDirectories:false,
            attributes:[.posixPermissions:0o700])
        try FileManager.default.createSymbolicLink(at:credentials.appending(path:id.uuidString),withDestinationURL:item)
        #expect(throws:ComponentAdapterError.self) { try f.vault.httpKey(for:id,in:state) }
        try f.service.host.deleteComponentSecrets([id:row])
        #expect(FileManager.default.fileExists(atPath:item.path))
    }

    @Test func scopedStatusIsLocalAndFiltered() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect(as:f.remote.id)
        let query: [String:CJ] = ["connection":.id(account.id),"workspaceID":.id(account.workspace)]
        let unsupported = try await f.manage("probeAccount",query,as:f.remote.id)
        #expect(unsupported == .object(["status":.string("unavailable")]))
        await #expect(throws:(any Error).self) { try await f.manage("probeAccount",query,as:UUID()) }
        let status = try await f.manage("accountStatus",query,as:f.remote.id)
        #expect(status == .object(["status":.string("connected"),"canRotate":.bool(true)]))
        await #expect(throws:(any Error).self) { try await f.manage("accountStatus",query,as:UUID()) }
        await #expect(throws:(any Error).self) {
            try await f.manage("accountStatus",["connection":.id(account.id),"workspaceID":.id(UUID())])
        }
        try f.vault.remove(account.generation)
        #expect(try await f.manage("accountStatus",query)["status"] == .string("unavailable"))
    }
}
#endif
