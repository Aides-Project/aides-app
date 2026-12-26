import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN16SeriesTests {
    private func economy(_ code: String, _ short: String) throws -> WDIEconomy {
        try WDIEconomy(.object(["id": .string(code), "iso2Code": .string(short), "name": .string("同名"),
                                "region": .object(["id": .string("EAS")])]))
    }

    @Test func comparisonAlignsByCodeAndYearWithoutImputing() throws {
        let selection = try WDISelection(.object([
            "economies": .array([.string("AUS"), .string("CHN")]),
            "indicators": .array([.string("NY.GDP.PCAP.KD")]), "source": .string("2"),
            "start": .int(2018), "end": .int(2022)
        ]), currentYear: 2024)
        let a = try economy("AUS", "AU"), b = try economy("CHN", "CN")
        let first = WDISeries(economy: a, indicator: .realPerCapita, updated: "2025-12-01",
                              values: [2018: 0, 2019: 3, 2021: 4, 2022: 5])
        let second = WDISeries(economy: b, indicator: .realPerCapita, updated: "2025-12-01",
                               values: [2018: 11, 2021: 12])
        let result = try WDISeries.comparison([first, second], selection: selection, retrieved: .distantPast)
        let rows = try #require(result["items"]?.arrayValue)
        #expect(rows.count == 10)
        #expect(rows[0]["value"] == .number(0))
        #expect(rows[2]["yoy"] == nil)
        #expect(rows[4]["value"] == nil)
        #expect(rows[6]["yoy"] == nil)
        #expect(rows[8]["yoy"] == .number(25))
        #expect(rows[9]["economy"] == .string("CHN"))
        #expect(result["common"] == .string("2018, 2021"))
        #expect(result["url"] == .string("https://data.worldbank.org/indicator/NY.GDP.PCAP.KD?locations=AU-CN"))
        let empty = WDISeries(economy: b, indicator: .realPerCapita, updated: "2025-12-01", values: [:])
        let missing = try WDISeries.comparison([first, empty], selection: selection, retrieved: .now)
        #expect(missing["common"] == .string("—"))
        #expect(missing["coverage"]?.stringValue?.contains("CHN NY.GDP.PCAP.KD —") == true)
        let revised = WDISeries(economy: b, indicator: .realPerCapita, updated: "2025-12-02", values: [2021: 200])
        #expect(throws: ComponentAdapterError.conflict) {
            try WDISeries.comparison([first, revised], selection: selection, retrieved: .now)
        }
    }

    @Test func growthRateChangesArePercentagePointsAndUnitsAreDistinct() throws {
        let series = try WDISeries(economy: economy("AUS", "AU"), indicator: .growth,
                                   updated: "2025-12-01", values: [2020: 0, 2021: -2, 2022: 1])
        #expect(series.row(2021)["points"] == .number(-2))
        #expect(series.row(2022)["points"] == .number(3))
        #expect(series.row(2022)["yoy"] == nil)
        #expect(Set(WDIIndicator.allCases.map(\.unit)).count == 6)
    }
}
