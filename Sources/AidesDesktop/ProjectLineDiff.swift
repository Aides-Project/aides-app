import AidesCore
import Foundation

/// The preview is a projection of host-supplied bytes, never a patch to execute.
/// Compare bytes, including line terminators and Unicode normalization.
struct ProjectLineDiff: Sendable {
    struct Row: Identifiable, Sendable {
        let id: Int
        let old: Int?
        let new: Int?
        let text: String
        let ending: String
        var sign: String { old == nil ? "+" : new == nil ? "-" : " " }
        var changed: Bool { old == nil || new == nil }
    }

    let rows: [Row]
    let added: Int
    let removed: Int
    let replacedRange: Bool

    init(before: String?, after: String?) {
        let a = Self.lines(before ?? ""), b = Self.lines(after ?? "")
        var start = 0, left = a.count, right = b.count
        while start < min(left, right), a[start] == b[start] { start += 1 }
        while min(left, right) > start, a[left - 1] == b[right - 1] { left -= 1; right -= 1 }

        // Bound worst-case edit-script generation for e.g. 65k one-byte lines.
        // Large changes use one explicit replacement hunk between equal ends.
        let replace = (left - start) + (right - start) > 1024 && min(left, right) > start
        var additions = Set<Int>(), removals = Set<Int>()
        if replace || min(left, right) == start {
            additions = Set(start..<right)
            removals = Set(start..<left)
        } else {
            for change in b[start..<right].difference(from: a[start..<left]) {
                switch change {
                case .insert(let offset, _, _): additions.insert(offset + start)
                case .remove(let offset, _, _): removals.insert(offset + start)
                }
            }
        }
        var output = [Row]()
        var i = 0, j = 0
        while i < a.count || j < b.count {
            let remove = removals.contains(i)
            let insert = !remove && additions.contains(j)
            let bytes = insert ? b[j] : a[i]
            let ending = bytes.last == 10 ? (bytes.dropLast().last == 13 ? "CRLF" : "LF")
                : bytes.last == 13 ? "CR" : ""
            let size = ending.isEmpty ? 0 : ending == "CRLF" ? 2 : 1
            let text = String(decoding: bytes.dropLast(size), as: UTF8.self)
            output.append(Row(id: output.count, old: insert ? nil : i + 1, new: remove ? nil : j + 1,
                              text: Self.visible(text), ending: ending))
            if !insert { i += 1 }
            if !remove { j += 1 }
        }
        rows = output
        added = additions.count
        removed = removals.count
        replacedRange = replace
    }

    /// Show potentially misleading formatting and terminal controls literally.
    static func visible(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            if scalar.properties.isBidiControl || scalar.properties.generalCategory == .control ||
                scalar == "\u{2028}" || scalar == "\u{2029}" {
                result += "\\u{" + String(scalar.value, radix: 16) + "}"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func lines(_ text: String) -> [Data] {
        let bytes = Array(text.utf8)
        var result = [Data]()
        var start = 0, i = 0
        while i < bytes.count {
            let ch = bytes[i]
            i += 1
            if ch == 13, i < bytes.count, bytes[i] == 10 { i += 1 }
            if ch == 13 || ch == 10 || i == bytes.count {
                result.append(Data(bytes[start..<i]))
                start = i
            }
        }
        return result
    }

    /// Include three lines on each side of a change. Preserve original indices
    /// so the UI can label the exact gaps, including a trailing folded range.
    func contextIndices() -> [Int] {
        var result = [Int]()
        for row in rows where row.changed {
            let start = max(row.id - 3, (result.last ?? -1) + 1)
            result.append(contentsOf: start..<min(row.id + 4, rows.count))
        }
        return result
    }

    func copyText(from: String?, to: String?) -> String {
        var result = "--- \(from.map(Self.visible) ?? "/dev/null")\n+++ \(to.map(Self.visible) ?? "/dev/null")\n"
        for row in rows {
            result += "\(row.sign)\(row.text)\n"
            if row.ending != "LF" {
                result += row.ending.isEmpty ? "\\ No newline at end of file\n" : "\\ \(row.ending)\n"
            }
        }
        return result
    }
}

struct ProjectEditSelection: Equatable {
    private(set) var ids = Set<UUID>()

    mutating func set(_ item: ProjectEditItem, accepted: Bool) {
        guard item.status == .pending else { return }
        if accepted { ids.insert(item.id) } else { ids.remove(item.id) }
    }

    mutating func all(in plan: ProjectEditPlan, accepted: Bool) {
        ids = accepted ? Set(plan.items.filter { $0.status == .pending }.map(\.id)) : []
    }

    func decision(for plan: ProjectEditPlan, at now: Date) -> ProjectEditDecision? {
        let available = plan.items.filter { $0.status == .pending }.map(\.id)
        guard !available.isEmpty, plan.sequence == 1, now < min(plan.expires, plan.recoveryExpires),
              ids.isSubset(of: available) else { return nil }
        return ProjectEditDecision(id: plan.id, fingerprint: plan.fingerprint, sequence: plan.sequence,
                                   selected: available.filter(ids.contains))
    }
}
