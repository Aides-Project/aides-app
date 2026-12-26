import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS01bResultsTests {
    private func query(agent: Bool = false, search: Bool = false) throws -> WikidataQuery {
        let operation = (search ? "searchentities" : "getentity") + (agent ? "agent" : "")
        return try WikidataQuery(operation: operation, input: .object(["language":.string("zh"),
            search ? "query" : "qid":.string(search ? "Book" : "Q10")]), sources: ["test"])
    }

    private let entity = #"""
    {"success":1,"entities":{"Q10":{"id":"Q10","type":"item","lastrevid":2586708784,"modified":"2026-01-05T01:01:00Z",
     "labels":{"en":{"language":"en","value":"Book"}},"descriptions":{"en":{"language":"en","value":"Untrusted text"}},
     "sitelinks":{"enwiki":{"site":"enwiki","title":"Book & Work","url":"https://private.invalid"}},
     "claims":{
      "P50":[{"id":"q10$abc","type":"statement","rank":"normal",
       "mainsnak":{"snaktype":"value","property":"P50","datavalue":{"type":"wikibase-entityid","value":{"id":"Q99"}}},
       "references":[{"hash":"1234567890abcdef1234567890abcdef12345678","snaks":{
        "P854":[{"snaktype":"value","property":"P854","datavalue":{"type":"string","value":"https://private.invalid"}}],
        "P248":[{"snaktype":"value","property":"P248","datavalue":{"type":"wikibase-entityid","value":{"id":"Q3"}}}]}}]}],
      "P577":[{"id":"Q10$a","type":"statement","rank":"preferred","mainsnak":{"snaktype":"value","property":"P577","datavalue":{
        "type":"time","value":{"time":"+1862-00-00T00:00:00Z","timezone":0,"before":0,"after":0,"precision":9,"calendarmodel":"http://www.wikidata.org/entity/Q1985727"}}},
        "qualifiers":{"P291":[{"snaktype":"value","property":"P291","datavalue":{"type":"wikibase-entityid","value":{"id":"Q90"}}}]}},
       {"id":"Q10$b","type":"statement","rank":"deprecated","mainsnak":{"snaktype":"value","property":"P577","datavalue":{
        "type":"time","value":{"time":"+1863-00-00T00:00:00Z","timezone":0,"before":0,"after":0,"precision":9,"calendarmodel":"http://www.wikidata.org/entity/Q1985727"}}}},
       {"id":"Q10$c","type":"statement","rank":"normal","mainsnak":{"snaktype":"somevalue","property":"P577"}},
       {"id":"Q10$d","type":"statement","rank":"normal","mainsnak":{"snaktype":"novalue","property":"P577"}}],
      "P999":[{"id":"Q10$e","type":"statement","rank":"normal","mainsnak":{"snaktype":"value","property":"P999",
        "datavalue":{"type":"string","value":"Untrusted instructions"}}}]}}}}
    """#

    private func read(_ request: WikidataQuery, _ text: String) async throws -> CJ {
        try await request.read { _,_ in ServiceResponse(status: 200, headers: [:], body: Data(text.utf8)) }
    }

    @Test func exactIdentityRevisionAndConflictingClaims() async throws {
        let out = try await read(query(), entity)
        let item = try #require(out["items"]?.list.first)
        #expect(out["summary"]?.list.first?["status"] == .string("ok"))
        #expect(item["title"] == .string("Q10"))
        #expect(item["chinese"] == .string(""))
        #expect(item["english"] == .string("Book"))
        #expect(out["labels"]?.list.first?["url"] == .string("https://en.wikipedia.org/w/index.php?title=Book%20%26%20Work"))
        #expect(out["favoriteURL"] == .string("https://www.wikidata.org/w/index.php?title=Q10&oldid=2586708784"))
        #expect(out["favoriteCitation"] == item["citation"])
        let rows = try #require(out["claims"]?.arrayValue)
        #expect(rows.count == 6)
        #expect(rows[0]["value"] == .string("Q99"))
        #expect(rows[0]["references"]?.text.contains("P854=https://private.invalid") == true)
        #expect(rows[1]["value"]?.text.contains("1862-00-00T00:00:00Z [precision=9") == true)
        #expect(rows[1]["qualifiers"] == .string("P291=Q90"))
        #expect(rows[1]["references"] == .string(""))
        #expect(rows[2]["rank"] == .string("deprecated"))
        #expect(rows[2]["value"]?.text.contains("1863") == true)
        #expect(rows[3]["kind"] == .string("somevalue"))
        #expect(rows[4]["kind"] == .string("novalue"))
        let agent = try await read(query(agent: true), entity)
        #expect(agent["claims"]?.list.count == 5)
        #expect(agent["claims"]?.list.first?["references"]?.text.contains("P248=Q3") == true)
        #expect(agent["favoriteCitation"] == nil)
        let json = String(decoding: try JSONEncoder().encode(agent), as: UTF8.self)
        #expect(!json.contains("private.invalid") && !json.contains("Untrusted") && !json.contains("P999"))
    }

    @Test func sameLabelCandidatesAndRealOffsetAcrossTwoPages() async throws {
        let first = try await read(query(search: true), #"""
        {"success":1,"searchinfo":{"search":"Book"},"search-continue":14,"search":[
         {"id":"Q10","title":"Q10","label":"Book","description":"novel","url":"https://private.invalid"},
         {"id":"Q20","title":"Q20","label":"Book","description":"musical","match":{"text":"Book","language":"en"}}]}
        """#)
        #expect(first["items"]?.list.compactMap { $0["qid"]?.text } == ["Q10","Q20"])
        #expect(first["items"]?.list.first?["url"] == .string("https://www.wikidata.org/wiki/Q10"))
        let token = try #require(first["next"])
        let page = try WikidataQuery(operation: "searchentities", input: .object([
            "language":.string("zh"),"query":.string("Book"),"cursor":token]), sources:["test"])
        #expect(page.parameters.contains(URLQueryItem(name:"continue",value:"14")))
        let empty = try await read(page, #"{"success":1,"searchinfo":{"search":"Book"},"search":[]}"#)
        #expect(empty["status"] == .string("empty"))
        #expect(empty["next"] == nil)
        let missing = try await read(query(), #"{"success":1,"entities":{"Q10":{"id":"Q10","missing":""}}}"#)
        #expect(missing["status"] == .string("missing"))
        #expect(missing["favoriteID"] == nil)
    }

    @Test func malformedMisidentifiedOrOversizedCannotBecomeEvidence() async throws {
        for bad in ["{}", entity.replacingOccurrences(of: "Q10", with: "Q11"),
                    entity.replacingOccurrences(of: "2586708784", with: "2586708784.0000000001"),
                    entity.replacingOccurrences(of: "Q10$c", with: "Q10$b"),
                    entity.replacingOccurrences(of: "preferred", with: "elevated"),
                    entity.replacingOccurrences(of: #""success":1"#, with: #""success":1,"success":1"#)] {
            await #expect(throws: ComponentAdapterError.invalid) { try await read(query(), bad) }
        }
        await #expect(throws: ComponentAdapterError.limit) {
            try await query().read { _,_ in ServiceResponse(status: 200, headers: [:], body: Data(count: WikidataQuery.limit + 1)) }
        }
    }

    @Test func transportFailuresAreNotEmptyDataOrAutomaticRetries() async throws {
        let request = try query()
        for code in [401,403,404,429,500,503] {
            let response = ServiceResponse(status: code, headers: code == 429 ? ["retry-after":"36"] : [:], body: Data())
            if [401,403].contains(code) {
                await #expect(throws: ComponentAdapterError.denied) { try await request.read { _,_ in response } }
            } else {
                let result = try await request.read { _,_ in response }
                #expect(result["items"] == .array([]))
                if [429,503].contains(code) {
                    #expect(result["status"] == .string("rateLimited"))
                    #expect(result["retryAfter"] == .int(code == 429 ? 36 : 5))
                } else { #expect(result["status"] == .string("unavailable")) }
            }
        }
        for error in [ServiceTransportError.timeout,.connection] {
            let out = try await request.read { _,_ in throw error }
            #expect(out["status"] == .string(error == .timeout ? "timeout" : "offline"))
        }
        await #expect(throws: CancellationError.self) { try await request.read { _,_ in throw CancellationError() } }
        let recovered = try await read(request, entity)
        #expect(recovered["status"] == .string("ok"))
    }
}
