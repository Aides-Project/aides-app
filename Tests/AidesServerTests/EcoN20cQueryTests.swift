import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN20cQueryTests {
    @Test func searchUsesOnlyLiteralFieldsAndExplicitPage() throws {
        let request = try OpenLibraryQuery(.object([
            "mode": .string("title"), "query": .string("一 & 二"), "language": .string("ENG"),
            "publisher": .string("A + B"), "page": .string("2")
        ]))
        #expect(request.path == ["search.json"])
        #expect(request.parameters.map(\.name) == ["q", "fields", "limit", "page"])
        #expect(request.parameters.first?.value == #"title:"一 & 二" AND language:eng AND publisher:"A + B""#)
        #expect(request.parameters.last?.value == "2")
        #expect(request.offset == 8)
        let author = try OpenLibraryQuery(.object(["mode": .string("author"), "query": .string("Jane Doe")]))
        #expect(author.parameters.first?.value == #"author:"Jane Doe""#)
        let editions = try OpenLibraryQuery(.object(["mode": .string("editions"), "query": .string("OL123W"), "page": .string("3")]))
        #expect(editions.path == ["works", "OL123W", "editions.json"])
        #expect(editions.parameters == [.init(name: "limit", value: "8"), .init(name: "offset", value: "16")])
    }

    @Test func checkDigitsAreMandatoryAndXIsOnlyAllowedAtEndOfISBN10() throws {
        for pair in [("0-8044-2957-x", "080442957X"), ("0 306 40615 2", "0306406152"), ("978-0-306-40615-7", "9780306406157")] {
            let q = try OpenLibraryQuery(.object(["mode": .string("isbn"), "query": .string(pair.0)]))
            #expect(q.parameters.first?.value == "isbn:" + pair.1)
        }
        for code in ["", "0000000000", "X804429570", "0-8044-2957-0", "9780306406158", "1234567890128", "0/306/40615/2"] {
            #expect(OpenLibraryQuery.isbn(code) == nil)
        }
    }

    @Test func rejectEscapesInvalidPagingWrongIdentifierTypeAndIgnoredFilters() {
        for fields in [
            ["mode":"title","query":"  "], ["mode":"isbn","query":"9780306406158"],
            ["mode":"title","query":"a\" OR *:*"], ["mode":"title","query":"x","page":"1001"],
            ["mode":"title","query":"x","page":"0"], ["mode":"author","query":"a","language":"en"],
            ["mode":"author","query":"a","url":"https://invalid.example"],
            ["mode":"editions","query":"OL1M"], ["mode":"editions","query":"OL1W","publisher":"Other"],
            ["mode":"edition","query":"OL1W"], ["mode":"edition","query":"OL1M?x"],
            ["mode":"edition","query":"../OL1M"], ["mode":"edition","query":"OL1M","page":"2"]
        ] {
            #expect(throws: ComponentAdapterError.invalid) { try OpenLibraryQuery(.object(fields.mapValues(CJ.string))) }
        }
    }
}
