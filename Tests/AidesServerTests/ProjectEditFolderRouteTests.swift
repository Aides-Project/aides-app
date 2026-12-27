import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ProjectEditFolderRouteTests {
    private let access = ProjectEditAccess(mode: .direct, recursive: true, exclusions: ["research/private"])

    private func begin(_ f: OperationFixture, device: UUID, previous: UUID? = nil) async throws -> UUID {
        var fields: [String: CJ] = [
            "op": .string("start"), "purpose": .string("projectEditFolder"), "target": .id(f.owner),
            "area": .id(try #require(f.project.areaID)), "project": .id(f.project.id),
            "access": try .encoding(access)
        ]
        fields["previous"] = previous.map { .id($0) }
        return try await f.chooseResource(fields, device: device).identifier("id")
    }

    private func select(_ f: OperationFixture, id: UUID, root: URL) async throws {
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        try LocalImport.makeDirectory(registry.data)
        let token = UUID()
        let file = registry.data.appending(path: token.uuidString + ".directory")
        let pin = try ComponentFilePin.choose(root, directory: true)
        try JSONEncoder().encode(["path": root.path, "parent": pin.identity, "request": id.uuidString,
                                  "issued": String(Date.now.timeIntervalSince1970)]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let result = try await f.chooseResource(["op": .string("select"), "ticket": .id(token), "id": .id(id)],
                                                device: f.owner)
        #expect(result["name"] == .string(root.lastPathComponent))
        #expect(result["path"] == nil && result["parent"] == nil)
    }

    @Test func newProtocolRequiredForSelectionAndMutation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let peer = try await f.service.pair(code: f.service.host.createInvite(), name: "Third")
        let area = try #require(f.project.areaID)
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: f.service)
            func send(_ data: Data? = nil, version: String? = ProjectEditProtocol.version) async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: peer.token)
                if let version { headers.add(name: ProjectEditProtocol.header, value: version) }
                let request = Request(application: app, method: data == nil ? .GET : .POST,
                                      url: .init(string: "/api/v1/projects/\(f.project.id)/edit-folder"),
                                      headers: headers, collectedBody: data.map { ByteBuffer(bytes: $0) },
                                      on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            #expect(try await send(version: nil).status == .upgradeRequired)
            #expect(try await send(version: "0").status == .upgradeRequired)
            await #expect(throws: (any Error).self) { try await begin(f, device: peer.deviceID) }
            let ticket = try await ChatProjection.$projectEditEnabled.withValue(true) {
                let ticket = try await begin(f, device: peer.deviceID)
                try await select(f, id: ticket, root: f.folder)
                return ticket
            }
            let change = ProjectEditFolderChange(area: area, target: f.owner, previous: nil, ticket: ticket, access: access)
            let data = try JSONEncoder().encode(change)
            #expect(try await send(data, version: nil).status == .upgradeRequired)
            var malicious = try #require(CJ.encoding(change).objectValue)
            malicious["path"] = .string("/another-folder")
            #expect(try await send(JSONEncoder().encode(malicious)).status == .badRequest)
            #expect(try await send(data).status == .ok)
            let result = try await send()
            #expect(result.headers.first(name: ProjectEditProtocol.header) == ProjectEditProtocol.version)
            #expect(result.headers.first(name: .cacheControl) == "no-store")
            let body = try #require(result.body.data)
            #expect(!String(decoding: body, as: UTF8.self).contains(f.root.lastPathComponent))
            let current = try JSONDecoder().decode(ProjectEditFolderState.self, from: body)
            #expect(current.available && current.binding?.access == access)
            #expect(try await send(data).status == .conflict)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test(arguments: [false, true])
    func eitherDeviceCanInitiateAndPeersCanDowngradeAndRevoke(_ fromHost: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let area = try #require(f.project.areaID)
        let requester = fromHost ? f.owner : f.peer
        let other = fromHost ? f.peer : f.owner
        let project = f.project.id
        let original = try #require(await f.service.store.snapshot().checkFolders?[project])
        _ = try await f.service.setFolder(project, change: .init(remove: original.binding.id), device: other)
        try FileManager.default.removeItem(at: f.folder.appending(path: "check.sh"))
        let initial = try await f.service.projectEditFolder(project, device: requester)
        #expect(initial.binding == nil && !initial.available)
        let ticket = try await ChatProjection.$projectEditEnabled.withValue(true) {
            let id = try await begin(f, device: requester)
            try await select(f, id: id, root: f.folder)
            return id
        }
        let grant = ProjectEditFolderChange(area: area, target: f.owner, previous: nil, ticket: ticket, access: access)
        await #expect(throws: (any Error).self) {
            try await f.service.setProjectEditFolder(project, change: grant, device: other)
        }
        let altered = ProjectEditFolderChange(area: area, target: f.owner, previous: nil, ticket: ticket,
                                              access: .init(mode: .direct, recursive: true))
        await #expect(throws: (any Error).self) {
            try await f.service.setProjectEditFolder(project, change: altered, device: requester)
        }
        let live = try await f.service.setProjectEditFolder(project, change: grant, device: requester)
        let previous = try #require(live.binding?.revision)
        #expect(live.available && live.binding?.access == access)
        #expect(await f.service.store.snapshot().checkFolders?[project] == nil)
        let ask = ProjectEditFolderChange(area: area, target: f.owner, previous: previous, ticket: nil,
                                          access: .init(mode: .ask, recursive: false))
        let changed = try await f.service.setProjectEditFolder(project, change: ask, device: other)
        let next = try #require(changed.binding?.revision)
        #expect(previous != next && changed.binding?.access.mode == .ask)
        await #expect(throws: (any Error).self) {
            try await f.service.setProjectEditFolder(project, change: ask, device: requester)
        }
        let read = ProjectEditFolderChange(area: area, target: f.owner, previous: next, ticket: nil,
                                           access: .init(mode: .readOnly, recursive: false))
        let final = try await f.service.setProjectEditFolder(project, change: read, device: requester)
        #expect(final.available && final.binding?.access.mode == .readOnly)
        let reopened = try await AidesService(host: f.service.host)
        #expect(try await reopened.projectEditFolder(project, device: other) == final)
        try FileManager.default.moveItem(at: f.folder, to: f.root.appending(path: "Displaced"))
        try FileManager.default.createDirectory(at: f.folder, withIntermediateDirectories: false)
        let stale = try await reopened.projectEditFolder(project, device: other)
        #expect(!stale.available && stale.binding == final.binding)
        let remove = ProjectEditFolderChange(area: area, target: f.owner, previous: final.binding?.revision,
                                             ticket: nil, access: nil, remove: true)
        #expect(try await reopened.setProjectEditFolder(project, change: remove, device: other) == initial)
    }
}

extension ProjectEditFolderRouteTests {
    @Test func aCheckFolderCannotBePromotedAndTheSelectedInodeCannotBeSubstituted() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let project = f.project.id
        let area = try #require(f.project.areaID)
        let check = try await f.projectChoice()
        let old = try #require(check["previous"])
        let ready = try await f.chooseResource(check.merging(["reuse": old]) { _, value in value })
        let wrongTicket = ProjectEditFolderChange(area: area, target: f.owner, previous: nil,
                                                   ticket: try ready.identifier("id"), access: access)
        await #expect(throws: (any Error).self) {
            try await f.service.setProjectEditFolder(project, change: wrongTicket, device: f.peer)
        }
        let ticket = try await ChatProjection.$projectEditEnabled.withValue(true) {
            let draft: [String: CJ] = [
                "op": .string("start"), "purpose": .string("projectEditFolder"), "target": .id(f.owner),
                "area": .id(area), "project": .id(project), "access": try .encoding(access)
            ]
            for extra: [String: CJ] in [["reuse": old], ["path": .string(f.folder.path)], ["target": .id(f.peer)]] {
                let supplied = draft.merging(extra) { _, value in value }
                await #expect(throws: (any Error).self) { try await f.chooseResource(supplied) }
            }
            let id = try await begin(f, device: f.peer)
            // A legacy stage file does not include the identity captured by the native picker.
            await #expect(throws: (any Error).self) { try await f.selectResource(id, f.folder) }
            try await select(f, id: id, root: f.folder)
            return id
        }
        try FileManager.default.moveItem(at: f.folder, to: f.root.appending(path: "Original"))
        try FileManager.default.createDirectory(at: f.folder, withIntermediateDirectories: false)
        let stale = ProjectEditFolderChange(area: area, target: f.owner, previous: nil, ticket: ticket, access: access)
        await #expect(throws: (any Error).self) {
            try await f.service.setProjectEditFolder(project, change: stale, device: f.peer)
        }
        let state = await f.service.store.snapshot()
        #expect(state.editFolders?[project] == nil)
        #expect(state.checkFolders?[project]?.binding.id == old.uuid)
    }
}
