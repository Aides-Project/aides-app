#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatJUnitPresentationTests {
    @Test func rendersNumberedOutcomesAndLocationsInBothLanguages() throws {
        let suite = "chat-tests-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        DesktopLocalization.$shared.withValue(localization) {
            localization.language = .simplifiedChinese
            #expect(JUnitCaseText.title(4, name: nil, outcome: .skipped) == "用例 4　跳过")
            #expect(JUnitCaseText.title(2, name: "同名", outcome: .error).contains("出错　同名"))
            #expect(JUnitCaseText.location(7, sourceLine: 19) == "报告中的源代码第 19 行（XML 第 7 行）")
            #expect(JUnitCaseText.location(7, sourceLine: nil) == "XML 第 7 行")
            localization.language = .english
            #expect(JUnitCaseText.title(4, name: nil, outcome: .passed) == "Case #4 — Passed")
            #expect(JUnitCaseText.title(2, name: "duplicate", outcome: .failed).contains("Failed　duplicate"))
            #expect(JUnitCaseText.location(7, sourceLine: 19) == "Reported source line 19 (XML line 7)")
            #expect(JUnitCaseText.location(7, sourceLine: nil) == "XML line 7")
        }
    }

    @Test func measuringSummaryNeverRequestsCaseNames() {
        _ = NSApplication.shared
        let xml = Data("<testsuite><testcase name='sensitive'><failure/></testcase></testsuite>".utf8)
        let summary = JUnitReport.read(xml, exitCode: 1)
        var requested = false
        let results = ChatTestResults(report: summary, operationID: UUID()) {
            requested = true
            return nil
        }
        let narrow = NSHostingView(rootView: results.frame(width: 190))
        let wide = NSHostingView(rootView: results.frame(width: 650))
        let narrowSize = narrow.fittingSize
        let wideSize = wide.fittingSize
        #expect(narrowSize.height > wideSize.height && wideSize.height > 0)
        #expect(!requested)
    }
}
#endif
