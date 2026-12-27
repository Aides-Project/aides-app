import AidesCore
import Foundation

extension VerifiedReplyTable {
    /// The projection layer attaches the CSV and pins its exact attempt.
    /// No row content travels in an AppState snapshot or a fallback.
    func sourceBlock(id: String, key: String, chinese: Bool) -> MessageBlock? {
        guard key.wholeMatch(of: #/R[1-9][0-9]{0,6}/#) != nil else { return nil }
        let bytes = csv
        guard ArtifactFormat.csv.accepts(bytes) else { return nil }
        var payload: [String: ComponentJSON] = [
            "key": .string(key), "sha256": .string(ArtifactFormat.digest(bytes))
        ]
        if let storageTypes { payload["types"] = .string(storageTypes) }
        var fallback = chinese ? "数据明细" : "Source data"
        if let week = weeklyReading, let day = columns.firstIndex(where: {
            ["date", "day", "日期"].contains($0.trimmingCharacters(in: .whitespaces).lowercased())
        }) {
            // Keep raw row order and IDs. A missing day never creates a row.
            let days = rows.compactMap { week.dates.firstIndex(of: $0[day]) }
            guard days.count == rows.count else { return nil }
            payload["week"] = .array(days.map { .number(Double($0)) })
            if id == "weekly-table" { fallback = chinese ? "每日阅读记录" : "Daily reading log" }
        }
        return MessageBlock(id: id, kind: "table", fallback: fallback, payload: .object(payload))
    }
}
