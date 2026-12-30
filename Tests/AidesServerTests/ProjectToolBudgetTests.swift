import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct ProjectToolBudgetTests {
    @Test func eachRequestedWorkerKeepsOneSlotAcrossAttempts() {
        let scope = ResolvedScope(workspaceID: UUID(), areaID: UUID(), projectID: UUID(), chatID: UUID(), revision: 1)
        var pin = ContextRequest(scope: scope, deviceID: UUID(), taskID: UUID(), origin: UUID(), modelID: UUID(),
                                 connectionID: nil, credentialRevision: nil, preferenceRevision: 0, cutoff: 1)
        for workers in 0...3 {
            var selection = TurnSelection(revision: scope.revision)
            selection.documents = (0..<max(1, workers)).map { _ in UUID() }
            selection.approved = selection.documents
            if workers > 0 { selection.analysisDocuments = selection.documents }
            pin.selection = selection
            pin.lookupCount = 0
            // The frozen request can lag the latest durable handoff count.
            for consumed in 0...3 {
                #expect(LookupLimits.permitsProjectLookup(after: consumed, for: pin) == (consumed + workers < 3))
            }
        }
    }
}

extension ProjectToolBudgetTests {
    enum Scenario: CaseIterable {
        case twoWithFirstFragment, oneWithSecondFragment, twoWithSecondFragment
        case explicitEditTarget, wrongTarget, separateDeviceAction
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
        let before = "First heading\n" + String(repeating: "Notes for another date.\n", count: 1500) + "Last heading\n"
        try Data(before.utf8).write(to: file, options: .withoutOverwriting)
        let count = scenario == .oneWithSecondFragment ? 1 : 2
        let docs = try await store.update { state -> [UUID] in
            // The synthetic model artifact has an 8K window, but an unset
            // chat profile otherwise gets the much larger local default.
            let index = try #require(state.app.models.firstIndex { $0.kind == .mlx && $0.canRun })
            state.app.models[index].contextLength = 8192
            try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                previous: nil, root: .choose(f.folder, directory: true), access: .init(mode: .direct, recursive: false),
                workspace: f.service.host.directory)
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let connector = ComponentBinding(area: try #require(f.project.areaID),
                component: try #require(state.installed?.keys.first), kind: .connector, entry: "documents")
            try state.bind(connector)
            let documents = try ["SourceOne", "SourceTwo"].prefix(count).map { label in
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
        let heading = scenario == .oneWithSecondFragment || scenario == .twoWithSecondFragment ? "Last heading" : "First heading"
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
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, _, _ in
                let context = request.context
                let wire = try context.reviewableText()
                let response: String
                if context.applicationInstructions.hasPrefix("AIDES-PROJECT-EDITS/1 ") {
                    #expect(!wire.contains("SourceOne") && !wire.contains("SourceTwo"))
                    let nonce = try #require(context.applicationInstructions.split(separator: "\n").first?.split(separator: " ").last)
                    let block = try #require(context.blocks.first { $0.citation == "ProjectTargets" })
                    let rows = try JSONDecoder().decode([[String: String]].self, from: Data(block.text.utf8))
                    let excerpt = try #require(rows.first?["excerpt"])
                    if excerpt.contains(heading) {
                        response = #"{"offer":"\#(nonce)","edits":[{"ref":"F1","op":"modify","old":"\#(heading)","new":"Updated heading"}]}"#
                    } else {
                        response = #"{"offer":"\#(nonce)","read":[{"ref":"F1","find":"Last heading"}]}"#
                    }
                } else if context.applicationInstructions.hasPrefix("You are a read-only document analyst.") {
                    #expect(wire.contains("SourceOne") != wire.contains("SourceTwo"))
                    #expect(!wire.contains("Notes for another date."))
                    response = wire.contains("SourceOne") ? "SourceOne" : "SourceTwo"
                } else {
                    #expect(wire.contains("verified=1") && wire.contains("line 1"))
                    response = "Reviewed the selected documents."
                }
                return ModelOutput(text: response, inputTokens: 120, outputTokens: 35)
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: library, client: client)
        let result = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, useLoop: true).run()
        let current = await store.snapshot()
        let run = try #require(current.runs.first { $0.id == id })
        let progress = try await f.service.taskProgress(id, after: 0, deviceID: f.owner)
        if scenario == .twoWithSecondFragment {
            #expect(result == .waiting && run.summary().projectEditPlanningIssue == .limit)
            #expect(current.consumedLookups(for: id) == 1 && current.app.metrics.requests == 1)
            #expect(progress.summary?.workers == nil)
            #expect(try Data(contentsOf: file) == Data(before.utf8))
        } else {
            try #require(result == .completed, "Unexpected status: \(run.error ?? "nil")")
            #expect(current.consumedLookups(for: id) == 3 && current.app.metrics.requests == 4)
            let workers = try #require(progress.summary?.workers)
            #expect(workers.count == count && workers.allSatisfy { $0.stage == .completed })
            let after = before.replacingOccurrences(of: heading, with: "Updated heading")
            #expect(try Data(contentsOf: file) == Data(after.utf8))
        }
    }
}
