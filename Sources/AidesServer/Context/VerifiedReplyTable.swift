import AidesCore
import Foundation

/// Only complete host-read tables are eligible. Never reconstruct omitted
/// fields, complete a truncated result, or use model values as observations.
struct VerifiedReplyTable: Sendable {
    let columns: [String]
    let rows: [[String]]

    init?(csv: String) {
        guard let text = try? FilePreviewHost.plainText(Data(csv.utf8)),
              let parsed = try? FilePreviewHost.table(text, separator: ","),
              let values = parsed["rows"]?.arrayValue,
              let columns = values.first?.strings else { return nil }
        self.init(columns: columns, rows: values.dropFirst().map(\.strings))
    }

    init?(storage: CJ) {
        let fields: [String]
        let values: [CJ]
        if let groups = storage["groups"]?.arrayValue {
            guard let total = storage["total"]?.intValue, (0...Int(Int32.max)).contains(total),
                  groups.count <= 500 else { return nil }
            var counted = 0
            for group in groups {
                guard let count = group["total"]?.intValue, (0...total).contains(count) else { return nil }
                counted += count
            }
            guard counted == total else { return nil }
            fields = ["key", "sum"]
            values = groups
        } else {
            guard let items = storage["items"]?.arrayValue, storage["total"]?.intValue == items.count,
                  storage["partial"] != .bool(true), let first = items.first?.objectValue else { return nil }
            // Internal record identifiers and version pins have no display purpose.
            let keys = Set(first.keys).subtracting(["id", "version"])
            guard items.allSatisfy({ Set($0.objectValue?.keys.map { $0 } ?? []).subtracting(["id","version"]) == keys })
            else { return nil }
            fields = keys.sorted()
            values = items
        }
        var rows = [[String]]()
        for row in values {
            var result = [String]()
            for key in fields {
                switch row[key] {
                case .number(let n) where n.isFinite: result.append(String(n))
                case .string(let value): result.append(value)
                case .null: result.append("")
                default: return nil
                }
            }
            rows.append(result)
        }
        self.init(columns: fields, rows: rows)
    }

    private init?(columns: [String], rows: [[String]]) {
        guard (2...24).contains(columns.count), Set(columns).count == columns.count,
              columns.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 }),
              !rows.isEmpty, rows.count <= MessagePresentationLimits.maxTableCells / columns.count,
              rows.allSatisfy({ $0.count == columns.count }),
              ([columns] + rows).allSatisfy({ $0.allSatisfy(Self.safeCell) }) else { return nil }
        self.columns = columns
        self.rows = rows
    }

    private static func safeCell(_ value: String) -> Bool {
        guard value.utf8.count <= 4096, value.unicodeScalars.allSatisfy({
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }) else { return false }
        let text = value.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        // Quoting alone does not disarm formulas when opened in spreadsheet apps.
        if let first = text.first, "=+-@".contains(first) { return number(text) != nil }
        return true
    }

    private static func number(_ text: String) -> Double? {
        guard !text.isEmpty, text.utf8.count <= 64, text.utf8.allSatisfy({ (48...57).contains($0) ||
            [43, 45, 46, 69, 101].contains($0) }), let n = Double(text), n.isFinite, abs(n) <= 1e12 else { return nil }
        return n
    }

    var csv: Data {
        let lines = ([columns] + rows).map { row in
            row.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",")
        }
        return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    }

    /// Use only column selectors and shape from the proposal. In particular,
    /// a title, unit or series name supplied by a model cannot assert provenance.
    func chart(_ proposal: CJ) -> CJ? {
        guard let fields = proposal.objectValue,
              Set(fields.keys).isSubset(of: ["kind", "title", "xLabel", "yLabel", "unit", "timeZone"]),
              let kind = proposal["kind"]?.stringValue,
              ["line","area","bar","horizontalBar","stackedBar","pie","donut"].contains(kind),
              rows.count <= 4096 else { return nil }
        let numeric = columns.indices.filter { index in
            rows.contains { !$0[index].isEmpty } && rows.allSatisfy { $0[index].isEmpty || Self.number($0[index]) != nil }
        }
        let labels = columns.indices.filter { !numeric.contains($0) }
        let x: Int
        let y: Int
        if let name = proposal["xLabel"]?.stringValue, let index = columns.firstIndex(of: name) {
            x = index
        } else if proposal["xLabel"] == nil, let index = labels.first {
            x = index
        } else { return nil }
        if let name = proposal["yLabel"]?.stringValue, let index = columns.firstIndex(of: name),
           numeric.contains(index), index != x { y = index }
        else if proposal["yLabel"] == nil, numeric.count == 1, let index = numeric.first, index != x { y = index }
        else { return nil }
        let extra = labels.filter { $0 != x }
        guard extra.count <= 1, extra.isEmpty || !["pie","donut"].contains(kind) else { return nil }
        var points = [CJ](), seen = Set<[String]>(), series = Set<String>()
        var positive = false
        for row in rows {
            let label = row[x]
            guard !label.isEmpty, label.utf8.count <= 128 else { return nil }
            var point: [String: CJ] = ["label": .string(label)]
            var key = [label]
            if let column = extra.first {
                let name = row[column]
                guard !name.isEmpty, name.utf8.count <= 64 else { return nil }
                series.insert(name)
                guard series.count <= 8 else { return nil }
                point["series"] = .string(name)
                key.append(name)
            }
            guard seen.insert(key).inserted else { return nil }
            if let value = Self.number(row[y]) {
                if ["pie", "donut"].contains(kind), value < 0 { return nil }
                positive = positive || value > 0
                point["y"] = .number(value)
            } else if !["line","area"].contains(kind) { return nil }
            points.append(.object(point))
        }
        guard positive || !["pie","donut"].contains(kind) else { return nil }
        return .object(["kind": .string(kind), "title": .string(columns[y] + " · " + columns[x]),
                        "xLabel": .string(columns[x]), "yLabel": .string(columns[y]),
                        "sample": .bool(false), "points": .array(points)])
    }
}
