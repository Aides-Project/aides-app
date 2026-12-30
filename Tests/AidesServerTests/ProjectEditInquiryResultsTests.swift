import AidesCore
import AidesExecution
import Foundation
import Testing
import Vapor
@testable import AidesServer

extension ProjectEditInquiryTests {
    @Test func readOnlyLookupRequiresAValidQuestionAndCurrentPeer() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let workspace = f.service.host.directory
        let store = f.service.store
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.create, ["daily.md"]))
        _ = try await tool.execute([tool.edit("daily.md", "raw-secret-body", new: true)])
        _ = try await f.service.cancelTask(tool.claim.run.id, deviceID: f.owner)
        let text = "Which files did you just change?"
        // The same words in an ordinary v3 turn do not mint a receipt.
        let ordinary = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await ContinuityConversation(fixture: f).reply(text)
        }
        let ordinaryID = ordinary.claim.run.id
        let state = await store.snapshot()
        let pin = try #require(state.context.requests[ordinaryID])
        #expect(pin.selection == nil && pin.permitsWorkspaceDiscovery)
        let completed = try #require(state.runs.first { $0.id == ordinaryID })
        #expect(completed.status == .completed && completed.editInquiry == nil)
        let sent = try ordinary.plan.input.reviewableText()
        #expect(!sent.contains("raw-secret-body"))
        let restricted = try await Self.ask(f, text: text, messageOnly: true)
        let query = try await Self.ask(f, text: text)
        let source = try #require(query.projectEditHistory)
        #expect(restricted.projectEditHistory == source)
        let device = try await f.service.pair(code: f.service.host.createInvite(), name: "Third")
        let revision = await store.snapshot().app.revision
        let saved = try await tool.batch()
        let file = f.folder.appending(path: "daily.md")
        try Data("intervening manual edit".utf8).write(to: file)
        let before = try ProjectEditTarget.read(grant: tool.grant, path: "daily.md").target

        let app = try await Application.make(.testing)
        configureRoutes(app, service: f.service)
        func get(_ id: UUID, negotiate: Bool = true) async throws -> Response {
            var headers = HTTPHeaders()
            headers.bearerAuthorization = .init(token: device.token)
            if negotiate {
                headers.add(name: ProjectEditProtocol.header, value: ProjectEditProtocol.version)
                headers.add(name: ChatPresentationProtocol.header, value: ChatPresentationProtocol.version)
                headers.add(name: ChatPresentationProtocol.turnHeader, value: ChatPresentationProtocol.turnVersion)
            }
            let url = "/api/v1/tasks/\(id)/edit-results/history"
            let request = Request(application: app, method: .GET, url: .init(string: url), headers: headers,
                                  on: app.eventLoopGroup.next())
            return try await app.responder.current.respond(to: request).get()
        }
        do {
            #expect(try await get(source).status == .notFound)
            #expect(try await get(ordinaryID).status == .notFound)
            #expect(try await get(restricted.id).status == .notFound)
            #expect(try await get(query.id, negotiate: false).status == .upgradeRequired)
            let response = try await get(query.id)
            try #require(response.status == .ok)
            #expect(response.headers.first(name: .cacheControl) == "no-store")
            let data = try #require(response.body.data)
            let wire = String(decoding: data, as: UTF8.self)
            for hidden in ["secret", "manual", "recovery", "beforeDigest", f.folder.path] {
                #expect(!wire.contains(hidden))
            }
            let recalled = try AppJSON.decoder().decode(ProjectEditResults.self, from: data)
            #expect(recalled.run == source && recalled.chat == f.chat.id && recalled.reviews.isEmpty)
            #expect(recalled.files.map(\.name) == ["daily.md"])
            let entry = try #require(recalled.files.first)
            #expect(entry.status == .verified && !entry.canUndo && !entry.canRedo && entry.added == 1)
            let repeated = try await store.editHistory(query.id, device: f.peer)
            // The HTTP representation uses ISO 8601 seconds. Compare it to
            // the same wire projection, and check full precision separately.
            let projected = try AppJSON.decoder().decode(ProjectEditResults.self, from: AppJSON.encoder().encode(repeated))
            #expect(projected == recalled)
            let deadline = try #require(saved.receipts[entry.id]?.expires)
            #expect(repeated.files.first?.expires == deadline)
            let live = await store.snapshot()
            #expect(live.app.revision == revision)
            let scope = try ProjectEditResultScope(run: source, device: f.peer, state: live, gateway: tool.gateway)
            let expired = try scope.history.recalledEdits(grant: tool.grant, directory: workspace, now: .distantFuture)
            #expect(expired.files.isEmpty)
            #expect(try await tool.batch() == saved)
            #expect(try ProjectEditTarget.read(grant: tool.grant, path: "daily.md").target == before)

            let reopened = try await AidesService(host: f.service.host)
            let replay = try await reopened.store.editHistory(query.id, device: f.owner)
            #expect(replay == repeated)
            _ = try await f.service.setProjectEditFolder(tool.grant.project, change: .init(
                area: tool.grant.area, target: tool.grant.grantor, previous: tool.grant.binding.revision,
                ticket: nil, access: nil, remove: true), device: f.peer)
            #expect(try await get(query.id).status != .ok)
            _ = try await f.service.revoke(device.deviceID, deviceID: f.owner)
            #expect(try await get(query.id).status == .unauthorized)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test func remoteInquiryDoesNotRequestAWritePermit() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let session = try await RemoteProjectEditRunTests.Session(f, mode: .direct)
        let store = f.service.store, run = session.claim.run.id
        let folder = f.root.appending(path: "other/Project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let remote = folder.appending(path: "daily.md")
        try Data("Day 1\r\nUntouched\n".utf8).write(to: remote)
        let target = try await RemoteProjectEditRelayRunTests.Device(f, session, folder: folder)
        let listener = Task { try await target.listen() }
        defer { listener.cancel() }
        let offer = try await session.gateway.projectToolOffer(claim: session.claim, model: f.model, store: store)
        let edit = #"{"offer":"\#(offer.nonce)","edits":[{"op":"modify","ref":"F1","old":"1","new":"2"}]}"#
        let commands = try offer.commands(from: edit, run: run, intent: session.intent,
                                          grant: session.grant, limitedTo: nil)
        let plan = try await session.gateway.runProjectEdits(claim: session.claim, model: f.model, store: store,
            operation: ProjectToolEdit.operation(run: run), commands: commands)
        try #require(plan?.items.first?.status == .verified)
        _ = try await f.service.cancelTask(run, deviceID: f.owner)
        let query = try await Self.ask(f, text: "刚才改了哪些文件？")
        let history = try await store.editHistory(query.id, device: f.peer)
        #expect(history.target == f.peer && history.run == run)
        #expect(history.files.map(\.name) == ["daily.md"])
        #expect(history.files.first?.canUndo == false)
        #expect(try Data(contentsOf: remote) == Data("Day 2\r\nUntouched\n".utf8))
        listener.cancel()
        #expect(try await listener.value == 1)
    }
}
