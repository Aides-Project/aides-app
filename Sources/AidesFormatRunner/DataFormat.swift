import Foundation
import AidesCore

enum DataFormat {
    static func run(_ job: FormatJob) throws -> FormatResult {
        let allowed: Set<String> = ["text", "format", "delimiter", "filterField", "filterOp", "filterValue",
                                    "sortField", "direction", "compare", "renameFrom", "renameTo", "columns"]
        guard ["inspect", "transform"].contains(job.action), let raw = job.params.objectValue,
              Set(raw.keys).isSubset(of: allowed), raw.values.allSatisfy({ $0.stringValue != nil }),
              job.files.count == (job.hasSource ? 1 : 0), job.hasSource != (raw["text"] != nil)
        else { throw FormatFailure.invalid }
        guard raw.allSatisfy({ $0.key == "text" || ($0.value.stringValue?.utf8.count ?? 0) <= 4096 }) else {
            throw FormatFailure.limit
        }
        let params = raw.compactMapValues(\.stringValue).filter { !$0.value.isEmpty }
        var format = params["format"] ?? "auto"
        let delimiter = params["delimiter"] ?? "auto"
        guard ["auto", "csv", "json", "xml", "yaml"].contains(format),
              delimiter == "auto" || DataTable.separators[delimiter] != nil else { throw FormatFailure.invalid }
        let data = job.files.first ?? Data((params["text"] ?? "").utf8)
        guard data.count <= DataTable.byteLimit else { throw FormatFailure.limit }
        let bom = data.starts(with: [239, 187, 191])
        let encoding = bom ? "UTF-8 BOM" : "UTF-8"
        do {
            guard let source = String(data: data.dropFirst(bom ? 3 : 0), encoding: .utf8),
                  !source.utf8.contains(0) else { throw TableIssue("encoding", 1, 1) }
            if format == "auto" { format = DataTable.detect(source) }
            var table = try DataTable.parse(source, format: format, delimiter: delimiter)
            if bom { table.notices.append("bomRemoved") }
            let sourceCount = table.rows.count
            try table.apply(params)
            var output: String?
            var destination = ""
            if job.action == "transform" {
                guard let ext = job.extensionName else { throw FormatFailure.invalid }
                destination = ext == "yml" ? "yaml" : ext
                output = try table.export(format: destination)
            }
            let result = table.project(format: format, encoding: encoding, sourceCount: sourceCount,
                                       destination: destination, output: output)
            return FormatResult(result, bytes: output.map { Data($0.utf8) })
        } catch let error as TableIssue {
            guard job.action == "inspect" else { throw FormatFailure.invalid }
            return FormatResult(DataTable().project(format: format, encoding: error.code == "encoding" ? "" : encoding,
                                                   sourceCount: 0, issue: error))
        }
    }
}

extension DataTable {
    func project(format: String, encoding: String, sourceCount: Int, destination: String = "",
                 output: String? = nil, issue: TableIssue? = nil) -> ComponentJSON {
        var items = [ComponentJSON]()
        var preview = names.joined(separator: "\t")
        var remaining = 24 << 10
        var truncated = false
        outer: for (index, row) in rows.enumerated() {
            if index >= 100 { truncated = true; break }
            for (column, value) in row.enumerated() {
                let text = value.text.bounded(to: 512)
                remaining -= text.utf8.count + names[column].utf8.count
                if remaining < 0 || items.count >= 500 { truncated = true; break outer }
                if text.utf8.count != value.text.utf8.count { truncated = true }
                items.append(.object(["row": .number(Double(index + 1)), "field": .string(names[column]),
                                      "type": .string(value.kind.rawValue), "value": .string(text)]))
                preview += (column == 0 ? "\n" : "\t") + text
            }
        }
        var warnings = notices
        if truncated { warnings.append("previewTruncated") }
        if let output {
            preview = output.bounded(to: 16 << 10)
            if preview.utf8.count != output.utf8.count { warnings.append("outputTruncated") }
        }
        let summary = issue.map { "\($0.code) · \($0.line):\($0.column)" }
            ?? "\(format.uppercased()) · \(encoding) · \(sourceCount) → \(rows.count) × \(names.count)"
        let stats = statistics()
        return .object([
            "valid": .bool(issue == nil), "format": .string(format), "encoding": .string(encoding),
            "delimiter": .string(delimiter), "destination": .string(destination),
            "count": .number(Double(rows.count)), "sourceCount": .number(Double(sourceCount)),
            "summary": .string(summary), "warning": .string(warnings.joined(separator: ",")),
            "preview": .string(preview), "statistics": .string(stats.text), "error": .string(issue?.code ?? ""),
            "line": .number(Double(issue?.line ?? 0)), "column": .number(Double(issue?.column ?? 0)),
            "rows": .array(items), "fields": .array(stats.fields)
        ])
    }
}

extension String {
    func bounded(to limit: Int) -> String {
        guard utf8.count > limit else { return self }
        return String(decoding: utf8.prefix(limit), as: UTF8.self) + "…"
    }
}
