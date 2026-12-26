import Foundation
import Testing
@testable import AidesServer

struct EcoN17DomainTests {
    typealias SEC = EDGAR
    // Apple 10-K consolidated statements of operations, USD millions.
    // Cross-check 2026 accession 0000320193-26-000026 and 2024 0000320193-24-000123.
    static let sample = [
        (2022, "2021-09-26", "2022-09-24", "2022-10-28", "0000320193-22-000108", [394328,99803,26251]),
        (2023, "2022-09-25", "2023-09-30", "2023-11-03", "0000320193-23-000106", [383285,96995,29915]),
        (2024, "2023-10-01", "2024-09-28", "2024-11-01", "0000320193-24-000123", [391035,93736,31370]),
        (2025, "2024-09-29", "2025-09-27", "2025-10-31", "0000320193-25-000079", [416161,112010,34550]),
        (2026, "2025-09-28", "2026-09-26", "2026-11-03", "0000320193-26-000026", [478834,132175,45765])
    ]
    static let metrics: [EDGARMetric] = [.revenue,.income,.research]
    static let id = "0000320193"
    static func submissions() throws -> Data {
        let recent = ["form": Array(repeating: "10-K", count: sample.count),
                      "accessionNumber": sample.map(\.4), "filingDate": sample.map(\.3), "reportDate": sample.map(\.2)]
        return try JSONSerialization.data(withJSONObject: ["cik": id,"name":"Apple Inc.",
            "filings":["recent":recent,"files":[]] as [String:Any]] as [String:Any])
    }
    static func concept(_ metric: EDGARMetric) throws -> Data {
        let i = try #require(metrics.firstIndex(of: metric))
        let rows: [[String:Any]] = sample.map {
            ["fy":$0.0,"fp":"FY","start":$0.1,"end":$0.2,"filed":$0.3,"accn":$0.4,"form":"10-K","val":$0.5[i]*1_000_000]
        }
        return try JSONSerialization.data(withJSONObject:["cik":320193,"taxonomy":"us-gaap","tag":metric.tag,"units":["USD":rows]])
    }

    @Test func fiveAnnualPeriodsAndFifteenTraceableValues() throws {
        let filings = try SEC.catalog(Self.submissions(), id:Self.id).rows
        let facts = try Self.metrics.flatMap { try SEC.facts(Self.concept($0), id:Self.id, metric:$0) }
        let result = SEC.compare(filings, facts:facts + facts, metrics:Self.metrics, through:nil, original:false)
        #expect(result.count == 15)
        for row in Self.sample {
            for (i, metric) in Self.metrics.enumerated() {
                let cell = try #require(result.first { $0.year == row.0 && $0.metric == metric })
                let fact = try #require(cell.fact)
                #expect(fact.value == String(row.5[i] * 1_000_000))
                #expect(fact.span == (row.0 == 2023 ? 371 : 364))
                #expect(fact.url.hasSuffix("/\(row.4)-index.htm"))
                #expect(fact.unit == "USD")
            }
        }
    }

    @Test func alternateCurrenciesQuarterCumulativeAndRevisions() throws {
        let report = SEC.Filing(form:"10-K",filed:"2024-03-01",period:"2024-01-06",accession:"0000000001-24-000001",url:"")
        func fact(_ value: Int, _ currency: String, _ start: String, _ form: String = "10-K",
                  _ filed: String = "2024-03-01", _ accession: String? = nil) throws -> SEC.Fact {
            let raw = """
            {"cik":1,"taxonomy":"us-gaap","tag":"NetIncomeLoss","units":{"\(currency)":[
              {"val":\(value),"form":"\(form)","filed":"\(filed)","start":"\(start)","end":"2024-01-06",
               "accn":"\(accession ?? report.accession)","fy":2023,"fp":"FY"}]}}
            """
            return try #require(try SEC.facts(Data(raw.utf8),id:"0000000001",metric:.income).first)
        }
        let first = try fact(10,"USD","2023-01-01")
        let amended = try fact(-2,"USD","2023-01-01","10-K/A","2025-10-31","0000000001-25-000003")
        let eur = try fact(12,"EUR","2023-01-01")
        let quarter = try fact(6,"USD","2023-10-01")
        let cumulative = try fact(9,"USD","2023-04-01")
        #expect(quarter.kind == "quarter")
        #expect(cumulative.kind == "cumulative")
        func cells(_ rows:[SEC.Fact], _ original:Bool = false) -> [SEC.Cell] {
            SEC.compare([report], facts:rows, metrics:[.income,.research], through:2023, original:original)
        }
        let rows = [first,amended,eur,quarter,cumulative]
        #expect(cells(rows).first?.year == 2023)
        #expect(cells(rows).first?.fact?.value == "-2")
        #expect(cells(rows).first?.status == "changed")
        #expect(cells(rows,true).first?.fact == first)
        #expect(cells(rows).last?.status == "missing")
        #expect(cells([eur]).first?.status == "unitMismatch")
        #expect(cells([quarter,cumulative]).first?.fact == nil)
        let conflicting = try fact(42,"USD","2023-01-01")
        #expect(cells([first,conflicting]).first?.status == "ambiguous")
    }

    @Test func hostileDataAndTruncation() throws {
        let data = Data(#"{"0":{"title":"=CMD()","ticker":"ABC","cik_str":1},"1":{"title":"=CMD()","ticker":"ABD","cik_str":2}}"#.utf8)
        let matches = try SEC.issuers(data)
        #expect(matches.map(\.cik) == ["0000000001","0000000002"])
        #expect(matches.allSatisfy { $0.name == "—" })
        #expect(SEC.label("https://evil.invalid/") == "—")
        #expect(throws: SEC.Failure.invalid) { try SEC.issuers(data.dropLast()) }
        #expect(throws: SEC.Failure.invalid) { try SEC.index("0000000001","../../evil") }
        #expect(throws: SEC.Failure.invalid) { try SEC.cik("12/other") }
        #expect(throws: SEC.Failure.invalid) { try SEC.date("2023-02-29") }
        #expect(throws: SEC.Failure.limit) { try SEC.issuers(Data(count:(4 << 20)+1)) }
        #expect(throws: SEC.Failure.invalid) { try SEC.facts(Self.concept(.revenue), id:Self.id, metric:.income) }
        #expect(throws: SEC.Failure.invalid) { try SEC.catalog(Self.submissions(),id:"0000000001") }
    }
}

extension EcoN17DomainTests {
    @Test func instantAssetsRemainDistinctFromDurationAndZero() throws {
        let data = Data("""
        {"cik":"0000000001","taxonomy":"us-gaap","tag":"Assets","units":{"USD":[
        {"val":0,"fy":2023,"fp":"FY","form":"10-K","end":"2023-12-31","filed":"2024-03-01","accn":"0000000001-24-000002"},
        {"val":1,"fy":2023,"fp":"FY","form":"10-K","start":"2023-01-01","end":"2023-12-31","filed":"2024-03-01","accn":"0000000001-24-000002"}]}}
        """.utf8)
        let facts = try SEC.facts(data,id:"0000000001",metric:.assets)
        #expect(facts.count == 1)
        #expect(facts.first?.kind == "instant")
        #expect(facts.first?.value == "0")
        #expect(facts.first?.annual == true)
    }
}
