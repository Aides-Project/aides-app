import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension GroupServiceLinksTests {
    @Test func approvedWikipediaReplyKeepsItsLanguageRevisionHistoryAndLicense() async throws {
        let query = try WikipediaQuery(operation: "article",
            input: .object(["pageid": .string("52"), "language": .string("zh")]), authority: ["test"])
        let reply = try await query.run { _, _ in
            ServiceResponse(status: 200, headers: [:], body: Data(#"""
            {"batchcomplete":true,"query":{
              "rightsinfo":{"url":"https://creativecommons.org/licenses/by-sa/4.0/deed.zh","text":"CC BY-SA 4.0"},
              "pages":[{"ns":0,"pageid":52,"title":"Test","extract":"Example",
              "revisions":[{"revid":88,"timestamp":"2026-05-03T12:01:02Z"}]}]}}
            """#.utf8))
        }
        let operation = op("wikipedia", "article")
        let checked = try #require(ServiceLinks(operation: operation, result: reply))
        let row = try #require(reply["items"]?.arrayValue?.first)
        #expect(checked.matches(resource: nil))
        #expect(!checked.matches(resource: "saved"))
        for field in ["url", "history", "permalink", "licenseURL"] {
            let target = checked.group?.destination(column: field, item: row, index: 0)
            #expect(target?.url.absoluteString == row[field]?.stringValue)
        }
        #expect(checked.group?.destination(column: "citation", item: row, index: 0) == nil)
        #expect(ServiceLinks(operation: op("wikipedia", "articleagent"), result: reply) == nil)
        #expect(ServiceLinks(operation: op("wikidata", "getentity"), result: reply) == nil)
        var fields = try #require(reply.objectValue)
        fields["language"] = .string("en")
        #expect(ServiceLinks(operation: operation, result: .object(fields)) == nil)
    }

    @Test func verifiedTranslationAtTheSameOffsetCannotReplaceAnEntityOrAddQueryItems() throws {
        let operation = op("wikidata", "getentity")
        let origin = "https://www.wikidata.org"
        let item = ["qid": "Q54", "url": origin + "/wiki/Q54", "revision": "20",
                    "permalink": origin + "/w/index.php?title=Q54&oldid=20",
                    "licenseURL": "https://creativecommons.org/publicdomain/zero/1.0/"]
        var fields = try #require(response("wikidata", item, ["language": "en"]).objectValue)
        let link = "https://fr.wikipedia.org/w/index.php?title=A%2BB%26x"
        let label: Value = .object(["language": .string("fr"), "article": .string("A+B&x"), "url": .string(link)])
        fields["labels"] = .array([label])
        let entities = try #require(ServiceLinks(operation: operation, result: .object(fields)))
        let row = Value.object(item.mapValues(Value.string))
        #expect(entities.group?.destination(column: "url", item: row, index: 0)?.domain == "www.wikidata.org")
        #expect(entities.group?.destination(column: "url", item: label, index: 0)?.url.absoluteString == link)
        let altered = Value.object(["language": .string("fr"), "article": .string("A+B&x"),
                                    "url": .string(link + "&action=edit")])
        fields["labels"] = .array([altered])
        let forged = try #require(ServiceLinks(operation: operation, result: .object(fields)))
        #expect(forged.group?.destination(column: "url", item: altered, index: 0) == nil)
    }

    @Test func museumPageIsIndependentOfImageRightsAndAnimeIsBoundToItsReturnedTitle() throws {
        let museum = op("met", "object")
        let page = "https://www.metmuseum.org/art/collection/search/42"
        func art(_ url: String) -> ServiceLinks? {
            ServiceLinks(operation: museum, result: response("met", ["objectID": "42", "objectURL": url],
                                                             ["language": "en"]))
        }
        #expect(art(page)?.destinations.first?.url.absoluteString == page)
        #expect(art("https://images.metmuseum.org/example.jpg") == nil)
        #expect(art(page + "0") == nil)
        func anime(_ id: String, _ status: String, _ caller: String = "view") -> ServiceLinks? {
            let result = Value.object(["summary": .array([.object(["source": .string("AniList"),
                "status": .string(status)])]), "titles": .array([.object(["animeId": .string(id),
                "url": .string("https://anilist.co/anime/21")])])])
            return ServiceLinks(operation: op("anilist", "animedetails", caller: caller), result: result)
        }
        #expect(anime("21", "ok")?.destinations.first?.domain == "anilist.co")
        #expect(anime("22", "ok") == nil)
        #expect(anime("021", "ok") == nil)
        #expect(anime("21", "expired") == nil)
        #expect(anime("21", "ok", "agent") == nil)
    }
}
