import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN17ServiceTests {
    typealias F = EcoN17DomainTests

    static func replay(_ path:[String], _ limit:Int) async throws -> Data {
        #expect(limit == 2 << 20)
        if path == ["submissions","CIK0000320193.json"] { return try F.submissions() }
        #expect(Array(path.dropLast()) == ["api","xbrl","companyconcept","CIK0000320193","us-gaap"])
        let metric = try #require(F.metrics.first { $0.tag + ".json" == path.last })
        return try F.concept(metric)
    }

    @Test func hostProjectionAndWidget() async throws {
        let compare = SECClient(operation:"compare", input:["cik":"320193"],get:Self.replay)
        let result = try await compare.run()
        #expect(result["facts"]?.arrayValue?.count == 15)
        let first = try #require(result["facts"]?.arrayValue?.first)
        #expect(first["value"] == .string("478834000000"))
        #expect(first["year"] == .string("2026"))
        #expect(first["retrieved"] == result["retrieved"])
        #expect(first["url"] == .string("https://www.sec.gov/Archives/edgar/data/320193/000032019326000026/0000320193-26-000026-index.htm"))
        let latest = try await SECClient(operation:"latest",input:["cik":"320193"],get:Self.replay).run()
        #expect(latest["items"]?.arrayValue?.first?["filed"] == .string("2026-11-03"))
        let filing = try await SECClient(operation:"filings",input:["cik":"320193","form":"10-K","through":"2023-12-30"],
                                        get:Self.replay).run()
        #expect(filing["filings"]?.arrayValue?.count == 2)
    }

    @Test func privateSearchAndArchiveValidation() async throws {
        let matches = try await SECClient(operation:"search",input:["query":"same"]) { path, limit in
            #expect(path == ["files","company_tickers.json"])
            #expect(limit == 4 << 20)
            return Data(#"{"0":{"title":"Same","ticker":"ABC","cik_str":1},"1":{"title":"Same","ticker":"ABD","cik_str":2}}"#.utf8)
        }.run()
        #expect(matches["companies"]?.arrayValue?.count == 2)
        let closed = try await SECClient(operation:"compare",input:["cik":"320193"]) { path,_ in
            #expect(path == ["submissions","CIK0000320193.json"])
            let text = """
            {"cik":"320193","name":"A","filings":{"files":[{"name":"CIK0000000002-submissions-001.json"}],
              "recent":{"accessionNumber":[],"filingDate":[],"reportDate":[],"form":[]}}}
            """
            return Data(text.utf8)
        }.run()
        #expect(closed["status"] == .string("invalid"))
        let unknown = try await SECClient(operation:"compare",input:["cik":"320193","metric":"../else"],
                                          get:Self.replay).run()
        #expect(unknown["status"] == .string("invalid"))
    }

    @Test func fairAccessAndStatusRecovery() async throws {
        for invalid in [nil,"","a@example.invalid","a@test.org\r\nHeader:"] {
            #expect(throws: EDGAR.Failure.unidentified) { try SECReadWindow.identity(invalid) }
        }
        for (code,state) in [(401,"restricted"),(403,"restricted"),(429,"rateLimited"),(503,"rateLimited"),
                             (404,"empty"),(500,"unavailable")] {
            let window = SECReadWindow()
            let client = SECClient(operation:"filings",input:["cik":"1"]) { path, limit in
                try await window.read(path:path,limit:limit) {
                    ServiceResponse(status:code,headers:["retry-after":"61"],body:Data())
                }
            }
            let response = try await client.run()
            #expect(response["status"] == .string(state))
            if [401,403,429,503].contains(code) {
                let denied = try await client.run()
                #expect(denied["status"] == .string("rateLimited"))
            }
        }
    }
}

extension EcoN17ServiceTests {
    @Test func historicalOverlapMustNotDuplicateOrEraseRecentRows() async throws {
        let client = SECClient(operation:"filings",input:["cik":"1"]) { path,_ in
            let duplicate = """
            {"form":["10-K"],"filingDate":["2024-03-01"],"reportDate":["2023-12-31"],"accessionNumber":["0000000001-24-000002"]}
            """
            if path == ["submissions","CIK0000000001.json"] {
                return Data("""
                {"cik":1,"name":"Issuer","filings":{"recent":\(duplicate),"files":[
                {"name":"CIK0000000001-submissions-002.json","filingTo":"2010-01-15"},
                {"name":"CIK0000000001-submissions-001.json","filingTo":"2024-03-01"}]}}
                """.utf8)
            }
            if path == ["submissions","CIK0000000001-submissions-001.json"] { return Data(duplicate.utf8) }
            #expect(path == ["submissions","CIK0000000001-submissions-002.json"])
            throw EDGAR.Failure.missing
        }
        let result = try await client.run()
        #expect(result["status"] == .string("partial"))
        #expect(result["filings"]?.arrayValue?.count == 1)
    }
}
