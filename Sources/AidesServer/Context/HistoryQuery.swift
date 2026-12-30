import Foundation

/// An explicit history or memory search uses one literal. An overlong
/// query never becomes a shorter query against a wider set of records.
struct HistoryQuery: Sendable {
    private let literal: String

    init(_ query: String) {
        literal = query.utf8.count <= 4096 ? query.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    var searchTerms: [String] { literal.isEmpty ? [] : [literal] }

    func score(_ text: String) -> Int {
        guard !literal.isEmpty else { return 0 }
        return text.range(of: literal, options: [.literal, .caseInsensitive]) == nil ? 0 : 1
    }
}
