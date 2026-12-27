@testable import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Synthetic local replies only. Repeat the same snapshot independently
/// of the end-to-end loopback benchmark. Never print text, URLs or IDs.
struct HistoryCostTests {
    @Test func classificationCannotAuthorizeEditedTextOrWithdrawnHistory() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let first = try await chat.reply("Use card HH78.",answer:"Understood.")
        let claim = try await chat.submit("Which card?",peer:true)
        let plan = try await chat.plan(claim)
        let policy = DispatchPolicy(claim:claim,model:f.model,plan:plan,registry:chat.registry)
        let state = await chat.service.store.snapshot()
        try HistoryClassification.$current.withValue(HistoryClassification()) {
            try policy.validate(state)
            try policy.validate(state,verifyFiles:false)
            var edited = state
            let index = try #require(edited.app.chats.firstIndex { $0.id == claim.run.chatID })
            edited.app.chats[index].messages[1] = Message("verification code: 482913",role:.assistant,id:first.claim.run.id)
            #expect(throws: ApprovalExpired.self) { try policy.validate(edited) }
            #expect(HistoryClassification.level("verification code: 482913") == .credential)
            var revoked = state
            try revoked.editMemory(.init(revoked.contextRevision ?? 0,.exclude(first.claim.origin,true)),device:f.peer)
            #expect(throws: ApprovalExpired.self) { try policy.validate(revoked,verifyFiles:false) }
        }
        #expect(HistoryClassification.current == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MEASURE_HISTORY"] == "1"))
    func fixedHistoryCost() async throws { try await exercise() }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MEASURE_RESPONSES"] == "1"),
          arguments: [740, 370, 20])
    func fixedResponseCost(_ repetitions: Int) async throws {
        try await exercise(response:repetitions)
    }

    private func exercise(response: Int? = nil) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let store = f.service.store
        let checkpoints = response == nil ? [8, 48, 62, 63, 64, 65, 66, 90, 108] : [8,16]
        func micros(_ from: ContinuousClock.Instant) -> Int {
            let span = from.duration(to: .now).components
            return Int(span.seconds * 1_000_000 + span.attoseconds / 1_000_000_000_000)
        }
        for n in 0...(checkpoints.last ?? 0) {
            let token = try #require(UnicodeScalar(0x5210+n))
            let input = response == nil ? String(repeating:String(token), count:850+(37*n)%61)+"。" : "Progress \(n)"
            let begin = ContinuousClock.now
            let claim = try await chat.submit(input, peer: n % 2 == 1)
            let submitted = micros(begin)
            let state = await store.snapshot()
            let pin = try #require(state.context.requests[claim.run.id])
            let thread = try #require(state.app.chats.first { $0.id == claim.run.chatID })
            let end = try #require(thread.messages.firstIndex { $0.id == claim.origin })
            var expected: [UUID]?
            let measure = checkpoints.contains(n)
            try await HistoryClassification.$current.withValue(HistoryClassification()) {
                for pass in 0..<(measure ? 5 : 1) {
                    let start = ContinuousClock.now
                    let base = try ChatContextPreparation.prepare(work:claim.run,model:f.model,snapshot:state)
                    let prep = micros(start)
                    var session = try await TurnSession(pin,latest:fixedState(state),work:claim.run,
                        model:f.model,registry:chat.registry,base:base)
                    let setup = micros(start)-prep
                    let plan = try session.plan(.reply,model:f.model)
                    let fit = micros(start)-prep-setup
                    let policy = DispatchPolicy(claim:claim,model:f.model,plan:plan,registry:chat.registry)
                    let ids = plan.input.history.compactMap(\.sourceMessageID)
                    if let expected { #expect(expected == ids) } else { expected = ids }
                    let last = thread.messages.prefix(end).suffix(8).map(\.id)
                    #expect(Array(ids.suffix(8)) == last)
                    if response == nil { #expect(ids == last) }
                    if measure {
                        let check = ContinuousClock.now
                        try policy.validate(state)
                        let dispatch = micros(check)
                        try policy.validate(state,verifyFiles:false)
                        let delivery = micros(check)-dispatch
                        let work = ContinuousClock.now
                        let history = ChatHistory(state, chat:thread, before:end, work:claim.run, local:true)
                        let total = micros(work)
                        _ = history.search(input)
                        let search = micros(work)-total
                        #expect(history.recent.suffix(8).map(\.id) == last)
                        if response == nil { #expect(history.recent.map(\.id) == ids) }
                        let classify = ContinuousClock.now
                        for message in thread.messages.prefix(end) { _ = CloudBoundary.classify(message.text) }
                        let levels = micros(classify)
                        let commit = ContinuousClock.now
                        await store.beginMeasuringWrites()
                        try await store.update { _ in }
                        let storage = micros(commit)
                        let writes = try #require(await store.measuredWrites)
                        let size = try AppJSON.encoder().encode(state.context.traces).count
                        print("HISTORY_US width=\(response ?? 0) n=\(n) pass=\(pass) submit=\(submitted) prepare=\(prep) setup=\(setup) fit=\(fit) dispatch=\(dispatch) delivery=\(delivery) history=\(total) search=\(search) classify=\(levels) unchangedCommit=\(storage) encoded=\(writes.nextPrivateBytesEncoded) traces=\(size) bytes=\(plan.trace.estimatedBytes)")
                    }
                    if !measure || pass == 4 {
                        let completing = ContinuousClock.now
                        try await chat.complete(claim,plan,answer:response.map { String(repeating:"sample ",count:$0)+String(n) })
                        if measure { print("COMPLETION_US n=\(n) invokeAndCommit=\(micros(completing))") }
                    }
                }
            }
        }
    }
}
