#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

@Suite(.enabled(if: RealComponentFixture.enabled))
struct SubagentDecisionTests {
    enum Choice: CaseIterable, Sendable {
        case direct, invalid, noConsent, duplicate, invalidTeam

        var proposal: String {
            switch self {
            case .direct, .noConsent: #"{"action":"answer"}"#
            case .invalid: "answer"
            case .duplicate: #"{"action":"answer","action":"answer"}"#
            case .invalidTeam: #"{"spawn":[{"source":"I9","focus":"requirements"}]}"#
            }
        }
    }

    @Test(arguments: Choice.allCases)
    func directAnswerNeedsAnOfferAndAnAcceptedDecision(_ choice: Choice) async throws {
        let shared = SubagentRevisionTests.question.replacingOccurrences(of: "\n", with: " ")
        let result = try await SubagentFixture.run(shared, grants: "none", solo: choice == .noConsent) { body in
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rules = try #require(object["instructions"] as? String)
            if rules.contains("Next step only.") {
                #expect(rules.contains("\"spawn\"") == (choice != .noConsent))
                return choice.proposal
            }
            #expect(!rules.contains("Read-only subagent") && !rules.contains("Subagent coordinator"))
            #expect(rules.contains("the planner had the option to delegate") == (choice == .direct))
            #expect(!rules.contains("No independent check reports are available."))
            return "I am answering alone."
        }
        #expect(result.status == .completed && result.answer == "I am answering alone.")
        #expect(result.receipts.isEmpty && result.calls.allSatisfy { $0.subagent == nil })
        #expect(result.events.allSatisfy { ($0.subagents ?? []).isEmpty })
        if choice != .noConsent { #expect(result.calls.map(\.purpose).filter { $0 == .lookup }.count == 1) }
    }
}
#endif
