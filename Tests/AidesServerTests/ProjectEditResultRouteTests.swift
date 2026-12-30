import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ProjectEditResultRouteTests {
    private func routes(_ f: OperationFixture, run: UUID, body: (Client) async throws -> Void) async throws {
        let peer = try await f.service.pair(code: f.service.host.createInvite(), name: "Third")
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: f.service)
            try await body(.init(app: app, device: peer.deviceID, token: peer.token, run: run))
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private struct Client: Sendable {
        let app: Application
        let device: UUID
        let token: String
        let run: UUID

        func send(_ suffix: String = "", data: Data? = nil, version: String? = ProjectEditProtocol.version) async throws
            -> Response {
            var headers = HTTPHeaders()
            headers.bearerAuthorization = .init(token: token)
            if let version { headers.add(name: ProjectEditProtocol.header, value: version) }
            let path = "/api/v1/tasks/\(run)/edit-results" + suffix
            let request = Request(application: app, method: data == nil ? .GET : .POST, url: .init(string: path),
                                  headers: headers, collectedBody: data.map { ByteBuffer(bytes: $0) },
                                  on: app.eventLoopGroup.next())
            return try await app.responder.current.respond(to: request).get()
        }

        func summary(_ suffix: String = "", data: Data? = nil) async throws -> ProjectEditResults {
            let response = try await send(suffix, data: data)
            try #require(response.status == .ok)
            #expect(response.headers.first(name: ProjectEditProtocol.header) == ProjectEditProtocol.version)
            #expect(response.headers.first(name: .cacheControl) == "no-store")
            let bytes = try #require(response.body.data)
            let wire = String(decoding: bytes, as: UTF8.self)
            for hidden in ["recovery", "beforeDigest", "afterDigest", "Project/", "body-secret"] {
                #expect(!wire.contains(hidden))
            }
            return try AppJSON.decoder().decode(ProjectEditResults.self, from: bytes)
        }
    }

    @Test func authorizedPeersGetOnlyScopedMetadataAndRevisionBoundPages() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.create, ["daily.md"]))
        let contents = "body-secret\r\nlast"
        _ = try await tool.execute([tool.edit("daily.md", contents, new: true)])
        let run = tool.claim.run.id
        try await routes(f, run: run) { client in
            #expect(try await client.send(version: nil).status == .upgradeRequired)
            #expect(try await client.send(version: "0").status == .upgradeRequired)
            let summary = try await client.summary()
            let file = try #require(summary.files.first)
            #expect(summary.target == f.owner && summary.project == f.project.id)
            #expect(file.name == "daily.md" && file.status == .verified && file.added == 2)
            let path = "/\(summary.revision)/\(file.id)/0"
            let response = try await client.send(path)
            let page = try AppJSON.decoder().decode(ProjectEditPage.self, from: #require(response.body.data))
            #expect(page.next == nil && page.rows.map(\.text) == ["body-secret", "last"])
            #expect(page.rows.map(\.ending) == ["CRLF", ""])
            #expect(try await client.send("/\(summary.revision + 1)/\(file.id)/0").status == .conflict)
            #expect(try await client.send("/\(summary.revision)/\(UUID())/0").status == .notFound)
            let grant = tool.grant
            _ = try await f.service.setProjectEditFolder(grant.project, change: .init(
                area: grant.area, target: grant.grantor, previous: grant.binding.revision,
                ticket: nil, access: nil, remove: true), device: f.peer)
            #expect(try await client.send(path).status == .forbidden)
            #expect(try await client.send().status == .forbidden)
            _ = try await f.service.revoke(client.device, deviceID: f.owner)
            #expect(try await client.send(path).status == .unauthorized)
        }
    }
}

extension ProjectEditResultRouteTests {
    @Test func exactReviewWakesRunAndDuplicateCannotDispatchTwice() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.create, ["daily.md"]), mode: .ask)
        let commands = try [tool.edit("daily.md", "checked", new: true)]
        await #expect(throws: ApprovalWait.self) { try await tool.execute(commands) }
        let path = f.folder.appending(path: "daily.md")
        try await routes(f, run: tool.claim.run.id) { client in
            let pending = try await client.summary()
            let review = try #require(pending.reviews.first)
            func decision(_ items: [UUID], revision: Int) throws -> Data {
                try AppJSON.encoder().encode(ProjectEditReviewRequest(
                    revision: revision, id: review.id, fingerprint: review.fingerprint,
                    sequence: review.sequence, selected: items))
            }
            let stale = try decision(review.selected, revision: pending.revision + 1)
            let actual = try decision(review.selected, revision: pending.revision)
            let duplicate = Data(("{\"sequence\":1," + String(decoding: actual, as: UTF8.self).dropFirst()).utf8)
            #expect(try await client.send("/decision", data: stale).status == .conflict)
            #expect(try await client.send("/decision", data: duplicate).status == .badRequest)
            #expect(try await client.send("/decision", data: actual, version: nil).status == .upgradeRequired)
            #expect(!FileManager.default.fileExists(atPath: path.path))
            let result = try await client.summary("/decision", data: actual)
            #expect(result.files.first?.status == .verified && result.reviews.isEmpty)
            #expect(await f.service.store.snapshot().runs.last?.status == .queued)
            #expect(try Data(contentsOf: path) == Data("checked".utf8))
            try Data("manual".utf8).write(to: path)
            #expect(try await client.summary("/decision", data: actual).revision == result.revision)
            let altered = try decision([], revision: pending.revision)
            #expect(try await client.send("/decision", data: altered).status == .conflict)
            #expect(try Data(contentsOf: path) == Data("manual".utf8))
        }
    }
}

extension ProjectEditResultRouteTests {
    @Test func reversalNotifiesOtherDevicesAndRequiresCurrentRevision() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.create, ["daily.md"]))
        _ = try await tool.execute([tool.edit("daily.md", "checked", new: true)])
        let path = f.folder.appending(path: "daily.md")
        try await routes(f, run: tool.claim.run.id) { client in
            let original = try await client.summary()
            let file = try #require(original.files.first)
            try #require(file.canUndo)
            let cursor = try await f.service.bootstrap(deviceID: f.owner).cursor
            let reverse = ProjectEditReverseRequest(id: UUID(), revision: original.revision, action: .undo,
                                                    selected: [file.id])
            let data = try AppJSON.encoder().encode(reverse)
            let undo = try await client.summary("/reverse", data: data)
            #expect(undo.files.first?.undone == true && undo.files.first?.canRedo == true)
            #expect(!FileManager.default.fileExists(atPath: path.path))
            let updates = try await f.service.changes(after: cursor, deviceID: f.owner, timeout: .zero)
            #expect(!updates.commits.isEmpty || updates.reset)
            #expect(try await client.summary("/reverse", data: data).revision == undo.revision)
            let stale = ProjectEditReverseRequest(id: UUID(), revision: original.revision, action: .redo,
                                                  selected: [file.id])
            let old = try AppJSON.encoder().encode(stale)
            #expect(try await client.send("/reverse", data: old).status == .conflict)
            let redo = ProjectEditReverseRequest(id: UUID(), revision: undo.revision, action: .redo, selected: [file.id])
            let restored = try await f.service.store.editResult(tool.claim.run.id, device: f.peer,
                                                                 command: .reverse(redo)).summary
            #expect(restored.files.first?.undone == false)
            #expect(try Data(contentsOf: path) == Data("checked".utf8))
        }
    }
}

extension ProjectEditResultRouteTests {
    @Test func cancellationKeepsCheckedHistoryAndArchivingMakesItReadOnly() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.create, ["daily.md"]))
        _ = try await tool.execute([tool.edit("daily.md", "checked", new: true)])
        let run = tool.claim.run.id
        _ = try await f.service.cancelTask(run, deviceID: f.peer)
        try await routes(f, run: run) { client in
            let original = try await client.summary()
            let file = try #require(original.files.first)
            #expect(file.canUndo)
            _ = try await f.service.archive(id: f.chat.id, report: nil, deviceID: f.owner)
            let archived = try await client.summary()
            let history = try #require(archived.files.first)
            #expect(history.status == .verified && !history.canUndo && !history.canRedo)
            let reverse = ProjectEditReverseRequest(id: UUID(), revision: original.revision, action: .undo,
                                                    selected: [file.id])
            let data = try AppJSON.encoder().encode(reverse)
            #expect(try await client.send("/reverse", data: data).status == .forbidden)
            #expect(try Data(contentsOf: f.folder.appending(path: "daily.md")) == Data("checked".utf8))
        }
    }

    @Test func lostDecisionResponseRestartsOnlyTheAlreadyApprovedAttempt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.create, ["daily.md"]), mode: .ask)
        let commands = try [tool.edit("daily.md", "checked", new: true)]
        await #expect(throws: ApprovalWait.self) { try await tool.execute(commands) }
        let plan = try await tool.batch().plan
        let answer = ProjectEditDecision(id: plan.id, fingerprint: plan.fingerprint, sequence: 1, selected: [])
        _ = try await tool.batch(answer)
        #expect(await f.service.store.snapshot().runs.last?.status == .waiting)
        try await routes(f, run: plan.run) { client in
            let recovered = try await client.summary()
            #expect(recovered.reviews.isEmpty && recovered.files.first?.status == .denied)
            #expect(await f.service.store.snapshot().runs.last?.status == .queued)
            let revision = await f.service.store.snapshot().app.revision
            #expect(try await client.summary() == recovered)
            #expect(await f.service.store.snapshot().app.revision == revision)
            #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "daily.md").path))
        }
    }
}
