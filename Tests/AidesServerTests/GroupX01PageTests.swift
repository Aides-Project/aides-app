import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupX01PageTests {
    func item(_ id: Int, year: Int, form: String) -> String {
        """
        {"id":\(id),"type":"ANIME","genres":["Drama"],"isAdult":false,
         "title":{"native":"灯河","romaji":"Tōga","english":"River Lantern"},"seasonYear":null,
         "startDate":{"year":\(year)},"format":"\(form)","status":"FINISHED","episodes":null,
         "siteUrl":"https://untrusted.invalid","coverImage":"must not escape"}
        """
    }

    func page(_ rows: [String], number: Int = 1, more: Bool = false) -> String {
        """
        {"data":{"Page":{"media":[\(rows.joined(separator:","))],"pageInfo":{"currentPage":\(number),
        "perPage":10,"hasNextPage":\(more),"total":0,"lastPage":1}}}}
        """
    }

    func response(_ body: String, code: Int = 200) -> ServiceResponse {
        .init(status: code, headers: [:], body: Data(body.utf8))
    }

    @Test func disambiguationFilteringAndNoRemoteLinks() throws {
        let tv = item(101, year: 2030, form: "TV")
        let film = item(102, year: 2032, form: "MOVIE")
        let blocked = [tv.replacingOccurrences(of: "false", with: "true"),
                       tv.replacingOccurrences(of: "false", with: "null"),
                       tv.replacingOccurrences(of: "ANIME", with: "MANGA"),
                       tv.replacingOccurrences(of: "Drama", with: "Ecchi"),
                       tv.replacingOccurrences(of: "Drama", with: "Hentai"),
                       tv.replacingOccurrences(of: "genres", with: "missing")]
        let result = try AniListPage.decode(response(page([tv, film] + blocked, more: true)), page: 1)
        #expect(result.more && result.candidates == [101,102])
        #expect(result.rows.map { $0["title"] } == [.string("灯河"),.string("灯河")])
        #expect(result.rows.map { $0["year"] } == [.string("2030"),.string("2032")])
        #expect(result.rows.map { $0["format"] } == [.string("TV"),.string("MOVIE")])
        #expect(result.rows[0]["episodes"] == .string(""))
        #expect(result.rows[1]["url"] == .string("https://anilist.co/anime/102"))
        #expect(result.rows[1]["coverImage"] == nil)
        #expect(try AniListPage.decode(response(page([])), page: 1).status == "empty")
        let envelope = "{\"data\":{\"Media\":\(film)}}"
        #expect(try AniListPage.decode(response(envelope), page: 1, selected: 102).rows == [result.rows[1]])
        #expect(throws: ComponentAdapterError.invalid) {
            try AniListPage.decode(response(envelope), page: 1, selected: 101)
        }
        for item in blocked {
            let hidden = "{\"data\":{\"Media\":\(item)}}"
            #expect(try AniListPage.decode(response(hidden), page: 1, selected: 101).status == "notFound")
        }
    }

    @Test func unexpectedPagesAndPartialRepliesNeverAdvance() throws {
        let tv = item(101, year: 2030, form: "TV")
        let valid = page([tv])
        for body in [valid.replacingOccurrences(of: "101", with: "101.00000000000001"),
                     valid.replacingOccurrences(of: "false", with: "false,\"isAdult\":true"),
                     valid.replacingOccurrences(of: "hasNextPage", with: "unknown"),
                     page([tv],number: 2), page([],more: true), page(Array(repeating: tv, count: 11)), "[]"] {
            #expect(throws: ComponentAdapterError.invalid) { try AniListPage.decode(response(body), page: 1) }
        }
        #expect(throws: ServiceTransportError.pagination) {
            try AniListPage.decode(response(valid), page: 1, previous: [101])
        }
        #expect(throws: ServiceTransportError.pagination) {
            try AniListPage.decode(response(page([tv,tv])), page: 1)
        }
        let last = try AniListPage.decode(response(page([tv],number: 20,more: true)), page: 20)
        #expect(last.status == "limit" && !last.more)
        let body = "{\"errors\":[{\"message\":\"hidden\"}]," + valid.dropFirst()
        let partial = try AniListPage.decode(response(body), page: 1)
        #expect(partial.status == "partial" && !partial.more && partial.rows.isEmpty)
        #expect(throws: ComponentAdapterError.limit) {
            try AniListPage.decode(.init(status: 200, headers: [:], body: Data(count: (2 << 20)+1)), page: 1)
        }
    }

    @Test func failuresAreDistinctFromEmptyResults() throws {
        let exhausted = ServiceResponse(status: 200, headers: ["x-ratelimit-remaining":"0","retry-after":"72"],
                                        body: Data(page([]).utf8))
        let exhaustedPage = try AniListPage.decode(exhausted, page: 1)
        #expect(exhaustedPage.status == "empty" && exhaustedPage.retry == 72)
        let reset = String(Int(Date.now.timeIntervalSince1970) + 180)
        let limited = ServiceResponse(status: 429, headers: ["x-ratelimit-reset":reset,"retry-after":"5"], body: Data())
        let wait = try #require(try AniListPage.decode(limited, page: 1).retry)
        #expect((170...180).contains(wait))
        for code in [429,503] {
            let server = ServiceResponse(status: code, headers: ["retry-after":"83"], body: Data())
            let limited = try AniListPage.decode(server, page: 1)
            #expect(limited.status == "rateLimited" && limited.retry == 83)
            #expect(try AniListPage.decode(response("", code: code), page: 1).retry == 60)
        }
        #expect(try AniListPage.decode(response("",code: 404), page: 1, selected: 11).status == "notFound")
        #expect(try AniListPage.decode(response("",code: 403), page: 1).status == "unavailable")
    }
}
