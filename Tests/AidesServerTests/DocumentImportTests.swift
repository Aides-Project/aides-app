import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct DocumentImportTests {
    private static func copy(_ name: String = "Notes.md", _ bytes: Data = Data("Approved copy".utf8)) -> CJ {
        .object(["name": .string(name), "digest": .string(LocalImport.digest(bytes)),
                 "content": .string(bytes.base64EncodedString())])
    }

    @Test func pairedClientsImportViewReplaceAndRevokeThroughAuthenticatedRoutes() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let sender = try await service.pair(code: service.host.createInvite(), name: "Sender")
        let other = try await service.pair(code: service.host.createInvite(), name: "Manager")
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: service)
            func post(_ input: [String: CJ], _ token: String) async throws -> Response {
                let body = ByteBuffer(bytes: try JSONEncoder().encode(input))
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: token)
                let request = Request(application: app, method: .POST, url: "/api/v1/components/manage",
                                      headers: headers, collectedBody: body, on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            func submit(_ input: [String: CJ], _ token: String) async throws -> CJ {
                let result = try await post(input, token)
                try #require(result.status == .ok)
                return try JSONDecoder().decode(CJ.self, from: #require(result.body.data))
            }
            let area = try #require(fixture.project.areaID)
            let catalog = try await submit(["action": .string("catalog"), "area": .id(area)], sender.token)
            #expect(catalog["copyImportVersion"] == .int(1))
            let workspace = try #require(catalog["workspaceID"])
            let revision = try #require(catalog["revision"]?.intValue)
            let created = try await submit(["action": .string("createCollection"), "area": .id(area), "name": .string("Library"),
                                            "revision": .int(revision)], sender.token)
            let set = try #require(created["dataset"])
            var request: [String: CJ] = ["action": .string("importDocuments"), "workspaceID": workspace,
                "area": .id(area), "dataset": set, "version": .int(0), "revision": .int(revision + 1),
                "files": .array([Self.copy()])]
            #expect(try await post(request, Host.token()).status == .unauthorized)
            let invalid: [String: CJ] = ["workspaceID": .id(UUID()), "area": .id(UUID()), "project": .id(fixture.project.id),
                "path": .string("/not-a-resource"), "device": .id(other.deviceID), "version": .int(1), "binding": .id(UUID())]
            for (field, value) in invalid {
                var changed = request
                changed[field] = value
                #expect(try await post(changed, sender.token).status.code >= 400)
            }
            #expect(try await submit(request, sender.token)["imported"] == .int(1))
            #expect(try await post(request, sender.token).status == .conflict)
            let imported = await service.store.snapshot()
            let doc = try #require(imported.documents?.first)
            #expect(imported.documents?.count == 1 && imported.components.directories.isEmpty)
            #expect(imported.bindings?.isEmpty != false && imported.installed?.isEmpty != false)
            var detail: [String: CJ] = ["action": .string("copyDetail"), "area": .id(area), "dataset": set,
                "document": .id(doc.id), "version": .int(doc.version), "workspaceID": workspace]
            #expect(try await submit(detail, other.token)["text"]?.text.contains("Approved copy") == true)
            detail["area"] = .id(UUID())
            #expect(try await post(detail, other.token).status == .forbidden)
            detail["area"] = .id(area)
            _ = try await service.revoke(sender.deviceID, deviceID: other.deviceID)
            request["revision"] = .int(revision + 2)
            request["version"] = .int(1)
            request["files"] = .array([Self.copy("Notes.md", Data("Replacement".utf8))])
            #expect(try await post(request, sender.token).status == .unauthorized)
            #expect(try await post(detail, sender.token).status == .unauthorized)
            #expect(try await submit(request, other.token)["imported"] == .int(1))
            #expect(try await post(detail, other.token).status.code >= 400)
            let registry = ComponentRegistry(workspace: service.host.directory)
            #expect(!FileManager.default.fileExists(atPath: registry.file(doc.id).path))
            let after = await service.store.snapshot()
            let replacement = try #require(after.documents?.first)
            #expect(after.documents?.count == 1 && replacement.id != doc.id)
            #expect(try LocalImport.read(registry.file(replacement.id), limit: 32) == Data("Replacement".utf8))
            let deleted = try await submit(["action": .string("deleteDataset"), "dataset": set, "area": .id(area),
                "revision": .int(revision + 3)], other.token)
            #expect(deleted == .object([:]))
            #expect(!FileManager.default.fileExists(atPath: registry.file(replacement.id).path))
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test func oldLibraryRequiresTheActiveInstallationAndCannotBypassAReadGrant() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let area = try #require(f.project.areaID)
        let id = try await f.service.store.update { state in
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let key = try #require(state.installed?.keys.first)
            let binding = ComponentBinding(area: area, component: key, kind: .connector, entry: "documents")
            try state.bind(binding)
            return binding.id
        }
        let gateway = OperationGateway(registry: registry)
        let state = await f.service.store.snapshot()
        let binding = try state.activeBinding(id)
        let installation = try #require(state.installed?[binding.component])
        var request: [String: CJ] = ["action": .string("importDocuments"), "workspaceID": .id(try #require(state.workspaceID)),
            "revision": .int(state.contextRevision ?? 0), "version": .int(binding.version),
            "area": .id(area), "binding": .id(id), "installation": .string(binding.component),
            "entry": .string(binding.entry), "generation": installation.generation.map(CJ.id) ?? .null,
            "files": .array([Self.copy()])]
        func run(_ fields: [String: CJ]) async throws -> CJ {
            try await gateway.manage(.object(fields), device: f.peer, service: f.service)
        }
        let invalid: [String: CJ] = ["generation": .id(UUID()), "entry": .string("another"), "installation": .id(UUID()),
                                    "version": .int(binding.version + 1)]
        for (key, value) in invalid {
            var changed = request
            changed[key] = value
            await #expect(throws: (any Error).self) { try await run(changed) }
        }
        #expect(try await run(request)["imported"] == .int(1))
        let updated = await f.service.store.snapshot()
        #expect(try updated.grantedDocuments(binding, slot: nil, permission: "manage").count == 1)
        try await f.service.store.update { state in
            state.components.settings[id] = .object(["slots": .object(["documents": .object([
                "dataset": .id(id), "permissions": .array([.string("list")])])])])
        }
        request["revision"] = .int(updated.contextRevision ?? 0)
        await #expect(throws: (any Error).self) { try await run(request) }
        let scoped = await f.service.store.snapshot()
        #expect(try scoped.grantedDocuments(binding, slot: nil, permission: "list").count == 1)
        #expect(throws: (any Error).self) { try scoped.grantedDocuments(binding, slot: nil, permission: "read") }
        #expect(throws: (any Error).self) { try scoped.grantedDocuments(binding, slot: nil, permission: "manage") }
    }

    @Test func malformedBatchesCannotWriteAnyFileOrGrantAPath() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let area = try #require(f.project.areaID)
        let set = ComponentDataset(area: area, name: "Reports", definition: ComponentDataset.documents)
        try await f.service.store.update { $0.components.datasets[set.id] = set }
        let state = await f.service.store.snapshot()
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let gateway = OperationGateway(registry: registry)
        let wrongDigest = CJ.object(["name": .string("new.txt"), "digest": .string("wrong"), "content": .string("YQ==")])
        let cases = [[], [Self.copy(), Self.copy()], [Self.copy("../other.txt")], [Self.copy("a\\b.md")],
                     [Self.copy("a\n.md")], [Self.copy("bad.zip")], [Self.copy("auth.json")], [Self.copy("safe\u{202E}x.md")], [Self.copy(), wrongDigest],
                     [Self.copy("bad.txt", Data([0]))], [Self.copy("huge.txt", Data(repeating: 65, count: 2_097_153))],
                     Array(repeating: Self.copy(), count: 501)]
        for items in cases {
            let request = CJ.object(["action": .string("importDocuments"), "workspaceID": .id(try #require(state.workspaceID)),
                "area": .id(area), "dataset": .id(set.id), "version": .int(0), "revision": .int(state.contextRevision ?? 0),
                "files": .array(items)])
            await #expect(throws: (any Error).self) { try await gateway.manage(request, device: f.peer, service: f.service) }
        }
        let live = await f.service.store.snapshot()
        #expect(live.contextRevision == state.contextRevision && live.documents?.isEmpty != false)
        #expect(!FileManager.default.fileExists(atPath: registry.data.appending(path:"Libraries").path))
    }

    @Test func onlyVerifiedLocalDesktopCanRedeemTheOldStagingFile() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let peer = try await service.pair(code: service.host.createInvite(), name: "Remote")
        let local = try await service.pair(code: service.host.createInvite(), name: "Local")
        let area = try #require(f.project.areaID)
        let set = ComponentDataset(area: area, name: "Library", definition: ComponentDataset.documents)
        let revision = try await service.store.update { state in
            state.components.datasets[set.id] = set
            var profile = DeviceProfile(local.deviceID, alias: "Local", enabled: false)
            profile.verifiedHost = true
            var board = DeviceBoard()
            board.host = local.deviceID
            board.profiles = [profile]
            state.devices = board
            return state.contextRevision ?? 0
        }
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: service)
            let id = UUID()
            let batch = LocalImport(source: "synthetic", files: ["One.md": Data("Local".utf8)])
            try batch.stage(in: service.host.directory, id: id)
            let url = service.host.directory.appending(path: "Context/" + id.uuidString + ".json")
            func submit(_ edit: ComponentChange, as token: String) async throws -> HTTPStatus {
                let body = ByteBuffer(bytes: try JSONEncoder().encode(ComponentEdit(revision, edit)))
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: token)
                let request = Request(application: app, method: .POST, url: "/api/v1/context/components",
                                      headers: headers, collectedBody: body, on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get().status
            }
            #expect(try await submit(.importCopies(set.id, id), as: peer.token) == .forbidden)
            #expect(try await submit(.importFiles(set.id, id), as: peer.token) == .forbidden)
            #expect(FileManager.default.fileExists(atPath: url.path))
            #expect(try await submit(.importCopies(set.id, id), as: local.token) == .ok)
            #expect(!FileManager.default.fileExists(atPath: url.path))
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
