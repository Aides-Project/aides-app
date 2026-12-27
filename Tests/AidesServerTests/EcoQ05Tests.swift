#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Optional, read-only public-data replays. The test directory holds World Bank
/// snapshots, reconstructed SEC response envelopes and disposable report output.
/// No SEC contact, account or network transport is consulted.
struct EcoQ05Tests {
    private static let environment = ProcessInfo.processInfo.environment
    private static let enabled = environment["AIDES_TEST_Q05"] != nil
    private static func tape(_ file: String) throws -> Data {
        let dir = try #require(environment["AIDES_TEST_Q05"])
        return try Data(contentsOf: URL(filePath: dir).appending(path: file))
    }

    private static func store(_ file: String, _ data: Data) throws {
        let dir = try #require(environment["AIDES_TEST_Q05"])
        try data.write(to: URL(filePath: dir).appending(path: file), options: .atomic)
    }

    private static func archive(_ name: String) throws -> (ComponentManifest, [String: CJ]) {
        let root = try #require(environment["AIDES_TEST_Q05_PACKS"])
        let data = try Data(contentsOf: URL(filePath: root).appending(path: name + "-1.0.0.zip"))
        let batch = try ComponentArchive.unpack(data)
        return try PackageContract(files: batch.files).validate()
    }

    private static func report(_ operation: CJ, result: CJ, name: String, count: Int) throws {
        let source = try #require(ComparisonReport.Source(operation: operation))
        let report = try #require(ComparisonReport(source: source, result: result))
        let projection = try AgentProjection.localResult(result)
        #expect(projection == result)
        #expect(report.rows.count == count)
        let charts = report.trends(yearLabel: "Year", valueLabel: "Value")
        let trend = try #require(charts.first)
        #expect(charts.count == 1)
        #expect(trend.chart.points.count == count)
        #expect(trend.indices.compactMap { $0 }.sorted() == Array(0..<count))
        try store(name + "-agent.json", JSONEncoder.sortedComponent(projection))
        try store(name + "-chart.json", JSONEncoder().encode(trend.chart))
        try store(name + "-indices.json", JSONEncoder().encode(trend.indices))
        try store(name + ".csv", #require(report.csv()))
        if source == .sec {
            for row in report.rows where row["value"] != nil {
                let filing = try #require(ComparisonReport.filing(row))
                #expect(row["url"] == .string(filing.absoluteString))
            }
        } else {
            #expect(report.indicatorLinks.count == 1)
        }
    }

    @Test(.enabled(if: enabled))
    func publicWDIReportAndChatCard() async throws {
        let (manifest, definitions) = try Self.archive("economics")
        let entry = try manifest.fixtureConnectorPath("worldbank")
        let operations = try #require(definitions[entry]?["operations"]?.arrayValue)
        let cards = try #require(definitions["views/series.json"]?["chat"]?.arrayValue)
        let api = WorldBankAPI { path, query in
            let file: String
            if path == ["country"] { file = "countries.json" }
            else if path == ["indicator","NY.GDP.PCAP.KD"] { file = "../N16/indicator.json" }
            else {
                guard path.count == 4, ["AUS","CHN","USA"].contains(path[1]),
                      path == ["country",path[1],"indicator","NY.GDP.PCAP.KD"],
                      query.contains(.init(name: "date", value: "2005:2024"))
                else { throw ComponentAdapterError.invalid }
                file = "../N16/" + path[1] + ".json"
            }
            return ServiceResponse(status: 200, headers: [:], body: try Self.tape(file))
        }
        for id in ["compare", "trend"] {
            let op = try #require(operations.first { $0["id"] == .string(id) })
            let card = try #require(cards.first { $0["operation"] == .string(id) })
            let fields = try #require(card["fields"]?.strings)
            let schema = try #require(op["output"])
            let countries = id == "compare" ? ["AUS","CHN","USA"] : ["AUS"]
            let input: CJ = .object(["source": .string("2"), "start": .int(2005), "end": .int(2024),
                "economies": .array(countries.map(CJ.string)), "indicators": .array([.string("NY.GDP.PCAP.KD")])])
            let result = try await api.execute(id, input)
            let view = try ChatCardProjection(result, fields: fields, schema: schema, execution: op["execution"])
            try Self.store(id + "-card.json", JSONEncoder.sortedComponent(.array(view.rows.map(CJ.object))))
            if id == "compare" {
                try Self.report(op, result: result, name: "wdi", count: 60)
                #expect(view.partial || view.rows.count >= 60)
            } else {
                #expect(!view.partial)
                #expect(view.rows.filter { $0["items.value"] != nil }.count == 20)
            }
            for key in ["source","license","updated","retrieved","url","attribution"] {
                #expect(view.rows.contains { $0[key] != nil && $0[key] == result[key] }, "Missing \(id) metadata \(key)")
            }
        }
    }

    @Test(.enabled(if: enabled))
    func annualDisclosuresWithComparativeColumns() async throws {
        let (manifest, definitions) = try Self.archive("company-research")
        let entry = try manifest.fixtureConnectorPath("sec")
        let operations = try #require(definitions[entry]?["operations"]?.arrayValue)
        let op = try #require(operations.first { $0["id"] == .string("compare") })
        for basis in ["original","latest"] {
            let client = SECClient(operation: "compare", input: ["cik":"320193", "basis":basis]) { path, limit in
                #expect(limit == 2 << 20)
                if path == ["submissions","CIK0000320193.json"] { return try Self.tape("filings.json") }
                guard Array(path.dropLast()) == ["api","xbrl","companyconcept","CIK0000320193","us-gaap"],
                      let tag = path.last, ["NetIncomeLoss.json","ResearchAndDevelopmentExpense.json",
                        "RevenueFromContractWithCustomerExcludingAssessedTax.json"].contains(tag)
                else { throw ComponentAdapterError.invalid }
                return try Self.tape(tag)
            }
            let result = try await client.run()
            #expect(result["status"] == .string("ok"))
            let data = try JSONEncoder.sortedComponent(result)
            _ = try ContentUse.screen(String(decoding: data, as: UTF8.self), local: true)
            try Self.report(op, result: result, name: basis, count: 15)
            let rows = try #require(result["facts"]?.arrayValue)
            let repeated = rows.filter { $0["status"] == .string("repeated") }.count
            #expect(repeated == (basis == "latest" ? 12 : 0))
        }
    }

    @Test func amendedValueAndMissingConceptRemainDistinctInTheChartAndExport() async throws {
        let client = SECClient(operation: "compare", input: ["cik": "1"]) { path, _ in
            let data: String
            switch path.last {
            case "CIK0000000001.json":
                data = """
                {"cik":"0000000001","name":"=1+1","filings":{"files":[],"recent":{
                "accessionNumber":["0000000001-24-000001","0000000001-24-000002"],
                "form":["10-K","10-K/A"],"filingDate":["2024-03-25","2024-04-01"],
                "reportDate":["2023-12-31","2023-12-31"]}}}
                """
            case "NetIncomeLoss.json":
                data = """
                {"cik":1,"taxonomy":"us-gaap","tag":"NetIncomeLoss","units":{"USD":[
                {"fy":2023,"fp":"FY","start":"2023-01-01","end":"2023-12-31","filed":"2024-03-25",
                 "accn":"0000000001-24-000001","form":"10-K","val":10},
                {"fy":2023,"fp":"FY","start":"2023-01-01","end":"2023-12-31","filed":"2024-04-01",
                 "accn":"0000000001-24-000002","form":"10-K/A","val":-4}]}}
                """
            default: throw EDGAR.Failure.missing
            }
            return Data(data.utf8)
        }
        let raw = try await client.run()
        #expect(raw["status"] == .string("partial"))
        let report = try #require(ComparisonReport(source: .sec, result: raw))
        let rows = report.rows
        #expect(rows.count == 3)
        #expect(rows.filter { $0["status"] == .string("missing") && $0["value"] == nil }.count == 2)
        let revised = try #require(rows.first { $0["status"] == .string("changed") })
        #expect(revised["value"] == .string("-4"))
        #expect(revised["accession"] == .string("0000000001-24-000002"))
        let csv = String(decoding: try #require(report.csv()), as: UTF8.self)
        #expect(!csv.contains("=1+1"))
        #expect(csv.contains(#""income",-4,"USD""#))
        #expect(csv.contains(#""revenue",,"""#))
        let trend = try #require(report.trends(yearLabel: "FY", valueLabel: "USD").first)
        #expect(trend.chart.points.compactMap(\.y) == [-4])
        #expect(trend.chart.points.filter { $0.y == nil }.count == 2)
    }
}
#endif
