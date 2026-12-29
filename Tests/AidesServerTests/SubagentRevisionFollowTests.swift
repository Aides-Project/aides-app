#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Replay a coordinator response that arrives after the other worker has
/// completed. No sleeps determine the order: the host ledger is the barrier.
@Suite(.enabled(if: RealComponentFixture.enabled))
struct SubagentRevisionFollowTests {
    static let proposal = #"{"spawn":[{"source":"I1","goal":"Independently verify the earlier revision’s itemized costs, taxable base, tax, all-in total, budget compliance and quantity compliance."},{"source":"I2","goal":"Independently verify the revised quote’s itemized costs, taxable base, tax, all-in total, budget compliance and quantity compliance."}]}"#
    static let correction = #"{"follow":[{"id":1,"goal":"Rev 2 (Monday) is the earlier revision to check, not a missing predecessor. Use the Rev 2 figures in your source to calculate itemized costs, taxable base, tax, all-in total, and compliance with the budget and minimum quantity. Identify any missing inputs explicitly."}]}"#

    private actor Receiver {
        let crossSource: Bool
        var host: (RealComponentFixture, ClaimedReply)?
        var secondInFlight = false
        var coordinating = false
        var returnedCorrection = false
        var corrected = false

        init(crossSource: Bool) { self.crossSource = crossSource }

        func prepare(_ f: RealComponentFixture, _ claim: ClaimedReply) { host = (f, claim) }

        private func wait(_ deadline: ContinuousClock.Instant) async throws {
            guard ContinuousClock.now < deadline else {
                Issue.record("Expected concurrent host transition did not occur")
                throw ModelExecutionError.unavailable
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        func respond(_ body: Data) async throws -> SubagentAPI.Reply {
            let deadline = ContinuousClock.now + .seconds(5)
            let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rules = try #require(envelope["instructions"] as? String)
            let wire = String(decoding: body, as: UTF8.self)
            if rules.contains("\"spawn\"") { return .text(SubagentRevisionFollowTests.proposal) }
            if rules.contains("Read-only subagent") {
                let first = wire.contains("Rev 2, Monday: 80 posters")
                #expect(wire.contains("$600"))
                #expect(wire.contains("at least 85 posters") != first)
                #expect(first != wire.contains("Tuesday"))
                #expect(first != wire.contains("90 posters"))
                #expect(first != wire.contains("delivery $60."))
                #expect(first == wire.contains("setup $45"))
                if !first {
                    #expect(!wire.contains("MissingPredecessor"))
                    secondInFlight = true
                    while !coordinating { try await wait(deadline) }
                    return .text(#"{"report":"LaterFinding: 555, meets both limits.","quotes":["Rev 3, Tuesday","90 posters","delivery $60"]}"#)
                }
                #expect(!wire.contains("LaterFinding"))
                if wire.contains("Use the Rev 2 figures") {
                    #expect(!crossSource && returnedCorrection && !corrected)
                    #expect(wire.contains("MissingPredecessor"))
                    corrected = true
                    return .text(#"{"report":"CorrectedFinding: taxable 485, tax 48.50, total 568.50, 80 posters, unknown minimum.","quotes":["80 posters at $5.50","setup $45","delivery $35"]}"#)
                }
                while !secondInFlight { try await wait(deadline) }
                return .text(#"{"report":"MissingPredecessor: I cannot verify the earlier revision because no predecessor to Rev 2 was provided.","quotes":["Rev 2, Monday","Booth print quote"]}"#)
            }
            if rules.contains("Subagent coordinator") {
                if coordinating { return .text(#"{"action":"wait"}"#) }
                let (fixture, claim) = try #require(host)
                #expect(wire.contains("MissingPredecessor") && !wire.contains("LaterFinding"))
                let live = try await fixture.service.store.subagents(claim)
                try #require(live.map(\.stage) == [.completed, .running])
                coordinating = true
                while true {
                    let rows = try await fixture.service.store.subagents(claim)
                    if rows.map(\.stage) == [.completed, .completed] { break }
                    try await wait(deadline)
                }
                returnedCorrection = true
                let command = SubagentRevisionFollowTests.correction
                return .text(crossSource ? command.replacingOccurrences(of: "Monday", with: "Tuesday, 90 posters") : command)
            }
            #expect(wire.contains("at least 85 posters"))
            #expect(returnedCorrection && corrected == !crossSource)
            #expect(wire.contains("LaterFinding") && wire.contains("MissingPredecessor"))
            #expect(wire.contains("CorrectedFinding") == !crossSource)
            return .text(crossSource ? "The first check remains uncertain." : "Rev 2 misses the quantity requirement. Rev 3 qualifies.")
        }
    }

    @Test(arguments: [false, true])
    func lateSiblingCannotBlockAnAuthorizedCorrectionOrExpandItsScope(_ crossSource: Bool) async throws {
        let receiver = Receiver(crossSource: crossSource)
        let result = try await SubagentFixture.historicalObserve(SubagentRevisionTests.question, grants: "none", solo: false,
            clock: .init(), billing: .openai, setup: { await receiver.prepare($0, $1) }) { body, _ in
                try await receiver.respond(body)
            }
        try #require(result.status == .completed && result.receipts.isEmpty)
        let children = try #require(result.events.last?.subagents)
        try #require(children.count == 2)
        #expect(children.map(\.stage) == [.completed, .completed])
        #expect(children.map(\.sourceOrdinal) == [1, 2])
        #expect(children.map(\.round) == (crossSource ? [1, 1] : [2, 1]))
        let jobs = result.calls.compactMap(\.subagent)
        #expect(jobs.filter { $0.id == children[0].id }.map(\.round).sorted() == (crossSource ? [1] : [1, 2]))
        #expect(jobs.filter { $0.id == children[1].id }.map(\.round) == [1])
        #expect(jobs.count <= SubagentDispatch.callsPerRun)
    }
}
#endif
