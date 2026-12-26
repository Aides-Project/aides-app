import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor TraktFixture {
    static let user = "12345678-aaaa-4bbb-bccc-123456789abc"
    static let settings = #"{"user":{"ids":{"trakt":734,"uuid":"12345678-aaaa-4bbb-bccc-123456789abc"},"vip":false},"limits":{"watchlist":{"item_count":50}}}"#
    static let film = #"{"title":"Echo","year":1980,"runtime":120,"ids":{"trakt":31},"released":"1980-01-12"}"#
    static let other = #"{"title":"Echo","year":2024,"runtime":null,"ids":{"trakt":32}}"#
    static let first = #"{"type":"episode","id":9007199254740992,"watched_at":"2021-02-01T01:00:00Z","show":{"title":"North","ids":{"trakt":73}},"episode":{"ids":{"trakt":88},"season":0,"number":1,"title":"Ice"}}"#
    static let second = #"{"type":"episode","id":9007199254740993,"watched_at":"2021-02-01T01:00:01Z","show":{"title":"North","ids":{"trakt":73}},"episode":{"ids":{"trakt":88},"season":0,"number":1,"title":"Ice"}}"#

    struct Step: Sendable {
        let route: String, json: String, status: Int
        init(_ route: String, _ json: String, status: Int = 200) {
            self.route = route
            self.json = json
            self.status = status
        }
    }
    private var steps: [Step]
    var writes = 0
    init(_ steps: [Step]) { self.steps = steps }

    nonisolated func api() -> TraktAPI {
        TraktAPI(subject: Self.user, generation: UUID(), now: Date(timeIntervalSince1970: 1_609_459_200)) {
            try await self.run($0, $1, $2)
        }
    }

    func finished() -> Bool { steps.isEmpty }

    func run(_ path: [String], _ query: [URLQueryItem], _ body: ServiceCommand?) throws -> ServiceResponse {
        if path == ["users","settings"] { return Self.response(Self.settings) }
        guard !steps.isEmpty else { throw ComponentAdapterError.failed }
        let step = steps.removeFirst()
        #expect(path.joined(separator:"/") == step.route)
        var headers = [String:String]()
        if let command = body {
            writes += 1
            switch command {
            case .traktUndo(let play):
                #expect(play == 9_007_199_254_740_993)
            case .post(let object):
                #expect(object["movies"]?.arrayValue?.first?["ids"]?["trakt"] == .int(31))
                if path == ["sync","history"] {
                    #expect(object["movies"]?.arrayValue?.first?["watched_at"] == .string("2021-01-01T00:00:00Z"))
                }
            default: Issue.record("Unreviewed mutation")
            }
        } else if let limit = query.first(where: { $0.name == "limit" })?.value {
            let count = (try? JSONDecoder().decode([CJ].self, from:Data(step.json.utf8)).count) ?? 0
            headers = ["x-pagination-page":"1","x-pagination-limit":limit,
                       "x-pagination-page-count":"1","x-pagination-item-count":String(count)]
        }
        return Self.response(step.json, step.status, headers)
    }

    static func response(_ json: String, _ status: Int = 200, _ headers: [String:String] = [:]) -> ServiceResponse {
        ServiceResponse(status:status, headers:headers.merging(["content-type":"application/json"]) { $1 },
                        body:Data(json.utf8))
    }
}

struct EcoN13ServiceTests {
    private typealias Fixture = TraktFixture

    @Test func remakeDisambiguationAndLocalShortlist() async throws {
        let films = #"[{"type":"movie","movie":\#(Fixture.film)},{"type":"movie","movie":\#(Fixture.other)}]"#
        let api = Fixture([.init("search/movie", films),.init("sync/watchlist/movies", films)]).api()
        let search = try await api.read("search", .object(["query":.string("Echo"),"year":.string("2024")]), caller:"view")
        #expect(search["items"]?.arrayValue?.first?["key"] == .string("movie:32"))
        let matches = try await api.read("shortlist", .object(["minutes":.string("120")]), caller:"agent")
        #expect(matches["unknown"] == .int(1))
        #expect(matches["items"] == .array([.object(["title":.string("Echo"),"year":.int(1980),"minutes":.int(120)])]))
    }

    @Test func upNextHonorsGapsAndNeverInventsAirDates() async throws {
        let fixture = Fixture([
            .init("sync/progress/up_next", #"[{"show":{"title":"North","ids":{"trakt":73},"first_aired":"2000-01-01T00:00:00Z"},"progress":{"next_episode":{"season":1,"number":2,"ids":{"trakt":8},"first_aired":null}}}]"#),
            .init("shows/73/progress/watched", #"{"seasons":[{"number":0,"episodes":[{"number":1,"completed":false},{"number":2,"completed":true,"stats":{"play_count":2}}]}]}"#)
        ])
        let api = fixture.api()
        let next = try await api.read("upnext", .object([:]), caller:"widget")
        #expect(next["items"] == .array([.object(["title":.string("North"),"episode":.string("S1 E2"),"name":.string("S1 E2")])]))
        let season = try await api.read("episodes", .object(["query":.string("73"),"season":.string("0")]), caller:"view")
        #expect(season["items"]?.arrayValue?.first?["seen"] == .bool(false))
        #expect(season["items"]?.arrayValue?.last?["plays"] == .int(2))
        #expect(season["items"]?.arrayValue?.last?["key"] == .string("episode:73:0:2"))
    }

    @Test func undoOnlySelectedRewatchBeyondDoublePrecision() async throws {
        let rows = "[" + Fixture.second + "," + Fixture.first + "]"
        let fixture = Fixture([
            .init("sync/history/episodes", rows),
            .init("shows/73/seasons/0/episodes/1", #"{"ids":{"trakt":88},"season":0,"number":1,"title":"Ice"}"#),
            .init("sync/history/episodes/88", rows),.init("sync/history/remove", #"{"deleted":{"episodes":1}}"#),
            .init("sync/history/episodes/88", "[" + Fixture.first + "]")
        ])
        let api = fixture.api()
        let history = try await api.read("history", .object(["kind":.string("episode")]), caller:"view")
        let target = try #require(history["items"]?.arrayValue?.first)
        #expect(target["play"] == .string("9007199254740993"))
        let receipt = try await api.write("undo", target)
        #expect(receipt["status"] == .string("removed"))
        #expect(await fixture.finished())
        #expect(await fixture.writes == 1)
    }

    @Test func duplicateAndUncertainWritesAreNotReplayed() async throws {
        let empty: [Fixture.Step] = [.init("movies/31",Fixture.film), .init("sync/watchlist/movies","[]"),
            .init("sync/ratings/movies","[]"), .init("sync/history/movies/31","[]")]
        let result = #"[{"id":701,"watched_at":"2021-01-01T00:00:00Z","type":"movie","movie":\#(Fixture.film)}]"#
        let seen = Array(empty.dropLast()) + [.init("sync/history/movies/31",result)]
        let fixture = Fixture(empty + empty + [.init("sync/history",#"{"added":{"movies":1},"not_found":{"movies":[]}}"#)] + seen + seen)
        let api = fixture.api()
        var target = try await api.detail(.init("movie:31"))
        target["mode"] = .string("first")
        let receipt = try await api.write("watched", .object(target))
        #expect(receipt["items"]?.arrayValue?.first?["plays"] == .int(1))
        await #expect(throws: (any Error).self) { try await api.write("watched", .object(target)) }
        #expect(await fixture.writes == 1)
        let broken = Fixture(empty + empty + [.init("sync/watchlist",#"{"added":{"movies":1},"not_found":{}}"#),
                                              .init("movies/31","",status:503)])
        let second = broken.api()
        let input = CJ.object(try await second.detail(.init("movie:31")))
        await #expect(throws: (any Error).self) { try await second.write("add", input) }
        #expect(await broken.writes == 1)
        #expect(await broken.finished())
    }

    @Test func listOwnerMustMatchCurrentSettingsEvenWithSameVisibleName() async throws {
        let own = #"{"name":"Weekend","ids":{"trakt":8},"user":{"deleted":false,"ids":{"trakt":734}}}"#
        let foreign = #"{"name":"Weekend","ids":{"trakt":8},"user":{"deleted":false,"ids":{"trakt":444}}}"#
        let api = Fixture([.init("users/me/lists/8",own),
            .init("users/me/lists/8/items/movie", #"[{"type":"movie","movie":\#(Fixture.film)}]"#),
            .init("users/me/lists/8",foreign)]).api()
        let input = CJ.object(["query":.string("8"),"kind":.string("movie")])
        let result = try await api.read("listitems",input,caller:"view")
        #expect(result["items"]?.arrayValue?.first?["year"] == .int(1980))
        await #expect(throws: (any Error).self) { try await api.read("listitems",input,caller:"view") }
    }

    @Test func unreleasedEpisodesCannotBeMarked() async throws {
        let data: [Fixture.Step] = [
            .init("shows/73/seasons/1/episodes/1",#"{"ids":{"trakt":8},"season":1,"number":1,"first_aired":"2099-01-01T00:00:00Z"}"#),
            .init("sync/watchlist/episodes","[]"),.init("sync/ratings/episodes","[]"),.init("sync/history/episodes/8","[]")
        ]
        let fixture = Fixture(data + data)
        let api = fixture.api()
        var input = try await api.detail(.init("episode:73:1:1"))
        input["mode"] = .string("first")
        await #expect(throws: (any Error).self) { try await api.write("watched",.object(input)) }
        #expect(await fixture.finished())
        #expect(await fixture.writes == 0)
    }

    @Test func watchlistAndRatingRequireMatchingReadback() async throws {
        func snapshot(_ listed: Bool, _ rated: Bool = false) -> [Fixture.Step] {
            let movie = #"[{"type":"movie","movie":\#(Fixture.film)}]"#
            let rating = #"[{"type":"movie","rating":9,"movie":\#(Fixture.film)}]"#
            return [.init("movies/31",Fixture.film),.init("sync/watchlist/movies",listed ? movie : "[]"),
                    .init("sync/ratings/movies",rated ? rating : "[]"),.init("sync/history/movies/31","[]")]
        }
        for (operation, old, new, path) in [("add",false,true,"sync/watchlist"),
                                            ("remove",true,false,"sync/watchlist/remove"),
                                            ("rate",false,false,"sync/ratings")] {
            let ack = operation == "remove" ? #"{"deleted":{"movies":1},"not_found":{}}"# :
                #"{"added":{"movies":1},"not_found":{}}"#
            let steps = snapshot(old) + snapshot(old) + [.init(path,ack,status:operation == "remove" ? 200 : 201)]
            let fixture = Fixture(steps + snapshot(new, operation == "rate"))
            let api = fixture.api()
            var input = try await api.detail(.init("movie:31"))
            if operation == "rate" { input["score"] = .string("9") }
            let receipt = try await api.write(operation,.object(input))
            #expect(receipt["status"] == .string("verified"))
            #expect(await fixture.finished())
            #expect(await fixture.writes == 1)
        }
    }

    @Test func wrappedArraysRejectDuplicateMembersAndTrailingPayloads() throws {
        for malformed in [#"[{"id":1,"id":2}]"#, #"[],"extra":{}"#, #"[{"id":1.1}]"#, "null"] {
            #expect(throws: (any Error).self) { try TraktAPI.decode(Fixture.response(malformed)) }
        }
    }

    @Test func accountAndPaginationFailuresNeverBecomeEmptyPages() async throws {
        for status in [401,403,420,423,426,429,502] {
            #expect(throws: (any Error).self) { try TraktAPI.decode(Fixture.response("[]",status)) }
        }
        let expired = Fixture([.init("sync/ratings/movies","[]",status:401)]).api()
        await #expect(throws: (any Error).self) {
            try await expired.read("ratings",.object(["page":.string("2")]),caller:"view")
        }
        let other = TraktAPI(subject:"someone-else",generation:UUID(),now:.now) { _,_,_ in Fixture.response(Fixture.settings) }
        await #expect(throws: (any Error).self) { try await other.settings() }
        for key in ["show:01","movie:../x","episode:1:1","episode:2:-1:1","movie:9007199254740992"] {
            #expect(throws: (any Error).self) { try TraktAPI.Target(key) }
        }
    }
}
