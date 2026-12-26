import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct VerifiedCSVSumTests {
    private let both = "Show a line chart and export CSV. Sum the practice minutes for both days."
    private let chinese = "给我折线图，并导出 CSV。用一句话回答两天共练习几分钟。"

    @Test func exactDecimalAndOnlyTheRequestedMeasure() throws {
        let CSV = try #require(VerifiedReplyTable(csv: "day,minutes,hours\nMonday,0.1,1\nTuesday,0.2,2"))
        #expect(VerifiedCSVSum.request(both)?.answer(CSV) == "Total for both days is 0.3 minutes.")
        #expect(VerifiedCSVSum.request(chinese)?.answer(CSV) == "两天合计 0.3 分钟。")
        #expect(VerifiedCSVSum.request("请计算小时列的总和。")?.answer(CSV) == "所选 CSV 的 2 行合计 3 小时。")
        #expect(VerifiedCSVSum.request("Sum the seconds column.")?.answer(CSV) == nil)
        let money = try #require(VerifiedReplyTable(csv: "day,amount,currency\nMon,10.53,GBP\nTue,-2.09,GBP"))
        #expect(VerifiedCSVSum.request("Sum amount")?.answer(money) == "Total across 2 rows is 8.44 GBP.")
    }

    @Test func ambiguousMixedOrIncompleteMeasurementsAreNeverAdded() throws {
        let request = try #require(VerifiedCSVSum.request(both))
        for body in ["day,minutes\nMon,20\nTue,", "day,minutes\nMon,NaN\nTue,30",
                     "day,minutes\nMon,2e10\nTue,30", "day,minutes\nMon,20\nTue,30\nWed,40",
                     "day,minutes\nMon,20\nMon,30", "day,minutes\nMon,20\nTotal,20",
                     "day,minutes,分钟\nMon,20,30\nTue,30,60",
                     "day,minutes,unit\nMon,20,minutes\nTue,30,hours",
                     "day,minutes,unit\nMon,20,hours\nTue,30,hours",
                     "day,minutes,note\nMon,20,min\nTue,30,hr",
                     "day,minutes\nMonday,30min\nTue,40"] {
            let table = try #require(VerifiedReplyTable(csv: body))
            #expect(request.answer(table) == nil)
        }
        let money = try #require(VerifiedReplyTable(csv: "day,amount,currency\nMon,20,USD\nTue,30,EUR"))
        #expect(VerifiedCSVSum.request("Sum the amount column.")?.answer(money) == nil)
    }

    @Test func unrelatedOrFilteredInstructionsKeepTheirNormalReply() {
        for question in ["Compute the average minutes.", "How do I sum minutes?",
                         "Sum minutes for Monday.", "Sum minutes. Explain your reasoning.",
                         "Sum minutes by category.", "请勿对分钟列求和", "按日期分组对金额列求和",
                         "解释如何计算合计", "Give source code to sum minutes", "Sum minutes and seconds",
                         "What’s the difference?", "Show a line chart and export CSV."] {
            #expect(VerifiedCSVSum.request(question) == nil)
        }
    }

    @Test func unselectedOrMissingCSVNeverSuppliesAVerifiedSum() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: "Sum minutes.", file: "Unknown.csv",
                                  contents: "day,minutes\nMonday,20\nTuesday,30")
        let owner = AttemptToken(workspaceID: f.pin.scope.workspaceID, taskID: f.pin.taskID,
                                 attemptID: try #require(f.pin.attemptID))
        let claim = ClaimedReply(owner: owner, run: f.work, reviewModelID: nil)
        var turn = try await f.session()
        var plan = try turn.plan(.reply, model: f.model)
        plan.selectPresentation(for: f.model)
        let projection = TrustedReplyProjection(claim: claim, plan: plan, state: f.state)
        #expect(projection.verifiedTotal == nil)
        #expect(projection.requestedAttachments(plan).isEmpty)
        #expect(f.audit.opened.isEmpty)
    }

    @Test func correctedTextAndPresentationShareTheSameAuthorization() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: chinese, file: "Practice.csv",
                                  contents: "day,minutes\nMonday,20\nTuesday,30", chooseBoth: true)
        let owner = AttemptToken(workspaceID: f.pin.scope.workspaceID, taskID: f.pin.taskID,
                                 attemptID: try #require(f.pin.attemptID))
        let claim = ClaimedReply(owner: owner, run: f.work, reviewModelID: nil)
        var turn = try await f.session()
        var plan = try turn.plan(.reply, model: f.model)
        plan.selectPresentation(for: f.model)
        let question = try #require(VerifiedCSVSum.request(chinese))
        let result = CallResult(id: UUID(), output: .init(text:"两天共练习了20分钟。", inputTokens: 5, outputTokens: 8))
        let prepared = f.state.prepareReply(claim: claim, result: result, plan: plan, workspace: root)
        defer { withExtendedLifetime(prepared) {} }
        #expect(prepared.validatedText(claim: claim, trace: plan.trace, state: f.state) == "两天合计 50 分钟。")
        var revoked = f.state
        revoked.bindings?.removeAll { $0.id == f.first.binding }
        #expect(prepared.validatedText(claim: claim, trace: plan.trace, state: revoked) == question.unavailable)
        #expect(prepared.validatedText(claim: claim, trace: .init(), state: f.state) == question.unavailable)
    }
}
