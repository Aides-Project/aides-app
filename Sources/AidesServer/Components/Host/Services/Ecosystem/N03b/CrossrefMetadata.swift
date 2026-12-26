import AidesCore
import Foundation

/// Project only selected bibliographic fields. Never copy a publisher URL,
/// abstract, reference, affiliation, full text or arbitrary relation payload.
struct CrossrefMetadata {
    let id: String
    let work: CJ
    var partial = false

    mutating func project() throws -> CJ {
        let url = "https://doi.org/" + id
        var row: [String: CJ] = [
            "id": .string(id), "doi": .string(id), "url": .string(url), "provider": .string("Crossref")
        ]
        row["title"] = text(work["title"]?.arrayValue?.first?.stringValue, bytes: 580).map(CJ.string)
        row["journal"] = text(work["container-title"]?.arrayValue?.first?.stringValue, bytes: 160).map(CJ.string)
        row["authors"] = authors().map(CJ.string)
        row["published"] = ["published", "issued", "published-online", "published-print"]
            .compactMap { Self.date(work[$0]) }.first.map(CJ.string)
        if ["title", "authors", "journal", "published"].contains(where: { row[$0] == nil }) { partial = true }

        // A retraction *notice* updates the target. Its own update-to array
        // says nothing about whether the notice has itself been retracted.
        var retracted = false
        let incoming = try notices("updated-by", retracted: &retracted)
        let outgoing = try notices("update-to", retracted: &retracted)
        if retracted { row["retracted"] = .bool(true) }
        if row["title"] != nil {
            row["record"] = .string(String(decoding: try JSONEncoder.sortedComponent(.object(row)), as: UTF8.self))
        }
        let parts = ["authors", "title", "journal", "published"].compactMap { row[$0]?.stringValue }
        row["citation"] = .string((parts + [url]).joined(separator: ". "))
        row["updatedBy"] = incoming.map(CJ.string)
        row["updates"] = outgoing.map(CJ.string)
        if let date = work["deposited"]?["date-time"]?.stringValue,
           date.utf8.count <= 40, (try? Date(date, strategy: .iso8601)) != nil {
            row["updated"] = .string(date)
        } else if let day = Self.date(work["deposited"]) {
            row["updated"] = .string(day)
        }
        return .object(row)
    }

    private mutating func authors() -> String? {
        guard let list = work["author"]?.arrayValue else { return nil }
        var names = [String]()
        for author in list.prefix(12) {
            let person = ["given", "family"].compactMap { author[$0]?.stringValue }.joined(separator: " ")
            if let name = text(author["name"]?.stringValue ?? person, bytes: 160) { names.append(name) }
            else { partial = true }
        }
        guard !names.isEmpty else { return nil }
        if list.count > 12 { partial = true; names.append("et al.") }
        return text(names.joined(separator: ", "), bytes: 320)
    }

    private mutating func notices(_ field: String, retracted: inout Bool) throws -> String? {
        guard let raw = work[field], raw != .null else { return nil }
        guard let notices = raw.arrayValue else { throw ComponentAdapterError.invalid }
        var seen = Set<String>(), lines = [String]()
        for note in notices {
            guard let kind = note["type"]?.stringValue?.lowercased(),
                  kind.wholeMatch(of: /[a-z][a-z0-9 _-]{0,63}/) != nil else { partial = true; continue }
            if field == "updated-by", kind == "retraction" { retracted = true }
            var parts = [kind]
            if let raw = note["DOI"]?.stringValue, let target = try? CrossrefClient.doi(raw) { parts.append(target) }
            else { partial = true }
            if let date = Self.date(note["updated"]) { parts.append(date) }
            if let source = note["source"]?.stringValue, ["publisher", "retraction-watch"].contains(source) {
                parts.append(source)
            }
            let line = parts.joined(separator: " · ")
            if seen.insert(line).inserted { lines.append(line) }
        }
        return text(lines.joined(separator: " | "), bytes: 1_024)
    }

    private mutating func text(_ source: String?, bytes: Int) -> String? {
        guard let source else { return nil }
        let value = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !value.isEmpty, value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        if value.utf8.count <= bytes { return value }
        partial = true
        var end = value.utf8.index(value.startIndex, offsetBy: bytes)
        while end.samePosition(in: value) == nil { end = value.utf8.index(before: end) }
        return String(value[..<end]) + "…"
    }

    /// Preserve partial date precision. A year-only deposit is not January 1.
    private static func date(_ node: CJ?) -> String? {
        guard let parts = node?["date-parts"]?.arrayValue?.first?.arrayValue,
              (1...3).contains(parts.count), let year = parts.first?.intValue, (1...9999).contains(year)
        else { return nil }
        var result = String(format: "%04d", year)
        if parts.count >= 2 {
            guard let month = parts[1].intValue, (1...12).contains(month) else { return nil }
            result += String(format: "-%02d", month)
            if parts.count == 3 {
                let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
                let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
                guard let day = parts[2].intValue, (1...days[month - 1]).contains(day) else { return nil }
                result += String(format: "-%02d", day)
            }
        }
        return result
    }
}
