#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct SubagentInlineAssignmentTests {
    enum Example: CaseIterable, Sendable {
        case printing, seating

        var question: String {
            switch self {
            case .printing:
                """
                请两位助手分别核对两家快印店的书面报价，再给我一个建议。我要至少 210 本，总预算 1200 元。所有价格含税。不要下单。回答不超过 120 字。
                报价甲：每本 4.8 元，最低 240 本。运费 55 元，不接更小的订单。
                报价乙：每本 5.2 元，210 本起订。运费 60 元，另收一次性制版费 35 元。
                """
            case .seating:
                """
                Have two assistants separately verify these revisions, then recommend one. We need at least 72 seats by Friday, including 6 accessible seats. Budget $1,300 including the service fee. Do not make a booking. Answer in 75 words or fewer.
                Rev 1, Monday: 80 seats at $14 each, 4 accessible seats included. Service charge $65. Delivery by Thursday.
                Rev 2, Wednesday: 72 seats at $16 each, including 6 accessible seats. Service charge 12% of seat cost. Delivery Friday.
                """
            }
        }

        var proposal: String {
            switch self {
            case .printing:
                #"{"spawn":[{"goal":"核对报价甲的最低订量、含运费总价及是否符合预算。","source":"I1"},{"goal":"核对报价乙的最低订量、含全部费用的总价及是否符合预算。","source":"I2"}]}"#
            case .seating:
                #"{"spawn":[{"goal":"Verify Rev 1 against all seating, accessibility, delivery and budget requirements, calculating the total including service charge.","source":"I1"},{"goal":"Verify Rev 2 against all seating, accessibility, delivery and budget requirements, calculating the total including service charge.","source":"I2"}]}"#
            }
        }

        var marker: String { self == .printing ? "最低订量" : "against all seating" }
        var privateValues: [[String]] {
            switch self {
            case .printing: [["报价甲", "4.8", "240 本", "55 元"], ["报价乙", "5.2", "60 元", "制版费 35 元"]]
            case .seating: [["Monday", "80 seats", "Thursday", "$65"], ["Wednesday", "$16", "12% of seat cost"]]
            }
        }
        var reports: [String] {
            switch self {
            case .printing:
                [#"{"report":"240 × 4.8 + 55 = 1207，超过预算。","quotes":["每本 4.8 元","最低 240 本","运费 55 元"]}"#,
                 #"{"report":"210 × 5.2 + 60 + 35 = 1187，符合预算。","quotes":["每本 5.2 元","运费 60 元","制版费 35 元"]}"#]
            case .seating:
                [#"{"report":"80 × 14 + 65 = 1185. Two accessible seats short.","quotes":["80 seats at $14","4 accessible seats","Service charge $65"]}"#,
                 #"{"report":"72 × 16 × 1.12 = 1290.24. Meets all constraints.","quotes":["72 seats at $16","6 accessible seats","12% of seat cost"]}"#]
            }
        }
        var totals: [String] { self == .printing ? ["1207", "1187"] : ["1185", "1290.24"] }
    }

    @Test(arguments: Example.allCases)
    func ambiguousWordingIsDiscardedBeforeAdmission(_ example: Example) throws {
        let input = SubagentMessage(example.question)
        let raw = try #require(try SubagentProtocol.spawn(example.proposal, local: false))
        #expect(raw.contains { !input.allows(goal: $0.goal, source: $0.source) })
        let assigned = try input.initialAssignments(raw)
        #expect(assigned.map(\.source) == ["I1", "I2"])
        #expect(Set(assigned.map(\.goal)).count == 1)
        for job in assigned {
            #expect(job.read == nil && !job.goal.contains(example.marker))
            #expect(input.allows(goal: job.goal, source: job.source))
        }
        let reversed = try input.initialAssignments(Array(raw.reversed()))
        #expect(reversed.map(\.source) == ["I2", "I1"])
    }

    @Test func aSecondSourceNeverValidatesAnUnknownIDOrCopiedLiteral() throws {
        let example = Example.seating
        let input = SubagentMessage(example.question)
        for changed in [example.proposal.replacingOccurrences(of: "I2", with: "I3"),
                        example.proposal.replacingOccurrences(of: "I2", with: "I1"),
                        example.proposal.replacingOccurrences(of: "Rev 1 against", with: "Rev 1 using Wednesday against"),
                        example.proposal.replacingOccurrences(of: "Rev 2 against", with: "Rev 2 using $65 against"),
                        example.proposal.replacingOccurrences(of: "against all", with: "against $65 and all")] {
            let proposed = try #require(try SubagentProtocol.spawn(changed, local: false))
            #expect(throws: SubagentProtocol.Invalid.self) { _ = try input.initialAssignments(proposed) }
        }
        let previous = SubagentMessage(SubagentRevisionTests.question)
        let valid = try #require(try SubagentProtocol.spawn(SubagentRevisionTests.proposal, local: false))
        #expect(try previous.initialAssignments(valid).map(\.goal) == valid.map(\.goal))
    }

    @Test func closedFocusAcceptsNoFreeTextOrNonSectionSelector() throws {
        for field in [#""source":"D1""#, #""source":"message""#, #""source":"I2","goal":"custom""#,
                      #""source":"I2","input":{}"#, #""handle":"I1""#, #""source":"I02""#] {
            let raw = #"{"spawn":[{"focus":"requirements",\#(field)}]}"#
            #expect(throws: SubagentProtocol.Invalid.self) { _ = try SubagentProtocol.spawn(raw, local: false) }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: Example.allCases, [false, true])
    func theActualDispatchContainsOneSourceAndNoDisputedGoal(_ example: Example, closed: Bool) async throws {
        let result = try await SubagentFixture.historicalObserve(example.question, grants: "none", solo: false,
            clock: .init(), billing: .openai) { body, _ in
                let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let rules = try #require(envelope["instructions"] as? String)
                let wire = String(decoding: body, as: UTF8.self)
                if rules.contains("\"spawn\"") {
                    if !closed { return .text(example.proposal) }
                    let proposal = #"{"spawn":[{"source":"I1","focus":"requirements"},{"source":"I2","focus":"requirements"}]}"#
                    #expect(rules.contains(proposal))
                    return .text(proposal)
                }
                #expect(!wire.contains(example.marker))
                if rules.contains("Read-only subagent") {
                    if closed { #expect(wire.contains(SubagentProtocol.sectionCheck)) }
                    let index = wire.contains(example.privateValues[0][0]) ? 0 : 1
                    for bit in example.privateValues[index] { #expect(wire.contains(bit)) }
                    for bit in example.privateValues[1 - index] { #expect(!wire.contains(bit)) }
                    let common = try #require(example.question.split(separator: "\n").first)
                    #expect(wire.contains(String(common)))
                    return .text(example.reports[index])
                }
                if rules.contains("Subagent coordinator") { return .text(#"{"action":"wait"}"#) }
                for total in example.totals { #expect(wire.contains(total)) }
                return .text(example == .printing ? "建议报价乙，含税 1187 元，未下单。" : "Rev 2 meets the conditions. No booking was made.")
            }
        #expect(result.status == .completed && result.receipts.isEmpty)
        let agents = try #require(result.events.last?.subagents)
        #expect(agents.map(\.stage) == [.completed, .completed])
        #expect(agents.map(\.sourceOrdinal) == [1, 2])
        #expect(Set(result.calls.compactMap { $0.subagent?.id }) == Set(agents.map(\.id)))
    }
}
#endif
