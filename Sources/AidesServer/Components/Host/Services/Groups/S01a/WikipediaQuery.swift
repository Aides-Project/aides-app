import AidesCore
import CryptoKit
import Foundation

/// One approved read per page. A cursor conveys no authority to make another
/// request. The next invocation must pass the live policy again.
struct WikipediaQuery: Sendable {
    static let languages = ["en", "zh", "fr", "de", "ja", "es", "it", "pt", "ko", "ru"]
    let language: String
    let pageID: String?
    let agent: Bool
    let items: [URLQueryItem]
    private let binding: Data
    private let offset: Int
    var origin: String { "https://\(language).wikipedia.org" }

    init(operation: String, input: CJ, authority: [String]) throws {
        let invalid = ComponentAdapterError.invalid
        guard let fields = input.objectValue, fields.values.allSatisfy({ $0.stringValue != nil }),
              let language = fields["language"]?.stringValue, Self.languages.contains(language),
              !authority.isEmpty, !authority.contains("") else { throw invalid }
        self.language = language
        agent = operation.hasSuffix("agent")
        var query = ["action":"query", "format":"json", "formatversion":"2"]
        switch operation {
        case "search", "searchagent":
            guard Set(fields.keys).isSubset(of: ["language","query","cursor"]),
                  let term = fields["query"]?.stringValue, term.utf8.count <= 200,
                  !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  term.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
            binding = try JSONEncoder().encode(authority + [operation, language, term])
            pageID = nil
            query["list"] = "search"
            query["srsearch"] = term
            query["srnamespace"] = "0"
            query["srlimit"] = "10"
            query["srinfo"] = "totalhits"
            query["srprop"] = "snippet"
            if let token = fields["cursor"]?.stringValue, !token.isEmpty {
                let page = try Page.open(token, binding: binding)
                offset = page.sroffset
                query["sroffset"] = String(offset)
                query["continue"] = page.marker
            } else {
                offset = 0
            }
        case "article", "articleagent":
            guard fields.count == 2, let id = fields["pageid"]?.stringValue,
                  id.wholeMatch(of: /[1-9][0-9]{0,9}/) != nil else { throw invalid }
            pageID = id
            binding = Data()
            offset = 0
            query["pageids"] = id
            query["prop"] = "extracts|revisions|pageprops"
            query["redirects"] = "1"
            query["exintro"] = "1"
            query["explaintext"] = "1"
            query["rvprop"] = "ids|timestamp"
            query["ppprop"] = "wikibase_item|disambiguation"
            query["meta"] = "siteinfo"
            query["siprop"] = "rightsinfo"
        default: throw invalid
        }
        items = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    }

    func next(_ value: CJ) throws -> String? {
        // Only list=search is in this query. Reject extra continuation keys
        // instead of forwarding arbitrary response parameters to Wikimedia.
        guard pageID == nil, value.objectValue?.count == 2,
              let next = value["sroffset"]?.intValue, next > offset,
              let marker = value["continue"]?.stringValue, !marker.isEmpty, marker.utf8.count <= 128,
              marker.rangeOfCharacter(from: .controlCharacters) == nil,
              let initial = URL(string: origin + "/w/api.php") else { throw ServiceTransportError.pagination }
        var pages = ServicePagination(initial: initial, maxPages: 3)
        try pages.advance(cursor: String(offset))
        try pages.advance(cursor: String(next))
        guard next <= 1000 else { return nil }
        return try Page(sroffset: next, marker: marker).seal(binding: binding)
    }

    /// Never persist a query term. Bind the entire provider continuation to
    /// the exact input, current source grant and caller using a process key.
    private struct Page: Codable {
        static let key = SymmetricKey(size: .bits256)
        let sroffset: Int
        let marker: String
        enum CodingKeys: String, CodingKey { case sroffset, marker = "continue" }

        func seal(binding: Data) throws -> String {
            let payload = try JSONEncoder().encode(self)
            let tag = HMAC<SHA256>.authenticationCode(for: binding + payload, using: Self.key)
            return (Data(tag) + payload).base64EncodedString()
        }

        static func open(_ token: String, binding: Data) throws -> Self {
            guard token.utf8.count <= 1024, let data = Data(base64Encoded: token), data.count > 32,
                  data.base64EncodedString() == token,
                  HMAC<SHA256>.isValidAuthenticationCode(data.prefix(32), authenticating: binding + data.dropFirst(32), using: key)
            else { throw ServiceTransportError.pagination }
            return try JSONDecoder().decode(Self.self, from: data.dropFirst(32))
        }
    }
}
