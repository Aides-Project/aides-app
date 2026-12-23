import AidesCore
import Foundation

enum NumbersSort {
    /// Verify the permutation, including duplicate rows, and the direction.
    /// Ambiguous mixed collation or volatile formula results fail closed.
    static func verify(_ before: [NumbersCell], _ after: [NumbersCell], selection: NumbersSelection,
                       column: Int, ascending: Bool) throws {
        let addresses = selection.range.addresses, width = selection.range.width
        guard (1...width).contains(column), before.map(\.address) == addresses, after.map(\.address) == addresses else {
            throw AppleFailure.conflict
        }
        let rows = stride(from: 0, to: before.count, by: width)
        func bag(_ cells: [NumbersCell]) -> [[NumbersValue]: Int] {
            var result: [[NumbersValue]: Int] = [:]
            for start in rows {
                result[cells[start..<(start + width)].map(\.value), default: 0] += 1
            }
            return result
        }
        guard bag(before) == bag(after) else { throw AppleFailure.conflict }
        let keys = rows.map { after[$0 + column - 1].value }
        for (left, right) in zip(keys, keys.dropFirst()) where left != right {
            let increasing: Bool
            switch (left, right) {
            case (_, .empty): continue
            case (.empty, _): throw AppleFailure.conflict
            case let (.text(l), .text(r)): increasing = l.localizedStandardCompare(r) == .orderedAscending
            case let (.number(l), .number(r)): increasing = l < r
            case let (.boolean(l), .boolean(r)): increasing = !l && r
            case let (.date(l), .date(r)): increasing = l < r
            default: throw AppleFailure.unsupported
            }
            guard increasing == ascending else { throw AppleFailure.conflict }
        }
    }
}
