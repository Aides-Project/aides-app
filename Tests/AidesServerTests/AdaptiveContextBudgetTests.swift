import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct AdaptiveContextBudgetTests {
    // The two files together exceed the default evidence share of a small
    // window, although a passage from each file fits in the overall budget.
    @Test(arguments: [4096, 8192], [false, true])
    func comparingDocumentsUnderPressure(_ window: Int, _ repeated: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let question = repeated ? "请比较两份文档，桥梁开放条件有什么变化？" :
            "Compare both documents. Which bridge clearance changed?"
        let sentence = "Bridge clearance CP37 applies during inspection. "
        let f = try LookupFixture(root, question: question, file: "Crossing.md",
                                  contents: String(repeating: sentence, count: repeated ? 59 : 29))
        let data = Data(String(repeating: "Final clearance RX65 replaces the temporary rule. ", count: 28).utf8)
        let update = LibraryDocument(binding: f.first.binding, name: "Change.md", digest: LocalImport.digest(data), version: 1)
        try data.write(to: f.registry.file(update.id))

        var state = f.state
        state.documents = [f.first, update]
        let history = (0..<2).flatMap { i in
            [Message("How do I fold a paper bird? \(i)", role: .user),
             Message(String(repeating: "Fold the corner. ", count: 97), role: .assistant)]
        }
        state.app.chats[0].messages.insert(contentsOf: history, at: 0)
        var model = f.model
        model.contextLength = window
        state.app.models = [model]
        var pin = ContextRequest(scope: f.pin.scope, deviceID: f.pin.deviceID, taskID: f.work.id,
            origin: f.pin.origin, modelID: model.id, connectionID: nil, credentialRevision: nil,
            preferenceRevision: 0, cutoff: state.app.revision, contextLength: window, attemptID: UUID())
        try pin.freeze(work: f.work, model: model, in: state)
        state.context.requests[f.work.id] = pin
        let base = try ChatContextPreparation.prepare(work: f.work, model: model, snapshot: state)
        try #require(base.history.count == 4)
        var turn = try await TurnSession(pin, latest: fixedState(state), work: f.work, model: model,
                                         registry: f.registry, base: base)
        let docs: Set<UUID> = [f.first.id, update.id]
        try #require(turn.verifiedIDs == docs)
        try #require(turn.items.filter { $0.kind == .reference }.count == (repeated ? 3 : 2))
        let reads = f.audit.physicalReads
        let budget = ContextBudget(model: model, purpose: .reply)
        var plan = try turn.plan(.reply, model: model)
        var refits = 0
        while !budget.accommodates(plan.input) {
            try #require(try plan.trimOptional())
            refits += 1
        }
        let input = try plan.input.reviewableText()
        let sources = plan.trace.sources.filter { $0.kind == .reference }
        let ids = Set(sources.map(\.location.id))
        print("budget08 compare window=\(window) repeated=\(repeated) docs=\(ids.count) passages=\(sources.count) history=\(plan.input.history.count) bytes=\(plan.trace.estimatedBytes) refits=\(refits)")
        if let n = ProcessInfo.processInfo.environment["AIDES_BUDGET_SAMPLES"].flatMap(Int.init), (1...50).contains(n) {
            try measure(turn, in: budget, final: plan, repeats: n, window: window)
        }
        #expect(ids == docs)
        #expect(input.contains("CP37") && input.contains("RX65"))
        #expect(plan.input.history.count.isMultiple(of: 2))
        #expect(plan.coverage.verified == 2 && plan.coverage.missing == 0)
        #expect(plan.trace.estimatedBytes == (try plan.input.inputBytes()))
        #expect(f.audit.physicalReads == reads)
        try plan.dependencies.validate(pin, state: state, registry: f.registry)
        // A real template may still overflow after the host estimate. A
        // redundant excerpt or unrelated turn can go before either side.
        while plan.input.blocks.filter({ $0.kind == .reference }).count > 2 || !plan.input.history.isEmpty {
            try #require(try plan.trimOptional())
            #expect(plan.coverage.verified == 2)
        }
        while try plan.trimOptional() {}
        #expect(plan.coverage.verified == 0 && plan.coverage.missing == 2)
        #expect(plan.trace.sources.isEmpty && plan.trace.restricted)
        var revoked = state
        revoked.documents?.removeAll { $0.id == update.id }
        #expect(throws: (any Error).self) {
            try plan.dependencies.validate(pin, state: revoked, registry: f.registry)
        }
    }

    // Both one-passage hits fit with the baseline host instructions. Mixed
    // widths exercise the local estimator without splitting either passage.
    @Test(arguments: [false, true])
    func comparisonGuidancePreservesBothLocalDocuments(_ compare: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let question = compare ? "Compare both documents. Which bridge clearance changed?" :
            "Look up the bridge clearance codes in the project documents."
        let prefix = "Bridge clearance" + String(repeating: " abc", count: 295) + String(repeating: "甲", count: 160)
        let left = prefix + " CP37"
        let right = prefix + " RX65"
        let f = try LookupFixture(root, question: question, file: "Bridge East.md", contents: left)
        let data = Data(right.utf8)
        let update = LibraryDocument(binding: f.first.binding, name: "Bridge West.md", digest: LocalImport.digest(data), version: 1)
        try data.write(to: f.registry.file(update.id))

        var state = f.state
        state.documents = [f.first, update]
        var model = f.model
        model.contextLength = 4096
        state.app.models = [model]
        var pin = ContextRequest(scope: f.pin.scope, deviceID: f.pin.deviceID, taskID: f.work.id,
            origin: f.pin.origin, modelID: model.id, connectionID: nil, credentialRevision: nil,
            preferenceRevision: 0, cutoff: state.app.revision, contextLength: 4096, attemptID: UUID())
        try pin.freeze(work: f.work, model: model, in: state)
        state.context.requests[f.work.id] = pin
        let base = try ChatContextPreparation.prepare(work: f.work, model: model, snapshot: state)
        var turn = try await TurnSession(pin, latest: fixedState(state), work: f.work, model: model,
                                         registry: f.registry, base: base)
        let docs: Set<UUID> = [f.first.id, update.id]
        try #require(turn.verifiedIDs == docs)
        try #require(turn.items.filter { $0.kind == .reference && !$0.required }.count == 2)
        let reads = f.audit.physicalReads
        let plan = try turn.plan(.reply, model: model)
        let refs = plan.input.blocks.filter { $0.kind == .reference }
        let complete = refs.count == 2 && Set(refs.map(\.text)) == Set([left, right])
        #expect(complete)
        #expect(Set(plan.trace.sources.filter { $0.kind == .reference }.map(\.location.id)) == docs)
        #expect(plan.coverage.verified == 2 && plan.coverage.missing == 0)
        #expect(plan.input.currentMessage.text == question)
        #expect(ContextBudget(model: model, purpose: .reply).accommodates(plan.input))
        #expect(f.audit.physicalReads == reads)
        if compare {
            #expect(plan.input.applicationInstructions.contains(ComparisonGuidance.briefAnswer))
            #expect(plan.input.applicationInstructions.contains("evidence for each side"))
        } else {
            #expect(plan.input.applicationInstructions == base.applicationInstructions)
        }
        try plan.dependencies.validate(pin, state: state, registry: f.registry)
    }

    /// Same authorized candidates in alternating order. Only the comparison
    /// signal differs. Time fitting and simulated trims separately from I/O.
    private func measure(_ turn: TurnSession, in budget: ContextBudget, final: ContextPlan,
                         repeats: Int, window: Int) throws {
        let raw = ModelContext(applicationInstructions: final.input.applicationInstructions,
                               history: turn.base.history, currentMessage: turn.base.currentMessage)
        var blocks = [ContextBlock]()
        var scores = [String: Int]()
        var sources = [String: Set<SourceUse>]()
        var documents = [String: UUID]()
        for item in turn.items {
            try #require(item.kind == .reference && !item.required)
            let key = "R" + String(blocks.count + 1)
            blocks.append(.init(item.kind, citation: key, label: item.label, text: item.text))
            scores[key] = item.score
            sources[key] = [try turn.dependency(of: item)]
            documents[key] = item.source.id
        }
        let expected = try final.input.reviewableText()
        for i in 0..<repeats {
            for adaptive in (i.isMultiple(of: 2) ? [false, true] : [true, false]) {
                let start = ContinuousClock.now
                var fitted = try budget.fit(raw, blocks: blocks, scores: scores, comparisonSources: adaptive ? sources : [:])
                let fitTime = ContinuousClock.now
                let initial = fitted
                while !budget.accommodates(fitted) {
                    fitted = try #require(fitted.discardingOldestOptionalContent())
                }
                let end = ContinuousClock.now
                if adaptive { #expect(try fitted.reviewableText() == expected) }
                func count(_ input: ModelContext) -> Int {
                    Set(input.blocks.compactMap { documents[$0.citation] }).count
                }
                func micros(_ instant: ContinuousClock.Instant) -> Int64 {
                    let d = start.duration(to: instant).components
                    return d.seconds * 1_000_000 + d.attoseconds / 1_000_000_000_000
                }
                print("budget08 fit window=\(window) candidates=\(blocks.count) adaptive=\(adaptive)" +
                      " initial=\(count(initial)) initialBytes=\(try initial.inputBytes())" +
                      " docs=\(count(fitted)) bytes=\(try fitted.inputBytes())" +
                      " fitUS=\(micros(fitTime)) totalUS=\(micros(end))")
            }
        }
    }

    @Test func fitCannotReplaceSelectedEvidenceAndHonorsCancellation() async throws {
        let profile = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: "test", contextLength: 4096)
        let budget = ContextBudget(model: profile, purpose: .reply)
        let input = ModelContext(applicationInstructions: "Host", currentMessage: .init(role: .user, text: "Compare."))
        let selected = ContextBlock(.reference, citation: "R1", label: "Selected", text: "Signed material")
        let left = ContextBlock(.reference, citation: "R2", label: "Earlier", text: "Before")
        let right = ContextBlock(.reference, citation: "R3", label: "Revision", text: "After")
        let sources: [String: Set<SourceUse>] = ["R2": [.document(UUID(), 1, .excerpt)],
                                               "R3": [.document(UUID(), 1, .excerpt)]]
        let blocks = [selected, left, right]
        let scores = ["R2": 1, "R3": 2]
        var fitted = try budget.fit(input, blocks: blocks, scores: scores, comparisonSources: sources)
        while let reduced = fitted.discardingOldestOptionalContent() { fitted = reduced }
        #expect(fitted.blocks == [selected])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try budget.fit(input, blocks: blocks, scores: scores, comparisonSources: sources)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func sameOriginalOrMixedAuthorityDoesNotFormAComparison() throws {
        let profile = ModelProfile(name: "Fixture", kind: .mlx, endpoint: "", model: "test", contextLength: 4096)
        let budget = ContextBudget(model: profile, purpose: .reply)
        let input = ModelContext(applicationInstructions: "Host", currentMessage: .init(role: .user, text: "Compare."))
        let left = ContextBlock(.reference, citation: "R1", label: "A", text: "First")
        let right = ContextBlock(.reference, citation: "R2", label: "B", text: "Second")
        let matched = SourceUse.document(UUID(), 1, .excerpt)
        for other in [matched, .note(UUID(), 1), .document(UUID(), 1, .directory)] {
            let fitted = try budget.fit(input, blocks: [left, right], scores: ["R1": 3, "R2": 2],
                                        comparisonSources: ["R1": [matched], "R2": [other]])
            #expect(fitted.discardingOldestOptionalContent()?.blocks == [left])
        }
    }

    @Test func aDirectReplyAndAReversalStillNeedOnlyOneDispatchEach() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let original = "修补工具在北楼，柜号 FV28。"
        let change = "Move the repair kit to the annex, locker KW46."
        let undo = "撤销上一次调整，修补工具还是按最初的安排。"
        for text in ["Hello", original, change, undo, "修补工具最后放在哪里？"] {
            let claim = try await chat.submit(text, peer: text == undo)
            let state = await chat.service.store.snapshot()
            let pin = try #require(state.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
            var turn = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                             registry: chat.registry, base: base)
            #expect(!turn.needsLookup)
            let plan = try turn.plan(.reply, model: f.model)
            if text.hasSuffix("？") {
                let users = plan.input.history.filter { $0.role == .user }.map(\.text)
                #expect(users.suffix(3).elementsEqual([original, change, undo]))
            }
            try await chat.complete(claim, plan, answer: "Noted.")
            let current = await chat.service.store.snapshot()
            let calls = current.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
            #expect(calls.count == 1 && calls.first?.purpose == .reply)
            #expect(calls.first?.receivedAt != nil)
        }
    }
}
