import Foundation
import Testing
@testable import AidesCore

struct WeeklyReportRevisionTests {
    @Test(arguments: [true, false])
    func composeCoverAndGoalsWithoutChangingRecordedRows(_ chinese: Bool) throws {
        let heading = chinese ? "# 阅读周报" : "# Weekly reading report"
        let rows = "\n\n280 min\n\n| A | 25 |\n"
        let original = Data((heading + rows).utf8)
        let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline/covers.json")
        let items = try JSONDecoder().decode([[String: String]].self, from: Data(contentsOf: file))
        let plan = try #require(WeeklyCanvasPlan(weekday: 40, saturday: 55, sunday: 75))
        let goal = WeeklyReportRevision.forecast(plan, chinese: chinese)
        #expect(goal.contains("330") && goal.contains("40") && goal.contains("55") && goal.contains("75"))
        #expect(WeeklyReportRevision.markdown(original: original, coverJPEG: nil, plan: plan) ==
                Data((heading + "\n\n" + goal + rows).utf8))
        #expect(WeeklyReportRevision.markdown(original: original, coverJPEG: nil, plan: nil) == nil)
        var digests = Set<String>()
        for item in items {
            let png = try #require(Data(base64Encoded: item["png"] ?? ""))
            #expect(WeeklyReportRevision.markdown(original: original, coverJPEG: png, plan: plan) == nil)
            let jpeg = try ChatImageSnapshot.make(from: png)
            let image = "![\(chinese ? "封面" : "Cover")](data:image/jpeg;base64,\(jpeg.base64EncodedString()))"
            let combined = try #require(WeeklyReportRevision.markdown(original: original, coverJPEG: jpeg, plan: plan))
            #expect(combined == Data((heading + "\n\n" + image + "\n\n" + goal + rows).utf8))
            #expect(WeeklyReportRevision.markdown(original: original, coverJPEG: jpeg, plan: nil) ==
                    Data((heading + "\n\n" + image + rows).utf8))
            digests.insert(ArtifactFormat.digest(combined))
        }
        #expect(digests.count == 3)
    }
}
