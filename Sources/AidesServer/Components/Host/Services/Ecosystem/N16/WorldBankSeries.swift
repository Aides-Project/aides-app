import AidesCore
import Foundation

/// A reviewed WDI subset. The provider often returns an empty unit, so the
/// identifier, title, definition and base year are checked together on reads.
enum WDIIndicator: String, CaseIterable, Sendable {
    case realPerCapita = "NY.GDP.PCAP.KD"
    case currentPerCapita = "NY.GDP.PCAP.CD"
    case pppPerCapita = "NY.GDP.PCAP.PP.KD"
    case real = "NY.GDP.MKTP.KD"
    case current = "NY.GDP.MKTP.CD"
    case growth = "NY.GDP.MKTP.KD.ZG"

    var title: String {
        switch self {
        case .realPerCapita: "GDP per capita (constant 2015 US$)"
        case .currentPerCapita: "GDP per capita (current US$)"
        case .pppPerCapita: "GDP per capita, PPP (constant 2021 international $)"
        case .real: "GDP (constant 2015 US$)"
        case .current: "GDP (current US$)"
        case .growth: "GDP growth (annual %)"
        }
    }

    var explanation: String {
        switch self {
        case .realPerCapita: "Real output per person / 实际人均国内生产总值（2015 年不变美元）"
        case .currentPerCapita: "Nominal output per person / 名义人均国内生产总值（现价美元）"
        case .pppPerCapita: "Price-level adjusted output per person / 人均国内生产总值（购买力平价，2021 年不变国际元）"
        case .real: "Real output / 实际国内生产总值（2015 年不变美元）"
        case .current: "Nominal output / 名义国内生产总值（现价美元）"
        case .growth: "Annual change in real output / 实际国内生产总值年度增速（2015 年基期）"
        }
    }

    var unit: String {
        switch self {
        case .realPerCapita: "2015 USD/person"
        case .currentPerCapita: "current USD/person"
        case .pppPerCapita: "2021 intl$/person (PPP)"
        case .real: "2015 USD"
        case .current: "current USD"
        case .growth: "%"
        }
    }

    func validate(_ metadata: CJ) throws {
        guard metadata["id"] == .string(rawValue), metadata["source"]?["id"] == .string("2"),
              metadata["source"]?["value"] == .string("World Development Indicators"),
              metadata["name"] == .string(title), metadata["unit"] == .string(""),
              let note = metadata["sourceNote"]?.stringValue?.lowercased(),
              note.contains("gross domestic product"),
              note.contains("per capita") == rawValue.contains(".PCAP."),
              let org = metadata["sourceOrganization"]?.stringValue, org.contains("World Bank"),
              org.contains("OECD") else { throw ComponentAdapterError.conflict }
        let terms: [String] = switch self {
        case .growth: ["percentage change", "previous year", "2015"]
        case .current, .currentPerCapita: ["current prices", "united states dollars"]
        case .pppPerCapita: ["purchasing power", "constant", "2021", "international dollars"]
        case .real, .realPerCapita: ["constant prices", "2015", "united states dollars"]
        }
        guard terms.allSatisfy({ note.contains($0) }) else { throw ComponentAdapterError.conflict }
    }
}

struct WDIEconomy: Sendable {
    let code: String
    let short: String
    let name: String
    let aggregate: Bool

    init(_ row: CJ) throws {
        guard let code = row["id"]?.stringValue, code.wholeMatch(of: /[A-Z]{3}/) != nil,
              let short = row["iso2Code"]?.stringValue, short.wholeMatch(of: /[A-Z0-9]{2}/) != nil,
              let name = row["name"]?.stringValue, !name.isEmpty, name.utf8.count <= 128,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let region = row["region"]?["id"]?.stringValue,
              region.wholeMatch(of: /[A-Z]{2,3}/) != nil else { throw ComponentAdapterError.failed }
        self.code = code
        self.short = short
        self.name = name
        aggregate = region == "NA"
    }

    var label: String {
        if aggregate { return ServiceRowText.qualified(name, by: code) + " [Aggregate / 汇总]" }
        let local = Locale(identifier: "zh-Hans").localizedString(forRegionCode: short)
        let title = local.flatMap { $0 == name ? nil : name + " / " + $0 } ?? name
        return ServiceRowText.qualified(title, by: code)
    }
}

struct WDISelection: Sendable {
    let economies: [String]
    let indicators: [WDIIndicator]
    let years: ClosedRange<Int>
    let includeAggregates: Bool

    init(_ input: CJ, currentYear: Int) throws {
        func identifiers(_ key: String) throws -> [String] {
            guard let array = input[key]?.arrayValue, (1...3).contains(array.count) else {
                throw ComponentAdapterError.invalid
            }
            let values = array.compactMap(\.stringValue)
            guard Set(values).count == array.count else { throw ComponentAdapterError.invalid }
            return values
        }
        let countries = try identifiers("economies")
        let measures = try identifiers("indicators")
        guard input["source"] == .string("2"),
              countries.allSatisfy({ $0.wholeMatch(of: /[A-Z]{3}/) != nil }),
              countries.count == 1 || measures.count == 1,
              let start = input["start"]?.intValue, let end = input["end"]?.intValue,
              start >= 1960, start <= end, end <= currentYear,
              end - start < 90 / (countries.count * measures.count),
              let allow = (input["includeAggregates"] ?? .bool(false)).boolValue
        else { throw ComponentAdapterError.invalid }
        economies = countries
        indicators = try measures.map {
            guard let value = WDIIndicator(rawValue: $0) else { throw ComponentAdapterError.denied }
            return value
        }
        years = start...end
        includeAggregates = allow
    }
}

struct WDISeries: Sendable {
    let economy: WDIEconomy
    let indicator: WDIIndicator
    let updated: String
    let values: [Int: Double]

    func row(_ year: Int) -> CJ {
        var item: [String: CJ] = ["year": .int(year), "indicator": .string(indicator.rawValue),
                                  "unit": .string(indicator.unit), "economy": .string(economy.code)]
        if let value = values[year] {
            item["value"] = .number(value)
            if let previous = values[year - 1] {
                if indicator == .growth {
                    item["points"] = .number(value - previous)
                } else if previous != 0 {
                    let change = (value - previous) / previous * 100
                    if change.isFinite { item["yoy"] = .number(change) }
                }
            }
        }
        return .object(item)
    }

    var coverage: String {
        let available = values.keys.sorted()
        let id = "\(economy.code) \(indicator.rawValue)"
        guard let first = available.first, let last = available.last, let value = values[last] else {
            return id + " —"
        }
        return ServiceRowText.details(["\(id) \(first)–\(last) (n=\(available.count))",
                                       "\(last) = \(value) \(indicator.unit)"])
    }

    static func comparison(_ series: [Self], selection: WDISelection, retrieved: Date) throws -> CJ {
        guard let first = series.first, series.allSatisfy({ $0.updated == first.updated }) else {
            // A revision during a comparison invalidates the whole read.
            throw ComponentAdapterError.conflict
        }
        let years = selection.years
        let shared = years.filter { year in series.allSatisfy { $0.values[year] != nil } }
        let common = shared.map(String.init).joined(separator: ", ")
        let items = years.flatMap { year in series.map { $0.row(year) } }
        let locations = series.filter { $0.indicator == first.indicator }.map(\.economy.short).joined(separator: "-")
        let urls = selection.indicators.map { "https://data.worldbank.org/indicator/\($0.rawValue)?locations=\(locations)" }
        let definitions = selection.indicators.map {
            ServiceRowText.details([ServiceRowText.qualified($0.title, by: $0.rawValue), $0.explanation])
        }
        var credit = "National statistical organizations and central banks, OECD, World Bank"
        if selection.indicators.contains(.pppPerCapita) { credit += ", ICP, Eurostat, IMF" }
        let groups = series.filter(\.economy.aggregate).map(\.economy.code)
        let source = ServiceRowText.details([
            "World Bank, World Development Indicators (2)", "Annual / 年度",
            groups.isEmpty ? "" : "Aggregate / 汇总 " + Set(groups).sorted().joined(separator: ", ")
        ])
        return .object([
            "items": .array(items), "updated": .string(first.updated), "retrieved": .string(retrieved.ISO8601Format()),
            "source": .string(source), "url": .string(urls.joined(separator: "\n")),
            "license": .string("CC BY 4.0 https://creativecommons.org/licenses/by/4.0/"),
            "attribution": .string(credit + "\nAides: year alignment, YoY (%) and point changes / 年度对齐、同比与百分点变化"),
            "coverage": .string(series.map(\.coverage).joined(separator: "\n\n")),
            "common": .string(common.isEmpty ? "—" : common),
            "definitions": .string(definitions.joined(separator: "\n\n"))
        ])
    }
}
