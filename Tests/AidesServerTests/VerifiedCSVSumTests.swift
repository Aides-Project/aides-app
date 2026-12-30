import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct VerifiedCSVSumTests {
    @Test func unselectedOrMissingCSVNeverSuppliesAVerifiedSum() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: "Sum minutes.", file: "Unknown.csv",
                                  contents: "day,minutes\nMonday,20\nTuesday,30")
        var turn = try await f.session()
        var plan = try turn.plan(.reply, model: f.model)
        plan.selectPresentation(for: f.model)
        #expect(plan.presentationOffer?.sources.isEmpty != false)
        #expect(f.audit.opened.isEmpty)
    }

    @Test(arguments: ["Sum the practice minutes for both days.", "请导出明细，计算两天共练习几分钟。", "Do not add the columns."])
    func plainTextStaysProseAndRevokedEvidenceCannotBeAdopted(_ question: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: question, file: "Practice.csv",
                                  contents: "day,minutes\nMonday,20\nTuesday,30", chooseBoth: true)
        let owner = AttemptToken(workspaceID: f.pin.scope.workspaceID, taskID: f.pin.taskID,
                                 attemptID: try #require(f.pin.attemptID))
        let claim = ClaimedReply(owner: owner, run: f.work, reviewModelID: nil)
        var turn = try await f.session()
        var plan = try turn.plan(.reply, model: f.model)
        plan.selectPresentation(for: f.model)
        let result = CallResult(id: UUID(), output: .init(text:"两天共练习了20分钟。", inputTokens: 5, outputTokens: 8))
        let prepared = f.state.prepareReply(claim: claim, result: result, plan: plan, workspace: root)
        defer { withExtendedLifetime(prepared) {} }
        #expect(prepared.validatedText(claim: claim, trace: plan.trace, state: f.state) == result.output.text)
        var revoked = f.state
        revoked.bindings?.removeAll { $0.id == f.first.binding }
        #expect(prepared.validatedText(claim: claim, trace: plan.trace, state: revoked) != result.output.text)
        #expect(prepared.validatedText(claim: claim, trace: .init(), state: f.state) != result.output.text)
    }
}
