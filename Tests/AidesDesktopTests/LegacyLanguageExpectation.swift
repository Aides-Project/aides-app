import Foundation
@testable import AidesDesktop

// Keep historical English/Chinese UI expectations independent of the tables
// under test. New locale tests provide their own expected strings.
func ccText(_ english: String, _ chinese: String) -> String {
    DesktopLocalization.shared.language.resolved == .simplifiedChinese ? chinese : english
}
