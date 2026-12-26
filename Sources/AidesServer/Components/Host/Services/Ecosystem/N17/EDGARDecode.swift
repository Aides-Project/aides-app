import Foundation

extension EDGAR {
    struct Catalog: Sendable {
        let name: String
        let rows: [Filing]
        let archives: [String]
    }
    private struct IssuerKey: Decodable {
        let id: String
        init(from decoder: Decoder) throws {
            let scalar = try decoder.singleValueContainer()
            if let number = try? scalar.decode(Int.self) { id = try EDGAR.cik(String(number)) }
            else { id = try EDGAR.cik(scalar.decode(String.self)) }
        }
    }
    private struct Submissions: Decodable {
        let cik: IssuerKey
        let name: String
        let filings: Reports
        struct Reports: Decodable {
            let recent: Columns
            let files: [File]
        }
        struct File: Decodable { let name: String; let filingTo: String? }
        struct Columns: Decodable {
            let accessionNumber, filingDate, reportDate, form: [String]
        }
    }
    private struct Concept: Decodable {
        let cik: IssuerKey
        let taxonomy, tag: String
        let units: [String: [Observation]]
    }

    // Never buffer a second whole ticker dictionary. Feed one numbered flat
    // object at a time to the decoder and reject an incomplete last record.
    static func issuers(_ data: Data) throws -> [Issuer] {
        struct Ticker: Decodable { let cik_str: Int; let ticker, title: String }
        guard data.count <= 4 << 20 else { throw Failure.limit }
        var rows = [Issuer](), ids = Set<String>(), keys = Set<String>()
        var cursor = data.startIndex
        func peek() -> UInt8? {
            while cursor < data.endIndex && [9,10,13,32].contains(data[cursor]) { cursor += 1 }
            return cursor < data.endIndex ? data[cursor] : nil
        }
        func take(_ ch: UInt8) throws {
            guard peek() == ch else { throw Failure.invalid }
            cursor += 1
        }
        try take(123)
        let decoder = JSONDecoder()
        while peek() != 125 {
            if !keys.isEmpty { try take(44) }
            try take(34)
            let start = cursor
            while cursor < data.endIndex && (48...57).contains(data[cursor]) { cursor += 1 }
            guard (1...6).contains(cursor - start),
                  keys.insert(String(decoding: data[start..<cursor], as: UTF8.self)).inserted else { throw Failure.invalid }
            if keys.count % 100 == 0 { try Task.checkCancellation() }
            guard keys.count <= 25_000 else { throw Failure.limit }
            try take(34)
            try take(58)
            try take(123)
            let record = cursor - 1
            var quoted = false
            while cursor < data.endIndex {
                let ch = data[cursor]
                cursor += 1
                if quoted && ch == 92 { cursor += 1; continue }
                if ch == 34 { quoted.toggle() }
                if !quoted && [123,91].contains(ch) { throw Failure.invalid }
                if !quoted && ch == 125 { break }
            }
            guard cursor <= data.endIndex, cursor - record <= 2048,
                  let row = try? decoder.decode(Ticker.self, from: data[record..<cursor]) else { throw Failure.invalid }
            let id = try cik(String(row.cik_str))
            guard row.ticker.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,31}/) != nil else { continue }
            if ids.insert(id + ":" + row.ticker).inserted {
                rows.append(Issuer(cik: id, name: label(row.title), ticker: row.ticker))
            }
        }
        try take(125)
        guard peek() == nil else { throw Failure.invalid }
        return rows
    }

    // Shape and numeric budgets precede Decodable allocation. Keep the
    // representation decimal end to end, including very large integer USD.
    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        guard data.count <= 2 << 20 else { throw Failure.limit }
        var depth = 0, tokens = 0, digits = 0
        var quoted = false, escaped = false
        for ch in data {
            if escaped { escaped = false; continue }
            if quoted && ch == 92 { escaped = true; continue }
            if ch == 34 { quoted.toggle() }
            if quoted { continue }
            if ch == 123 || ch == 91 { depth += 1 }
            if ch == 125 || ch == 93 { depth -= 1 }
            if ch == 44 || ch == 58 { tokens += 1 }
            if (48...57).contains(ch) { digits += 1 } else if ch != 46 { digits = 0 }
            guard (0...16).contains(depth), tokens < 200_000, digits <= 32 else { throw Failure.limit }
        }
        guard !quoted, depth == 0, let result = try? JSONDecoder().decode(type, from: data) else {
            throw Failure.invalid
        }
        return result
    }

    static func catalog(_ data: Data, id: String) throws -> Catalog {
        let body = try decode(Submissions.self, data)
        guard body.cik.id == id else { throw Failure.invalid }
        var archives = [String:String]()
        for item in body.filings.files {
            guard item.name.hasPrefix("CIK\(id)-"),
                  item.name.wholeMatch(of: /CIK[0-9]{10}-submissions-[0-9]{3}\.json/) != nil,
                  archives[item.name] == nil, archives.count < 999 else { throw Failure.invalid }
            if let dateText = item.filingTo { _ = try date(dateText) }
            archives[item.name] = item.filingTo ?? ""
        }
        return Catalog(name: label(body.name), rows: try rows(body.filings.recent, id: id),
                       archives: archives.keys.sorted { a,b in
                           let x = archives[a] ?? "", y = archives[b] ?? ""
                           return x == y ? a < b : x > y
                       })
    }

    static func archive(_ data: Data, id: String) throws -> [Filing] {
        try rows(decode(Submissions.Columns.self, data), id: id)
    }

    private static func rows(_ page: Submissions.Columns, id: String) throws -> [Filing] {
        guard page.form.count <= 5_000 else { throw Failure.limit }
        guard [page.accessionNumber, page.filingDate, page.reportDate].allSatisfy({ $0.count == page.form.count })
        else { throw Failure.invalid }
        var found = [String: Filing]()
        for i in page.form.indices {
            if i % 100 == 0 { try Task.checkCancellation() }
            let form = page.form[i], acc = page.accessionNumber[i]
            guard reports.contains(form) else { continue }
            let filed = page.filingDate[i], period = page.reportDate[i]
            _ = try date(filed)
            if !period.isEmpty { _ = try date(period) }
            let row = Filing(form: form, filed: filed, period: period, accession: acc, url: try index(id, acc))
            if let old = found[acc], row != old { throw Failure.invalid }
            found[acc] = row
        }
        let sorted = found.values.sorted { ($0.filed, $0.accession) > ($1.filed, $1.accession) }
        return sorted
    }

    static func facts(_ data: Data, id: String, metric: EDGARMetric) throws -> [Fact] {
        let body = try decode(Concept.self, data)
        guard body.cik.id == id, body.taxonomy == "us-gaap", body.tag == metric.tag,
              body.units.count <= 32 else { throw Failure.invalid }
        var seen = Set<Fact>()
        for (unit, records) in body.units {
            guard unit.wholeMatch(of: /[A-Z]{3}/) != nil else { continue }
            guard records.count <= 5_000 else { throw Failure.limit }
            for row in records where reports.contains(row.form) {
                try Task.checkCancellation()
                let end = try date(row.end)
                guard try date(row.filed) >= end, row.val.isFinite,
                      row.fp?.wholeMatch(of: /[A-Za-z0-9-]{1,12}/) != nil || row.fp == nil,
                      row.fy.map({ (1900...2199).contains($0) }) ?? true else { throw Failure.invalid }
                let span = try row.start.map { Int(end.timeIntervalSince(try date($0)) / 86400) + 1 } ?? 0
                guard metric.instant ? row.start == nil : span > 0 else { continue }
                let fact = Fact(metric: metric, unit: unit, data: row, url: try index(id, row.accn), span: span)
                guard fact.value.wholeMatch(of: /-?[0-9]{1,24}(?:\.[0-9]{1,8})?/) != nil else { throw Failure.limit }
                seen.insert(fact)
            }
        }
        return seen.sorted {
            let a = $0.data, b = $1.data
            if a.filed != b.filed { return a.filed > b.filed }
            if a.accn != b.accn { return a.accn > b.accn }
            if a.end != b.end { return a.end > b.end }
            if a.start != b.start { return (a.start ?? "") < (b.start ?? "") }
            if $0.unit != $1.unit { return $0.unit < $1.unit }
            return a.val < b.val
        }
    }
}
