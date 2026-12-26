import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

/// In-process Vapor requests. No user workspace, listener, keychain or real account.
struct WorkspaceSessionTests {
    static func isolated(_ body: (Application, AidesService) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try await AidesService(host: Host(environment: [
            "AIDES_DATA_DIR": root.appending(path: "workspace").path,
            "AIDES_MODEL_CACHE_DIR": root.appending(path: "models").path
        ]))
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: service)
            try await body(app, service)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    static func send(_ app: Application, _ method: HTTPMethod, _ path: String,
                     token: String, body: Data = Data()) async throws -> Response {
        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: token)
        let request = Request(application: app, method: method, url: URI(string: path),
                              headers: headers, collectedBody: ByteBuffer(bytes: body), on: app.eventLoopGroup.next())
        return try await app.responder.current.respond(to: request).get()
    }

    @Test func peerWritesConflictsAndSnapshots() async throws {
        try await Self.isolated { app, service in
            let a = try await service.pair(code: service.host.createInvite(), name: "Same name")
            let b = try await service.pair(code: service.host.createInvite(), name: "Same name")
            let c = try await service.pair(code: service.host.createInvite(), name: "Same name")
            let sync = ProcessInfo.processInfo.environment["AIDES_DISABLE_SYNC"] != "1"
            func read<T: Decodable>(_ path: String, _ client: PairingResult, as: T.Type) async throws -> T {
                let result = try await Self.send(app, .GET, "/api/v1/" + path, token: client.token)
                #expect(result.status == .ok)
                return try AppJSON.decoder().decode(T.self, from: #require(result.body.data))
            }
            for (creator, editor) in [(a, b), (b, a)] {
                let id = UUID()
                let create = AreaDetails(id: id, name: "Shared", icon: .book, tint: .blue)
                let response = try await Self.send(app, .POST, "/api/v1/areas", token: creator.token,
                                                  body: AppJSON.encoder().encode(create))
                #expect(response.status == .ok)
                let initial = try AppJSON.decoder().decode(AppState.self, from: #require(response.body.data))
                let base = try #require(initial.areas.first { $0.id == id })
                let before = try await read("state", editor, as: AppState.self)
                #expect(before.areas.first { $0.id == id }?.name == base.name)
                let cursor = sync ? try await read("sync/bootstrap", c, as: SyncBootstrap.self).cursor : nil
                var edit = AreaDetails(name: "Updated", icon: base.icon, tint: base.tint)
                edit.expected = base
                let endpoint = "/api/v1/areas/" + id.uuidString
                let updated = try await Self.send(app, .POST, endpoint, token: editor.token,
                                                 body: AppJSON.encoder().encode(edit))
                #expect(updated.status == .ok)
                let written = try AppJSON.decoder().decode(AppState.self, from: #require(updated.body.data))
                #expect(written.revision == initial.revision + 1)
                #expect(written.areas.first { $0.id == id }?.name == "Updated")
                var stale = AreaDetails(name: "Lost edit", icon: base.icon, tint: base.tint)
                stale.expected = base
                let conflict = try await Self.send(app, .POST, endpoint, token: c.token,
                                                  body: AppJSON.encoder().encode(stale))
                #expect(conflict.status == .conflict)
                for peer in [a, b, c] {
                    let latest = try await read("events", peer, as: AppState.self)
                    #expect(latest.revision == written.revision)
                    #expect(latest.areas.map(\.id) == written.areas.map(\.id))
                    #expect(latest.areas.map(\.name) == written.areas.map(\.name))
                    if let cursor {
                        let page = try await read("sync/changes?after=" + cursor.token, peer, as: SyncPage.self)
                        #expect(page.reset || page.commits.contains(where: \.invalidate))
                        let full = try await read("sync/bootstrap", peer, as: SyncBootstrap.self)
                        #expect(full.state.revision == written.revision)
                        #expect(full.state.areas.map(\.name) == written.areas.map(\.name))
                    }
                }
            }
            let deleted = try await Self.send(app, .DELETE, "/api/v1/devices/" + a.deviceID.uuidString,
                                              token: a.token)
            #expect(deleted.status == .ok)
            let empty = try AppJSON.decoder().decode(AppState.self, from: #require(deleted.body.data))
            #expect(empty.areas.isEmpty && empty.devices.isEmpty)
            let denied = try await Self.send(app, .GET, "/api/v1/state", token: a.token)
            #expect(denied.status == .unauthorized)
            let peer = try await read("state", b, as: AppState.self)
            #expect(peer.areas.filter { $0.name == "Updated" }.count == 2)
        }
    }

    @Test func generationAndWorkspaceAreRecheckedAtTheTransaction() async throws {
        try await Self.isolated { _, service in
            let client = try await service.pair(code: service.host.createInvite(), name: "A")
            let other = try await service.pair(code: service.host.createInvite(), name: "B")
            let initial = await service.store.snapshot()
            let session = WorkspaceSession(workspace: try #require(initial.workspaceID), device: client.deviceID,
                                           credential: Host.digest(client.token))
            var swapped = initial
            swapped.workspaceID = UUID()
            #expect(throws: Abort.self) { try session.validate(in: swapped) }
            try await service.store.update { state in
                state.tokenOwners[session.credential] = nil
                state.tokenOwners[Host.digest(Host.token())] = client.deviceID
            }
            try await WorkspaceSession.$current.withValue(session) {
                let current = await service.store.snapshot()
                try current.requirePairedDevice(other.deviceID)
                #expect(throws: Abort.self) { try Policy().page(client.deviceID, in: current) }
                let change = AreaDetails(name: "Forbidden", icon: .book, tint: .blue)
                await #expect(throws: Abort.self) { try await service.createArea(change, deviceID: client.deviceID) }
            }
            let latest = await service.store.snapshot()
            #expect(latest.app.revision == initial.app.revision)
            #expect(latest.app.areas.isEmpty)
        }
    }

    @Test func revokedWhileRespondingDoesNotReleaseContent() async throws {
        try await Self.isolated { app, service in
            let client = try await service.pair(code: service.host.createInvite(), name: "Delayed")
            let other = try await service.pair(code: service.host.createInvite(), name: "Resolver")
            let protected = app.grouped(WorkspaceSessionMiddleware(service: service))
            // Deliberately omit endpoint-level authentication and response checks.
            protected.get("delayed") { _ async throws -> Response in
                guard WorkspaceSession.current?.device == client.deviceID else { throw Abort(.forbidden) }
                _ = try await service.revoke(client.deviceID, deviceID: other.deviceID)
                return try json("sensitive")
            }
            protected.get("participant") { _ async throws -> Response in
                try await service.store.snapshot().requirePairedDevice(client.deviceID)
                return try json("sensitive")
            }
            let denied = try await Self.send(app, .GET, "/delayed", token: client.token)
            #expect(denied.status == .unauthorized)
            #expect(denied.body.string?.contains("sensitive") != true)
            let conflict = try await Self.send(app, .GET, "/participant", token: other.token)
            #expect(conflict.status == .conflict)
            let valid = try await Self.send(app, .GET, "/api/v1/state", token: other.token)
            #expect(valid.status == .ok)
        }
    }

    @Test func searchAndDetailsReflectPeerChangesAndForget() async throws {
        try await Self.isolated { app, service in
            let a = try await service.pair(code: service.host.createInvite(), name: "Same name")
            let b = try await service.pair(code: service.host.createInvite(), name: "Same name")
            let c = try await service.pair(code: service.host.createInvite(), name: "Same name")
            let area = UUID()
            let details = AreaDetails(id: area, name: "Work", icon: .book, tint: .blue)
            _ = try await service.createArea(details, deviceID: c.deviceID)
            let state = await service.store.snapshot()
            let draft = OptionsRequest(Chat(title: "Home", role: .task))
            let search = WorkspaceSearchRequest(workspace: try #require(state.workspaceID), draft: draft,
                                                query: "Briefing", kind: .memory)
            let query = try AppJSON.encoder().encode(search)
            let path = "/api/v1/context/"
            func post(_ operation: String, _ input: Data, _ client: PairingResult) async throws -> Response {
                try await Self.send(app, .POST, path + operation, token: client.token, body: input)
            }
            func read<T: Decodable>(_ response: Response, as: T.Type) throws -> T {
                #expect(response.status == .ok)
                return try AppJSON.decoder().decode(T.self, from: #require(response.body.data))
            }
            for (creator, editor) in [(a, b), (b, a)] {
                let initial = try await read(Self.send(app, .GET, path + "memory", token: creator.token),
                                             as: MemorySettings.self)
                let note = ContextNote(scope: .area(area), value: "Briefing on Friday")
                let create = try AppJSON.encoder().encode(MemoryEdit(initial.revision, .save(note)))
                let created = try await read(post("memory", create, creator), as: MemorySettings.self)
                var change = try #require(created.notes.first { $0.id == note.id })
                change.value = "Briefing on Monday"
                let update = try AppJSON.encoder().encode(MemoryEdit(created.revision, .save(change)))
                let saved = try await read(post("memory", update, editor), as: MemorySettings.self)
                #expect(saved.revision == initial.revision + 2)
                let first = try await read(post("search", query, c), as: WorkspaceSearchPage.self)
                let locator = try #require(first.hits.first?.source)
                #expect(locator.area == area && locator.id == note.id)
                let preview = try AppJSON.encoder().encode(WorkspacePreviewRequest(draft: draft, source: locator))
                let endpoint = "preview/\(locator.id)/\(locator.version)"
                for client in [a, b, c] {
                    let page = try await read(post("search", query, client), as: WorkspaceSearchPage.self)
                    #expect(page.total == 1 && page.hits == first.hits)
                    let evidence = try await read(post(endpoint, preview, client), as: ContextEvidence.self)
                    #expect(evidence.text == change.value)
                    let stale = try await post("memory", update, client)
                    #expect(stale.status == .conflict)
                }
                let forget = try AppJSON.encoder().encode(MemoryEdit(saved.revision, .forget(note.id)))
                let removed = try await read(post("memory", forget, c), as: MemorySettings.self)
                #expect(removed.revision == saved.revision + 1)
                for client in [a, b, c] {
                    let page = try await read(post("search", query, client), as: WorkspaceSearchPage.self)
                    #expect(page.total == 0 && page.hits.isEmpty)
                    let unavailable = try await post(endpoint, preview, client)
                    #expect(unavailable.status == .conflict)
                }
            }
        }
    }
}
