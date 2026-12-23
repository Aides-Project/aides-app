import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AppleReviewArgumentsTests {
    private func verify(_ profile: String, _ action: String, _ values: [String:CJ]) throws {
        let route = try #require(AppleRoute.resolve(profile: "apple." + profile, operation: action))
        let bytes = try JSONEncoder.sortedComponent(.object(values))
        let review = try AppleReview.arguments(route, input: .object(values))
        let exact = String(decoding: bytes, as: UTF8.self) + "\nSHA-256 " + ComponentAdapterHost.digest(bytes)
        #expect(review.utf8.elementsEqual(exact.utf8))
        #expect(review.utf8.count <= AppleReview.argumentLimit(route))
    }

    @Test func escapedTextAndCellBatchesStayCompleteAndBounded() throws {
        let full = String(repeating: "\"", count: 65_536)
        for (profile, action) in [("notes","create"),("notes","update"),("notes","append"),
                                  ("pages","create"),("pages","replace")] {
            try verify(profile, action, ["text":.string(full)])
            #expect(throws:(any Error).self) { try verify(profile, action, ["text":.string(full + "a")]) }
        }
        try verify("pages", "replace", ["text":.string(full), "find":.string(String(full.prefix(4096)))])
        #expect(throws:(any Error).self) { try verify("pages", "create", ["text":.string("ok"),"other":.string(full)]) }
        #expect(throws:(any Error).self) { try verify("pages", "table", ["rows":.string(full)]) }
        #expect(throws:(any Error).self) { try verify("shortcuts", "run", ["text":.string(full)]) }
        #expect(throws:(any Error).self) { try verify("notes", "append", ["text":.string(" ")]) }
        let escaped = String(repeating: "\u{01}", count: 8192)
        for action in ["create", "addslide"] {
            try verify("keynote", action, ["title":.string(escaped),"body":.string(escaped),"notes":.string(escaped)])
            #expect(throws:(any Error).self) { try verify("keynote", action, ["notes":.string(escaped + "a")]) }
        }
        for action in ["text", "notes"] { try verify("keynote", action, ["text":.string(escaped)]) }
        let row = String(repeating: "abc", count: 1365)
        let lines = Array(repeating: row, count: 127)
        try verify("numbers", "cells", ["lines":.string(lines.joined(separator: "\r\n"))])
        try verify("numbers", "cells", ["values":.array(lines.map(CJ.string))])
        let big = String(repeating: "x", count: 8192)
        for bad: [String:CJ] in [
            ["lines":.string(big + "x")], ["lines":.string("a\n")],
            ["lines":.string("a"),"values":.array([.string("b")])],
            ["values":.array(Array(repeating:.string(big), count:64))],
            ["values":.array(Array(repeating:.string("a"), count:129))],
            ["values":.array([.number(0)])]
        ] {
            #expect(throws:(any Error).self) { try verify("numbers", "cells", bad) }
        }
    }
}
