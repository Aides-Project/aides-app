import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS01aQueryTests {
    @Test func continuationBoundToOperationLanguageQueryAndGrant() throws {
        func request(_ token: String = "", query: String = "山", language: String = "zh",
                     authority: String = "binding", operation: String = "search") throws -> WikipediaQuery {
            try WikipediaQuery(operation: operation, input: .object(["language":.string(language),
                "query":.string(query), "cursor":.string(token)]), authority: [authority])
        }
        let value = CJ.object(["continue":.string("-||"), "sroffset":.number(10)])
        let first = try request()
        let token = try #require(try first.next(value))
        let second = try request(token)
        #expect(second.origin == "https://zh.wikipedia.org")
        #expect(Set(second.items) == Set(first.items + [
            .init(name:"continue", value:"-||"), .init(name:"sroffset", value:"10")]))
        #expect(throws: ServiceTransportError.pagination) { try second.next(value) }
        #expect(throws: ServiceTransportError.pagination) { try request(token, language:"en") }
        #expect(throws: ServiceTransportError.pagination) { try request(token, query:"海") }
        #expect(throws: ServiceTransportError.pagination) { try request(token, authority:"other") }
        #expect(throws: ServiceTransportError.pagination) { try request(token, operation:"searchagent") }
        #expect(throws: ServiceTransportError.pagination) { try request(token + "!") }
        #expect(throws: ServiceTransportError.pagination) {
            try first.next(.object(["continue":.string("-||"), "sroffset":.number(1), "action":.string("edit")]))
        }
    }

    @Test func fixedSiteAndSinglePageOnly() throws {
        for fields in [["language":"en", "query":"\na"], ["language":"fr", "query":" "],
                       ["language":"en", "query":String(repeating:"山", count:67)],
                       ["language":"en.invalid", "pageid":"42"], ["language":"fr", "pageid":"1|2"],
                       ["language":"ja", "pageid":"42","url":"https://example.invalid"]] {
            #expect(throws: ComponentAdapterError.invalid) {
                try WikipediaQuery(operation: fields["query"] == nil ? "article" : "search",
                    input:.object(fields.mapValues(CJ.string)), authority:["binding"])
            }
        }
    }
}
