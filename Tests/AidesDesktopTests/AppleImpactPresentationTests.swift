#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct AppleImpactPresentationTests {
    @Test func onlyExactHostNoticesAreLocalizedInVerifiedReviews() throws {
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let localization = DesktopLocalization(preferences:preferences)
        try DesktopLocalization.$shared.withValue(localization) {
            func review(_ notice: String, claim: String? = nil, content: String = "{}") throws -> OperationReview {
                let target = notice + "\n" + notice
                let summary = ["operation", "read, execute", target, "", notice, content].joined(separator:"\n")
                let detail = ComponentJSON.object(["operation":.string("operation"),"target":.string(target),
                    "effects":.array([.string("read"),.string("execute")]),"resources":.array([.string(notice)]),
                    "arguments":.string(content),"appleNotice":.string(claim ?? notice)])
                #expect(OperationReview(summary:summary + "!", detail:detail) == nil)
                return try #require(OperationReview(summary:summary, detail:detail))
            }
            for notice in AppleImpact.allCases.map(\.rawValue) {
                localization.language = .english
                #expect(try review(notice).destination == notice + "\n" + notice)
                localization.language = .simplifiedChinese
                let result = try review(notice, content:notice)
                let expected = L10n.lookup(notice, language:.simplifiedChinese)
                #expect(expected != notice)
                #expect(result.destination == notice + "\n" + expected)
                #expect(result.resources == [notice] && result.arguments == notice)
            }
            let trusted = [AppleImpact.iwork, .newFile, .keynoteNative].map(\.rawValue)
            let notice = trusted.joined(separator:"\n")
            let content = String(repeating:"x", count:512 << 10) + "\nSHA-256 " + String(repeating:"a", count:64)
            let result = try review(notice, content:content)
            #expect(result.arguments.utf8.elementsEqual(content.utf8))
            let translated = trusted.map { L10n.lookup($0, language:.simplifiedChinese) }
            #expect(result.destination == notice + "\n" + translated.joined(separator:"\n"))
            #expect(try review(notice, claim:AppleImpact.shortcut.rawValue).destination == notice + "\n" + notice)
            // Unknown lines must never be used as general localization keys.
            #expect(try review("System").destination == "System\nSystem")
        }
    }
}
#endif
