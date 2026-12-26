import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN04rDocumentTests {
    let account = UUID()
    let article: CJ = .object(["id":.string("d01"),"category":.string("article"),"location":.string("later"),
        "tags":.object(["science":.object(["name":.string("Science")])]), "title":.string("Aides"),
        "updated_at":.string("2026-01-01T00:00:00.327701+00:00"), "notes":.string("private"),
        "url":.string("https://host.invalid/read/d01"), "html_content":.string("private")])

    @Test func projectionAndGeneration() throws {
        let highlight: CJ = .object(["id":.string("x"),"category":.string("highlight"),
                                    "updated_at":.string("2026-01-01T00:00:00Z"),"title":.string("private")])
        let page = try ReaderPage(.object(["count":.int(2),"results":.array([article,highlight]),
                                          "nextPageCursor":.string("next-12")]),generation:account,limit:10)
        #expect(page.skipped == 1 && page.documents.count == 1)
        let doc = try #require(page.documents.first)
        #expect(doc.tags == ["Science"])
        #expect(doc.row["url"] == .string("https://read.readwise.io/read/d01"))
        let text = String(decoding: try JSONEncoder().encode(doc.row), as:UTF8.self)
        #expect(!text.contains("private"))
        let other = try #require(try ReaderDocument(article, generation: UUID()))
        #expect(doc.version != other.version)
        var changed = try #require(article.objectValue)
        changed["location"] = .string("archive")
        let concurrent = try #require(try ReaderDocument(.object(changed), generation:account))
        #expect(doc.version != concurrent.version)
    }

    @Test func malformedOrOverbroadRequests() throws {
        for link in ["http://example.org", "https://user:a@x.org","https://127.0.0.1","https://example.local",
                     "https://x.org/?access_token=abc","https://x.org/?X-Amz-Signature=abc","file:///x"] {
            #expect(throws: ComponentAdapterError.invalid) { try ReaderDocument.link(link) }
        }
        let publicLink = "https://example.org/article?p=123"
        #expect(try ReaderDocument.link(publicLink) == publicLink)
        #expect(try ReaderDocument.names("") == [])
        for invalid in ["one,One", "a,,b", "a\nb"] {
            #expect(throws: ComponentAdapterError.invalid) { try ReaderDocument.names(invalid) }
        }
        for filter: CJ in [.object(["updatedAfter":.string("yesterday")]), .object(["id":.string("../save")]),
                           .object(["id":.string("a"),"tag":.string("b")]),
                           .object(["pageCursor":.string("https://host.invalid")])] {
            #expect(throws: ComponentAdapterError.invalid) { try ReaderPage.query(filter,limit:10) }
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try ReaderPage(.object(["results":.array([]),"count":.int(0)]),generation:account,limit:10)
        }
    }
}
