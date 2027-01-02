import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Use real admission, dispatch, claim ownership and persistent receipts.
/// Only the local inference callback is substituted. No external credentials.
struct PlannerFailureTests {
    enum Failure: CaseIterable, Sendable {
        case length, empty, nativeWindow, input, badForm, stop, revoke, cancel, provider
        case malformedAfterRead, repeatAfterRead

        var afterRead: Bool { self == .malformedAfterRead || self == .repeatAfterRead }
    }

    @Test(arguments: Failure.allCases, [true, false])
    func missingLookupNeverConfirmsAnUnreadSource(_ failure: Failure, _ selected: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let host = f.service.host
        let store = f.service.store
        let local = try await ReviewTestLibrary(root: f.root, store: store)
        try await AgentScaleTests().install(1, enabled: 1, perPackage: 1, on: f, paged: true, titled: true)
        let registry = ComponentRegistry(workspace: host.directory)
        let docs = try await store.update { state -> [UUID] in
            if failure.afterRead {
                let dataset = try #require(state.components.datasets.keys.first)
                state.components.datasets[dataset]?.records["rows"] = (1...3).map {
                    .object(["id": .string("private-row-\($0)"), "title": .string("water-\($0)")])
                }
                state.revise()
            }
            guard selected else { return [] }
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let library = try #require(state.installed?.values.first { $0.manifest.id != "synthetic0" })
            let area = try #require(f.chat.areaID)
            let connector = ComponentBinding(area: area, component: library.storageKey, kind: .connector, entry: "documents")
            try state.bind(connector)
            return try ["North-48", "Lake-36", "Unselected-72"].map { word in
                let bytes = Data(word.utf8)
                let doc = LibraryDocument(binding: connector.id, name: String(word.prefix { $0 != "-" }) + ".md", digest: LocalImport.digest(bytes), version: 1)
                try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
                try bytes.write(to: registry.file(doc.id))
                if state.documents == nil { state.documents = [] }
                state.documents?.append(doc)
                return doc.id
            }
        }
        let original = await store.snapshot()
        let model = try #require(original.app.models.first { $0.kind == .mlx && $0.canRun })
        let book = try #require(original.bindings?.first { $0.kind == .connector && $0.entry == "source" })
        var pick = TurnSelection(revision: original.contextRevision ?? 0)
        pick.modelID = model.id
        pick.lookup = true
        pick.documents = Array(docs.prefix(2))
        pick.approved = pick.documents + [book.id]
        let text = "Check the first 2 rows of Catalog 0." + (selected ? " Compare with both selected documents." : "")
        let input = NewMessage(text: text, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, selection: pick)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let owner = try #require(try await store.claimQueuedReply())
        let wires = Mutex<[String]>([])
        // A page alone cannot establish that the requested work is complete.
        // Test both malformed and duplicate follow-ups with and without documents.
        let secondPlan = failure.afterRead
        // A malformed or duplicate proposal now gets feedback. End the
        // synthetic planning conversation with a real, valid stop.
        let feedback = failure == .badForm || secondPlan
        let plans = (secondPlan ? 2 : 1) + (feedback ? 1 : 0)
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, _, _ in
                let wire = try request.context.reviewableText()
                let n = wires.withLock { $0.append(wire); return $0.count }
                #expect(!wire.contains("Unselected-72") && !wire.contains("private-row-"))
                func proposal() throws -> ModelOutput {
                    let offer = try #require(request.context.blocks.flatMap { $0.offers ?? [] }.first { $0.op == "read_operation" })
                    let output = #"{"requests":[{"op":"read_operation","handle":"\#(offer.handle)","column":"title","input":{"limit":2}}]}"#
                    return ModelOutput(text: output, inputTokens: 32, outputTokens: 8)
                }
                if n == 1 {
                    #expect(request.requiresCompleteOutput && wire.contains("read_operation"))
                    switch failure {
                    case .malformedAfterRead, .repeatAfterRead:
                        return try proposal()
                    case .revoke:
                        try await store.update { state in state.bindings = nil; state.revise() }
                        throw ModelExecutionError.outputLimit
                    case .cancel: throw CancellationError()
                    case .provider: throw ModelExecutionError.invalidConfiguration
                    case .length: throw ModelExecutionError.outputLimit
                    case .empty: throw ModelExecutionError.unexpectedResponse
                    case .nativeWindow: throw MLXRuntimeError.contextExceeded
                    case .input: throw ModelExecutionError.inputLimit
                    case .badForm: return ModelOutput(text: #"{"action":"answer","text":"untrusted-finish-837"}"#, inputTokens: 14, outputTokens: 4)
                    case .stop: return ModelOutput(text: #"{"action":"answer"}"#, inputTokens: 12, outputTokens: 3)
                    }
                }
                // Read-only excerpts are temporary. Observe the original binding
                // and bytes at each subsequent dispatch, before terminal cleanup.
                let active = await store.snapshot()
                let receipts = active.agentReceipts(owner.run.id)
                #expect(receipts.count == (failure.afterRead ? 1 : 0))
                if failure.afterRead {
                    let row = try #require(receipts.first?.1)
                    #expect(row["binding"]?.uuid == book.id)
                    #expect(row["status"] == .string("excerpt"))
                    let preview = try #require(row["preview"]?.text)
                    let page = try ComponentJSONDocument.decode(Data(preview.utf8), path: "receipt")
                    #expect(page["items"] == .array([.object(["title": .string("water-1")]),
                                                     .object(["title": .string("water-2")])]))
                    #expect(page["total"] == .int(3) && page["partial"] == .bool(true))
                    #expect(!preview.contains("private-row-") && !preview.contains("water-3"))
                    #expect(row["resultDigest"] == .string(LocalImport.digest(Data(preview.utf8))))
                }
                if n == 2, secondPlan {
                    #expect(request.requiresCompleteOutput)
                    if failure == .malformedAfterRead {
                        return ModelOutput(text: #"{"action":"answer","text":"untrusted-finish-837"}"#, inputTokens: 21, outputTokens: 5)
                    }
                    return try proposal()
                }
                if feedback && n == plans {
                    #expect(request.requiresCompleteOutput)
                    #expect(request.context.blocks.contains { $0.offers != nil })
                    #expect(!wire.contains("untrusted-finish-837"))
                    if failure == .repeatAfterRead {
                        #expect(wire.contains("No new operation"))
                    } else {
                        #expect(wire.contains("Lookup rejected") && wire.contains("Nothing ran"))
                    }
                    return ModelOutput(text: #"{"action":"answer"}"#, inputTokens: 17, outputTokens: 3)
                }
                #expect(n == plans + 1)
                #expect(!wire.contains("untrusted-finish-837"))
                #expect(request.context.blocks.allSatisfy { $0.offers == nil })
                let gaps = request.context.blocks.filter { $0.kind == .progress && $0.label == "Lookup status" }
                if failure == .stop {
                    // An explicit stop before any read is neither an error nor an empty result.
                    #expect(gaps.isEmpty && receipts.isEmpty)
                    #expect(request.context.blocks.filter { $0.kind == .reference }.count == (selected ? 2 : 0))
                } else if feedback {
                    // The stop is a fresh valid decision. The malformed
                    // proposal was reported in planning, not as a lost read.
                    #expect(gaps.isEmpty)
                } else {
                    #expect(gaps.count == 1 && gaps.first?.text.contains("Lookup incomplete.") == true)
                }
                #expect(wire.contains("water-1") == failure.afterRead && wire.contains("water-2") == failure.afterRead)
                #expect(!wire.contains("water-3"))
                #expect(!wire.contains("No matching evidence found."))
                #expect(wire.contains("North-48") == selected && wire.contains("Lake-36") == selected)
                return ModelOutput(text: failure.afterRead ? "water-1, water-2" : "The list could not be checked.", inputTokens: 16, outputTokens: 6)
            })
        let gateway = ModelGateway(host: host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: local.library, client: client)
        let status = await AgentRuntime(owner, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, useLoop: true).run()
        let end = await store.snapshot()
        let calls = end.context.calls.values.filter { $0.taskID == owner.run.id && $0.dispatchedAt != nil }
        let stop = failure == .revoke || failure == .cancel || failure == .provider
        #expect((status == .completed) != stop)
        #expect(wires.withLock { $0.count } == (stop ? 1 : plans + 1))
        #expect(calls.filter { $0.purpose == .lookup }.count == plans)
        #expect(calls.filter { $0.purpose == .reply }.count == (stop ? 0 : 1))
        #expect(end.agentReceipts(owner.run.id).isEmpty)
        if failure.afterRead {
            #expect(end.app.chats.first { $0.id == f.chat.id }?.messages.last?.text == "water-1, water-2")
        }
    }
}

extension PlannerFailureTests {
    // Observe the actual final handoff without modifying dispatch.
    enum Inquiry: String, CaseIterable, Sendable {
        case stop, malformed, deadline, empty, one, write, explain, revise, restrict

        var request: String {
            let list = "Check the first two rows of Catalog 0."
            switch self {
            case .write: return list + " If unavailable, write my invitation anyway."
            case .explain: return list + " Explain how to reconcile two lists."
            case .revise: return list + " Rewrite this message: the doors open at 4."
            case .restrict: return "Do not read Catalog 0. Just explain how to sort a list."
            default: return list
            }
        }
    }

    @Test(arguments: Inquiry.allCases)
    func observePureReadGap(_ inquiry: Inquiry) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let host = f.service.host
        let store = f.service.store
        let local = try await ReviewTestLibrary(root: f.root, store: store)
        try await AgentScaleTests().install(1, enabled: 1, perPackage: 1, on: f, paged: true)
        let registry = ComponentRegistry(workspace: host.directory)
        if inquiry == .one {
            try await store.update { state in
                let data = try #require(state.components.datasets.keys.first)
                state.components.datasets[data]?.records["rows"] = [.object(["id": .string("parcel-88")])]
                state.revise()
            }
        }
        let state = await store.snapshot()
        let model = try #require(state.app.models.first { $0.kind == .mlx && $0.canRun })
        let binding = try #require(state.bindings?.first { $0.kind == .connector })
        var pick = TurnSelection(revision: state.contextRevision ?? 0)
        pick.modelID = model.id
        pick.lookup = true
        pick.approved = [binding.id]
        let input = NewMessage(text: inquiry.request, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, selection: pick)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let owner = try #require(try await store.claimQueuedReply())
        let started = await store.snapshot()
        let pin = try #require(started.context.requests[owner.run.id])
        let base = try ChatContextPreparation.prepare(work: owner.run, model: model, snapshot: started)
        let turn = try await TurnSession(pin, latest: fixedState(started), work: owner.run, model: model,
            registry: registry, base: base, componentStore: store, componentHost: host)
        let pure = turn.catalog.operations.count == 1 && turn.catalog.operations.contains { action in
            action.explicit && action.effects == "read" && ReadConditions.pagedList(action) &&
                ReadConditions(pin).permits(action)
        }
        #expect(pure)
        let events = Mutex<[Bool]>([])
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, _, _ in
                let active = await store.snapshot()
                let receipts = active.agentReceipts(owner.run.id)
                let source = request.context.blocks.flatMap { $0.offers ?? [] }.first { $0.op == "read_operation" }
                if let source {
                    let first = events.withLock { let new = $0.isEmpty; $0.append(false); return new }
                    if first {
                        switch inquiry {
                        case .deadline: throw LookupTimedOut()
                        case .malformed: return ModelOutput(text: "invalid", inputTokens: 12, outputTokens: 3)
                        case .empty, .one:
                            let text = #"{"requests":[{"op":"read_operation","handle":"\#(source.handle)","input":{"limit":2}}]}"#
                            return ModelOutput(text: text, inputTokens: 19, outputTokens: 7)
                        default: break
                        }
                    }
                    return ModelOutput(text: #"{"action":"answer"}"#, inputTokens: 10, outputTokens: 3)
                }
                let seen = events.withLock { $0.contains(false) }
                let context = request.context
                let noMaterial = context.history.isEmpty && context.attachments.isEmpty &&
                    context.excerpts.isEmpty && context.userUpdates.isEmpty &&
                    !context.blocks.contains { $0.kind == .reference }
                let candidate = pure && seen && noMaterial && receipts.isEmpty
                print("READ_GAP case=\(inquiry.rawValue) exact=\(pure) lookup=\(seen) receipts=\(receipts.count) noMaterial=\(noMaterial) candidate=\(candidate)")
                events.withLock { $0.append(candidate) }
                return ModelOutput(text: "Fixture only.", inputTokens: 15, outputTokens: 4)
            })
        let gateway = ModelGateway(host: host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: local.library, client: client)
        let status = await AgentRuntime(owner, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, useLoop: true).run()
        let end = await store.snapshot()
        let calls = end.context.calls.values.filter { $0.taskID == owner.run.id && $0.dispatchedAt != nil }
        #expect(status == .completed && calls.filter { $0.purpose == .reply }.count == 1)
        #expect(events.withLock { $0.last } == ![.empty,.one].contains(inquiry))
    }
}
