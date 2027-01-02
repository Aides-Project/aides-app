import Foundation

/// The anonymous endpoint receives one query, never a chat or a page body.
/// https://developer.mwmbl.org/ and https://developer.mwmbl.org/terms/
enum MwmblSearch {
    static let responseBytes = 512 << 10

    private struct Result: Decodable {
        let title: String?
        let url: String
        let content: String?
    }
    private struct Envelope: Decodable {
        let query: String
        let number_of_results: Int
        let results: [Result]
    }

    static func url(_ query: String) throws -> URL {
        guard query.utf8.count <= 1024 else { throw WebAccessError.tooLarge }
        let allowed = CharacterSet(charactersIn:"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        guard !query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !query.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              CloudBoundary.classify(query) == .ordinary,
              let q = query.addingPercentEncoding(withAllowedCharacters:allowed),
              let url = URL(string:"https://\(PublicWebURL.searchHost)/api/v2/search/?q=" + q,
                            encodingInvalidCharacters:false) else { throw WebAccessError.denied }
        return url
    }

    static func hits(_ data: Data, query: String) throws -> [WebHit] {
        guard data.count <= responseBytes else { throw WebAccessError.tooLarge }
        guard let envelope = try? JSONDecoder().decode(Envelope.self,from:data),
              envelope.query.utf8.elementsEqual(query.utf8),
              envelope.number_of_results >= envelope.results.count else { throw WebAccessError.unavailable }
        guard !envelope.results.isEmpty else {
            guard envelope.number_of_results == 0 else { throw WebAccessError.unavailable }
            return []
        }
        var output = [WebHit]()
        var visited = Set<String>()
        for row in envelope.results {
            try Task.checkCancellation()
            guard let url = try? PublicWebURL.page(row.url),
                  visited.insert(url.absoluteString).inserted else { continue }
            let title = PublicWebText.plain(row.title ?? "")
            let name = title.isEmpty ? url.host(percentEncoded:true) ?? "" : title
            let snippet = PublicWebText.plain(row.content ?? "")
            output.append(WebHit(title:clipped(name,to:240),url:url.absoluteString,snippet:clipped(snippet,to:768)))
        }
        guard !output.isEmpty else { throw WebAccessError.blocked }
        return output
    }

    static func clipped(_ value: String, to bytes: Int) -> String {
        guard value.utf8.count > bytes else { return value }
        var prefix = ""
        for c in value {
            guard prefix.utf8.count + c.utf8.count <= bytes - 3 else { break }
            prefix.append(c)
        }
        return prefix + "…"
    }
}

/// Anonymous quota is per IP. Space writes across concurrent host tasks.
/// Do not retry or switch providers on an exhausted quota.
actor MwmblPacer {
    static let shared = MwmblPacer()
    private var next = ContinuousClock.now

    func wait(until deadline: ContinuousClock.Instant, authorize: @Sendable () async throws -> Void = {}) async throws {
        while true {
            try Task.checkCancellation()
            let current = ContinuousClock.now
            guard current < deadline else { throw WebAccessError.timedOut }
            if current < next {
                guard next < deadline else { throw WebAccessError.blocked }
                try await Task.sleep(until: next, clock: .continuous)
                continue
            }
            // Recheck the slot after any asynchronous access check. A slow
            // grant must not bunch two writes together or hold a stale grant.
            try await authorize()
            try Task.checkCancellation()
            let approved = ContinuousClock.now
            guard approved < deadline else { throw WebAccessError.timedOut }
            if approved >= next { next = approved + .seconds(1); return }
        }
    }
}
