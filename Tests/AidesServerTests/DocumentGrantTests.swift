import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct DocumentGrantTests {
    @Test func sameTextOnAnotherBindingCannotReplaceARevokedOriginal() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let registry = ComponentRegistry(workspace: service.host.directory)
        let operations = OperationGateway(registry: registry)
        let library = try await ReviewTestLibrary(root: f.root, store: store).library
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let line = "North office: 08:00"
        let docs = try await store.update { state -> [LibraryDocument] in
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let documents = try (0..<2).map { _ in
                let binding = ComponentBinding(area: try #require(f.chat.areaID),
                    component: try #require(state.installed?.keys.first), kind: .connector, entry: "documents")
                try state.bind(binding)
                let bytes = Data(line.utf8)
                let copy = LibraryDocument(binding: binding.id, name: "hours.md",
                                           digest: LocalImport.digest(bytes), version: 1)
                let url = registry.file(copy.id)
                try LocalImport.makeDirectory(url.deletingLastPathComponent())
                try bytes.write(to: url, options: .withoutOverwriting)
                return copy
            }
            state.documents = documents
            state.revise()
            return documents
        }
        #expect(docs[0].binding != docs[1].binding)
        @Sendable func changeFirst(_ enabled: Bool) async throws {
            try await store.update { state in
                var binding = try #require(state.bindings?.first { $0.id == docs[0].binding })
                binding.enabled = enabled
                try state.bind(binding)
                try state.editContext(state.contextRevision ?? 0, device: f.owner)
            }
        }
        func submit() async throws -> ClaimedReply {
            let options = try operations.options(.init(f.chat), device: f.peer, in: await store.snapshot())
            var selection = TurnSelection(revision: options.scope.revision)
            selection.modelID = model.id
            selection.documents = docs.map(\.id)
            selection.approved = selection.documents
            selection.analysisDocuments = selection.documents
            let input = NewMessage(text: "Compare the two office schedules.", modelID: model.id,
                approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection)
            _ = try await service.message(in: f.chat.id, input: input, deviceID: f.peer)
            return try #require(try await store.claimQueuedReply())
        }
        let dispatches = Mutex(0)
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                 exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
                                 localGenerate: { request, _, _ in
            let n = dispatches.withLock { $0 += 1; return $0 }
            if n == 2 { try await changeFirst(false) }
            return ModelOutput(text: request.requiresCompleteOutput ? line : "Both open at eight.",
                               inputTokens: 10, outputTokens: 4)
        })
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: library, client: client)
        func run(_ claim: ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim, gateway: gateway, notifications: service.jobs.notifications,
                               registry: registry, useLoop: true).run()
        }
        let old = try await submit()
        try #require(await run(old) == .waiting)
        #expect(dispatches.withLock { $0 } == 2)
        let paused = await store.snapshot()
        let remaining = try operations.options(.init(f.chat), device: f.peer, in: paused)
        #expect(remaining.resources.map(\.document.id) == [docs[1].id])
        #expect(paused.app.chats.first?.messages.count == 1)
        let progress = try await service.taskProgress(old.run.id, after: 0, deviceID: f.peer)
        #expect(progress.summary?.reason == .approvalChanged)
        try await changeFirst(true)
        await #expect(throws: (any Error).self) {
            try await service.resumeTask(old.run.id, after: progress.summary?.sequence, deviceID: f.peer)
        }
        _ = try await service.cancelTask(old.run.id, deviceID: f.peer)
        let fresh = try await submit()
        try #require(await run(fresh) == .completed)
        let state = await store.snapshot()
        let trace = try operations.trace(fresh.run.id, device: f.peer, in: state)
        let references = trace.sources.filter { $0.kind == .reference }
        #expect(trace.calls == 3 && dispatches.withLock { $0 } == 5)
        #expect(Set(references.map(\.location.id)) == Set(docs.map(\.id)))
        for source in references {
            #expect(try operations.citation(fresh.run.id, key: source.id, device: f.peer, in: state) == line)
        }
    }
}
