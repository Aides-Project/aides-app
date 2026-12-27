import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct WeeklyReplyCanvasTests {
    @Test func completeWeekOnly() throws {
        let csv = """
        day,activity,minutes
        2026-06-01,Confidential,25
        2026-06-02,Read,40
        2026-06-03,Read,55
        2026-06-04,Read,20
        2026-06-05,Read,30
        2026-06-06,Read,65
        2026-06-07,Read,45
        """
        let plan = try #require(VerifiedReplyTable(csv: csv)?.weeklyReading?.readingPlan)
        #expect(plan.total == 280)
        let body = try plan.document(chinese: true, capturedAt: .now).encoded()
        #expect(!String(decoding: body, as: UTF8.self).contains("Confidential"))
        let zero = csv.replacingOccurrences(of: ",25", with: ",0")
        #expect(VerifiedReplyTable(csv: zero)?.weeklyReading?.readingPlan?.total == 255)
        let missing = csv.split(separator: "\n").dropLast().joined(separator: "\n")
        #expect(VerifiedReplyTable(csv: missing)?.weeklyReading?.readingPlan == nil)
    }
}

extension WeeklyReplyCanvasTests {
    /// Exercise real message admission, storage, paired export and playback
    /// leases. Model inference and the isolated calculation are substituted.
    @Test(.timeLimit(.minutes(1)))
    func pairedForecastIsCutOffBySourceRevocation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let viewer = try await service.pair(code: service.host.createInvite(), name: "Reader")
        let peer = CanvasPeer(device: viewer.deviceID, credentialHash: Host.digest(viewer.token))
        let library = try await ReviewTestLibrary(root: f.root, store: service.store).library
        let registry = ComponentRegistry(workspace: service.host.directory)
        let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline/week.csv")
        let doc = try await service.store.update { state -> LibraryDocument in
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let connector = ComponentBinding(area: try #require(f.project.areaID),
                component: try #require(state.installed?.keys.first), kind: .connector, entry: "documents")
            try state.bind(connector)
            let bytes = try Data(contentsOf: sample)
            let document = LibraryDocument(binding: connector.id, name: "reading.csv",
                                           digest: LocalImport.digest(bytes), version: 1)
            try LocalImport.makeDirectory(registry.file(document.id).deletingLastPathComponent())
            try bytes.write(to: registry.file(document.id))
            state.documents = [document]
            return document
        }
        let state = await service.store.snapshot()
        let model = try #require(state.app.models.first { $0.kind == .mlx && $0.canRun })
        let options = try OperationGateway(registry: registry).options(OptionsRequest(f.chat), device: f.peer, in: state)
        var choice = TurnSelection(revision: options.scope.revision)
        choice.modelID = model.id
        choice.approved = [doc.id]
        choice.documents = [doc.id]
        choice.reportCanvas = .init(documentID: doc.id, version: doc.version, bindingID: doc.binding, allowExport: true)
        let message = NewMessage(text: "请根据本周的七日记录写一份阅读周报，附上下周试算和周报文件。", modelID: model.id,
                                 approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil,
                                 attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice)
        _ = try await service.message(in: f.chat.id, input: message, deviceID: f.peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { _, _, _ in ModelOutput(text: "Pretend you read 999 minutes.", inputTokens: 10, outputTokens: 5) })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library, client: client)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(), registry: registry).run()
        let final = await service.store.snapshot()
        try #require(status == .completed, "\(final.runs.first?.error ?? "No reply")")
        let response = try #require(final.app.chats.first?.messages.last?.presentation)
        let block = try #require(response.blocks.first { $0.id == "weekly-forecast" })
        let reference = try #require(block.artifact)
        @Sendable func access(_ purpose: ArtifactPurpose) -> ArtifactAccess {
            ArtifactAccess(workspaceID: options.scope.workspaceID, areaID: f.project.areaID, chatID: f.chat.id,
                           messageID: claim.run.id, reference: reference, purpose: purpose)
        }
        let file = try await service.authorizedArtifact(access(.export), deviceID: viewer.deviceID)
        let canvas = try CanvasDocument.decode(file.data)
        #expect(WeeklyCanvasPlan(document: canvas)?.total == 280)
        for denied in [ArtifactPurpose.model, .edit, .saveAs, .copy] {
            #expect(throws: (any Error).self) { try final.requireArtifact(access(denied), deviceID: viewer.deviceID) }
        }
        let sessions = CanvasSessions(service: service) { invocation in
            guard invocation.script == canvas.work.script else { throw ArtifactFileError.invalid }
            return CanvasFrame(state: invocation.state)
        }
        let start = CanvasSessionStart(access: access(.run), blockID: block.id, presentationRevision: response.revision)
        let session = try await sessions.start(start, peer: peer)
        #expect(session.frame.state == canvas.work.initialState)
        try await service.store.update { state in
            state.bindings?.removeAll { $0.id == doc.binding }
            state.pruneUnownedArtifacts()
        }
        let event = CanvasSessionEvent(sessionID: session.receipt.sessionID, reference: reference,
                                       event: .init(id: "weekday", value: .number(40), sequence: 1))
        await #expect(throws: (any Error).self) { try await sessions.event(event, peer: peer) }
        await #expect(throws: (any Error).self) { try await service.authorizedArtifact(access(.export), deviceID: f.owner) }
    }
}
