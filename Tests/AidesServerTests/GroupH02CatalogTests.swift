import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH02CatalogTests {
    private func read(_ endpoint: ServiceEndpoint, path: [String], parameters: [String: String],
                      extra: [URLQueryItem] = []) throws {
        let profile = try #require(PublicCatalog.hosts[endpoint.authority])
        let plan = try ServiceCommand.get.prepare(on: endpoint, path: path, action: "read", headers: [:], profile: profile)
        let url = try endpoint.url(segments: path, query: parameters.map { URLQueryItem(name: $0.key, value: $0.value) } + extra)
        try PublicServiceAPI.check(plan, endpoint: endpoint, url: url, limit: 1 << 20)
        _ = try ServiceTransport.fields(endpoint, url: url, method: "GET", headers: plan.headers, size: nil)
    }

    @Test func fixedLanguagesAndOpaqueCursors() throws {
        let en = try ServiceEndpoint(official: "https://en.wikipedia.org")
        let zh = try PublicCatalog.wikipedia("zh", base: en)
        for invalid in ["localhost", "en.evil", "en:444", "en/", ""] {
            #expect(throws: ComponentAdapterError.denied) { try PublicCatalog.wikipedia(invalid, base: en) }
        }
        let path = ["w", "api.php"]
        let params = ["action": "query", "format": "json", "formatversion": "2", "list": "search", "srnamespace": "0",
                      "srsearch": "雨果 + Victor Hugo", "srlimit": "10", "srprop": "snippet", "srinfo": "totalhits",
                      "continue": "-||", "sroffset": "10"]
        try read(zh, path: path, parameters: params)
        for bad in ["action", "_method", "callback", "token", "url", "continue"] {
            #expect(throws: ComponentAdapterError.denied) {
                try read(zh, path: path, parameters: params, extra: [.init(name: bad, value: "edit")])
            }
        }
        var pages = try ServicePagination(initial: zh.url(), maxPages: 3)
        try pages.advance(cursor: "-||")
        #expect(throws: ServiceTransportError.pagination) { try pages.advance(cursor: "-||") }
        let wd = try ServiceEndpoint(official: "https://www.wikidata.org")
        try read(wd, path: path, parameters: ["format": "json", "action": "wbsearchentities", "search": "Hugo",
            "language": "zh", "uselang": "zh", "type": "item", "limit": "10", "continue": "10"])
        #expect(throws: ComponentAdapterError.denied) {
            try read(wd, path: path, parameters: ["format": "json", "action": "wbeditentity"])
        }
    }

    @Test func collectionWindows() throws {
        let endpoint = try ServiceEndpoint(official: "https://collectionapi.metmuseum.org/public/collection")
        let path = ["v1.1", "search"]
        try read(endpoint, path: path, parameters: ["q": "Print", "offset": "0", "limit": "100"])
        try read(endpoint, path: ["v1", "objects", "1"], parameters: [:])
        try read(endpoint, path: path, parameters: ["departmentId": "3", "offset": "0", "limit": "100"])
        #expect(throws: ComponentAdapterError.denied) {
            try read(endpoint, path: path, parameters: ["offset": "0", "limit": "100"])
        }
        for (offset, count) in [("-1", "100"), ("9990", "11"), ("0", "501"), ("0", "0")] {
            #expect(throws: ComponentAdapterError.denied) {
                try read(endpoint, path: path, parameters: ["q": "Print", "offset": offset, "limit": count])
            }
        }
        #expect(throws: ComponentAdapterError.denied) {
            try read(endpoint, path: ["v1", "search"], parameters: ["q": "Print"])
        }
    }

    @Test func fixedAnonymousGraphQL() throws {
        let api = try ServiceEndpoint(official: "https://graphql.anilist.co")
        let url = try api.url()
        func plan(_ command: ServiceCommand) throws -> ServicePlan {
            try command.prepare(on: api, path: [], action: "read", headers: [:], profile: "anilist")
        }
        for command in [ServiceCommand.aniListMedia(id: 1), .aniListSearch(keyword: "} mutation {", page: 2, perPage: 10)] {
            let p = try plan(command)
            #expect(p.method == "POST" && !p.mutating)
            try PublicServiceAPI.check(p, endpoint: api, url: url, limit: 1024)
            #expect(throws: ComponentAdapterError.limit) {
                try PublicServiceAPI.check(p, endpoint: api, url: url, limit: (2 << 20) + 1)
            }
            var body = try #require(p.body)
            let request = try JSONDecoder().decode(CJ.self, from: body)
            let query = try #require(request["query"]?.stringValue)
            #expect(query.contains("isAdult: false"))
            #expect(query.contains("isAdult genres"))
            let obsolete = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "isAdult genres", with: "isAdult")
            #expect(!AniListRead.accepts(Data(obsolete.utf8)))
            body.append(32)
            let extra = ServicePlan(method: "POST", headers: p.headers, body: body, mutating: false)
            #expect(throws: ComponentAdapterError.denied) {
                try PublicServiceAPI.check(extra, endpoint: api, url: url, limit: 1024)
            }
        }
        for command in [ServiceCommand.get, .post(.object([:])), .delete, .query(.object([:])),
                        .graphql("query { Viewer { id } }", variables: .object([:])),
                        .graphqlMutation("mutation { Delete { id } }", variables: .object([:])),
                        .aniListMedia(id: 0), .aniListSearch(keyword: "a", page: 21, perPage: 10)] {
            #expect(throws: ComponentAdapterError.denied) { try plan(command) }
        }
    }
}
