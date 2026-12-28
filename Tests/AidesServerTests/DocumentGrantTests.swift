import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
import struct Vapor.Abort
@testable import AidesServer

struct DocumentGrantTests {
    @Test func sameTextOnAnotherBindingCannotReplaceARevokedOriginal() async throws {
        try await exercise(.revoke)
    }

    @Test func lateTwinCannotFillAReorderedReplacementAfterCancellation() async throws {
        try await exercise(.replace)
    }

    enum SecondResult { case revoke, empty, timeout, replace }

    @Test(arguments: [SecondResult.empty, .timeout])
    func reversedTwinsKeepOnlyTheVerifiedPointer(_ result: SecondResult) async throws {
        try await exercise(result)
    }

    private func exercise(_ result: SecondResult) async throws {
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
        let correction = "Review the two schedules in reverse order."
        @Sendable func submit(reversed: Bool = false, replacement: Bool = false) async throws {
            let options = try operations.options(.init(f.chat), device: f.peer, in: await store.snapshot())
            var selection = TurnSelection(revision: options.scope.revision)
            selection.modelID = model.id
            selection.documents = docs.map(\.id)
            if reversed { selection.documents.reverse() }
            selection.approved = selection.documents
            selection.analysisDocuments = selection.documents
            let input = NewMessage(text: replacement ? correction : "Compare the two office schedules.", modelID: model.id,
                approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection)
            _ = try await service.message(in: f.chat.id, input: input, deviceID: f.peer)
        }
        try await submit(reversed: result == .empty || result == .timeout)
        let old = try #require(try await store.claimQueuedReply())
        let dispatches = Mutex(0)
        let parent = Mutex<[ContextBlock]>([])
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                 exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
                                 localGenerate: { request, _, _ in
            let n = dispatches.withLock { $0 += 1; return $0 }
            if n == 2 {
                let live = await store.snapshot()
                let calls = live.context.calls.values.filter {
                    $0.taskID == old.run.id && $0.purpose == .lookup && $0.dispatchedAt != nil
                }
                #expect(calls.count == 2 && calls.filter { $0.receivedAt != nil }.count == 1)
                switch result {
                case .revoke: try await changeFirst(false)
                case .empty: return ModelOutput(text: "[]", inputTokens: 10, outputTokens: 1)
                case .timeout: throw LookupTimedOut()
                case .replace:
                    // A document grant cannot be redirected with Steer. Enqueue
                    // a new approved selection before the old B lookup returns.
                    let task = try #require(live.chatState(for: f.owner).tasks.first { $0.id == old.run.id })
                    #expect(task.followUpModes == [])
                    do {
                        try await f.sendFollowUp(to: old, mode: .steer, correction, by: f.owner)
                        Issue.record("An active document review accepted a change of scope.")
                    } catch let error as Abort {
                        #expect(error.status == .badRequest)
                    }
                    _ = try await service.cancelTask(old.run.id, deviceID: f.owner)
                    try await submit(reversed: true, replacement: true)
                }
            }
            if result == .replace && n >= 3 {
                #expect(request.context.currentMessage.text == correction)
                // New B reports no match. The late, valid line from old B
                // would be indistinguishable by name, text or version.
                if n == 3 { return ModelOutput(text: "[]", inputTokens: 10, outputTokens: 1) }
            }
            if !request.requiresCompleteOutput { parent.withLock { $0 = request.context.blocks } }
            return ModelOutput(text: request.requiresCompleteOutput ? line : "Schedule reviewed.",
                               inputTokens: 10, outputTokens: 4)
        })
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: library, client: client)
        func run(_ claim: ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim, gateway: gateway, notifications: service.jobs.notifications,
                               registry: registry, useLoop: true).run()
        }
        if result != .revoke {
            let active: ClaimedReply
            if result == .replace {
                try #require(await run(old) == .cancelled)
                active = try #require(try await store.claimQueuedReply())
                #expect(active.run.id != old.run.id && active.owner.attemptID != old.owner.attemptID)
            } else {
                active = old
            }
            try #require(await run(active) == .completed)
            let state = await store.snapshot()
            #expect(state.app.chats.first?.messages.filter { $0.role == .assistant }.count == 1)
            let page = try await service.taskProgress(active.run.id, after: 0, deviceID: f.peer)
            let summary = try #require(page.summary)
            let second: AnalysisWorkerProgress.Stage = result == .timeout ? .timedOut : .completed
            #expect(summary.workers?.map(\.stage) == [.completed, second])
            #expect(summary.missing == 1 && dispatches.withLock { $0 } == (result == .replace ? 5 : 3))
            let trace = try operations.trace(active.run.id, device: f.peer, in: state)
            #expect(trace.calls == 3)
            let blocks = parent.withLock { $0 }
            let hint = blocks.filter { $0.kind == .progress }.map(\.text).joined()
            let refs = trace.sources.filter { $0.kind == .reference }
            try #require(refs.count == 2 && Set(refs.map(\.id)).count == 2)
            // In the replacement, B is first and unlocated. In the other
            // reversed trials B is first and located.
            let located = result == .replace ? docs[0].id : docs[1].id
            for doc in docs {
                let source = try #require(refs.first { $0.location.id == doc.id })
                let found = doc.id == located
                #expect(hint.contains(source.id + " line 1") == found)
                #expect(hint.contains("No verified match for document starting at " + source.id) == !found)
                #expect(blocks.contains { $0.kind == .reference && $0.citation == source.id && $0.text == line })
                #expect(try operations.citation(active.run.id, key: source.id, device: f.peer, in: state) == line)
            }
            return
        }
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
        try await submit()
        let fresh = try #require(try await store.claimQueuedReply())
        try #require(await run(fresh) == .completed)
        let state = await store.snapshot()
        let trace = try operations.trace(fresh.run.id, device: f.peer, in: state)
        let references = trace.sources.filter { $0.kind == .reference }
        #expect(trace.calls == 3 && dispatches.withLock { $0 } == 5)
        #expect(Set(references.map(\.location.id)) == Set(docs.map(\.id)))
        for source in references {
            #expect(try operations.citation(fresh.run.id, key: source.id, device: f.peer, in: state) == line)
        }

        // Start from a real, previously openable A citation. Revoke A and
        // explicitly send B alone, with no delegated read of the other twin.
        let a = try #require(references.first { $0.location.id == docs[0].id })
        let b = docs[1].id
        func preview(_ id: UUID, in snapshot: ServerState) throws -> String {
            let current = try operations.options(.init(f.chat), device: f.peer, in: snapshot)
            return try operations.preview(.init(f.chat), target: id, revision: String(current.scope.revision),
                                          device: f.peer, in: snapshot)
        }
        #expect(try preview(a.location.id, in: state).contains(line))
        try await changeFirst(false)
        let current = try operations.options(.init(f.chat), device: f.peer, in: await store.snapshot())
        var only = TurnSelection(revision: current.scope.revision)
        only.modelID = model.id
        only.documents = [b]
        only.approved = [b]
        only.selectedOnly = true
        let request = NewMessage(text: "Read the selected schedule.", modelID: model.id,
            approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: only)
        _ = try await service.message(in: f.chat.id, input: request, deviceID: f.peer)
        let single = try #require(try await store.claimQueuedReply())
        try #require(await run(single) == .completed)
        let after = await store.snapshot()
        let scoped = try operations.trace(single.run.id, device: f.peer, in: after)
        let remainingRefs = scoped.sources.filter { $0.kind == .reference }
        try #require(remainingRefs.map(\.location.id) == [b])
        #expect(scoped.calls == 1 && dispatches.withLock { $0 } == 6)
        #expect(try operations.citation(single.run.id, key: remainingRefs[0].id, device: f.peer, in: after) == line)
        #expect(try preview(b, in: after).contains(line))
        #expect(throws: (any Error).self) { try preview(a.location.id, in: after) }
        #expect(throws: (any Error).self) {
            try operations.citation(fresh.run.id, key: a.id, device: f.peer, in: after)
        }
        let oldTrace = try operations.trace(fresh.run.id, device: f.peer, in: after)
        #expect(!oldTrace.sources.contains { $0.location.id == a.location.id })
    }
}
