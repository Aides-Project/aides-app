import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WeeklyReplyCanvasTests {
    @Test func completeWeekOnly() throws {
        let csv = """
        day,activity,minutes
        2026-06-01,Confidential,25
        2026-06-02,Read,40
        2026-06-03,Read,55
        2026-06-04,Read,20
        2026-06-05,Read,30
        2026-06-06,Read,65
        2026-06-07,Read,45
        """
        let plan = try #require(VerifiedReplyTable(csv: csv)?.weeklyReading?.readingPlan)
        #expect(plan.total == 280)
        let body = try plan.document(chinese: true, capturedAt: .now).encoded()
        #expect(!String(decoding: body, as: UTF8.self).contains("Confidential"))
        let zero = csv.replacingOccurrences(of: ",25", with: ",0")
        #expect(VerifiedReplyTable(csv: zero)?.weeklyReading?.readingPlan?.total == 255)
        let missing = csv.split(separator: "\n").dropLast().joined(separator: "\n")
        #expect(VerifiedReplyTable(csv: missing)?.weeklyReading?.readingPlan == nil)
    }
}
