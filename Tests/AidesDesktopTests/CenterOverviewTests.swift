import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

struct CenterOverviewTests {
    @Test func guidePreservesCaveatsAndRemovesOnlyAnExactLeadingRepeat() {
        let summary = "Prepare drafts offline. Online access is unavailable."
        let warning = "Provider approval is still pending."
        let text = "  \(summary)\r\n\r\n\(warning)\n\nChat only.\n\(warning)"
        let guide = CenterUsageGuide(summary: summary, usage: text)
        #expect(guide.summary == summary)
        #expect(guide.sections == [warning, "Chat only.", warning])
        let chinese = CenterUsageGuide(summary: "准备草稿。", usage: "准备草稿。审批中，无法发布。\n\n不访问网络。")
        #expect(chinese.sections == ["准备草稿。审批中，无法发布。", "不访问网络。"])
    }

    @Test func missingAndLongGuideNeverReplaceTheSummary() {
        let summary = "Find notes."
        for usage in ["", "\n\r\n", summary] {
            let guide = CenterUsageGuide(summary: summary, usage: usage)
            #expect(guide.summary == summary)
            #expect(guide.sections.isEmpty)
        }
        let long = (0..<500).map { "Section \($0)" }.joined(separator: "\n")
        let guide = CenterUsageGuide(summary: "", usage: long)
        #expect(guide.summary.isEmpty)
        #expect(guide.sections.count <= 64)
        #expect(guide.sections.joined(separator: "\n") == long)
    }
}
