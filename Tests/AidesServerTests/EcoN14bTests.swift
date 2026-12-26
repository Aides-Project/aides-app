import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN14bTests {
    @Test func fixedReadBoundary() throws {
        #expect(EcoN14b.routes.map(\.operation) == ["search", "detail"])
        for route in EcoN14b.routes {
            #expect(route.profile == "usda")
            #expect(route.action == "read")
            #expect(route.methods == ["token"])
            #expect(route.callers == ["view"])
            #expect(route.scopes == ["foods.read"])
            #expect(route.uses == [.display])
            #expect(!route.requiresResource)
            guard case .official(let base) = route.endpoint else { Issue.record("Unpinned endpoint"); return }
            #expect(base == "https://api.nal.usda.gov/fdc/v1")
        }
        for id in ["", "0", "01", "-1", "9999999999", "../4", "1?api_key=x", "1/2"] {
            #expect(throws: ComponentAdapterError.invalid) {
                try USDARequest(operation: "detail", input: .object(["fdcId": .string(id)]))
            }
        }
        for body: CJ in [.object(["query": .string("   ")]), .object(["query": .string("a\nb")]),
                         .object(["query": .string("egg"), "diary": .string("private")]),
                         .object(["query": .string("egg"), "page": .string("0")]),
                         .object(["query": .string("egg"), "page": .int(2)])] {
            #expect(throws: ComponentAdapterError.invalid) { try USDARequest(operation: "search", input: body) }
        }
    }

    @Test func pagedLookupAndKeyIsolation() async throws {
        let input: CJ = .object(["query": .string("A+B & pear"), "page": .string("2")])
        let request = try USDARequest(operation: "search", input: input)
        let result = try await request.fetch(quota: USDAQuota()) { path, query in
            #expect(path == ["foods", "search"])
            let target = try ServiceEndpoint(official: EcoN14b.base)
            var url = try target.url(segments: path, query: query)
            var fields: [String:CJ] = ["entry":.string("usda"), "declaration":.string("usda"),
                "origin":.string("https://api.nal.usda.gov"), "method":.string("token"), "name":.string("Fixture"),
                "subject":.id(UUID()), "privateNetwork":.bool(false), "permissions":.array([.string("foods.read")])]
            for key in ["id","installation","owner","generation","workspace"] { fields[key] = .id(UUID()) }
            let account = try HostAccount.decode(.object(fields))
            var headers = [String:String]()
            try ServiceCredentials.apply("fixture-key", account: account, endpoint: target, url: &url, headers: &headers)
            #expect(headers == ["X-Api-Key":"fixture-key"])
            #expect(url.absoluteString == "https://api.nal.usda.gov/fdc/v1/foods/search?query=A%2BB%20%26%20pear&pageNumber=2&pageSize=8")
            let body = #"""
            {"currentPage":2,"totalPages":3,"foods":[{"fdcId":42,"description":"Pear, raw","dataType":"Foundation",
              "publishedDate":"2024-02-29","brandOwner":"A","foodNutrients":[{"value":777}],"unknown":"omit"}]}
            """#
            return ServiceResponse(status: 200, headers: [:], body: Data(body.utf8))
        }
        let food = try #require(result["foods"]?.arrayValue?.first)
        #expect(food["published"] == .string("2024-02-29"))
        #expect(food["fdcId"] == .string("42"))
        #expect(food["brand"] == .string("A"))
        #expect(food["unknown"] == nil && food["foodNutrients"] == nil)
        #expect(result["summary"]?.arrayValue?.first?["nextPage"] == .string("3"))
    }

    @Test func emptyAndMalformedSearch() async throws {
        let request = try USDARequest(operation: "search", input: .object(["query": .string("pear")]))
        let result = try await request.fetch(quota: USDAQuota()) { _, _ in
            ServiceResponse(status: 200, headers: [:], body: Data(#"{"currentPage":1,"totalPages":0,"foods":[]}"#.utf8))
        }
        #expect(result["summary"]?.arrayValue?.first?["status"] == .string("empty"))
        #expect(result["foods"] == .array([]))
        let item = #"{"description":"Pear","fdcId":42,"dataType":"Foundation"}"#
        for body in ["{}", #"{"foods":[],"currentPage":2,"totalPages":1}"#,
                     #"{"totalPages":1,"currentPage":1,"foods":[\#(item),\#(item)]}"#] {
            await #expect(throws: ComponentAdapterError.invalid) {
                try await request.fetch(quota: USDAQuota()) { _, _ in
                    ServiceResponse(status: 200, headers: [:], body: Data(body.utf8))
                }
            }
        }
    }

    @Test func fullFoodHasOneEnergyValueAndExplicitPortions() async throws {
        let request = try USDARequest(operation: "detail", input: .object(["fdcId": .string("42")]))
        let reply = try await request.fetch(quota: USDAQuota()) { path, query in
            #expect(path == ["food", "42"])
            #expect(query.isEmpty)
            let body = #"""
            {"description":"Cooked pear","fdcId":42,"dataType":"SR Legacy","publicationDate":"4/1/2019",
             "foodPortions":[{"gramWeight":150,"amount":1,"modifier":"cup slices","measureUnit":{"name":"undetermined"}}],
             "foodNutrients":[{"nutrient":{"id":1062,"unitName":"kJ"},"amount":837},
                              {"nutrient":{"id":1008,"unitName":"KCAL"},"amount":200},
                              {"nutrient":{"id":1004,"unitName":"g"},"amount":0},
                              {"nutrient":{"id":1003,"unitName":"mg"},"amount":5000},
                              {"nutrient":{"id":1005,"unitName":"g"},"amount":45}]}
            """#
            return ServiceResponse(status: 200, headers: [:], body: Data(body.utf8))
        }
        let food = try #require(reply["foods"]?.arrayValue?.first)
        #expect(food["basis"] == .string("100 g"))
        #expect(food["serving"] == .string("1 cup slices · 150 g"))
        #expect(food["published"] == .string("2019-04-01"))
        #expect(food["protein"] == .int(5))
        #expect(food["fat"] == .int(0))
        #expect(food["carbs"] == .int(45))
        #expect(food["kcal"] == .int(200))
        #expect(reply["summary"]?.arrayValue?.first?["status"] == .string("ok"))
    }

    @Test func volumeAndMissingUnitsNeverImplyGrams() throws {
        let item = #"""
        {"description":"Oat drink","fdcId":42,"dataType":"Branded","publicationDate":"2/29/2023",
         "servingSize":250,"servingSizeUnit":"ml","labelNutrients":{"calories":{"value":500}},
         "foodNutrients":[{"nutrient":{"id":1062,"unitName":"kJ"},"amount":836.8},
                          {"nutrient":{"id":1004,"unitName":"g"},"amount":2},
                          {"nutrient":{"id":1004,"unitName":"g"},"amount":3},
                          {"nutrient":{"id":1003,"unitName":"iu"},"amount":5}]}
        """#
        let raw = try JSONDecoder().decode(CJ.self, from: Data(item.utf8))
        #expect(throws: ComponentAdapterError.invalid) { try USDAFood.detail(raw, expected: "43") }
        let food = try USDAFood.detail(raw, expected: "42")
        #expect(food["published"] == nil)
        #expect(food["basis"] == .string("100 mL"))
        guard case .number(let kcal) = food["kcal"] else { Issue.record("Missing energy"); return }
        #expect(abs(kcal - 200) < 0.000001)
        #expect(food["protein"] == nil && food["fat"] == nil && food["carbs"] == nil)
        var noUnit = try #require(raw.objectValue)
        noUnit["servingSizeUnit"] = nil
        let unknown = try USDAFood.detail(.object(noUnit), expected: "42")
        #expect(unknown["basis"] == .string("—"))
        #expect(unknown["kcal"] == nil)
        #expect(unknown["serving"] == nil)
    }

    @Test func quotaIsSharedAndNoAutoReplayOccurs() async throws {
        let request = try USDARequest(operation: "detail", input: .object(["fdcId": .string("42")]))
        for status in [200, 429] {
            let quota = USDAQuota()
            let reply = try await request.fetch(quota: quota) { _, _ in
                let body = #"{"description":"Pear","fdcId":42,"dataType":"Foundation","foodNutrients":[{"nutrient":{"id":2047,"unitName":"kcal"},"amount":1},{"nutrient":{"id":2048,"unitName":"kcal"},"amount":2}]}"#
                return ServiceResponse(status: status, headers: ["retry-after":"90","x-ratelimit-remaining":"0"], body: Data(body.utf8))
            }
            if status == 200 {
                #expect(reply["foods"]?.arrayValue?.first?["kcal"] == .int(2))
                #expect(reply["summary"]?.arrayValue?.first?["status"] == .string("partial"))
            }
            let next = try await request.fetch(quota: quota) { _, _ in
                Issue.record("Unexpected replay"); throw ComponentAdapterError.failed
            }
            #expect(next["summary"]?.arrayValue?.first?["status"] == .string("rateLimited"))
            #expect((next["summary"]?.arrayValue?.first?["retryAfter"]?.intValue ?? 0) > 0)
            #expect(next["foods"] == .array([]))
        }
    }

    @Test func deniedOfflineAndCancellation() async throws {
        let request = try USDARequest(operation: "detail", input: .object(["fdcId": .string("42")]))
        for (code, expected) in [(401,"restricted"),(403,"restricted"),(404,"notFound"),(503,"unavailable")] {
            let result = try await request.fetch(quota: USDAQuota()) { _, _ in
                ServiceResponse(status: code, headers: [:], body: Data("untrusted".utf8))
            }
            #expect(result["summary"]?.arrayValue?.first?["status"] == .string(expected))
            #expect(result["foods"] == .array([]))
        }
        for error in [ServiceTransportError.connection, .timeout] {
            let result = try await request.fetch(quota: USDAQuota()) { _, _ in throw error }
            #expect(result["summary"]?.arrayValue?.first?["status"] == .string("offline"))
        }
        await #expect(throws: CancellationError.self) {
            try await request.fetch(quota: USDAQuota()) { _, _ in throw CancellationError() }
        }
        await #expect(throws: ComponentAdapterError.denied) {
            try await request.fetch(quota: USDAQuota()) { _, _ in throw ComponentAdapterError.denied }
        }
    }
}
