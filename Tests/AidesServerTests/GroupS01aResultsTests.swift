import AidesCore
import Foundation
import Testing
@testable import AidesServer

private let sample = """
{"batchcomplete":true,"query":{
 "rightsinfo":{"url":"https://creativecommons.org/licenses/by-sa/4.0/deed.zh","text":"CC BY-SA 4.0"},
 "redirects":[{"from":"A","to":"B"}],
 "pages":[{"ns":0,"pageid":52,"title":"B","extract":"Example only",
 "pageprops":{"wikibase_item":"Q1"},"revisions":[{"revid":88,"timestamp":"2026-05-03T12:01:02Z"}]}]}}
"""

private func response(_ body: String, _ status: Int = 200, retry: String? = nil) -> ServiceResponse {
    .init(status:status, headers:retry.map { ["retry-after":$0] } ?? [:], body:Data(body.utf8))
}

private func readArticle(_ body: String, agent: Bool = false) async throws -> CJ {
    let query = try WikipediaQuery(operation:agent ? "articleagent" : "article",
        input:.object(["pageid":.string("51"),"language":.string("zh")]), authority:["test"])
    return try await query.run { language, query in
        #expect(language == "zh")
        let fields = Dictionary(uniqueKeysWithValues:query.map { ($0.name,$0.value ?? "") })
        #expect(fields["pageids"] == "51")
        #expect(fields["prop"] == "extracts|revisions|pageprops")
        #expect(fields["explaintext"] == "1" && fields["exintro"] == "1")
        #expect(fields["meta"] == "siteinfo" && fields["siprop"] == "rightsinfo")
        return response(body)
    }
}

struct GroupS01aResultsTests {
    @Test func redirectRevisionAttributionAndBookmark() async throws {
        let result = try await readArticle(sample)
        let item = try #require(result["items"]?.arrayValue?.first)
        #expect(item["title"] == .string("B"))
        #expect(item["redirectedFrom"] == .string("A"))
        #expect(item["qid"] == .string("Q1"))
        #expect(result["favoriteID"] == .string("52"))
        #expect(result["favoriteURL"] == .string("https://zh.wikipedia.org/w/index.php?oldid=88"))
        #expect(result["favoriteRevision"] == .string("88"))
        let citation = try #require(result["favoriteCitation"]?.stringValue)
        for field in ["license","licenseURL","history","permalink","url","attribution","timestamp"] {
            let text = try #require(item[field]?.stringValue)
            #expect(citation.contains(text))
        }
        #expect(!citation.contains("Example only"))
        #expect(result["summary"]?.arrayValue?.first?["status"] == .string("ok"))
    }

    @Test func unresolvedOrAmbiguousArticlesDoNotInventEntities() async throws {
        let ambiguous = sample.replacingOccurrences(of: #""wikibase_item":"Q1""#,
                                                       with: #""wikibase_item":"Q1","disambiguation":"""#)
        let result = try await readArticle(ambiguous)
        #expect(result["status"] == .string("disambiguation"))
        #expect(result["favoriteURL"] == nil)
        #expect(result["items"]?.arrayValue?.first?["extract"] == .string(""))
        #expect(result["items"]?.arrayValue?.first?["qid"] == .string(""))
        let unlinked = try await readArticle(sample.replacingOccurrences(of: #""wikibase_item":"Q1""#, with:""))
        #expect(unlinked["items"]?.arrayValue?.first?["qid"] == .string(""))
        #expect(unlinked["status"] == .string("ok"))
        let missing = try await readArticle(#"{"batchcomplete":true,"query":{"pages":[{"pageid":51,"missing":true}]}}"#)
        #expect(missing["status"] == .string("missing"))
        #expect(missing["items"] == .array([]))
    }

    @Test func denyMalformedRedirectRevisionAndRights() async throws {
        for (key,bad) in [("creativecommons.org", "creativecommons.org.example.invalid"),
                          (#""to":"B""#, #""to":"C""#), ("Q1", "Q1|Q2"),
                          ("2026-05-03", "2026-02-31"), (#""pageid":52"#, #""pageid":51"#),
                          (#""revid":88"#, #""revid":0"#), (#""ns":0"#, #""ns":2"#)] {
            await #expect(throws: ComponentAdapterError.invalid) {
                try await readArticle(sample.replacingOccurrences(of:key, with:bad))
            }
        }
    }

    @Test func candidatesStaySeparateAndModelReceivesNoSearchSnippet() async throws {
        let data = """
        {"batchcomplete":true,"query":{"searchinfo":{"totalhits":2},"search":[
        {"ns":0,"pageid":1,"title":"Atlas","snippet":"<span>Poem</span>","extra":"hidden"},
        {"ns":0,"pageid":2,"title":"Atlas","snippet":"Book"}]}}
        """
        for agent in [false,true] {
            let search = try WikipediaQuery(operation:agent ? "searchagent" : "search",
                input:.object(["language":.string("fr"),"query":.string("Atlas")]), authority:["test"])
            let result = try await search.run { _,items in
                #expect(items.contains(.init(name:"srnamespace",value:"0")))
                return response(data)
            }
            let rows = try #require(result["items"]?.arrayValue)
            #expect(rows.compactMap { $0["pageid"]?.stringValue } == ["1","2"])
            #expect(rows.first?["snippet"] == .string(agent ? "" : "Poem"))
            #expect(rows.first?["extra"] == nil)
            #expect((result["summary"] == nil) == agent)
        }
        let detail = try await readArticle(sample.replacingOccurrences(of:"Example only",
            with:String(repeating:"a", count:600)), agent:true)
        #expect(detail["items"]?.arrayValue?.first?["extract"]?.stringValue?.count == 512)
        #expect(detail["favoriteCitation"] == nil)
    }

    @Test func interruptionRefusalAndRecovery() async throws {
        let search = try WikipediaQuery(operation:"search", input:.object(["language":.string("en"),
            "query":.string("Atlas")]), authority:["test"])
        for status in [401,403] {
            await #expect(throws:ComponentAdapterError.denied) { try await search.run { _,_ in response("",status) } }
        }
        await #expect(throws:CancellationError.self) { try await search.run { _,_ in throw CancellationError() } }
        let timeout = try await search.run { _,_ in throw ServiceTransportError.timeout }
        let offline = try await search.run { _,_ in throw ServiceTransportError.connection }
        let later = try await search.run { _,_ in response("",503) }
        let limited = try await search.run { _,_ in response("",429,retry:"23") }
        let recovered = try await search.run { _,_ in
            response(#"{"batchcomplete":true,"query":{"searchinfo":{"totalhits":0},"search":[]}}"#)
        }
        #expect(timeout["status"] == .string("timeout"))
        #expect(offline["status"] == .string("offline"))
        #expect(later["retryAfter"] == .number(5))
        #expect(limited["retryAfter"] == .number(23))
        #expect(recovered["status"] == .string("empty"))
        #expect(recovered["next"] == nil)
    }
}
