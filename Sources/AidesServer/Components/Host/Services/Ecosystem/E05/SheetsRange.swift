import AidesCore
import Foundation

/// A fully bounded rectangle on a single grid. Sheet names and IDs come from
/// separate fields so a name, named range or absolute address cannot reroute it.
struct SheetsRange {
    let top: Int, left: Int, height: Int, width: Int
    let a1: String

    init(_ range: String) throws {
        func cell(_ part: Substring) throws -> (Int, Int) {
            guard let parts = part.wholeMatch(of: /([A-Z]{1,3})([1-9][0-9]{0,7})/),
                  let row = Int(parts.2), row <= 10_000_000 else { throw ComponentAdapterError.invalid }
            let column = parts.1.utf8.reduce(0) { $0 * 26 + Int($1) - 64 }
            return (row - 1, column - 1)
        }
        let parts = range.split(separator:":", omittingEmptySubsequences:false)
        guard (1...2).contains(parts.count) else { throw ComponentAdapterError.invalid }
        let (r,c) = try cell(parts[0]), (endRow,endColumn) = try cell(parts[parts.count - 1])
        top = r
        left = c
        height = endRow - r + 1
        width = endColumn - c + 1
        guard height > 0, width > 0, width * height <= 100 else { throw ComponentAdapterError.invalid }
        a1 = range
    }

    func qualified(_ title: String) -> String {
        "'" + title.replacingOccurrences(of:"'", with:"''") + "'!" + a1
    }

    func address(_ index: Int) -> String {
        var value = left + index % width + 1, letters = ""
        while value > 0 {
            value -= 1
            letters = String(UnicodeScalar(UInt8(65 + value % 26))) + letters
            value /= 26
        }
        return letters + String(top + index / width + 1)
    }

    func grid(_ id: Int, lastRow: Bool = false) -> CJ {
        .object(["sheetId":.int(id),"startRowIndex":.int(lastRow ? top + height - 1 : top),
                 "endRowIndex":.int(top + height),"startColumnIndex":.int(left),"endColumnIndex":.int(left + width)])
    }

    /// Reject unresolved named protections and malformed bounds. Conservatively
    /// treat warning-only ranges and merged cells as non-writable.
    func overlaps(_ range: CJ, id: Int) throws -> Bool {
        guard range.objectValue != nil, (range["sheetId"] ?? .int(0)) == .int(id) else {
            throw ComponentAdapterError.denied
        }
        func bound(_ key: String, _ fallback: Int) throws -> Int {
            // An omitted end denotes an open interval. Keep Int.max out of
            // the JSON number representation, which rounds it past Int.max.
            guard let value = range[key] else { return fallback }
            guard let n = value.intValue, n >= 0 else { throw ComponentAdapterError.denied }
            return n
        }
        let r = try bound("startRowIndex",0), endRow = try bound("endRowIndex",Int.max)
        let c = try bound("startColumnIndex",0), endColumn = try bound("endColumnIndex",Int.max)
        guard r < endRow, c < endColumn else { throw ComponentAdapterError.denied }
        return r < top + height && endRow > top && c < left + width && endColumn > left
    }
}
