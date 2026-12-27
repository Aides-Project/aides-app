import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct AdaptiveContextBudgetTests {
    // Exercise actual two-file discovery. Each hit is bigger than its share in
    // a small window, although a passage from each file fits together.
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
