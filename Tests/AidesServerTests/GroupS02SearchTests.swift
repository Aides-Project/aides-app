import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS02SearchTests {
    private func search(_ fields: [String: String], scope: String = "view") throws -> MetSearch {
        try MetSearch(input: .object(fields.mapValues(CJ.string)), authority: [scope], expires: .distantFuture)
    }
    private func result(_ total: Int, _ ids: [Int]) -> CJ {
        .object(["total": .number(Double(total)), "objectIDs": .array(ids.map { .number(Double($0)) })])
    }
    private func wire(_ page: MetSearch) throws -> [String: String] {
        let route = try ServiceEndpoint(official: "https://collectionapi.metmuseum.org/public/collection")
        let path = ["v1.1", "search"]
        let url = try route.url(segments: path, query: page.query)
        let plan = try ServiceCommand.get.prepare(on: route, path: path, action: "read", headers: [:], profile: "met")
        try PublicServiceAPI.check(plan, endpoint: route, url: url, limit: 256 << 10)
        #expect(plan.headers == PublicCatalog.headers)
        return Dictionary(uniqueKeysWithValues: page.query.map { ($0.name, $0.value ?? "") })
    }

    @Test func approvedFiltersStartAtZeroWithNoAutomaticDetails() throws {
        let inputs = ["query":"Rembrandt", "artistOrCulture":"true", "departmentId":"9",
                      "medium":"Etching|Prints", "hasImages":"true", "dateBegin":"-100", "dateEnd":"1700"]
        let page = try search(inputs)
        var expected = inputs
        expected["q"] = expected.removeValue(forKey: "query")
        expected["offset"] = "0"
        expected["limit"] = "100"
        #expect(try wire(page) == expected)
        let (status, items, meta) = try page.project(result(302, [334627,334628,334647]))
        #expect(status == "ok" && items.count == 3 && meta["total"] == .number(302))
        #expect(items.first == .object(["objectID": .string("334627")]))
        let department = try search(["departmentId":"9"])
        #expect(try wire(department) == ["departmentId":"9", "offset":"0", "limit":"100"])
    }

    @Test func duplicateRowsKeepProviderOffsetAndCannotCrossScopes() throws {
        var input = ["query":"cat", "limit":"3"]
        let first = try search(input)
        let (_, rows, meta) = try first.project(result(5, [1,1,2]))
        #expect(rows.count == 2)
        input["cursor"] = try #require(meta["next"]?.stringValue)
        let second = try search(input)
        #expect(try wire(second)["offset"] == "3")
        let (_, last, end) = try second.project(result(5, [2,3]))
        #expect(end["next"] == nil && last == [.object(["objectID": .string("3")])])
        #expect(throws: ServiceTransportError.pagination) { try search(input, scope:"agent") }
        for (key, value) in [("query", "dog"), ("departmentId","1"), ("limit","2"), ("cursor","forged")] {
            var changed = input
            changed[key] = value
            #expect(throws: ServiceTransportError.pagination) { try search(changed) }
        }
    }

    @Test func emptyPartialAndTenThousandWindow() throws {
        var input = ["query":"cat", "limit":"499"]
        let first = try search(input)
        #expect(try first.project(result(0, [])).0 == "empty")
        #expect(try first.project(.object(["total":.number(0),"objectIDs":.null])).0 == "empty")
        let partial = try first.project(result(20, []))
        #expect(partial.0 == "partial" && partial.2["next"] == nil)
        var offset = 0
        while offset < 10_000 {
            let page = try search(input)
            let count = min(499, 10_000 - offset)
            let sent = try wire(page)
            #expect(sent["limit"] == String(count) && sent["offset"] == String(offset))
            let (status, rows, info) = try page.project(result(10_001, Array((offset+1)...(offset+count))))
            #expect(rows.count == count && info["refine"] == .bool(true))
            offset += count
            input["cursor"] = info["next"]?.stringValue
            #expect(status == (offset == 10_000 ? "refine" : "ok"))
            #expect((input["cursor"] == nil) == (offset == 10_000))
        }
    }

    @Test func failClosedOnInvalidQueryOrUntrustedIDs() throws {
        for input in [[:], ["query":"\n"], ["query":"   "], ["artistOrCulture":"true"], ["query":"x","offset":"1"],
                      ["query":"x","limit":"501"], ["query":"x","limit":"0"], ["query":"x","hasImages":"TRUE"],
                      ["query":"x","dateBegin":"1600"], ["query":"x","dateBegin":"0","dateEnd":"-1"],
                      ["query":"x","departmentId":"00"], ["query":"x","url":"https://example.invalid"]] {
            #expect(throws: ComponentAdapterError.invalid) { try search(input) }
        }
        let page = try search(["query":"x","limit":"1"])
        for value in [result(1,[0]), result(1,[-1]), result(1,[10_000_000_000]), result(2,[1,2]), result(0,[1])] {
            #expect(throws: ComponentAdapterError.invalid) { try page.project(value) }
        }
        #expect(throws: ComponentAdapterError.denied) {
            try MetSearch(input:.object(["query":.string("a")]), authority:["test"], expires:.distantPast)
        }
    }
}
