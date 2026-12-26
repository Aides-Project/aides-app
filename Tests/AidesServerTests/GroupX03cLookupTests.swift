import Foundation
import Testing
@testable import AidesServer

struct GroupX03cLookupTests {
    @Test func recognizeSensitiveDetailsInsideSummaryStrings() {
        for plain in ["Alex","X. Li","María-José","李欣","北区工作室","R&D","Studio 54","3M",""] {
            #expect(CardLookupSafety.allows(plain))
        }
        for privateField in ["a@example.invalid","Alex＠example.invalid","ＷＷＷ．example","Alex https://example.test",
                             "Studio +1 (202) 555-0100","电话 １２３４５６７","Tel: 123","867 5309",
                             "Studio ١٢٣٤٥٦٧","Studio example.invalid","a\u{200b}b","mailto:alex","例子.公司"] {
            #expect(!CardLookupSafety.allows(privateField))
        }
    }
}
