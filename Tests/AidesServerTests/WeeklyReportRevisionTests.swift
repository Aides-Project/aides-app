import AidesCore
import AidesExecution
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct WeeklyReportRevisionTests {
    // Real message, pinned input, file staging, admission and completion.
    // Only the provider call is substituted. Never load any model or account.
    func createReport(_ f: OperationFixture, allowExport: Bool) async throws -> WeeklyReportRevisionRequest {
        let service = f.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let samples = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline")
        let model = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: "fixture",
                                 supportsVision: true, downloadAvailable: true)
        let doc = try await service.store.update { state -> LibraryDocument in
            state.app.models = [model]
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let connector = ComponentBinding(area: try #require(f.project.areaID),
                component: try #require(state.installed?.keys.first), kind: .connector, entry: "documents")
            try state.bind(connector)
            let bytes = try Data(contentsOf: samples.appending(path: "week.csv"))
            let doc = LibraryDocument(binding: connector.id, name: "week.csv", digest: LocalImport.digest(bytes), version: 1)
            try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
            try bytes.write(to: registry.file(doc.id))
            state.documents = [doc]
            return doc
        }
        struct Image: Decodable { let png: Data }
        let imageData = try Data(contentsOf: samples.appending(path: "covers.json"))
        let image = try #require(JSONDecoder().decode([Image].self, from: imageData).first)
        let path = f.root.appending(path: "selected.png")
        try image.png.write(to: path)
        var cover = try ChatFileSnapshot.read(path)
        cover.keepSnapshot = true
        cover.showImageInReply = true
        let state = await service.store.snapshot()
        let options = try OperationGateway(registry: registry).options(OptionsRequest(f.chat), device: f.peer, in: state)
        var choice = TurnSelection(revision: options.scope.revision)
        choice.modelID = model.id
        choice.approved = [doc.id]
        choice.documents = [doc.id]
        choice.reportCanvas = .init(documentID: doc.id, version: doc.version, bindingID: doc.binding, allowExport: allowExport)
        let input = NewMessage(text: "请根据本周的七日记录写一份阅读周报，附上下周试算、封面和周报文件。", modelID: model.id,
                               approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil,
                               attachments: [cover], toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice, componentLocale: "zh-Hans")
        _ = try await ChatProjection.$enabled.withValue(true) {
            try await service.message(in: f.chat.id, input: input, deviceID: f.peer)
        }
        let claim = try #require(try await service.store.claimQueuedReply())
        let active = await service.store.snapshot()
        let pin = try #require(active.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: active)
        var session = try await TurnSession(pin, latest: fixedState(active), work: claim.run, model: model,
                                            registry: registry, base: base)
        let plan = try session.plan(.reply, model: model)
        let header = try #require(plan.presentationOffer?.header)
        let key = try #require(plan.trace.sources.first { $0.location.id == doc.id }?.id)
        let text = header + "\n" + #"{"summary":"Synthetic answer","blocks":[{"kind":"weeklyReport","source":"\#(key)","fallback":"Report"}]}"#
        let result = CallResult(id: UUID(), output: .init(text: text, inputTokens: 10, outputTokens: 2))
        try await service.store.update { current in
            try current.reserveCall(result.id, for: claim, purpose: .reply, modelID: model.id)
            current.context.calls[result.id]?.dispatchedAt = .now
            let prepared = current.prepareReply(claim: claim, result: result, plan: plan, workspace: service.host.directory)
            try current.completeReply(claim, model: model, result: result, trace: plan.trace, prepared: prepared)
        }
        let final = await service.store.snapshot()
        #expect(final.app.chats.first?.messages.last?.text == "Synthetic answer")
        let blocks = try #require(final.app.chats.first?.messages.last?.presentation?.blocks)
        let file = try #require(blocks.first { $0.id == "weekly-report" }?.artifact)
        let photo = try #require(blocks.first { $0.kind == "gallery" }?.artifact)
        let canvas = try #require(blocks.first { $0.id == "weekly-forecast" }?.artifact)
        let source = ArtifactAccess(workspaceID: options.scope.workspaceID, areaID: f.project.areaID, chatID: f.chat.id,
                                    messageID: claim.run.id, reference: file, purpose: .export)
        let report = try await service.authorizedArtifact(source, deviceID: f.owner)
        let goals = try #require(WeeklyCanvasPlan(weekday: 40, saturday: 55, sunday: 75))
        let data = try #require(WeeklyReportRevision.markdown(original: report.data, coverJPEG: cover.image, plan: goals))
        return .init(report: source, cover: photo, canvas: canvas, plan: goals, expectedDigest: ArtifactFormat.digest(data))
    }

    @Test func pairedExportIsImmutableAndRechecksEveryInput() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let peer = try await service.pair(code: service.host.createInvite(), name: "Export")
        let request = try await createReport(f, allowExport: true)
        let before = await service.store.snapshot()
        let original = try await service.authorizedArtifact(request.report, deviceID: f.owner)
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: service)
            func post(_ request: WeeklyReportRevisionRequest, extra: String = "") async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: peer.token)
                headers.add(name: ChatPresentationProtocol.header, value: ChatPresentationProtocol.version)
                let payload = try JSONEncoder().encode(request)
                let body = Data(("{"+extra).utf8) + payload.dropFirst()
                let req = Request(application: app, method: .POST, url: "/api/v1/chat/reports/revise",
                                  headers: headers, collectedBody: ByteBuffer(bytes: body), on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: req).get()
            }
            #expect(try await post(request, extra: #""path":"outside","#).status == .badRequest)
            let wrong = WeeklyReportRevisionRequest(report: request.report, cover: request.cover, canvas: request.canvas,
                                                    plan: request.plan, expectedDigest: original.sha256)
            #expect(try await post(wrong).status == .notFound)
            #expect(await service.store.snapshot().artifacts == before.artifacts)
            let response = try await post(request)
            try #require(response.status == .ok)
            let issued = try JSONDecoder().decode(ArtifactAccess.self, from: #require(response.body.data))
            #expect(issued.reference == ArtifactRef(id: original.access.reference.id, revision: 2))
            #expect(issued.purpose == .saveAs)
            let retry = try await post(request)
            #expect(try JSONDecoder().decode(ArtifactAccess.self, from: #require(retry.body.data)) == issued)
            let current = await service.store.snapshot()
            #expect(current.app.revision == before.app.revision)
            #expect(current.app.chats.first?.messages == before.app.chats.first?.messages)
            #expect(current.artifacts.count == before.artifacts.count + 1)
            let saved = try await service.authorizedArtifact(issued, deviceID: f.owner)
            #expect(saved.sha256 == request.expectedDigest)
            #expect(try await service.authorizedArtifact(request.report, deviceID: peer.deviceID).data == original.data)
            let reopened = try #require(try StateStore<ServerState>.readExisting(directory: service.host.directory))
            #expect(try reopened.requireArtifact(issued, deviceID: f.owner).sha256 == saved.sha256)
            for purpose in [ArtifactPurpose.model, .run, .display, .copy, .edit, .cite] {
                #expect(throws: (any Error).self) {
                    try current.requireArtifact(request.access(issued.reference, for: purpose), deviceID: f.owner)
                }
            }
            let cover = try #require(current.artifacts.values.first { $0.ref == request.cover })
            var expired = current
            expired.artifacts[cover.blobID] = ArtifactRecord(
                blobID: cover.blobID, ref: cover.ref, workspaceID: cover.workspaceID, chatID: cover.chatID,
                messageID: cover.messageID, areaID: cover.areaID, projectID: cover.projectID, format: cover.format,
                byteCount: cover.byteCount, sha256: cover.sha256, createdAt: cover.createdAt,
                source: cover.source, expiresAt: .distantPast)
            #expect(throws: ArtifactFileError.expired) { try expired.requireArtifact(issued, deviceID: f.owner) }
            expired.pruneUnownedArtifacts()
            #expect(!expired.artifacts.values.contains { $0.ref == issued.reference })
            #expect(try expired.requireArtifact(request.report, deviceID: f.owner).sha256 == original.sha256)
            var replaced = current
            replaced.context.requests[request.report.messageID]?.attemptID = UUID()
            #expect(throws: (any Error).self) { try replaced.requireArtifact(issued, deviceID: f.owner) }
            try await service.store.update { $0.artifacts[cover.blobID] = nil }
            await #expect(throws: (any Error).self) { try await service.authorizedArtifact(issued, deviceID: f.owner) }
            #expect(try await post(request).status == .notFound)
            let data = try #require(WeeklyReportRevision.markdown(original: original.data, coverJPEG: nil, plan: request.plan))
            let goals = WeeklyReportRevisionRequest(report: request.report, cover: nil, canvas: request.canvas,
                                                    plan: request.plan, expectedDigest: ArtifactFormat.digest(data))
            let next = try await post(goals)
            let latest = try JSONDecoder().decode(ArtifactAccess.self, from: #require(next.body.data))
            #expect(latest.reference.revision == 3)
            #expect(try await service.authorizedArtifact(latest, deviceID: f.owner).data == data)
            let doc = try #require(current.documents?.first)
            try Data("altered".utf8).write(to: ComponentRegistry(workspace: service.host.directory).file(doc.id))
            await #expect(throws: (any Error).self) { try await service.authorizedArtifact(latest, deviceID: f.owner) }
            #expect(try await post(goals).status == .notFound)
            _ = try await service.revoke(peer.deviceID, deviceID: f.owner)
            #expect(try await post(goals).status == .unauthorized)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test func viewOnlyCanvasCannotAuthorizeExport() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let peer = try await f.service.pair(code: f.service.host.createInvite(), name: "Reader")
        let request = try await createReport(f, allowExport: false)
        let state = await f.service.store.snapshot()
        await #expect(throws: (any Error).self) {
            try await f.service.reviseWeeklyReport(request, device: peer.deviceID, credentialHash: Host.digest(peer.token))
        }
        #expect(await f.service.store.snapshot().artifacts == state.artifacts)
    }
}
