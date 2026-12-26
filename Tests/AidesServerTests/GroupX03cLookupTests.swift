import Foundation
import Testing
@testable import AidesServer

struct GroupX03cLookupTests {
    @Test func nativeContactFieldsRequireTheirOwnScopes() {
        for plain in ["R&D","华南办事处 2 号","Acme Inc.","example.org","Studio 54","3M","North 123 South 321"] {
            #expect(CardLookupSafety.mayDisplay(plain,scopes:["card.read"]))
        }
        for address in ["help@example.invalid","Alex＠example.invalid","123456789@example.invalid","mailto:alex"] {
            #expect(!CardLookupSafety.mayDisplay(address,scopes:["card.read","card.phone"]))
            #expect(CardLookupSafety.mayDisplay(address,scopes:["card.read","card.email"]))
        }
        for number in ["电话：１２３４５６７","tel:911","Studio ١٢٣٤٥٦٧","Alex +1 (202) 555-0100","867 5309"] {
            #expect(!CardLookupSafety.mayDisplay(number,scopes:["card.read","card.email"]))
            #expect(CardLookupSafety.mayDisplay(number,scopes:["card.read","card.phone"]))
        }
        let mixed = "Alex 12345678@example.invalid +1 (202) 555-0100"
        #expect(!CardLookupSafety.mayDisplay(mixed,scopes:["card.email"]))
        #expect(!CardLookupSafety.mayDisplay(mixed,scopes:["card.phone"]))
        #expect(CardLookupSafety.mayDisplay(mixed,scopes:["card.phone","card.email"]))
    }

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
