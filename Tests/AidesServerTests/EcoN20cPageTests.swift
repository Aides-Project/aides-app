import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN20cPageTests {
    private let search = #"""
    {"start":0,"numFound":9,"docs":[{"key":"/works/OL123W","title":"A sample","edition_count":3,
      "author_name":["A. Writer"],"first_publish_year":1920,"isbn":["9780140328721"],"publisher":["unexpected"],
      "editions":{"numFound":2,"docs":[{"key":"/books/OL100M","title":"A sample","language":["eng"],
        "publisher":["Example Press"],"publish_date":["2000"],"isbn":["9780306406157","0306406152","0306406159"]}]}}]}
    """#
    private let edition = #"""
    {"key":"/books/OL100M","type":{"key":"/type/edition"},"works":[{"key":"/works/OL123W"}],
     "title":"A sample","edition_name":"Second edition","publish_date":"2000","publishers":["Example Press"],
     "isbn_13":["9780306406157"],"languages":[{"key":"/languages/eng"}],"by_statement":"A. Writer",
     "preview_url":"https://unexpected.example","description":"unexpected","covers":[23],"last_modified":{"value":"2026-01-01"}}
    """#

    private func project(_ mode: String, _ input: String, _ raw: String) throws -> CJ {
        let query = try OpenLibraryQuery(.object(["mode": .string(mode), "query": .string(input)]))
        var page = OpenLibraryPage(query)
        return try page.project(Data(raw.utf8))
    }

    @Test func workSearchKeepsOnlyTheMatchingEditionsFields() throws {
        let page = try project("isbn", "0306406152", search)
        let item = try #require(page["items"]?.list.first)
        #expect(item["work"] == .string("OL123W"))
        #expect(item["edition"] == .string("OL100M"))
        #expect(item["link"] == .string("https://openlibrary.org/works/OL123W"))
        #expect(item["isbn"] == .string("9780306406157, 0306406152"))
        #expect(item["publisher"] == .string("Example Press"))
        #expect(page["summary"]?.list.first?["next"] == .int(2))
        #expect(page["summary"]?.list.first?["status"] == .string("partial"))
        let mismatch = try project("isbn", "9780140328721", search)
        #expect(mismatch["items"] == .array([]))
        #expect(mismatch["summary"]?.list.first?["status"] == .string("partial"))
    }

    @Test func translationsKeepDistinctEditionsEvenWithoutCoversAndDuplicatesCollapse() throws {
        let second = edition.replacingOccurrences(of: "OL100M", with: "OL101M")
            .replacingOccurrences(of: "/eng", with: "/chi").replacingOccurrences(of: "9780306406157", with: "9780140328721")
        let raw = #"{"size":3,"links":{"work":"/works/OL123W","next":"https://unexpected.example"},"entries":["# + [edition, second, edition].joined(separator: ",") + "]}"
        let page = try project("editions", "OL123W", raw)
        let items = try #require(page["items"]?.arrayValue)
        #expect(items.map { $0["language"] } == [.string("eng"), .string("chi")])
        #expect(items.map { $0["id"] } == [.string("OL100M"), .string("OL101M")])
        #expect(items.first?["editionName"] == .string("Second edition"))
        #expect(items.first?["link"] == .string("https://openlibrary.org/books/OL100M"))
        #expect(page["summary"]?.list.first?["status"] == .string("partial"))
        let json = String(decoding: try JSONEncoder().encode(page), as: UTF8.self)
        #expect(!json.contains("unexpected"))
        let detail = try project("edition", "OL100M", edition)
        #expect(detail["summary"]?.list.first?["status"] == .string("ok"))
        #expect(detail["items"]?.list.first == items.first)
    }

    @Test func noFalseMatchesFromMalformedPagesOrMismatchedIDs() throws {
        let empty = try project("author", "Sample", #"{"numFound":0,"start":0,"docs":[]}"#)
        #expect(empty["summary"]?.list.first?["status"] == .string("empty"))
        let forged = #"{"size":1,"links":{"work":"/works/OL2W"},"entries":["# + edition + "]}"
        #expect(throws: ComponentAdapterError.invalid) { try project("editions", "OL2W", forged) }
        #expect(throws: ComponentAdapterError.invalid) { try project("edition", "OL101M", edition) }
        for bad in ["{}", search.replacingOccurrences(of: "OL123W", with: "../OL123W"),
                    search.replacingOccurrences(of: #""start":0"#, with: #""start":8"#),
                    search.replacingOccurrences(of: #""start":0"#, with: #""start":0,"start":0"#)] {
            #expect(throws: ComponentAdapterError.invalid) { try project("title", "Sample", bad) }
        }
    }
}
