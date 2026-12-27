import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditSummaryProjectionTests {
    @Test func approvalHintRequiresSealedWaitingRunAndNeverExposesTheRawError() throws {
        var run = Run(chatID: UUID(), input: Message("Edit", role: .user), modelID: nil)
        run.error = "projectEditApproval"
        run.status = .waiting
        #expect(run.summary().projectEditReview == nil)
        run.editSeal = "private-seal"
        let bytes = try JSONEncoder().encode(run.summary())
        let json = String(decoding: bytes, as: UTF8.self)
        #expect(!json.contains("private-seal"))
        #expect(!json.contains("projectEditApproval"))
        let summary = try JSONDecoder().decode(RunSummary.self, from: bytes)
        #expect(summary.projectEditReview == true)
        run.status = .failed
        #expect(run.summary().projectEditReview == false)
        run.status = .waiting
        run.error = "other"
        #expect(run.summary().projectEditReview == false)
    }
}
