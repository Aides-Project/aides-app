import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN03cPubMedTests {
    private static let contact = "research@fixture.edu"
    private static let input = CJ.object(["query": .string("sleep[Title] AND 2025[dp]"), "offset": .string("5")])
    private static let page = #"{"esearchresult":{"count":"13","retstart":"5","retmax":"5","idlist":["54","53","52","51","50"]}}"#
    private static let batch = """
    {"result":{"uids":["52","53","54","51","50"],
      "54":{"uid":"54","title":"Sample title","authors":[{"name":"Lee Q"},{"name":"Bao Y"}],
        "pubdate":"2025 Jan","fulljournalname":"Example Journal","pubtype":["Retracted Publication"],
        "articleids":[{"idtype":"doi","value":"10.1234/SLEEP.9"}],"abstract":"private",
        "url":"https://bad.invalid/","daterevised":"2026 Jan"},
      "53":{"uid":"53","title":"Notice","pubtype":["Retraction of Publication"]},
      "52":{"uid":"52","title":"Study","articleids":[{"idtype":"doi","value":"10.1234/../../bad"}]},
      "51":{"uid":"51","title":"Other"},
      "50":{"uid":"50","error":"suppressed"}}}
    """
    private static func json(_ body: String, status: Int = 200) -> ServiceResponse {
        ServiceResponse(status: status, headers: ["content-type":"application/json; charset=utf-8"], body: Data(body.utf8))
    }

    @Test func batchOrderSourceLinksRightsAndGaps() async throws {
        let client = PubMed(contact: Self.contact) { path, query, limit in
            let values = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
            var expected = ["tool":"AidesResearch", "email":Self.contact, "db":"pubmed", "retmode":"json"]
            if path == "esearch.fcgi" {
                expected["term"] = "sleep[Title] AND 2025[dp]"
                expected["retstart"] = "5"
                expected["retmax"] = "5"
                expected["sort"] = "relevance"
                #expect(values == expected)
                #expect(limit == 128 << 10)
                return Self.json(Self.page)
            }
            #expect(path == "esummary.fcgi")
            expected["id"] = "54,53,52,51,50"
            #expect(values == expected)
            #expect(limit == 1 << 20)
            return Self.json(Self.batch)
        }
        let result = try await client.search(Self.input)
        #expect(result["status"] == .string("partial"))
        #expect(result["total"] == .string("13"))
        #expect(result["next"] == .string("10"))
        #expect(result["missing"] == .string("50"))
        let papers = try #require(result["papers"]?.arrayValue)
        #expect(papers.compactMap { $0["id"]?.stringValue } == ["54","53","52","51"])
        let first = try #require(papers.first)
        #expect(first["retracted"] == .bool(true))
        #expect(papers[1]["retracted"] == nil)
        #expect(papers[2]["doi"] == nil)
        #expect(first["published"] == .string("2025 Jan"))
        #expect(first["updated"] == .string("2026 Jan"))
        #expect(first["article"] == .string("https://doi.org/10.1234/sleep.9"))
        #expect(first["url"] == .string("https://pubmed.ncbi.nlm.nih.gov/54/"))
        #expect(first["citation"]?.stringValue?.contains("Lee Q, Bao Y") == true)
        let text = try #require(first["record"]?.stringValue)
        let record = try ComponentJSONDocument.decode(Data(text.utf8), path:"comparison")
        let fields = try #require(record.objectValue)
        #expect(Set(fields.keys) == ["provider","id","title","url","journal","authors","retracted","published","doi"])
        #expect(record["doi"] == .string("10.1234/sleep.9"))
        let encoded = String(decoding: try JSONEncoder.sortedComponent(result), as: UTF8.self)
        #expect(!encoded.contains("private"))
        #expect(!encoded.contains("bad.invalid"))
        let compact = try await client.search(Self.input, compact:true)
        let item = try #require(compact["papers"]?.arrayValue?.first)
        #expect(item["record"] == nil && item["citation"] == nil)
        #expect(item["id"] == .string("54"))
    }

    @Test func setupAndScopeBeforeNetwork() async throws {
        for contact in [nil,"","fake@example.com","bad@local.invalid","a@b.com&api_key=bad"] {
            let client = PubMed(contact:contact) { _,_,_ in Issue.record("Unexpected request"); throw CancellationError() }
            let result = try await client.search(Self.input)
            #expect(result["status"] == .string("contactRequired"))
        }
        let client = PubMed(contact:Self.contact) { _,_,_ in Issue.record("Unexpected request"); throw CancellationError() }
        let bad: [CJ] = [.object(["query":.string("  ")]), .object(["query":.string("a\nb")]),
                         .object(["query":.string("a"), "offset":.string("10000")]),
                         .object(["query":.string("a"), "offset":.number(1)]),
                         .object(["query":.string("a"), "api_key":.string("bad")])]
        for input in bad {
            await #expect(throws: ComponentAdapterError.invalid) { try await client.search(input) }
        }
    }

    @Test func emptyPageAndFinalWindow() async throws {
        let empty = PubMed(contact:Self.contact) { path,_,_ in
            #expect(path == "esearch.fcgi")
            return Self.json(#"{"esearchresult":{"retstart":"5","count":"5","idlist":[]}}"#)
        }
        let result = try await empty.search(Self.input)
        #expect(result["status"] == .string("empty") && result["next"] == nil)
        let last = PubMed(contact:Self.contact) { path,query,_ in
            if path == "esearch.fcgi" {
                #expect(query.contains(URLQueryItem(name:"retmax",value:"1")))
                return Self.json(#"{"esearchresult":{"retstart":"9999","count":"11300","idlist":["4"]}}"#)
            }
            return Self.json(#"{"result":{"uids":["4"],"4":{"uid":"4","title":"Study"}}}"#)
        }
        let window = try await last.search(.object(["query":.string("sleep"), "offset":.string("9999")]))
        #expect(window["status"] == .string("partial") && window["next"] == nil)
    }

    @Test func rejectAmbiguousAndUnexpectedIdentities() async throws {
        for body in [#"{"result":{"uids":["54","54"]}}"#, #"{"result":{"uids":["99"]}}"#,
                     #"{"result":{"uids":["54"],"54":{"uid":"9","title":"wrong"}}}"#,
                     #"{"result":{"uids":[],"uids":[]}}"#, "not JSON"] {
            let client = PubMed(contact:Self.contact) { path,_,_ in
                Self.json(path == "esearch.fcgi" ? Self.page : body)
            }
            await #expect(throws: ComponentAdapterError.invalid) { try await client.search(Self.input) }
        }
        for ids in [#"["54","54"]"#, #"["5,4"]"#, #"[42]"#, #"["1&api_key=bad"]"#] {
            let client = PubMed(contact:Self.contact) { path,_,_ in
                #expect(path == "esearch.fcgi")
                return Self.json(#"{"esearchresult":{"retstart":"5","count":"7","idlist":\#(ids)}}"#)
            }
            await #expect(throws: ComponentAdapterError.invalid) { try await client.search(Self.input) }
        }
    }

    @Test func interruptedSummaryCannotAdvanceOrSilentlyFallback() async throws {
        for status in [401,403,429,500,503] {
            let client = PubMed(contact:Self.contact) { path,_,_ in
                path == "esearch.fcgi" ? Self.json(Self.page) : Self.json("{}",status:status)
            }
            if status == 401 || status == 403 {
                await #expect(throws: ComponentAdapterError.denied) { try await client.search(Self.input) }
            } else {
                let result = try await client.search(Self.input)
                #expect(result["next"] == nil && result["papers"] == .array([]))
                #expect(result["status"] == .string(status == 500 ? "unavailable" : "rateLimited"))
            }
        }
        for problem in [ServiceTransportError.connection, .timeout] {
            let client = PubMed(contact:Self.contact) { _,_,_ in throw problem }
            let result = try await client.search(Self.input)
            #expect(result["status"] == .string("unavailable"))
        }
        let cancelled = PubMed(contact:Self.contact) { _,_,_ in throw CancellationError() }
        await #expect(throws: CancellationError.self) { try await cancelled.search(Self.input) }
    }
}
