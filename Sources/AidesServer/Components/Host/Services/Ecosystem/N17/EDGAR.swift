import Foundation

/// Only standard entity-level concepts in this registry are comparable.
enum EDGARMetric: String, CaseIterable, Sendable {
    case revenue, income, research, assets

    var tag: String {
        switch self {
        case .revenue: "RevenueFromContractWithCustomerExcludingAssessedTax"
        case .income: "NetIncomeLoss"
        case .research: "ResearchAndDevelopmentExpense"
        case .assets: "Assets"
        }
    }
    var instant: Bool { self == .assets }
}

enum EDGAR {
    enum Failure: Error, Equatable { case invalid, limit, missing, denied, rateLimited, unavailable, unidentified }
    static let reports: Set<String> = ["10-K", "10-K/A", "10-Q", "10-Q/A", "8-K", "8-K/A", "20-F", "20-F/A"]
    static let annual: Set<String> = ["10-K", "20-F"]
    static let calendar = Date.ISO8601FormatStyle().year().month().day()

    static func date(_ text: String) throws -> Date {
        guard text.utf8.count == 10, let date = try? calendar.parse(text),
              calendar.format(date) == text else { throw Failure.invalid }
        return date
    }

    static func cik(_ input: String) throws -> String {
        guard input.wholeMatch(of: /[0-9]{1,10}/) != nil, let n = Int(input), n > 0 else { throw Failure.invalid }
        return String(format: "%010ld", n)
    }

    static func index(_ cik: String, _ accession: String) throws -> String {
        guard try self.cik(cik) == cik, accession.wholeMatch(of: /[0-9]{10}-[0-9]{2}-[0-9]{6}/) != nil else {
            throw Failure.invalid
        }
        let directory = accession.replacingOccurrences(of: "-", with: "")
        return "https://www.sec.gov/Archives/edgar/data/\(cik.drop(while: { $0 == "0" }))/\(directory)/\(accession)-index.htm"
    }

    static func label(_ name: String) -> String {
        let punctuation = CharacterSet(charactersIn: "<>[]{}\\\u{60}")
        let safe = name.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) &&
            !$0.properties.isBidiControl && !punctuation.contains($0)
        }
        let text = String(safe).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 512, let first = text.first, !text.contains("://"), !text.lowercased().contains("www."),
              !text.lowercased().contains("javascript:"), !"=+-@".contains(first) else { return "—" }
        return String(text.prefix(128))
    }

    struct Issuer: Sendable, Equatable {
        let cik, name, ticker: String
    }
    struct Filing: Sendable, Equatable {
        let form, filed, period, accession, url: String
    }
    struct Observation: Decodable, Sendable, Hashable {
        let start: String?
        let end, filed, form, accn: String
        let fy: Int?
        let fp: String?
        let val: Decimal
    }
    struct Fact: Sendable, Hashable {
        let metric: EDGARMetric
        let unit: String
        let data: Observation
        let url: String
        let span: Int
        var value: String { NSDecimalNumber(decimal: data.val).stringValue }
        var annual: Bool {
            data.fp == "FY" && ["10-K","10-K/A","20-F","20-F/A"].contains(data.form) &&
            (metric.instant ? span == 0 : (350...378).contains(span))
        }
        var kind: String {
            switch span {
            case 0: "instant"
            case 77...105: "quarter"
            case 160...295: "cumulative"
            case 350...378: "annual"
            default: "other"
            }
        }
    }
    struct Cell: Sendable {
        let metric: EDGARMetric
        let year: Int?
        let period: String
        let fact: Fact?
        let status: String
    }

    /// FY on a comparative column describes its *filing*, not the period
    /// it displays. Anchor by original accession and exact report date first.
    static func fiscalYear(_ filing: Filing, facts: [Fact]) -> Int? {
        let years = Set(facts.compactMap { fact -> Int? in
            guard fact.data.accn == filing.accession, fact.data.form == filing.form,
                  fact.data.filed == filing.filed, fact.data.end == filing.period else { return nil }
            return fact.data.fy
        })
        return years.count == 1 ? years.first : nil
    }

    static func compare(_ filings: [Filing], facts: [Fact], metrics: [EDGARMetric],
                        through: Int?, original: Bool) -> [Cell] {
        let originals = filings.filter { annual.contains($0.form) && !$0.period.isEmpty }
        let groups = Dictionary(grouping: originals, by: \.period)
        var result = [Cell]()
        for period in groups.keys.sorted(by: >) {
            guard let group = groups[period], let report = group.first else { continue }
            let year = group.count == 1 ? fiscalYear(report, facts: facts) : nil
            if let through, !(through - 4...through).contains(year ?? 0) { continue }
            for metric in metrics {
                var picked: Fact?
                var status = "missing"
                defer { result.append(Cell(metric: metric, year: year, period: period, fact: picked, status: status)) }
                guard let year else { status = "unverifiedFY"; continue }
                let matches = facts.filter {
                    $0.metric == metric && $0.annual && $0.data.end == period &&
                    ($0.data.form == report.form || $0.data.form == report.form + "/A")
                }
                let candidates = matches.filter {
                    $0.data.accn == report.accession && $0.data.filed == report.filed &&
                    $0.data.form == report.form && $0.data.fy == year
                }
                let base = Set(candidates.filter { $0.unit == "USD" })
                guard !base.isEmpty else {
                    if !candidates.isEmpty { status = "unitMismatch" }
                    continue
                }
                guard base.count == 1, let first = base.first else { status = "ambiguous"; continue }
                if original { picked = first; status = "original"; continue }
                let revisions = matches.filter {
                    $0.unit == first.unit && $0.data.start == first.data.start &&
                    $0.data.filed >= first.data.filed && ($0.data.fy ?? 0) >= year
                }
                let last = revisions.map(\.data.filed).max()
                let latest = Set(revisions.filter { $0.data.filed == last })
                guard latest.count == 1, let chosen = latest.first else { status = "ambiguous"; continue }
                picked = chosen
                if chosen == first { status = "original" }
                else { status = chosen.data.val == first.data.val ? "repeated" : "changed" }
            }
            if result.count >= metrics.count * 5 { break }
        }
        return result
    }
}
