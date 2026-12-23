#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ShortcutReviewTests {
    @Test func localizesOnlyTheTrustedApprovalNotice() throws {
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        try DesktopLocalization.$shared.withValue(localization) {
            let warning = "Aides cannot verify this shortcut’s steps or destinations. It may send data externally or change files. Review its current steps before approving this run."
            let target = "Origin → Mac\n" + warning
            let label = "“Test” · Review · Text → Text"
            let summary = "run\nexecute, outbound\n\(target)\n\n\(label)\n{}"
            let detail = ComponentJSON.object(["operation": .string("run"), "arguments": .string("{}"),
                "effects": .array([.string("execute"), .string("outbound")]), "target": .string(target),
                "resources": .array([.string(label)]), "appleNotice": .string(warning)])
            localization.language = .english
            #expect(OperationReview(summary: summary, detail: detail)?.destination == target)
            localization.language = .simplifiedChinese
            let review = try #require(OperationReview(summary: summary, detail: detail))
            #expect(review.resources == [label])
            #expect(review.destination.hasPrefix("Origin → Mac\n"))
            #expect(review.destination.contains("向外发送数据") && review.destination.contains("修改文件"))
            #expect(OperationReview(summary: "changed", detail: detail) == nil)
        }
    }
}
#endif
