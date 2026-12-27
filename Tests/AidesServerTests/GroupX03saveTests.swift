#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct GroupX03saveTests {
    private static let folder = "/Work Space"

    /// Only the provider and picker are fixtures. The two paired clients
    /// exercise the real approval, download, preview and disk-write paths.
    @Test(arguments: [true, false])
    func nextcloudSaveRequiresSeparateLiveConsent(allowSave: Bool) async throws {
        try await GroupX03aLoginTests().isolatedNextcloud { root, transport in
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport: transport)) {
                let fixture = try await AccountFixture(root.appending(path: "workspace"))
                let output = root.appending(path: "output")
                try LocalImport.makeDirectory(output)
                try await exercise(fixture, transport: transport, output: output, allowSave: allowSave)
            }
        }
    }

    private func install(_ f: AccountFixture) async throws -> (UUID, UUID) {
        let manifest = """
        {"id":"webdav","name":"Files","schemaVersion":1,"version":"1.3.0","minAidesVersion":"0.8.3",
         "connectors":[{"id":"nextcloud","name":"Nextcloud","entry":"connector/nextcloud.json"}],
         "views":[{"id":"nextcloud","name":"Files","entry":"views/files.json","requires":["connector:nextcloud"]}]}
        """
        let local = ["filelist":"list", "preview":"preview", "save":"create"].map { key, action in
            """
            {"id":"\(key)","name":"Local","effects":["\(action == "create" ? "create" : "read")"],
             "availability":["view"],"resources":["dav"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"file","action":"\(action)","version":1}}
            """
        }
        let connector = """
        {"connections":[{"id":"nextcloud","origin":"https://nextcloud.invalid"}],
         "resources":[{"id":"dav","type":"resource"}],"operations":[\(local.joined(separator: ",")),
          {"id":"download","name":"Download","effects":["read","outbound"],"availability":["view"],
           "resources":["dav"],"connection":"nextcloud","input":{"type":"object","additionalProperties":true},
           "output":{"type":"object","additionalProperties":true},"execution":{"adapter":"host","capability":"service",
           "action":"read","version":1,"profile":{"id":"nextcloud"}}}]}
        """
        let view = """
        {"title":"Files","layout":[{"type":"text","text":"Files"}],
         "dataSources":[{"id":"filelist","operation":"filelist"}],
         "actions":[{"id":"download","operation":"download","input":{"path":"notes.txt"}},
                    {"id":"preview","operation":"preview","input":{"handle":"$result.file"}},
                    {"id":"save","operation":"save","input":{"handle":"$result.file",
                     "directory":"$data.filelist.directory","name":"Copy.txt"}}]}
        """
        // Replay the same calls against the packaged connector when available.
        let external = try ProcessInfo.processInfo.environment["AIDES_TEST_NEXTCLOUD_ARCHIVE"].map {
            let archive = try ComponentArchive.unpack(Data(contentsOf: URL(filePath: $0)))
            let (manifest, _) = try PackageContract(files: archive.files).validate()
            let path = try manifest.fixtureConnectorPath("nextcloud")
            return try #require(archive.files[path])
        }
        let archive = LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
            "connector/nextcloud.json": external ?? Data(connector.utf8), "views/files.json": Data(view.utf8)])
        let registry = ComponentRegistry(workspace: f.service.host.directory, testImports: true)
        let token = UUID()
        try archive.stage(in: registry.workspace, id: token)
        let state = await f.service.store.snapshot()
        let receipt = try await OperationGateway(registry: registry).manage(.object([
            "action": .string("install"), "token": .id(token), "hostCapabilities": HostCapability.advertisement,
            "revision": .int(state.contextRevision ?? 0)]), device: f.owner.id, service: f.service)
        let id = try receipt.identifier("installation")
        let workspace = try #require(state.workspaceID)
        try await f.service.store.update { $0.components.areaMembers = [f.area.id: [id.uuidString]] }
        let start = try await f.manage("nextcloudBegin", [
            "workspaceID": .id(workspace), "entry": .string("nextcloud"), "installation": .id(id),
            "name": .string("Work"), "endpoint": .string("https://origin.test:8443/cloud"),
            "privateNetwork": .bool(false), "confirmed": .bool(true), "scopes": .array([.string("dav.list"), .string("dav.read")])])
        let poll = ["workspaceID": CJ.id(workspace), "flow": try #require(start["flow"])]
        _ = try await f.manage("nextcloudPoll", poll)
        let connected = try await f.manage("nextcloudPoll", poll)
        return (id, try connected.identifier("connection"))
    }

    private func exercise(_ f: AccountFixture, transport: ServiceTransport, output: URL, allowSave: Bool) async throws {
        let (installation, account) = try await install(f)
        let store = f.service.store
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let both = CJ.array([.string("display"), .string("storage")])
        let path = output.appending(path: "Copy.txt")
        let data = Data("file-body".utf8)
        func bind(_ allowed: CJ) async throws -> ComponentBinding {
            let pin = try ComponentFilePin.choose(output, directory: true)
            let grant = ComponentFileGrant(pin: pin, actions: ["create"], resource: Self.folder,
                installation: installation.uuidString, area: f.area.id, entry: "nextcloud", binding: nil)
            let key = UUID()
            try JSONEncoder().encode(grant).write(to: registry.data.appending(path: key.uuidString + ".file-grant"))
            return try await store.update { state in
                let connector = try state.saveBinding(.object(["installation": .id(installation), "area": .id(f.area.id),
                    "kind": .string("connector"), "entry": .string("nextcloud"), "connection": .id(account),
                    "fileTokens": .object(["output": .id(key)]), "resources": .array([.string(Self.folder)]),
                    "operations": .array(["download","filelist","preview","save"].map(CJ.string)),
                    "dataPurposes": both, "resourcePurposes": .object([Self.folder: allowed])]),
                    registry: registry, device: f.owner.id)
                let page = try state.saveBinding(.object(["installation": .id(installation), "area": .id(f.area.id),
                    "kind": .string("view"), "entry": .string("nextcloud"), "connector": .id(connector)]),
                    registry: registry, device: f.owner.id)
                return try state.activeBinding(page)
            }
        }
        func invoke(_ page: ComponentBinding, _ name: String, _ input: [String:CJ] = [:],
                    device: UUID? = nil, approve: Bool? = nil) async throws -> CJ {
            let key = UUID()
            let caller = device ?? f.remote.id
            var fields: [String:CJ] = ["action": .string("invoke"), "hostCapabilities": HostCapability.advertisement,
                "binding": .id(page.id), "version": .int(page.version), "area": .id(page.area), "operation": .string(name),
                "requestID": .id(key), "presentationVersion": .int(4), "readOnly": .bool(name == "filelist"),
                "source": .string(name), "input": .object(input)]
            let delivery = name == "download" ? ComponentDelivery(testHostHandler: {
                try await ServiceHost.execute($0, transport: transport)
            }) : ComponentDelivery()
            let result = try await f.service.invokePage(.object(fields), device: caller, delivery: delivery)
            guard let approve else { return result }
            try #require(result["status"] == .string("waiting"))
            let pending = await store.snapshot().components.receipts[key]
            #expect(pending?["payload"] == nil && pending?["review"] == nil && pending?["summary"] == nil)
            #expect(!FileManager.default.fileExists(atPath: path.path))
            fields["action"] = .string("approve")
            fields["approval"] = .id(key)
            if name == "save", approve {
                // A second paired client reviews this exact invocation. Only
                // the initiating device may pick up the private result once.
                fields["inspect"] = .bool(true)
                let inspection = CJ.object(fields)
                await #expect(throws: (any Error).self) {
                    try await f.service.invokePage(inspection, device: UUID())
                }
                let review = try await f.service.invokePage(inspection, device: f.owner.id)
                fields["inspect"] = nil
                fields["reviewDigest"] = review["reviewDigest"]
                fields["allow"] = .bool(true)
                let status = try await f.service.invokePage(.object(fields), device: f.owner.id)
                try #require(status == .object(["status": .string("ok")]))
                fields["allow"] = nil
                fields["reviewDigest"] = nil
                fields["pickup"] = .bool(true)
                let pickup = CJ.object(fields)
                await #expect(throws: (any Error).self) {
                    try await f.service.invokePage(pickup, device: f.owner.id)
                }
                let reply = try await f.service.invokePage(pickup, device: caller)
                let duplicate = try await f.service.invokePage(pickup, device: caller)
                #expect(duplicate == status)
                return reply
            }
            fields["allow"] = .bool(approve)
            return try await f.service.invokePage(.object(fields), device: caller, delivery: delivery)
        }
        func inputs(_ page: ComponentBinding) async throws -> [String:CJ] {
            let listing = try await invoke(page, "filelist")
            let input: [String:CJ] = ["path": .string("notes.txt"), "etag": .string("\"file-v2\"")]
            let reply = try await invoke(page, "download", input, approve: true)
            let file = try #require(reply["data"]?["file"])
            let preview = try await invoke(page, "preview", ["handle": file])
            #expect(preview["data"]?["preview"]?["text"] == .string("file-body"))
            return ["handle": file, "name": .string("Copy.txt"), "directory": try #require(listing["data"]?["directory"])]
        }

        if allowSave {
            let page = try await bind(both)
            let input = try await inputs(page)
            let saved = try await invoke(page, "save", input, approve: true)
            #expect(saved["data"]?["items"]?.list.first?["status"] == .string("ok"))
            #expect(try Data(contentsOf: path) == data)
            let id = try #require(saved["data"]?["receipt"]?.uuid)
            let row = await store.snapshot().components.receipts[id]
            #expect(row?["resultDigest"] == nil)
            let journal = row?["fileJournal"]
            #expect(journal == .object(["items": .array([.object(["index": .int(0), "status": .string("ok")])])]))
            await #expect(throws: (any Error).self) { try await invoke(page, "save", input) }
            return
        }

        let viewOnly = try await bind(.array([.string("display")]))
        let temporary = try await inputs(viewOnly)
        await #expect(throws: (any Error).self) { try await invoke(viewOnly, "save", temporary) }
        let saveOnly = try await bind(.array([.string("storage")]))
        await #expect(throws: (any Error).self) { try await invoke(saveOnly, "download", ["path": .string("notes.txt")]) }

        let page = try await bind(both)
        let revoked = try await inputs(page)
        let token = try #require(revoked["handle"]?["handle"]?.stringValue)
        await HostFileVault.shared.revoke(token)
        await #expect(throws: (any Error).self) { try await invoke(page, "save", revoked) }

        let input = try await inputs(page)
        let directory = try #require(input["directory"])
        let stale = temporary.merging(["directory": directory]) { _, new in new }
        await #expect(throws: (any Error).self) { try await invoke(page, "save", stale) }
        await #expect(throws: (any Error).self) { try await invoke(page, "save", input, device: f.owner.id) }
        var descriptor = try #require(input["handle"]?.objectValue)
        descriptor["digest"] = .string(String(repeating: "0", count: 64))
        let forged = input.merging(["handle": .object(descriptor)]) { _, new in new }
        await #expect(throws: (any Error).self) { try await invoke(page, "save", forged) }
        let denied = try await invoke(page, "save", input, approve: false)
        #expect(denied["status"] == .string("denied"))
        // Device identity alone is insufficient if an old credential was
        // removed and the same device ID paired again.
        try await store.update { state in state.tokenOwners[Host.digest(Host.token())] = f.remote.id }
        await #expect(throws: (any Error).self) { try await invoke(page, "save", input) }
        let fresh = try await inputs(page)
        let waiting = try await invoke(page, "save", fresh)
        let approval = try #require(waiting["approval"])
        // Revocation after review must also stop the previously approved path.
        let connector = try await store.snapshot().pageConnector(page).id
        let original = try #require(await store.snapshot().components.settings[connector]?.objectValue)
        for (field, value) in [("expires", CJ.int(1)), ("dataPurposes", .array([.string("display")])),
                               ("operations", .array([.string("save"), .string("filelist")])),
                               ("resources", .array([.string("/Other")]))] {
            try await store.update { state in
                state.components.settings[connector] = .object(original.merging([field: value]) { _, new in new })
            }
            await #expect(throws: (any Error).self) { try await invoke(page, "save", fresh) }
        }
        // Restore the choices in the fixture and rotate only the principal,
        // leaving the connector ID, generation, area, folder and device intact.
        try await store.update { state in
            state.components.settings[connector] = .object(original)
            var row = try #require(state.components.connections[account]?.objectValue)
            row["generation"] = .id(UUID())
            state.components.connections[account] = .object(row)
        }
        await #expect(throws: (any Error).self) { try await invoke(page, "save", fresh) }
        await #expect(throws: (any Error).self) {
            try await f.service.invokePage(.object(["action": .string("approve"), "approval": approval, "allow": .bool(true),
                "binding": .id(page.id), "version": .int(page.version), "area": .id(page.area),
                "hostCapabilities": HostCapability.advertisement]), device: f.remote.id)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
    }
}
#endif
