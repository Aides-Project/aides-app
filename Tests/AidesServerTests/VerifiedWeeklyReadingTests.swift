import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct VerifiedWeeklyReadingTests {
    private func input() throws -> String {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline/week.csv")
        return try String(contentsOf: fixture, encoding: .utf8)
    }

    @Test func bilingualReportAndReplyShareVerifiedObservations() throws {
        let source = try input()
        let table = try #require(VerifiedReplyTable(csv: source))
        let reading = try #require(table.weeklyReading)
        #expect(reading.total == 280 && reading.mean == "40")
        #expect(reading.weekend == 110 && reading.standardDeviation == "15.12")
        for chinese in [true, false] {
            let report = try #require(table.weeklyReport(chinese: chinese))
            let text = String(decoding: report, as: UTF8.self)
            #expect(ArtifactFormat.markdown.accepts(report))
            let summary = try #require(table.weeklySummary(chinese: chinese))
            #expect(text.contains(summary))
            #expect(text.contains(chinese ? "周末合计 110 分钟" : "weekend for 110 minutes"))
            #expect(text.contains(chinese ? "日均 40 分钟" : "averaging 40 minutes"))
            #expect(text.contains("15.12"))
            for row in table.rows {
                #expect(text.contains("| " + row.joined(separator: " | ") + " |\n"))
            }
        }
    }

    @Test func zeroIsRecordedButMissingDayOrDurationIsNotInferred() throws {
        let source = try input()
        let zero = try #require(VerifiedReplyTable(csv: source.replacingOccurrences(of: ",65", with: ",0")))
        #expect(zero.weeklyReading?.mean == "30.71")
        #expect(zero.weeklyReading?.total == 215 && zero.weeklyReading?.weekend == 45)
        for csv in [source.replacingOccurrences(of: "2026-12-26,第六章,65\n", with: ""),
                    source.replacingOccurrences(of: ",65", with: ",")] {
            let table = try #require(VerifiedReplyTable(csv: csv))
            let data = try #require(table.weeklyReport(chinese: true))
            let text = String(decoding: data, as: UTF8.self)
            #expect(table.weeklyReading?.mean == nil && table.weeklyReading?.standardDeviation == nil)
            #expect(table.weeklyReading?.weekend == nil)
            #expect(text.contains("小计 215 分钟") && text.contains("缺少 2026-12-26"))
            #expect(!text.contains("30.71"))
            #expect(table.weeklySummary(chinese: false)?.contains("subtotal 215 minutes") == true)
        }
    }

    @Test func rejectsAmbiguousDataAndEscapesMarkdownInUserCells() throws {
        for bad in ["day,minutes\n2026-02-29,15", "day,minutes\n2026-01-04,1\n2026-01-05,1",
                    "day,minutes\n2026-11-01,0\n2026-11-01,3", "day,minutes\n2026-01-01,",
                    "day,minutes,date\n2026-01-01,32,2026-01-01", "day,minutes,unit\n2026-01-01,2,hours",
                    "day,minutes\n2026-01-01,0.2", "day,minutes\n2026-01-01,1441",
                    "day,minutes\n2026-01-01,-5", "day,minutes\n2026-01-01,1e-999"] {
            #expect(VerifiedReplyTable(csv: bad)?.weeklyReport(chinese: false) == nil)
        }
        let csv = "分钟,日期,活动\n22.0,2026-01-01,![x](https://example.invalid)|<img>\n15,2025-12-31,书"
        let table = try #require(VerifiedReplyTable(csv: csv))
        #expect(table.weeklyReading?.dates.first == "2025-12-29")
        #expect(table.weeklyReading?.minutes == [nil, nil, 15, 22, nil, nil, nil])
        let data = try #require(table.weeklyReport(chinese: true))
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("![") && !text.contains("<img>") && !text.contains("https://"))
        #expect(text.contains("&#124;") && text.contains("| 2025-12-31 | 书 | 15 |"))
    }
}
