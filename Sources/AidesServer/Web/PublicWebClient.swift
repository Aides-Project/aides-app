import Foundation

/// Instantiate once per task. A next offset refers to the exact extracted
/// response, never to another network request or another task's snapshot.
actor PublicWebClient: WebAccess {
    typealias Check = @Sendable () async throws -> Void
    typealias Fetch = @Sendable (URL, Int, ContinuousClock.Instant, @escaping Check) async throws -> ServiceResponse

    private let fetch: Fetch
    private let authorize: Check
    private let pacer: MwmblPacer
    private var snapshots = [String:Snapshot]()
    private var aliases = [String:String]()
    private var pending = Set<String>()
    private let pageLimit = 2 << 20
    private let searchLimit = 512 << 10

    init() {
        fetch = PublicWebHTTP.get
        authorize = { try Task.checkCancellation() }
        pacer = .shared
    }

    /// The caller can additionally revalidate a live grant before DNS,
    /// before each write, and at delivery, including a cached continuation.
    init(authorize: @escaping Check) {
        fetch = PublicWebHTTP.get
        self.authorize = authorize
        pacer = .shared
    }

    #if DEBUG
    init(testFetch: @escaping Fetch, authorize: @escaping Check = {}) {
        fetch = testFetch
        self.authorize = authorize
        pacer = MwmblPacer()
    }
    #endif

    private static func map(_ error: any Error) -> any Error {
        if Task.isCancelled || error is CancellationError { return CancellationError() }
        if let known = error as? WebAccessError { return known }
        switch error as? ServiceTransportError {
        case .timeout: return WebAccessError.timedOut
        case .address, .request: return WebAccessError.denied
        case .redirect: return WebAccessError.blocked
        case .endpoint: return WebAccessError.invalidURL
        case .limit: return WebAccessError.tooLarge
        default: return WebAccessError.unavailable
        }
    }

    private static func check(_ grant: Check, _ deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw WebAccessError.timedOut }
        do { try await grant() }
        catch is CancellationError { throw CancellationError() }
        catch { throw WebAccessError.denied }
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw WebAccessError.timedOut }
    }

    private static func contentType(_ response: ServiceResponse) throws -> String {
        switch response.status {
        case 200: break
        case 401, 403, 407, 429, 451, 300...399: throw WebAccessError.blocked
        default: throw WebAccessError.unavailable
        }
        guard response.headers["content-range"] == nil else { throw WebAccessError.unavailable }
        guard let type = response.headers["content-type"] else { throw WebAccessError.unsupported }
        return type
    }

    func search(query: String) async throws -> [WebHit] {
        let deadline = ContinuousClock.now + .seconds(10)
        do {
            let url = try MwmblSearch.url(query)
            try await Self.check(authorize,deadline)
            let reply = try await fetch(url,searchLimit,deadline) { [authorize,pacer] in
                try await pacer.wait(until: deadline) { try await Self.check(authorize, deadline) }
            }
            let type = try Self.contentType(reply).split(separator:";",maxSplits:1).first
            guard type?.trimmingCharacters(in:.whitespaces).lowercased() == "application/json" else {
                throw WebAccessError.unsupported
            }
            guard reply.body.count <= searchLimit else { throw WebAccessError.tooLarge }
            let hits = try MwmblSearch.hits(reply.body,query:query)
            try await Self.check(authorize,deadline)
            return hits
        } catch { throw Self.map(error) }
    }

    func open(url: String, offset: Int) async throws -> WebPage {
        do {
            guard offset >= 0 else { throw WebAccessError.invalidOffset }
            let request = try PublicWebURL.page(url)
            let deadline = ContinuousClock.now + .seconds(12)
            try await Self.check(authorize,deadline)
            let key = request.absoluteString
            if let saved = snapshots[aliases[key] ?? key] {
                return try saved.read(at:offset)
            }
            guard offset == 0 else { throw WebAccessError.invalidOffset }
            guard snapshots.count + pending.count < 8 else { throw WebAccessError.tooLarge }
            guard pending.insert(key).inserted else { throw WebAccessError.blocked }
            defer { pending.remove(key) }
            let item = try await load(request,deadline:deadline)
            try await Self.check(authorize,deadline)
            // Two canonical aliases may converge. Never splice pages from
            // a different response, even when the final URL is identical.
            guard snapshots[key] == nil, aliases[key] == nil, aliases[item.url] == nil,
                  snapshots[item.url] == nil else { throw WebAccessError.blocked }
            let page = try item.read(at:0)
            snapshots[item.url] = item
            if item.url != key { aliases[key] = item.url }
            return page
        } catch { throw Self.map(error) }
    }

    private func load(_ request: URL, deadline: ContinuousClock.Instant) async throws -> Snapshot {
        var current = request
        var seen = Set<String>()
        while true {
            guard seen.count < 4, seen.insert(current.absoluteString).inserted else {
                throw WebAccessError.blocked
            }
            try await Self.check(authorize,deadline)
            let response = try await fetch(current,pageLimit,deadline) { [authorize] in
                try await Self.check(authorize,deadline)
            }
            if [301,302,303,307,308].contains(response.status) {
                guard let location = response.headers["location"] else { throw WebAccessError.blocked }
                do { current = try PublicWebURL.redirect(location,from:current) }
                catch { throw WebAccessError.blocked }
                continue
            }
            let type = try Self.contentType(response)
            guard response.body.count <= pageLimit else { throw WebAccessError.tooLarge }
            let article = try PublicWebText.extract(response.body,contentType:type)
            guard article.text.utf8.count <= pageLimit else { throw WebAccessError.tooLarge }
            return Snapshot(url:current.absoluteString,
                            title:MwmblSearch.clipped(article.title.isEmpty ? current.host(percentEncoded:true) ?? "" : article.title,to:320),
                            text:article.text)
        }
    }

    /// Actor-confined. Only issued boundaries are readable. A repeated
    /// request for the same offset is stable and does not advance a cursor.
    private final class Snapshot {
        let url, title, text: String
        private var positions: [Int:String.Index]
        init(url: String, title: String, text: String) {
            self.url = url
            self.title = title
            self.text = text
            positions = [0:text.startIndex]
        }
        func read(at offset: Int) throws -> WebPage {
            guard let start = positions[offset] else { throw WebAccessError.invalidOffset }
            var end = start
            var bytes = 0
            while end < text.endIndex {
                let next = text.index(after:end)
                let count = text[end..<next].utf8.count
                if bytes + count > 6144 { break }
                end = next
                bytes += count
            }
            guard bytes > 0 else { throw WebAccessError.tooLarge }
            let next = end == text.endIndex ? nil : offset + bytes
            if let next { positions[next] = end }
            return WebPage(title:title,url:url,text:String(text[start..<end]),nextOffset:next)
        }
    }
}
