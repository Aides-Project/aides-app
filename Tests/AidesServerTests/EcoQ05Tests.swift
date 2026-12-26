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

    private static func archive(_ name: String) throws -> [String: CJ] {
        let root = try #require(environment["AIDES_TEST_Q05_PACKS"])
        let data = try Data(contentsOf: URL(filePath: root).appending(path: name + "-1.0.0.zip"))
        let batch = try ComponentArchive.unpack(data)
        return try PackageContract(files: batch.files).validate().1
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
        let definitions = try Self.archive("economics")
        let operations = try #require(definitions["connector/worldbank.json"]?["operations"]?.arrayValue)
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
        let definitions = try Self.archive("company-research")
        let operations = try #require(definitions["connector/sec.json"]?["operations"]?.arrayValue)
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
}
#endif
