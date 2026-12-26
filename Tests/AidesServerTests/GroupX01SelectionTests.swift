import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupX01SelectionTests {
    private let driver = AnimeSelection()
    private let sample = GroupX01PageTests()
    private var query: CJ { .object(["query": .string("River")]) }
    private var detail: CJ { .object(["animeId": .string("101")]) }
    private var response: ServiceResponse {
        sample.response(sample.page([sample.item(101, year: 2030, form: "TV")], more: true))
    }

    private func initial() async throws -> CJ {
        try await driver.read(operation: "searchanime", input: query, scope: "one", check: {}) { command in
            let plan = try AniListRead.plan(command)
            #expect(plan.method == "POST" && !plan.mutating && plan.headers == AniListRead.headers)
            let body = try #require(plan.body)
            #expect(AniListRead.accepts(body))
            let value = try ComponentJSONDocument.decode(body, path: "search")
            #expect(value["variables"] == .object(["keyword": .string("River"), "page": .int(1), "perPage": .int(10)]))
            return response
        }
    }

    private func blocked(_ input: CJ, scope: String = "one", operation: String = "searchanime") async throws -> CJ {
        try await driver.read(operation: operation, input: input, scope: scope, check: {}) { _ in
            Issue.record("Unexpected request")
            throw ComponentAdapterError.failed
        }
    }

    @Test func fixedOperationsAndNoExternalApproval() async throws {
        #expect(throws: ComponentAdapterError.denied) { try GroupX01.requireEligibility(.init()) }
        #expect(GroupX01.routes.map(\.operation) == ["searchanime","animedetails"])
        for route in GroupX01.routes {
            #expect(route.profile == "anilist" && route.action == "read")
            #expect(route.callers == ["view"] && route.uses == [.display])
            #expect(route.origin == "https://graphql.anilist.co" && route.scopes.isEmpty && route.methods.isEmpty)
        }
        for input: CJ in [.object(["query":.string("  ")]),.object(["query":.string("one\ntwo")]),
                          .object(["query":.string(String(repeating:"天",count:67))]),
                          .object(["query":.string("test"),"page":.int(2)]),
                          .object(["query":.string("test"),"graphql":.string("mutation")]),
                          .object(["query":.string("test"),"cursor":.bool(true)])] {
            await #expect(throws: ComponentAdapterError.invalid) { try await blocked(input) }
        }
        for id in ["001","0","2147483648","1.0","-5","1\n"] {
            await #expect(throws: ComponentAdapterError.invalid) {
                try await blocked(.object(["animeId": .string(id)]),operation:"animedetails")
            }
        }
        await #expect(throws: ComponentAdapterError.invalid) { try await blocked(query, operation:"write") }
    }

    @Test func scopedPagesSelectionAndReplay() async throws {
        let first = try await initial()
        let token = try #require(first["next"])
        let next = CJ.object(["query": .string("River"),"cursor": token])
        for rejected in [try await blocked(next,scope: "two"),
                         try await blocked(.object(["query":.string("other"),"cursor":token])),
                         try await blocked(detail,scope: "two",operation:"animedetails"),
                         try await blocked(.object(["animeId":.string("102")]),operation:"animedetails")] {
            #expect(rejected["summary"]?.list.first?["status"] == .string("expired"))
        }
        let second = try await driver.read(operation:"searchanime",input:next,scope:"one",check:{}) { cmd in
            guard case .aniListSearch("River", 2, 10) = cmd else { throw ComponentAdapterError.failed }
            return sample.response(sample.page([sample.item(102,year:2032,form:"MOVIE")], number:2))
        }
        #expect(second["next"] == nil && second["titles"]?.list.first?["animeId"] == .string("102"))
        #expect(try await blocked(next)["titles"] == .array([]))
        #expect(try await blocked(detail, operation:"animedetails")["titles"] == .array([]))
        let fresh = try await initial()
        let cursor = try #require(fresh["next"])
        let repeatPage = try await driver.read(operation:"searchanime",input:.object(["query":.string("River"),"cursor":cursor]),
                                               scope:"one",check:{}) { _ in
            sample.response(sample.page([sample.item(101,year:2030,form:"TV")],number:2,more:true))
        }
        #expect(repeatPage["next"] == nil && repeatPage["titles"] == .array([]))
        #expect(repeatPage["summary"]?.list.first?["status"] == .string("invalid"))
    }

    @Test func lateRevocationCancellationTimeoutAndRecovery() async throws {
        actor Revocation {
            var expired = false
            func revoke() { expired = true }
            func check() throws { if expired { throw ComponentAdapterError.denied } }
        }
        let grant = Revocation()
        _ = try await initial()
        await #expect(throws: ComponentAdapterError.denied) {
            try await driver.read(operation:"animedetails",input:detail,scope:"one",check:{ try await grant.check() }) { _ in
                await grant.revoke()
                let tv = sample.item(101,year:2030,form:"TV")
                return sample.response("{\"data\":{\"Media\":\(tv)}}")
            }
        }
        #expect(try await blocked(detail,operation:"animedetails")["titles"] == .array([]))
        await #expect(throws: CancellationError.self) {
            try await driver.read(operation:"searchanime",input:query,scope:"one",check:{}) { _ in throw CancellationError() }
        }
        for error in [ServiceTransportError.connection,.timeout] {
            let out = try await driver.read(operation:"searchanime",input:query,scope:"one",check:{}) { _ in throw error }
            #expect(out["summary"]?.list.first?["status"] == .string(error == .connection ? "offline" : "unavailable"))
        }
        #expect(try await initial()["titles"]?.list.count == 1)
    }
}
