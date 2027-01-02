// A provider has no workspace, conversation, session cookies or model credentials.
// All offsets refer to UTF-8 bytes of the extracted text, starting at zero.
protocol WebAccess: Sendable {
    func search(query: String) async throws -> [WebHit]
    func open(url: String, offset: Int) async throws -> WebPage
}

struct WebHit: Sendable {
    let title: String
    let url: String
    let snippet: String
}

struct WebPage: Sendable {
    let title: String
    let url: String
    let text: String
    let nextOffset: Int?
    var cached: Bool = false
}

enum WebAccessError: Error, Sendable {
    case invalidURL, denied, unavailable, unsupported, tooLarge, invalidOffset, timedOut, blocked
}
