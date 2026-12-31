import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct ProjectToolBudgetTests {
    @Test func onlySupportedWorkerCountsCanBeAuthorized() {
        for workers in 0...4 {
            var selection = TurnSelection(revision: 1)
            selection.documents = (0..<workers).map { _ in UUID() }
            selection.approved = selection.documents
            selection.analysisDocuments = selection.documents
            #expect(selection.acceptsAnalysis(local: true) == (1...3).contains(workers))
        }
    }

    enum Scenario: CaseIterable {
        case twoWithFirstFragment, oneWithSecondFragment, twoWithSecondFragment
        case explicitEditTarget, wrongTarget, separateDeviceAction
        case long16, long32, repeatedFragment

        var long: Bool { self == .long16 || self == .long32 }
    }

    /// Exercise admission, project dispatch, actual file writes and document
    /// workers. Only model inference is simulated. The same file fits the
    /// direct edit limit but is too large for the model's full input window.
    @Test(.timeLimit(.minutes(1)), arguments: Scenario.allCases)
    func fragmentAndAnalysts(_ scenario: Scenario) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let store = f.service.store
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let library = try await ReviewTestLibrary(root: f.root, store: store).library
        let file = f.folder.appending(path: "daily.md")
        let before = "First heading\n" + String(repeating: "Notes for another date.\n", count: 2620) + "Last heading\n"
        try Data(before.utf8).write(to: file, options: .withoutOverwriting)
        let count = scenario.long ? 3 : scenario == .oneWithSecondFragment ? 1 : 2
        let labels = ["SourceOne", "SourceTwo", "SourceThree"]
        let window = scenario == .long32 ? 32_768 : 16_384
        let docs = try await store.update { state -> [UUID] in
            // Exercise the actual planner at both profile sizes. The model
            // itself is a fixed transport, no native weights are loaded.
            let index = try #require(state.app.models.firstIndex { $0.kind == .mlx && $0.canRun })
            state.app.models[index].contextLength = window
            try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                previous: nil, root: .choose(f.folder, directory: true), access: .init(mode: .direct, recursive: false),
                workspace: f.service.host.directory)
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let connector = ComponentBinding(area: try #require(f.project.areaID),
                component: try #require(state.installed?.keys.first), kind: .connector, entry: "documents")
            try state.bind(connector)
            let documents = try labels.prefix(count).map { label in
                let bytes = Data(label.utf8)
                let doc = LibraryDocument(binding: connector.id, name: label + ".md",
                    digest: LocalImport.digest(bytes), version: 1)
                try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
                try bytes.write(to: registry.file(doc.id), options: .withoutOverwriting)
                return doc
            }
            state.documents = documents
            state.revise()
            return documents.map(\.id)
        }
        let state = await store.snapshot()
        let model = try #require(state.app.models.first { $0.kind == .mlx && $0.canRun })
        let catalog = try OperationGateway(registry: registry).options(.init(f.chat), device: f.peer, in: state)
        var selection = TurnSelection(revision: catalog.scope.revision)
        selection.modelID = model.id
        selection.documents = docs
        selection.approved = docs
        selection.analysisDocuments = docs
        let lastPage = scenario.long || scenario == .oneWithSecondFragment || scenario == .twoWithSecondFragment
        let heading = lastPage ? "Last heading" : "First heading"
        let target: UUID? = switch scenario {
        case .explicitEditTarget, .separateDeviceAction: f.owner
        case .wrongTarget: f.peer
        default: nil
        }
        var prompt = "Edit daily.md to replace \(heading) with Updated heading. Delegate checks of the selected documents."
        if scenario == .separateDeviceAction { prompt += " Include steps to list files." }
        let input = NewMessage(text: prompt,
                               modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
                               computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                               toolkitMailAccountID: nil, selection: selection, targetDevice: target, requestID: UUID())
        _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        }
        if scenario != .wrongTarget && scenario != .separateDeviceAction {
            try await f.restoreSealedEdit(.files(.modify, ["daily.md"]))
        }
        let claim = try #require(try await store.claimQueuedReply())
        let id = claim.run.id
        let pin = try #require(await store.snapshot().context.requests[id])
        try #require(pin.projectWork == nil && pin.selection?.analysisDocuments == docs)
        try #require(pin.deviceTurn?.target == target)
        try #require(pin.deviceTurn?.action == nil)
        if scenario == .wrongTarget || scenario == .separateDeviceAction {
            try #require(pin.editIntent == nil && pin.editBlock == nil)
            let operations = OperationGateway(registry: registry)
            await #expect(throws: (any Error).self) {
                try await operations.projectToolOffer(claim: claim, model: model, store: store)
            }
            #expect(try Data(contentsOf: file) == Data(before.utf8))
            return
        } else {
            try #require(pin.editIntent?.target == f.owner)
        }
        #expect(pin.contextLength == window && pin.permitsContinuedPlanning)
        var old = pin
        old.basis?.selectionPolicy = AppState.currentInputPolicy - 1
        #expect(!old.permitsContinuedPlanning)
        let start = ContinuousClock.now
        let elapsed = Mutex(0)
        let clock = LookupClock(now: { start + .seconds(elapsed.withLock { $0 }) })
        let pages = Mutex<[Int]>([])
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, _, _ in
                let context = request.context
                let wire = try context.reviewableText()
                let response: String
                if context.applicationInstructions.hasPrefix("AIDES-PROJECT-EDITS/1 ") {
                    #expect(!labels.contains { wire.contains($0) })
                    let nonce = try #require(context.applicationInstructions.split(separator: "\n").first?.split(separator: " ").last)
                    let block = try #require(context.blocks.first { $0.citation == "ProjectTargets" })
                    let rows = try JSONDecoder().decode([[String: String]].self, from: Data(block.text.utf8))
                    let excerpt = try #require(rows.first?["excerpt"])
                    let first = try #require((rows.first?["offset"]).flatMap(Int.init))
                    let index = pages.withLock { $0.append(first); return $0.count }
                    if scenario == .repeatedFragment {
                        // Moving the center by one byte still shows the first page.
                        response = #"{"offer":"\#(nonce)","read":[{"ref":"F1","offset":"1"}]}"#
                    } else if scenario.long && index <= 7 {
                        response = #"{"offer":"\#(nonce)","read":[{"ref":"F1","offset":"\#(index * 4096)"}]}"#
                    } else if excerpt.contains(heading) {
                        response = #"{"offer":"\#(nonce)","edits":[{"ref":"F1","op":"modify","old":"\#(heading)","new":"Updated heading"}]}"#
                    } else {
                        response = #"{"offer":"\#(nonce)","read":[{"ref":"F1","find":"Last heading"}]}"#
                    }
                } else if context.applicationInstructions.hasPrefix("You are a read-only document analyst.") {
                    let attached = labels.filter { wire.contains($0) }
                    #expect(attached.count == 1)
                    #expect(!wire.contains("Notes for another date."))
                    response = try #require(attached.first)
                } else {
                    #expect(wire.contains("verified=1") && wire.contains("line 1"))
                    response = "Reviewed the selected documents."
                }
                elapsed.withLock { $0 += 5 }
                return ModelOutput(text: response, inputTokens: 120, outputTokens: 35)
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: library, client: client)
        let result = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, clock: clock, useLoop: true).run()
        let current = await store.snapshot()
        let run = try #require(current.runs.first { $0.id == id })
        let progress = try await f.service.taskProgress(id, after: 0, deviceID: f.owner)
        if scenario == .repeatedFragment {
            #expect(result == .waiting && run.summary().projectEditPlanningIssue == .proposal)
            #expect(current.consumedLookups(for: id) == 1 && current.app.metrics.requests == 1)
            #expect(progress.summary?.workers == nil)
            #expect(try Data(contentsOf: file) == Data(before.utf8))
        } else {
            try #require(result == .completed, "Unexpected status: \(run.error ?? "nil")")
            let expectedPages = scenario.long ? 9 : lastPage ? 2 : 1
            let starts = pages.withLock { $0 }
            #expect(starts.count == expectedPages && Set(starts).count == expectedPages)
            let planned = expectedPages + count
            #expect(current.consumedLookups(for: id) == planned && current.app.metrics.requests == planned + 1)
            let trace = try #require(current.context.traces[id])
            #expect(trace.calls == planned + 1 && trace.inputTokens == (planned + 1) * 120)
            #expect(Set(trace.sources.filter { $0.kind == .reference }.map(\.location.id)) == Set(docs))
            let calls = current.context.calls.values.filter { $0.taskID == id }
            #expect(calls.count == planned + 1 && calls.allSatisfy { $0.receivedAt != nil })
            if scenario.long {
                #expect(elapsed.withLock { $0 } == 65)
                let reopened = try await AidesService(host: f.service.host)
                let restored = await reopened.store.snapshot()
                #expect(restored.consumedLookups(for: id) == planned)
                #expect(restored.context.traces[id]?.calls == planned + 1)
                old.lookupCount = planned
                #expect(throws: StorageError.self) { try old.validateFormat() }
            }
            let workers = try #require(progress.summary?.workers)
            #expect(workers.count == count && workers.allSatisfy { $0.stage == .completed })
            let after = before.replacingOccurrences(of: heading, with: "Updated heading")
            #expect(try Data(contentsOf: file) == Data(after.utf8))
        }
    }
}
