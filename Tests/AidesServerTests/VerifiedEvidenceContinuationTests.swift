import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct VerifiedEvidenceContinuationTests {
    @Test func consecutiveReadsReopenFromOriginalsAndKeepEarlierRevocationsEffective() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var initial = ServerState()
        let pages = 36
        let width = 8
        for page in 0..<pages {
            for row in 0..<width {
                var note = ContextNote(scope: .global, value: "Evidence-page-\(page)-row-\(row)")
                note.version = 1
                initial.context.notes[note.id] = note
            }
        }
        var next = ContextNote(scope: .global, value: "Additional original after restart")
        next.version = 1
        initial.context.notes[next.id] = next
        let f = try LookupFixture(root, initialState: initial, lookup: false)
        try #require(f.pin.selection == nil && f.pin.basis?.defaultTools == true)
        var turn = try await f.session()
        let latest = fixedState(f.state)
        for page in 0..<pages {
            _ = try turn.plan(.lookup, model: f.model)
            let query = #"{"requests":[{"op":"search_memory","query":"Evidence-page-\#(page)-"}]}"#
            let result = try await turn.evaluate(query, latest: latest)
            try #require(result.gained && result.verified == (page + 1) * width)
        }
        #expect(turn.calls == pages && turn.reads == pages)
        let archive = try AppJSON.encoder().encode(turn.evidence())
        let json = String(decoding: archive, as: UTF8.self)
        #expect(archive.count > 65_536)
        #expect(!json.contains("Evidence-page-") && !json.contains("Additional original"))
        let saved = try AppJSON.decoder().decode(VerifiedEvidence.self, from: archive)
        let record = try saved.checked(for: f.pin)
        try #require(record.version == 2 && record.operations.count == pages)
        #expect(record.dependencies.count > 256)
        #expect(record.operations.allSatisfy { $0.points.count == width && $0.outcome == .hit })
        var restored = try await f.retry(from: saved, consumed: turn.calls)
        #expect(restored.request.attemptID != f.pin.attemptID)
        #expect(restored.verifiedIDs == turn.verifiedIDs && restored.consulted == turn.consulted)
        #expect(restored.reads == pages && restored.needsLookup)
        #expect(restored.items.contains { $0.text == "Evidence-page-35-row-7" })
        #expect(!restored.items.contains { $0.source.id == next.id })
        var live = f.state
        live.context.requests[f.work.id] = restored.request
        _ = try restored.plan(.lookup, model: f.model)
        let extra = #"{"requests":[{"op":"search_memory","query":"Additional original"}]}"#
        let result = try await restored.evaluate(extra, latest: fixedState(live))
        #expect(result.gained && restored.reads == pages + 1 && restored.verifiedIDs.contains(next.id))
        let after = try restored.evidence().checked(for: restored.request)
        #expect(after.operations.last?.points.first?.location.id == next.id)
        let first = try #require(record.operations.first?.points.first?.location.id)
        for window in [16_384, 32_768] {
            var model = f.model
            model.contextLength = window
            var plan = try restored.plan(.reply, model: model)
            let budget = ContextBudget(model: model, purpose: .reply)
            while !budget.accommodates(plan.input) { try #require(try plan.trimOptional()) }
            let newest = try #require(plan.trace.sources.first { $0.location.id == next.id })
            #expect(plan.input.blocks.contains { $0.citation == newest.id && $0.text == next.value })
            #expect(plan.trace.sources.map(\.id) == plan.input.blocks.filter { $0.kind == .memory }.map(\.citation))
            #expect(plan.dependencies.uses.contains(.note(first, 1)))
            if window == 16_384 { #expect(!plan.trace.sources.contains { $0.location.id == first }) }
        }
        var revoked = f.state
        try revoked.editMemory(.init(revoked.memorySettings.revision, .forget(first)), device: f.pin.deviceID)
        await #expect(throws: StorageError.self) {
            try await f.retry(from: saved, consumed: turn.calls, current: revoked)
        }
    }

    @Test(arguments: [16_384, 32_768])
    func oversizedDirectoryBindsOnlyTheHandlesInThisFrame(_ window: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, lookup: false)
        var model = f.model
        model.contextLength = window
        var state = f.state
        state.app.models = [model]
        let groups = 24
        let stem = String(repeating: "图", count: 76)
        state.documents = (0..<(groups * 8)).map { index in
            LibraryDocument(binding: f.first.binding, name: "Group-\(index / 8)-\(index % 8)-\(stem).md",
                            digest: "metadata-\(index)", version: 1)
        }
        var pin = ContextRequest(scope: f.pin.scope, deviceID: f.pin.deviceID, taskID: f.work.id,
            origin: f.pin.origin, modelID: model.id, connectionID: nil, credentialRevision: nil,
            preferenceRevision: 0, cutoff: state.app.revision, contextLength: window, attemptID: UUID())
        try pin.freeze(work: f.work, model: model, in: state)
        state.context.requests[f.work.id] = pin
        let base = try ChatContextPreparation.prepare(work: f.work, model: model, snapshot: state)
        let latest = fixedState(state)
        var turn = try await TurnSession(pin, latest: latest, work: f.work, model: model,
                                         registry: f.registry, base: base)
        let budget = ContextBudget(model: model, purpose: .lookup)
        for group in 0..<groups {
            let plan = try turn.plan(.lookup, model: model)
            try #require(budget.accommodates(plan.input))
            let query = #"{"requests":[{"op":"list_resources","query":"Group-\#(group)-"}]}"#
            _ = try await turn.evaluate(query, latest: latest)
        }
        let plan = try turn.plan(.lookup, model: model)
        #expect(budget.accommodates(plan.input))
        #expect(plan.trace.omissions.contains("Directory trimmed to fit."))
        let shown = plan.input.blocks.flatMap { $0.offers ?? [] }
        #expect(!shown.isEmpty && shown == turn.offers)
        #expect(shown.filter { $0.name.hasPrefix("Group-\(groups - 1)-") }.count == 8)
        #expect(plan.input.currentMessage.text == base.currentMessage.text)
        let hidden = try #require(turn.catalog.resources.first { item in
            !shown.contains { $0.handle == item.handle }
        })
        let invalid = #"{"requests":[{"op":"search_resources","handle":"\#(hidden.handle)","query":"test"}]}"#
        await #expect(throws: LookupFailure.self) { try await turn.evaluate(invalid, latest: latest) }
        #expect(turn.reads == groups && f.audit.opened.isEmpty && f.audit.physicalReads.isEmpty)
        _ = try turn.plan(.lookup, model: model)
        let relist = #"{"requests":[{"op":"list_resources","query":"\#(hidden.document.name)"}]}"#
        _ = try await turn.evaluate(relist, latest: latest)
        let fresh = try turn.plan(.lookup, model: model)
        #expect(budget.accommodates(fresh.input))
        #expect(turn.offers.contains { $0.handle == hidden.handle && $0.name == hidden.document.name })
        #expect(f.audit.opened.isEmpty && f.audit.physicalReads.isEmpty)
        var revoked = state
        revoked.documents?.removeAll { $0.id == hidden.document.id }
        #expect(throws: StorageError.self) { try plan.dependencies.validate(pin, state: revoked, registry: f.registry) }
    }

    @Test func lifetimeCapacityDoesNotRelaxSingleReadsOrUpgradeOlderGrants() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pin = try LookupFixture(root, lookup: false).pin
        var old = pin
        old.basis?.selectionPolicy = 3
        old.basis?.ordinaryToolsVersion = 1
        let reads = try (0..<19).map { index in
            let op = Lookup(op: .search_memory, handle: nil, query: "query-\(index)", filter: nil)
            return VerifiedEvidence.Read(operation: op.op, target: nil,
                fingerprint: try op.key(for: nil), outcome: .noMatch, points: [])
        }
        let oldEvidence = try VerifiedEvidence(old, consulted: [], operations: Array(reads.prefix(18)))
        #expect(try oldEvidence.checked(for: old).version == 1)
        #expect(throws: CheckpointError.self) { try oldEvidence.checked(for: pin) }
        #expect(throws: CheckpointError.self) { try VerifiedEvidence(old, consulted: [], operations: reads) }
        let dependencies = Set((0..<257).map { _ in SourceUse.note(UUID(), 1) })
        #expect(throws: CheckpointError.self) { try VerifiedEvidence(old, consulted: dependencies, operations: []) }
        #expect(try VerifiedEvidence(pin, consulted: dependencies, operations: []).checked(for: pin).dependencies.count == 257)
        let more = try VerifiedEvidence(pin, consulted: [], operations: reads)
        #expect(throws: CheckpointError.self) { try more.checked(for: old) }
        #expect(throws: CheckpointError.self) { try VerifiedEvidence(pin, consulted: [], operations: reads + [reads[0]]) }
        let points = (0..<9).map { VerifiedEvidence.Point(.init(UUID()), "Result \($0)") }
        let oversized = VerifiedEvidence.Read(operation: .search_memory, target: nil,
            fingerprint: reads[0].fingerprint, outcome: .hit, points: points)
        #expect(throws: CheckpointError.self) { try VerifiedEvidence(pin, consulted: [], operations: [oversized]) }
        var forged = VerifiedEvidence.Read(operation: .read_operation, target: points[0].location,
            fingerprint: reads[0].fingerprint, outcome: .hit, points: [points[0]])
        forged.nextTeamOffset = 1
        #expect(throws: CheckpointError.self) { try VerifiedEvidence(pin, consulted: [], operations: [forged]) }
        forged.nextTeamOffset = nil
        forged.workspaceStart = 0
        #expect(throws: CheckpointError.self) { try VerifiedEvidence(pin, consulted: [], operations: [forged]) }
    }

    @Test func pressureFoldsWholeEarlierPagesWithoutLosingTheNewestBytesOrReceipts() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let chat = ContinuityConversation(fixture: fixture)
        // Brackets expand during real wire escaping. All three originals
        // are each below the page limit even when their combination is not.
        for token in ["A", "B", "C"] {
            let text = String(repeating: "[\(token)]", count: 1_060) + " end-\(token)"
            try await chat.reply("Glasswork fixture \(token)", answer: text)
        }
        let destination = Chat(title: "Review", role: .task)
        try await fixture.service.store.update { state in
            state.app.chats.append(destination)
            state.revise()
        }
        let initial = await fixture.service.store.snapshot()
        let input = NewMessage(text: "Review the glasswork fixtures.", modelID: fixture.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, expectedRoute: ChatModelRoute(fixture.model, in: initial.app), requestID: UUID())
        _ = try await fixture.service.message(in: destination.id, input: input, deviceID: fixture.peer)
        let claim = try #require(try await fixture.service.store.claimQueuedReply())
        let state = await fixture.service.store.snapshot()
        let latest = fixedState(state)
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: fixture.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: fixture.model,
                                         registry: chat.registry, base: base)
        _ = try turn.plan(.lookup, model: fixture.model)
        let query = #"{"requests":[{"op":"search_workspace","query":"Glasswork","pairs":true}]}"#
        _ = try await turn.evaluate(query, latest: latest)
        let directory = try turn.plan(.lookup, model: fixture.model).input.blocks
            .flatMap { $0.text.split(separator: "\n") }.filter { $0.hasSuffix(" assistant") }
        let handles = turn.offers.filter { offer in
            offer.op == "read_workspace" && directory.contains { $0.hasPrefix(offer.handle + " ") }
        }.map(\.handle)
        try #require(handles.count == 3)
        let batch = handles.map { #"{"op":"read_workspace","handle":"\#($0)"}"# }.joined(separator: ",")
        _ = try await turn.evaluate(#"{"requests":[\#(batch)]}"#, latest: latest)
        let originals = turn.items.filter { $0.kind == .reference }
        try #require(originals.count == 3)
        for window in [16_384, 32_768] {
            var model = fixture.model
            model.contextLength = window
            let plan = try turn.plan(.lookup, model: model)
            let body = plan.input.blocks.map(\.text).joined(separator: "\n")
            #expect(ContextBudget(model: model, purpose: .lookup).accommodates(plan.input))
            #expect(body.contains(originals[2].text))
            #expect(body.contains("Earlier lookup details folded.") == (window == 16_384))
            #expect(plan.trace.omissions.contains("Earlier lookup previews did not fit.") == (window == 16_384))
            #expect(originals.allSatisfy { body.contains($0.text) } == (window == 32_768))
            #expect(turn.offers.contains { $0.handle == handles[2] })
        }
        let receipts = try turn.evidence().checked(for: pin).operations.filter { $0.operation == .read_workspace }
        #expect(receipts.count == 3 && receipts.allSatisfy { $0.workspaceStart == 0 })
    }

    @Test func historyPagesUnderPressureKeepTheirIssuedPositionsAndLatestOriginal() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var fixture = try LookupFixture(root, lookup: false)
        let messages = ["X", "Y", "Z"].map { token in
            let prefix = String(repeating: "[\(token)]", count: 1_060) + String(repeating: token, count: 864)
            return Message(prefix + " revision-\(token)" + String(repeating: ".", count: 80), role: .user)
        }
        fixture.state.app.chats[0].messages.insert(contentsOf: messages, at: 0)
        let latest = fixedState(fixture.state)
        var turn = try await fixture.session()
        _ = try turn.plan(.lookup, model: fixture.model)
        _ = try await turn.evaluate(#"{"requests":[{"op":"search_history","query":"*"}]}"#, latest: latest)
        _ = try turn.plan(.lookup, model: fixture.model)
        let handles = turn.offers.filter { $0.op == "read_history" }.map(\.handle)
        try #require(handles.count == 3)
        let batch = handles.map { #"{"op":"read_history","handle":"\#($0)","offset":0}"# }.joined(separator: ",")
        _ = try await turn.evaluate(#"{"requests":[\#(batch)]}"#, latest: latest)
        let opened = turn.items.filter { $0.kind == .history }
        try #require(opened.count == 3)
        for window in [16_384, 32_768] {
            var model = fixture.model
            model.contextLength = window
            let plan = try turn.plan(.lookup, model: model)
            let body = plan.input.blocks.map(\.text).joined(separator: "\n")
            #expect(ContextBudget(model: model, purpose: .lookup).accommodates(plan.input))
            #expect(body.contains(opened[2].text))
            #expect(turn.offers.contains { $0.handle == handles[2] })
            #expect(handles.allSatisfy { body.contains("History \($0) read ") })
            #expect(body.contains("Earlier lookup details folded.") == (window == 16_384))
            #expect(plan.trace.omissions.contains("Earlier lookup previews did not fit.") == (window == 16_384))
            #expect(opened.allSatisfy { body.contains($0.text) } == (window == 32_768))
        }
        let proof = try turn.evidence().checked(for: fixture.pin)
        #expect(proof.operations.filter { $0.operation == .read_history }.count == 3)
        // Reopen the first original after stepping back to its shorter hit.
        // Receipt order must not change to make that page win budget pressure.
        let shorter = #"{"requests":[{"op":"read_history","handle":"\#(handles[0])"}]}"#
        _ = try await turn.evaluate(shorter, latest: latest)
        var narrow = fixture.model
        narrow.contextLength = 16_384
        let before = try turn.plan(.lookup, model: narrow)
        #expect(!before.input.blocks.contains { $0.text.contains(opened[0].text) })
        try #require(turn.offers.contains { $0.handle == handles[0] })
        let revisit = #"{"requests":[{"op":"read_history","handle":"\#(handles[0])","offset":0}]}"#
        let result = try await turn.evaluate(revisit, latest: latest)
        try #require(!result.duplicateOnly)
        let newFrame = try turn.plan(.lookup, model: narrow)
        #expect(ContextBudget(model: narrow, purpose: .lookup).accommodates(newFrame.input))
        #expect(newFrame.input.blocks.contains { $0.text.contains(opened[0].text) })
        var reply = try turn.plan(.reply, model: narrow)
        let budget = ContextBudget(model: narrow, purpose: .reply)
        while !budget.accommodates(reply.input) { try #require(try reply.trimOptional()) }
        #expect(reply.input.blocks.contains { $0.kind == .history && $0.text == opened[0].text })
        #expect(reply.trace.sources.contains { $0.location == opened[0].source })
        let revised = try turn.evidence().checked(for: fixture.pin)
        #expect(revised.operations.count == proof.operations.count + 1)
        #expect(revised.operations.prefix(proof.operations.count).map(\.fingerprint) == proof.operations.map(\.fingerprint))
    }

    @Test func componentSearchKeepsOneHandlePerBindingAndOnlyCurrentPageCursors() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        try await AgentScaleTests().install(10, enabled: 10, perPackage: 2, on: fixture)
        let chat = ContinuityConversation(fixture: fixture)
        let claim = try await chat.submit("Check the directory.")
        let store = fixture.service.store
        let state = await store.snapshot()
        let latest = fixedState(state)
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: fixture.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: fixture.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: fixture.service.host)
        try #require(turn.catalog.operations.count == 20)
        _ = try turn.plan(.lookup, model: fixture.model)
        let first = #"{"requests":[{"op":"search_components","query":"*"},{"op":"search_operations","query":"*","offset":8}]}"#
        _ = try await turn.evaluate(first, latest: latest)
        let page = try turn.plan(.lookup, model: fixture.model).input.reviewableText()
        #expect(page.contains("Next offset 8.") && page.contains("Next offset 16."))
        let last = #"{"requests":[{"op":"search_components","query":"*","offset":8},{"op":"search_operations","query":"*","offset":16}]}"#
        _ = try await turn.evaluate(last, latest: latest)
        let end = try turn.plan(.lookup, model: fixture.model).input.reviewableText()
        #expect(!end.contains("Next offset") && end.contains("End of matches."))
        let bindings = turn.offers.filter { $0.op == "search_operations" }
        try #require(bindings.count == 10)
        let tail = try #require(bindings.first { $0.name.contains("Catalog 9") })
        let repeated = #"{"requests":[{"op":"search_components","query":"keyword0019"},{"op":"search_components","query":"keyword0018"}]}"#
        _ = try await turn.evaluate(repeated, latest: latest)
        let relisted = try turn.plan(.lookup, model: fixture.model).input.reviewableText()
        #expect(turn.offers.filter { $0.op == "search_operations" } == bindings)
        #expect(relisted.contains("Handles: " + tail.handle + "."))
        let scoped = #"{"requests":[{"op":"search_operations","query":"*","handle":"\#(tail.handle)"}]}"#
        _ = try await turn.evaluate(scoped, latest: latest)
        let menu = try turn.plan(.lookup, model: fixture.model).input.reviewableText()
        #expect(menu.contains("2 of 2 matches. End of matches."))
        #expect(turn.verifiedCount == 0 && turn.items.isEmpty)
        let duplicate = try await turn.evaluate(first, latest: latest)
        #expect(duplicate.duplicateOnly && turn.reads == 7)
        let snapshot = try turn.evidence()
        let proof = try snapshot.checked(for: pin)
        #expect(proof.operations.count == 7 && proof.operations.allSatisfy { $0.outcome == .directoryOnly })
        var reopened = state
        var retry = pin
        retry.attemptID = UUID()
        retry.lookupCount = turn.calls
        reopened.context.requests[claim.run.id] = retry
        let live = fixedState(reopened)
        var restored = try await TurnSession(retry, latest: live, work: claim.run, model: fixture.model,
            registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: fixture.service.host)
        try await restored.restore(snapshot, latest: live)
        _ = try restored.plan(.lookup, model: fixture.model)
        await #expect(throws: LookupFailure.self) { try await restored.evaluate(scoped, latest: live) }
        let fresh = try await restored.evaluate(last, latest: live)
        #expect(fresh.gained && !fresh.duplicateOnly && fresh.verified == 0)
        _ = try restored.plan(.lookup, model: fixture.model)
        let replacement = try #require(restored.offers.first { $0.op == "search_operations" && $0.name == tail.name })
        #expect(replacement.handle != tail.handle)
        await #expect(throws: LookupFailure.self) { try await restored.evaluate(scoped, latest: live) }
        let current = #"{"requests":[{"op":"search_operations","query":"*","handle":"\#(replacement.handle)"}]}"#
        _ = try await restored.evaluate(current, latest: live)
        _ = try restored.plan(.lookup, model: fixture.model)
        let secondDuplicate = try await restored.evaluate(last, latest: live)
        #expect(secondDuplicate.duplicateOnly && restored.reads == 3)
        #expect(try restored.evidence().checked(for: retry).operations.count == proof.operations.count)
    }
}
