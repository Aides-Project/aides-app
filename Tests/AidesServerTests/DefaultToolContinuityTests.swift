#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct DefaultToolContinuityTests {
    enum Source: CaseIterable { case search, workspace, workspaceWithGuide, document }

    @Test(arguments: Source.allCases)
    func referenceAndLocalPageAreIndependent(_ source: Source) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let chat = ContinuityConversation(fixture: f)
        let old = try await chat.reply("Larkspur43 sample.", answer: "Another message.")
        let (_, seed) = try await RecordBindingTests().prepare(f, "Setup")
        let destination = Chat(title: "Studio meeting", role: .task, areaID: f.chat.areaID)
        let registry = chat.registry
        let selected = try await store.update { state -> UUID? in
            _ = try state.cancelReply(seed.run.id)
            state.app.chats.append(destination)
            state.revise()
            guard source == .document || source == .workspaceWithGuide else { return nil }
            let area = try #require(destination.areaID)
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let key = try #require(state.installed?.values.first { $0.manifest.id == "library" }?.storageKey)
            state.components.areaMembers?[area, default: []].append(key)
            let binding = ComponentBinding(area: area, component: key, kind: .connector, entry: "documents")
            try state.bind(binding)
            if source == .workspaceWithGuide {
                let guide = ComponentBinding(area: area, component: key, kind: .skill, entry: "review-spec")
                try state.bind(guide)
                return guide.id
            }
            let bytes = Data("Pier Cobalt65".utf8)
            let doc = LibraryDocument(binding: binding.id, name: "Review.md", digest: LocalImport.digest(bytes), version: 1)
            try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
            try bytes.write(to: registry.file(doc.id), options: .withoutOverwriting)
            state.documents = [doc]
            return doc.id
        }
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let before = await live()
        let draft = OptionsRequest(destination)
        var selection = TurnSelection(revision: try #require(before.contextRevision))
        selection.modelID = f.model.id
        selection.preferenceRevision = before.app.settings.preferenceRevision
        if let selected {
            selection.approved = [selected]
            if source == .document { selection.documents = [selected] }
            else { selection.skill = selected }
        }
        if source == .workspace || source == .workspaceWithGuide {
            let search = WorkspaceSearchRequest(workspace: try #require(before.workspaceID),
                                                draft: draft, query: "Larkspur43", kind: .message)
            let result = try await OperationGateway(registry: chat.registry).searchWorkspace(search,
                caller: .page(device: f.peer, draft: draft), in: before)
            selection.workspaceSources = [try #require(result.hits.first { $0.source.id == old.claim.origin }?.source)]
        }
        let input = NewMessage(text: "Compare a card with a note.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: source == .search ? nil : selection,
            expectedRoute: ChatModelRoute(f.model, in: before.app), requestID: UUID())
        _ = try await service.message(in: destination.id, input: input, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let start = await live()
        let pin = try #require(start.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: start)
        var turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model, registry: chat.registry,
                                         base: base, componentStore: store, componentHost: service.host)
        if source == .search {
            _ = try turn.prepareLookup(model: f.model)
            _ = try await turn.evaluate(#"{"requests":[{"op":"search_workspace","query":"Larkspur43"}]}"#, latest: live)
            let directory = try turn.plan(.lookup, model: f.model).input.reviewableText()
            let handle = try #require(directory.firstMatch(of: /w[0-9a-f]{12}/).map { String($0.output) })
            let table = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Studio Index") })
            let read = #"{"op":"read_workspace","handle":"\#(handle)"}"#
            let list = #"{"op":"read_operation","handle":"\#(table.handle)","input":{"ids":["Q74"],"limit":1},"column":"note"}"#
            let wrong = #"{"op":"read_workspace","handle":"\#(handle)0"}"#
            let search = #"{"op":"search_workspace","query":"Studio"}"#
            for pair in [[read, list.replacingOccurrences(of: "note", with: "unknown")], [list, wrong], [list, search]] {
                var copy = turn
                await #expect(throws: LookupFailure.self) {
                    try await copy.evaluate(#"{"requests":[\#(pair.joined(separator: ","))]}"#, latest: live)
                }
                #expect(copy.reads == turn.reads)
                #expect((await live()).agentReceipts(claim.run.id).isEmpty)
            }
            var forgotten = await live()
            forgotten.context.forgotten[old.claim.origin] = true
            var unbound = await live()
            unbound.bindings?.removeAll { $0.entry == "desk" }
            for revoked in [forgotten, unbound] {
                for pair in [[list, read], [read, list]] {
                    var copy = turn
                    await #expect(throws: (any Error).self) {
                        try await copy.evaluate(#"{"requests":[\#(pair.joined(separator: ","))]}"#, latest: { revoked })
                    }
                    #expect(copy.reads == turn.reads)
                    #expect((await live()).agentReceipts(claim.run.id).isEmpty)
                }
            }
            _ = try await turn.evaluate(#"{"requests":[{"op":"read_workspace","handle":"\#(handle)"}]}"#, latest: live)
        }
        try #require(turn.usedWorkspace == (source != .document) && turn.needsLookup)
        guard case let .request(proposal) = try turn.prepareLookup(model: f.model) else {
            Issue.record("A valid reference must keep the ordinary menu")
            return
        }
        if source == .workspaceWithGuide {
            #expect(try proposal.input.reviewableText().contains("Compare the supplied draft"))
        }
        let handle = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Studio Index") }?.handle)
        #expect(!turn.offers.contains { $0.op == "invoke_operation" })
        let read = RecordBindingTests().read(handle, #"{"ids":["Q74"],"limit":1}"#, column: "note")
        if let skill = selection.skill {
            var removed = await live()
            removed.bindings?.removeAll { $0.id == skill }
            let revoked = removed
            var copy = turn
            await #expect(throws: (any Error).self) {
                try await copy.evaluate(read, latest: { revoked })
            }
            #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        }
        _ = try await turn.evaluate(read, latest: live)
        let plan = try turn.plan(.reply, model: f.model)
        let answer = try plan.input.reviewableText()
        #expect(answer.contains("Larkspur43") == (source != .document))
        #expect(answer.contains("Pier Cobalt65") == (source == .document))
        #expect(answer.contains("Studio-new") && !answer.contains("Harbor-new"))
        let state = await live()
        #expect(state.agentReceipts(claim.run.id).count == 1)
        try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
    }

    @Test(arguments: [false, true])
    func mixedReadsPreflightEveryMemberAndRestoreWithoutReissuing(_ reverse: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let first = try await chat.reply("Kiln48 reference one", answer: "Clay entry")
        try await chat.reply("Kiln48 reference two", answer: "Glaze entry")
        let (_, setup) = try await RecordBindingTests().prepare(f, "Setup")
        let destination = Chat(title: "Workshop", role: .task, areaID: f.chat.areaID)
        try await store.update { state in
            _ = try state.cancelReply(setup.run.id)
            state.app.chats.append(destination)
            state.revise()
        }
        let input = NewMessage(text: "Compare the notes and cards.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: nil,
            expectedRoute: ChatModelRoute(f.model, in: (await live()).app), requestID: UUID())
        _ = try await f.service.message(in: destination.id, input: input, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let start = await live()
        let pin = try #require(start.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: start)
        let seed = try await TurnSession(pin, latest: live, work: claim.run, model: f.model, registry: chat.registry,
                                         base: base, componentStore: store, componentHost: f.service.host)
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        _ = try await turn.evaluate(#"{"requests":[{"op":"search_workspace","query":"Kiln48","pairs":true}]}"#, latest: live)
        let menu = try turn.plan(.lookup, model: f.model).input
        #expect(try menu.reviewableText().contains("combine independent read_workspace"))
        let directory = menu.blocks.flatMap { $0.text.split(separator: "\n") }.filter { $0.hasSuffix(" assistant") }
        let hits = turn.offers.filter { offer in
            offer.op == "read_workspace" && directory.contains { $0.hasPrefix(offer.handle + " ") }
        }.map(\.handle)
        try #require(hits.count == 2)
        let studio = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Studio Index") })
        let harbor = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Harbor Index") })
        let a = #"{"op":"read_operation","handle":"\#(studio.handle)","input":{"ids":["Q74"],"limit":1},"column":"note"}"#
        let b = #"{"op":"read_operation","handle":"\#(harbor.handle)","input":{"ids":["Q17"],"limit":1},"column":"note"}"#
        let x = #"{"op":"read_workspace","handle":"\#(hits[0])"}"#
        let y = #"{"op":"read_workspace","handle":"\#(hits[1])"}"#
        func batch(_ rows: [String]) -> String { #"{"requests":[\#(rows.joined(separator: ","))]}"# }
        let valid = reverse ? [y, b, x, a] : [a, x, b, y]
        for tail in [
            #"{"op":"search_workspace","query":"Kiln48"}"#,
            #"{"op":"read_workspace","handle":"\#(hits[0])","offset":1}"#,
            b.replacingOccurrences(of: "note", with: "unknown")
        ] {
            var copy = turn
            await #expect(throws: LookupFailure.self) {
                try await copy.evaluate(batch(valid + [tail]), latest: live)
            }
            #expect(copy.reads == turn.reads)
            #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        }
        var forgotten = await live()
        forgotten.context.forgotten[first.claim.origin] = true
        let revoked = fixedState(forgotten)
        var blocked = turn
        await #expect(throws: (any Error).self) { try await blocked.evaluate(batch(valid), latest: revoked) }
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)

        _ = try await turn.evaluate(batch(valid + [a, y]), latest: live)
        let proof = try turn.evidence()
        let reads = try proof.checked(for: pin).operations
        #expect(reads.filter { $0.operation == .read_workspace }.count == 2)
        #expect(reads.filter { $0.operation == .read_operation }.count == 2)
        var restored = seed
        try await restored.restore(proof, latest: live)
        for var session in [turn, restored] {
            let plan = try session.plan(.reply, model: f.model)
            let text = try plan.input.reviewableText()
            #expect(text.contains("Clay entry") && text.contains("Glaze entry"))
            #expect(text.contains("Studio-new") && text.contains("Harbor-old"))
            #expect(!text.contains("Studio-old") && !text.contains("Harbor-new"))
            try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(await live())
        }
        #expect((await live()).agentReceipts(claim.run.id).count == 2)
    }

    @Test(arguments: [false, true], [ChatFollowUpMode.steer, .queue])
    func cloudDirectoryAloneDoesNotCloseFollowUp(_ afterLookup: Bool, _ mode: ChatFollowUpMode) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let (_, seed) = try await RecordBindingTests().prepare(f, "Setup")
        let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
        let model = ModelProfile(name: "Synthetic", kind: .openAI, endpoint: "", model: "fixture",
                                 hasCredential: true, connectionID: connection.id)
        try await service.store.update { state in
            _ = try state.cancelReply(seed.run.id)
            state.app.cloudConnections = [connection]
            state.app.models = [model]
            state.app.settings.defaultModelID = model.id
            for var binding in state.bindings ?? [] where binding.area == f.chat.areaID && binding.kind == .connector {
                binding.eligible = true
                try state.bind(binding)
            }
            state.revise()
        }
        let start = try await service.bootstrap(deviceID: f.peer)
        let route = try #require(ChatModelRoute(model, in: start.state))
        let request = NewMessage(text: "Draft a welcome.", modelID: model.id, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, expectedRoute: route, requestID: UUID())
        _ = try await service.message(in: f.chat.id, input: request, deviceID: f.peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        if afterLookup {
            try await service.store.update { state in
                try state.reserveCall(UUID(), for: claim, purpose: .lookup, modelID: model.id)
            }
        }
        let state = await service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        #expect(pin.basis?.operationGrants?.count == 2)
        let modes = pin.followUpModes(in: state)
        #expect(modes == nil)
        let follow = ChatFollowUpRequest(workspaceID: start.cursor.workspaceID, chatID: f.chat.id,
            taskID: claim.run.id, originMessageID: claim.origin, attemptID: claim.owner.attemptID,
            requestID: UUID(), mode: mode, text: "Use short sentences.",
            expectedRoute: route, approveCloud: true, cloudPreferenceRevision: start.state.settings.preferenceRevision)
        let accepted = try await service.followUp(in: f.chat.id, input: follow, deviceID: f.peer)
        #expect(accepted.chatFollowUps.first?.status == (mode == .steer ? .received : .queued))
        #expect(await service.store.snapshot().agentReceipts(claim.run.id).isEmpty)
    }
}
#endif
