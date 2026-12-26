import AidesCore
import Foundation

extension ServiceSession {
    /// Only a reviewed read adapter chooses which text to index and which
    /// output fields to expose. The package cannot select columns or routes.
    func searchCachedSync(operation: String, input: CJ, queryVersion: String, query: String, limit: Int = 20,
                          text: @Sendable (CJ) -> String?, project: @Sendable ([CJ]) throws -> CJ) async throws -> SyncSnapshot? {
        guard let read = request.purposeGrant, read.allowed.contains(.index) else {
            throw ComponentAdapterError.denied
        }
        return try await cachedSyncWithGrant(operation: operation, input: input, queryVersion: queryVersion) {
            _, rows, refresh in
            // cachedSyncWithGrant verifies the live refresh lock and display
            // authority, and pins that specific snapshot through final delivery.
            guard let refresh else { throw ComponentAdapterError.denied }
            let matches = try SyncSearch.rank(query, limit: limit, rows: rows, read: read, refresh: refresh, text: text)
            return try project(matches)
        }
    }
}

/// A query-local lexical index and optional sparse term-frequency vectors.
/// No ML calls, global statistics, persistent copies or cross-resource joins.
enum SyncSearch {
    typealias Vector = [String: Double]

    static func vector(_ tokens: [String]) -> Vector {
        var counts = Vector()
        for term in tokens { counts[term, default: 0] += 1 }
        let norm = sqrt(counts.values.reduce(0) { $0 + $1 * $1 })
        guard norm > 0 else { return [:] }
        return counts.mapValues { $0 / norm }
    }

    /// The two inputs have been independently revalidated by ServiceSession
    /// and AutomationRule. Neither permission may widen the other one.
    static func rank(_ query: String, limit: Int, rows: [String: CJ], read: DataPurposeGrant,
                     refresh: DataPurposeGrant, text: (CJ) -> String?,
                     vectorize: ([String]) -> Vector = vector) throws -> [CJ] {
        let grant = DataPurposeGrant.combining([read, refresh])
        func requireIndex() throws {
            try Task.checkCancellation()
            guard grant.permits(.display, current: grant.sources), grant.allowed.contains(.index) else {
                throw ComponentAdapterError.denied
            }
        }
        try requireIndex()
        let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...512).contains(phrase.utf8.count), (1...100).contains(limit), rows.count <= 2048 else {
            throw ComponentAdapterError.limit
        }
        _ = try ContentUse.screen(phrase, local: true)
        let terms = LibrarySearch.tokens(phrase, query: true)
        let lexical = Set(terms)
        let weights = grant.allowed.contains(.vector) ? vectorize(terms) : nil
        var hits: [(key: String, score: Double)] = []
        var remaining = 512 << 10
        for (id, row) in rows {
            try requireIndex()
            guard let body = text(row) else { continue }
            guard body.utf8.count <= min(remaining, 8192) else { throw ComponentAdapterError.limit }
            remaining -= body.utf8.count
            _ = try ContentUse.screen(body, local: true)
            let tokens = LibrarySearch.tokens(body, query: false)
            let exact = body.localizedCaseInsensitiveContains(phrase)
            let common = lexical.intersection(tokens).count
            guard exact || common > 0 else { continue }
            var score = (exact ? 2.0 : 0.0) + Double(common) / Double(max(1, lexical.count))
            if let weights {
                try requireIndex()
                let item = vectorize(tokens)
                for term in weights.keys.sorted() { score += weights[term, default: 0] * item[term, default: 0] }
            }
            hits.append((id, score))
        }
        try requireIndex()
        return hits.sorted { a, b in
            a.score == b.score ? a.key < b.key : a.score > b.score
        }.prefix(limit).compactMap { rows[$0.key] }
    }
}
