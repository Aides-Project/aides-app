import Foundation

/// The preview is a projection of host-supplied bytes, never a patch to execute.
/// Compare bytes, including line terminators and Unicode normalization.
package struct ProjectLineDiff: Sendable {
    package struct Row: Identifiable, Sendable {
        package let id: Int
        package let old: Int?
        package let new: Int?
        package let text: String
        package let ending: String
        package var sign: String { old == nil ? "+" : new == nil ? "-" : " " }
        package var changed: Bool { old == nil || new == nil }
    }

    package let rows: [Row]
    package let added: Int
    package let removed: Int
    package let replacedRange: Bool

    package init(before: String?, after: String?, includeRows: Bool = true) {
        let script = Script(before: before, after: after)
        added = script.additions.count
        removed = script.removals.count
        replacedRange = script.replaced
        guard includeRows else { rows = []; return }
        var output = [Row]()
        script.visit { old, new, bytes in
            let (body, ending) = Self.split(bytes)
            output.append(Row(id: output.count, old: old, new: new,
                              text: Self.visible(String(decoding: body, as: UTF8.self)), ending: ending))
            return true
        }
        rows = output
    }

    private static func split(_ bytes: ArraySlice<UInt8>) -> (ArraySlice<UInt8>, String) {
        let ending = bytes.last == 10 ? (bytes.dropLast().last == 13 ? "CRLF" : "LF")
            : bytes.last == 13 ? "CR" : ""
        let size = ending.isEmpty ? 0 : ending == "CRLF" ? 2 : 1
        return (bytes.dropLast(size), ending)
    }

    private struct Script {
        let a: Lines
        let b: Lines
        let replaced: Bool
        let additions: IndexSet
        let removals: IndexSet

        init(before: String?, after: String?) {
            let a = Lines(before ?? ""), b = Lines(after ?? "")
            var start = 0, left = a.count, right = b.count
            while start < min(left, right), a[start] == b[start] { start += 1 }
            while min(left, right) > start, a[left - 1] == b[right - 1] { left -= 1; right -= 1 }

            // Bound worst-case edit-script generation for e.g. 65k one-byte lines.
            // Large changes use one explicit replacement hunk between equal ends.
            let replace = (left - start) + (right - start) > 1024 && min(left, right) > start
            var additions = IndexSet(), removals = IndexSet()
            if replace || min(left, right) == start {
                additions = IndexSet(integersIn: start..<right)
                removals = IndexSet(integersIn: start..<left)
            } else {
                let old = (start..<left).map { Data(a[$0]) }
                let new = (start..<right).map { Data(b[$0]) }
                for change in new.difference(from: old) {
                    switch change {
                    case .insert(let offset, _, _): additions.insert(offset + start)
                    case .remove(let offset, _, _): removals.insert(offset + start)
                    }
                }
            }
            self.a = a
            self.b = b
            self.additions = additions
            self.removals = removals
            self.replaced = replace
        }

        func visit(_ yield: (Int?, Int?, ArraySlice<UInt8>) -> Bool) {
            var i = 0, j = 0
            while i < a.count || j < b.count {
                let remove = removals.contains(i)
                let insert = !remove && additions.contains(j)
                let bytes = insert ? b[j] : a[i]
                guard yield(insert ? nil : i + 1, remove ? nil : j + 1, bytes) else { break }
                if !insert { i += 1 }
                if !remove { j += 1 }
            }
        }
    }

    /// Show potentially misleading formatting and terminal controls literally.
    package static func visible(_ text: String) -> String {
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

    /// Only store line ends, so a one-megabyte document of blank lines
    /// does not allocate a million separate strings or data objects.
    private struct Lines {
        let bytes: [UInt8]
        var ends: [Int] = []
        var count: Int { ends.count }

        init(_ text: String) {
            bytes = Array(text.utf8)
            var i = 0
            while i < bytes.count {
                let ch = bytes[i]
                i += 1
                if ch == 13, i < bytes.count, bytes[i] == 10 { i += 1 }
                if ch == 13 || ch == 10 || i == bytes.count { ends.append(i) }
            }
        }

        subscript(_ index: Int) -> ArraySlice<UInt8> {
            bytes[(index == 0 ? 0 : ends[index - 1])..<ends[index]]
        }
    }

    /// Include three lines on each side of a change. Preserve original indices
    /// so the UI can label the exact gaps, including a trailing folded range.
    package func contextIndices() -> [Int] {
        var result = [Int]()
        for row in rows where row.changed {
            let start = max(row.id - 3, (result.last ?? -1) + 1)
            result.append(contentsOf: start..<min(row.id + 4, rows.count))
        }
        return result
    }

    package func copyText(from: String?, to: String?) -> String {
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

extension ProjectLineDiff {
    /// The cursor contains the logical row and a UTF-8 byte offset in that
    /// row. Never format an entire document or let a cursor split a scalar.
    package static func page(before: String?, after: String?, file: UUID, revision: Int, offset: Int) throws
        -> ProjectEditPage {
        let stride = 1 << 21
        guard revision > 0, offset >= 0,
              (before?.utf8.count ?? 0) <= ProjectEditBudget.hardFileBytes,
              (after?.utf8.count ?? 0) <= ProjectEditBudget.hardFileBytes,
              ProjectEditBudget.hardFileBytes < stride else { throw StorageError("Invalid diff bounds.") }
        let script = Script(before: before, after: after)
        var rows = [ProjectEditLine]()
        var next: Int?
        var row = 0, remaining = 64 << 10
        script.visit { old, new, bytes in
            defer { row += 1 }
            if row < offset / stride { return true }
            let (body, ending) = split(bytes)
            var start = row == offset / stride ? offset % stride : 0
            guard start == 0 || (start < body.count && body[body.startIndex + start] & 0xc0 != 0x80)
            else { return false }
            repeat {
                let id = row * stride + start
                if rows.count == 512 || remaining <= 0 {
                    next = id
                    return false
                }
                var end = min(start + 8192, body.count)
                while end < body.count && body[body.startIndex + end] & 0xc0 == 0x80 { end -= 1 }
                let chunk = body[(body.startIndex + start)..<(body.startIndex + end)]
                let text = visible(String(decoding: chunk, as: UTF8.self))
                rows.append(.init(id: id, old: old, new: new, text: text,
                                  ending: end == body.count ? ending : "more", continued: start != 0))
                remaining -= text.utf8.count
                start = end
            } while start < body.count
            return true
        }
        guard offset == 0 || rows.first?.id == offset else { throw StorageError("Invalid diff offset.") }
        return ProjectEditPage(revision: revision, file: file, offset: offset, next: next, rows: rows)
    }
}
