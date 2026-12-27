import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct WeeklyReportProjectTests {
    private func bind(_ f: OperationFixture, mode: ProjectEditMode) async throws -> ProjectEditBinding {
        try await f.registerResourceHost()
        let root = try ComponentFilePin.choose(f.folder, directory: true)
        return try await f.service.store.update { state in
            state.checkFolders = nil
            let binding = try state.setProjectEditAccess(project: f.project.id, device: f.peer,
                target: f.owner, previous: nil, root: root, access: .init(mode: mode, recursive: true),
                workspace: f.service.host.directory)
            state.revise()
            return try #require(binding)
        }
    }

    @Test func pairedProjectCreateIsReversibleWithoutModelDispatchOrReplayingTheSourceTurn() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let peer = try await service.pair(code: service.host.createInvite(), name: "Report writer")
        let report = try await WeeklyReportRevisionTests().createReport(f, allowExport: true)
        let access = report.access(report.report.reference, for: .saveAs)
        let original = try await service.authorizedArtifact(access, deviceID: peer.deviceID)
        let name = "Weekly reading report.md"
        let target = f.folder.appending(path: name)
        let binding = try await bind(f, mode: .direct)
        let before = await service.store.snapshot()
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: service)
            func post(_ id: UUID, leaf: String = name, digest: String = original.sha256,
                      revision: UUID = binding.revision, device: UUID = f.owner,
                      legacy: Bool = false, extra: String = "") async throws -> Response {
                let save = WeeklyReportProjectRequest(id: id, report: access, digest: digest, project: f.project.id,
                                                       binding: revision, target: device, name: leaf)
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: peer.token)
                headers.add(name: ChatPresentationProtocol.header, value: ChatPresentationProtocol.version)
                headers.add(name: ProjectEditProtocol.header, value: ProjectEditProtocol.version)
                if !legacy { headers.add(name: ChatPresentationProtocol.turnHeader, value: ChatPresentationProtocol.turnVersion) }
                let body = try Data(("{"+extra).utf8) + JSONEncoder().encode(save).dropFirst()
                let req = Request(application: app, method: .POST, url: "/api/v1/chat/reports/project",
                                  headers: headers, collectedBody: ByteBuffer(bytes: body), on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: req).get()
            }
            let id = UUID()
            #expect(try await post(id, legacy: true).status == .forbidden)
            #expect(try await post(id, extra: #""text":"forged","#).status == .badRequest)
            #expect(try await post(id, leaf: "../weekly.md").status == .badRequest)
            #expect(try await post(id, leaf: "test.sh").status == .badRequest)
            #expect(try await post(id, digest: report.expectedDigest).status == .notFound)
            #expect(try await post(id, revision: UUID()).status == .conflict)
            #expect(try await post(id, device: f.peer).status == .conflict)
            #expect(await service.store.snapshot().runs.count == before.runs.count)
            let response = try await post(id)
            try #require(response.status == .ok)
            let result = try AppJSON.decoder().decode(ProjectEditResults.self, from: #require(response.body.data))
            let file = try #require(result.files.first)
            #expect(file.status == .verified && file.canUndo)
            #expect(result.target == f.owner && result.binding == binding.revision)
            #expect(result.run != access.messageID)
            #expect(try Data(contentsOf: target) == original.data)
            #expect(try await post(UUID()).status == .conflict)
            #expect(try await post(id, leaf: "other.md").status == .conflict)
            let undo = ProjectEditReverseRequest(id: UUID(), revision: result.revision, action: .undo, selected: [file.id])
            let reversed = try await service.store.routedEditResult(result.run, device: f.owner,
                                                                    command: .reverse(undo)).summary
            #expect(reversed.files.first?.undone == true)
            #expect(try await post(id).status == .ok)
            #expect(!FileManager.default.fileExists(atPath: target.path))
            let redo = ProjectEditReverseRequest(id: UUID(), revision: reversed.revision, action: .redo, selected: [file.id])
            _ = try await service.store.routedEditResult(result.run, device: f.peer, command: .reverse(redo))
            #expect(try Data(contentsOf: target) == original.data)
            let current = await service.store.snapshot()
            #expect(current.runs.count == before.runs.count + 1)
            #expect(current.context.calls.count == before.context.calls.count)
            let turn = ChatProjection.$turnEnabled.withValue(true) { current.completedChatTurn(result.run, chatID: f.chat.id) }
            #expect(turn?.attemptID == current.runs.last?.weeklySave?.attempt && turn != nil)
            let reopened = try #require(try StateStore<ServerState>.readExisting(directory: service.host.directory))
            try reopened.validateRuns()
            try await service.store.update {
                $0.app.models.append(f.model)
                $0.revise()
            }
            let question = try await ProjectEditInquiryTests.ask(f, text: "刚才改了哪些文件？")
            #expect(question.projectEditHistory == result.run)
            let history = try await service.store.editHistory(question.id, device: f.peer)
            #expect(history.files.map(\.name) == [name])
            #expect(history.files.first?.canUndo == false)
            _ = try await service.revoke(peer.deviceID, deviceID: f.owner)
            #expect(try await post(id).status == .unauthorized)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test func approvalRechecksRevisedReportInputsAndNeverQueuesModelWork() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let peer = try await service.pair(code: service.host.createInvite(), name: "Writer")
        let token = Host.digest(peer.token)
        let request = try await WeeklyReportRevisionTests().createReport(f, allowExport: true)
        let issued = try await service.reviseWeeklyReport(request, device: peer.deviceID, credentialHash: token)
        let binding = try await bind(f, mode: .ask)
        let original = try await service.authorizedArtifact(issued, deviceID: f.owner)
        func prepare(_ name: String) async throws -> (UUID, ProjectEditResultCommand) {
            let save = WeeklyReportProjectRequest(id: UUID(), report: issued, digest: original.sha256,
                project: f.project.id, binding: binding.revision, target: f.owner, name: name)
            let result = try await service.saveWeeklyReport(save, device: peer.deviceID, credentialHash: token)
            let review = try #require(result.reviews.first)
            #expect(result.files.first?.status == .pending)
            #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: name).path))
            let decision = ProjectEditReviewRequest(revision: result.revision, id: review.id,
                fingerprint: review.fingerprint, sequence: review.sequence, selected: review.selected)
            return (result.run, .decide(decision))
        }
        let (first, accept) = try await prepare("已确认.md")
        let result = try await service.store.routedEditResult(first, device: f.peer, command: accept).summary
        #expect(result.files.first?.status == .verified)
        #expect(try Data(contentsOf: f.folder.appending(path: "已确认.md")) == original.data)
        #expect(await service.store.snapshot().runs.last?.status == .completed)
        #expect(try await service.store.claimQueuedReply() == nil)
        let (second, stale) = try await prepare("撤权.md")
        var restarted = await service.store.snapshot()
        let interrupted = try #require(restarted.runs.firstIndex { $0.id == second })
        restarted.runs[interrupted].status = .running
        restarted.recoverChatQueue()
        let summary = restarted.runs[interrupted].summary()
        #expect(summary.status == .failed && summary.error?.contains("Check the destination") == true)
        #expect(try restarted.claimReply() == nil)
        try await service.store.update { state in
            let cover = try #require(state.artifacts.values.first { $0.ref == request.cover })
            state.artifacts[cover.blobID] = nil
            state.revise()
        }
        await #expect(throws: (any Error).self) {
            try await service.store.routedEditResult(second, device: f.owner, command: stale)
        }
        _ = try await service.revoke(peer.deviceID, deviceID: f.owner)
        #expect(await service.store.snapshot().runs.last?.status == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "撤权.md").path))
        #expect(try Data(contentsOf: f.folder.appending(path: "已确认.md")) == original.data)
    }
}

extension WeeklyReportProjectTests {
    /// The relay is in-process. Its resource-side writer and journal run in
    /// a separate helper with a real folder unrelated to the host folder.
    @Test(.timeLimit(.minutes(1)), arguments: [ProjectEditMode.direct, .ask])
    func targetMacOwnsSaveAndUndo(_ mode: ProjectEditMode) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let session = try await RemoteProjectEditRunTests.Session(f, mode: mode)
        _ = try await service.cancelTask(session.claim.run.id, deviceID: f.owner)
        let report = try await WeeklyReportRevisionTests().createReport(f, allowExport: true)
        let access = report.access(report.report.reference, for: .saveAs)
        let peer = try await service.pair(code: service.host.createInvite(), name: "Writer")
        let original = try await service.authorizedArtifact(access, deviceID: peer.deviceID)
        let folder = f.root.appending(path: "peer/Project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = try await RemoteProjectEditRelayRunTests.Device(f, session, folder: folder)
        let save = WeeklyReportProjectRequest(id: UUID(), report: access, digest: original.sha256,
            project: f.project.id, binding: session.grant.binding.revision, target: f.peer, name: "Report.md")
        let path = folder.appending(path: save.name)
        let listener = Task { try await target.listen() }
        do {
            var result = try await service.saveWeeklyReport(save, device: peer.deviceID,
                                                             credentialHash: Host.digest(peer.token))
            if mode == .ask {
                let review = try #require(result.reviews.first)
                #expect(!FileManager.default.fileExists(atPath: path.path))
                let decision = ProjectEditReviewRequest(revision: result.revision, id: review.id,
                    fingerprint: review.fingerprint, sequence: review.sequence, selected: review.selected)
                result = try await service.store.routedEditResult(result.run, device: f.owner,
                                                                  command: .decide(decision)).summary
            }
            let file = try #require(result.files.first)
            #expect(file.status == .verified)
            #expect(await service.store.snapshot().runs.last?.status == .completed)
            #expect(try Data(contentsOf: path) == original.data)
            #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: save.name).path))
            let undo = ProjectEditReverseRequest(id: UUID(), revision: result.revision, action: .undo, selected: [file.id])
            var reversed = try await service.store.routedEditResult(result.run, device: f.peer, command: .reverse(undo)).summary
            if let review = reversed.reviews.first {
                let decision = ProjectEditReviewRequest(revision: reversed.revision, id: review.id,
                    fingerprint: review.fingerprint, sequence: review.sequence, selected: review.selected)
                reversed = try await service.store.routedEditResult(result.run, device: f.owner,
                                                                    command: .decide(decision)).summary
            }
            #expect(reversed.files.first?.undone == true)
            #expect(!FileManager.default.fileExists(atPath: path.path))
        } catch {
            listener.cancel()
            _ = try await listener.value
            throw error
        }
        listener.cancel()
        #expect(try await listener.value == 2)
    }
}
