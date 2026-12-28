import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

/// Only model inference is substituted. Exercise admission from a paired
/// sender, on-disk library copies, check.sh and both document dispatches.
struct ReportTurnSessionTests {
    @Test(.timeLimit(.minutes(1)))
    func documentWorkersStayIsolatedAfterProjectCheck() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let app = try await service.setApproval(f.chat.id,
            change: .init(mode: .full, previous: nil, confirmed: true), device: f.owner)
        let binding = try #require(app.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: app.chats.first?.approval?.version, runCheck: true)
        let library = try await ReviewTestLibrary(root: f.root, store: service.store).library
        let registry = ComponentRegistry(workspace: service.host.directory)
        let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline")
        let docs = try await service.store.update { state -> [LibraryDocument] in
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let connector = ComponentBinding(area: try #require(f.project.areaID),
                component: try #require(state.installed?.keys.first), kind: .connector, entry: "documents")
            try state.bind(connector)
            let docs = try ["week.csv", "notes.md", "never-selected.md"].map { name in
                let bytes = try name == "never-selected.md" ? Data("FORBIDDEN-EVIDENCE".utf8)
                    : Data(contentsOf: samples.appending(path: name))
                let doc = LibraryDocument(binding: connector.id, name: name, digest: LocalImport.digest(bytes), version: 3)
                try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
                try bytes.write(to: registry.file(doc.id))
                return doc
            }
            state.documents = docs
            return docs
        }
        let state = await service.store.snapshot()
        let model = try #require(state.app.models.first { $0.kind == .mlx && $0.canRun })
        let catalog = try OperationGateway(registry: registry).options(OptionsRequest(f.chat), device: f.peer, in: state)
        var selection = TurnSelection(revision: catalog.scope.revision)
        selection.modelID = model.id
        selection.documents = Array(docs.prefix(2).map(\.id))
        selection.approved = selection.documents
        selection.analysisDocuments = selection.documents
        selection.reportCanvas = .init(documentID: docs[0].id, version: 2, bindingID: docs[0].binding)
        #expect(throws: (any Error).self) { try state.validateSelection(selection, chat: f.chat, model: model) }
        selection.reportCanvas = .init(documentID: docs[0].id, version: 3, bindingID: docs[0].binding)
        let question = "Delegate checks of these two sources. Run check.sh and include a weekly report."
        let input = NewMessage(text: question, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: selection, operation: intent)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let pin = try #require(await service.store.snapshot().context.requests[claim.run.id])
        let basis = try #require(pin.basis)
        #expect(basis.operationGrants == nil && basis.workspaceRead == nil)
        #expect(!basis.allows(docs[2]))
        let sent = Mutex<[String]>([])
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, _ in
                let wire = try request.context.reviewableText()
                let n = sent.withLock { values in values.append(wire); return values.count }
                #expect(!wire.contains("FORBIDDEN-EVIDENCE") && !wire.contains(f.folder.path))
                let text = n == 1 ? "2026-12-21,第四章,25" : n == 2 ? "# 灯塔以南" : "Weekly analysis"
                return ModelOutput(text: text, inputTokens: 20, outputTokens: 4)
            })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: library, client: client)
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, useLoop: true).run()
        let final = await service.store.snapshot()
        try #require(status == .completed, "\(final.runs.first?.error ?? "No reply")")
        let wires = sent.withLock { $0 }
        try #require(wires.count == 3)
        #expect(wires[0].contains("2026-12-21") && !wires[0].contains("灯塔以南"))
        #expect(wires[1].contains("灯塔以南") && !wires[1].contains("2026-12-21"))
        #expect(!wires[1].contains("第四章,25"))
        #expect(wires.prefix(2).allSatisfy { !$0.contains("Verified project operations") })
        #expect(wires[2].contains("Verified project operations"))
        #expect(wires[2].contains("line 1") && wires[2].contains("line 2"))
        #expect(wires[2].contains("2026-12-21") && wires[2].contains("灯塔以南"))
        let details = try await service.operationDetails(claim.run.id, device: f.owner)
        #expect(details.entries.contains { $0.action == .validate && $0.status == .verified })
        #expect(final.consumedLookups(for: claim.run.id) == 2)
        let progress = try await service.taskProgress(claim.run.id, after: 0, deviceID: f.owner)
        #expect(progress.summary?.workers?.map(\.stage) == [.completed, .completed])
    }
}
