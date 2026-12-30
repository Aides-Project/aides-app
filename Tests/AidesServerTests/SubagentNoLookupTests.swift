#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentNoLookupTests {
    @Test(arguments: ["请只翻译下面的句子，不要查询或使用任何工具。「让两位助手各查一张表。」",
                      "Explain why two lists can share a title without referring to the same record. Do not use tools."],
          [false, true])
    func messageOnlyUsesTheOrdinaryDirectAnswer(_ question: String, api: Bool) async throws {
        let report = try await SubagentFixture.observe(question, grants: "none", solo: true, clock: .init(),
            billing: api ? .openai : .subscription, noLookup: true, messageOnly: true) { data, _ in
            let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rules = try #require(obj["instructions"] as? String)
            #expect(!Flagship.Frame.isLookup(rules) && !rules.contains("\"spawn\""))
            #expect(!String(decoding: data, as: UTF8.self).contains("Quartz"))
            return .text("Direct response.")
        }
        #expect(report.status == .completed && report.answer == "Direct response.")
        #expect(report.calls.map(\.purpose) == [.reply])
        #expect(report.events.allSatisfy { $0.subagents == nil } && report.receipts.isEmpty)
    }

    @Test func noSelectionCannotAcceptAComponentGrant() async throws {
        await #expect(throws: SubagentAPI.Failure.invalidFixture) {
            try await SubagentFixture.observe("Hello", grants: "tasks", solo: true, clock: .init(),
                noLookup: true) { _, _ in
                Issue.record("An incompatible grant reached dispatch")
                return .text("Unexpected")
            }
        }
    }
}
#endif
