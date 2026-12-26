import AidesCore
import Foundation
import Testing

struct EcoCSVReportTests {
    private func report(_ source: ComparisonReport.Source, _ json: String) throws -> ComparisonReport {
        let result = try JSONDecoder().decode(ComponentJSON.self, from: Data(json.utf8))
        return try #require(ComparisonReport(source: source, result: result))
    }

    @Test func yearAlignmentDoesNotInventRowsOrZeros() throws {
        let data = try report(.worldbank, #"""
        {"source":"World Bank","updated":"2025-09-14","retrieved":"2025-09-24T12:00:01Z",
         "attribution":"WDI, \"sample\"","license":"CC BY","url":"https://data.worldbank.org/indicator/GDP?locations=AU-CN",
         "items":[{"economy":"AUS","indicator":"GDP","year":2024,"value":21000000000000,"unit":"USD","points":0.01},
                  {"economy":"CHN","indicator":"GDP","year":2022,"value":0,"unit":"USD"},
                  {"economy":"AUS","indicator":"GDP","year":2022,"unit":"USD","value":-12.4,"yoy":-2},
                  {"economy":"CHN","indicator":"GDP","year":2024,"unit":"USD"},
                  {"economy":"CHN","indicator":"GDP","year":2024,"unit":"CNY","value":2},
                  {"economy":"AUS","indicator":"OTHER","year":2024,"unit":"USD","value":3}]}
        """#)
        let trends = data.trends(yearLabel: "年", valueLabel: "值")
        try #require(trends.count == 3)
        #expect(trends[0].indices == [2, 1, nil, nil, 0, 3])
        #expect(trends[0].chart.unit == "×10^3 USD")
        #expect(trends[0].chart.points.map(\.y) == [-0.0124, 0, nil, nil, 21000000000, nil])
        #expect(data.indicatorLinks.first?.absoluteString == "https://data.worldbank.org/indicator/GDP?locations=AU-CN")
        let csv = String(decoding: try #require(data.csv()), as: UTF8.self)
        let lines = csv.components(separatedBy: "\r\n")
        try #require(lines.count == 8)
        #expect(lines[1].hasPrefix(#"2024,"AUS","GDP",21000000000000,"USD",,0.01,"World Bank","2025-09-14","2025-09-24T12:00:01Z""#))
        #expect(lines[1].contains(#""CC BY","WDI, ""sample""""#))
        #expect(lines[2].contains(#""GDP",0,"USD""#))
        #expect(lines[3].contains(#""GDP",-12.4,"USD",-2,"#))
        #expect(lines[4].contains(#""GDP",,"USD""#))
    }

    @Test func exactFilingDecimalAndTrustedLinks() throws {
        let data = try report(.sec, #"""
        {"facts":[{"year":"2023","metric":"income","value":"-120003456789123.4567890","unit":"USD",
        "name":"=DANGEROUS(\"text\")","cik":"0000320193","accession":"0000320193-23-000106",
        "url":"https://www.sec.gov/Archives/edgar/data/320193/000032019323000106/0000320193-23-000106-index.htm"}]}
        """#)
        let csv = String(decoding: try #require(data.csv()), as: UTF8.self)
        #expect(csv.contains(#""2023","income",-120003456789123.4567890,"USD","0000320193","[text] =DANGEROUS(""text"")""#))
        let link = try #require(ComparisonReport.filing(data.rows[0]))
        #expect(link.host == "www.sec.gov")
        var fields = try #require(data.rows[0].objectValue)
        for suffix in ["/../", "?x=1", "#hello", "@example.com"] {
            fields["url"] = .string(link.absoluteString + suffix)
            #expect(ComparisonReport.filing(.object(fields)) == nil)
        }
        fields["url"] = .string(link.absoluteString)
        fields["cik"] = .string("0000000001")
        #expect(ComparisonReport.filing(.object(fields)) == nil)
    }

    @Test func unverifiedFiscalYearStaysInCSVAndDoesNotSuppressOtherPeriods() throws {
        let data = try report(.sec, #"""
        {"facts":[{"year":"","metric":"income","cik":"1","unit":"","status":"unverifiedFY"},
                  {"year":"2021","metric":"income","cik":"1","unit":"","status":"missing"},
                  {"year":"2022","metric":"income","cik":"1","unit":"USD","value":"0","kind":"duration"}]}
        """#)
        let trends = data.trends(yearLabel: "Year", valueLabel: "Value")
        #expect(trends.first?.indices == [1, 2])
        #expect(trends.first?.chart.points.map(\.y) == [nil, 0])
        let csv = String(decoding: try #require(data.csv()), as: UTF8.self)
        #expect(csv.contains("unverifiedFY"))
        #expect(csv.contains("duration"))
    }

    @Test func malformedRowsDoNotBecomeChartPointsOrExecutableCells() throws {
        for text in ["+42", "-3+2", "@x", "＝x", "  \u{FEFF}＋x", "\tcmd", "\r\n=x", "'=x", "－x", "＠x"] {
            let row = ComponentJSON.object(["name": .string(text), "value": .string(text)])
            let report = try #require(ComparisonReport(source: .sec, result: .object(["facts": .array([row])])))
            let csv = String(decoding: try #require(report.csv()), as: UTF8.self)
            #expect(csv.components(separatedBy: "[text] " + text).count == 3)
            #expect(report.trends(yearLabel: "Year", valueLabel: "Value").isEmpty)
        }
        for row in [ComponentJSON.object(["name": .string("a\0b")]), .object(["unit": .object([:])])] {
            let report = try #require(ComparisonReport(source: .sec, result: .object(["facts": .array([row])])))
            #expect(report.csv() == nil)
        }
        #expect(ComparisonReport(source: .sec, result: .object(["facts": .array([])])) == nil)
    }
}
