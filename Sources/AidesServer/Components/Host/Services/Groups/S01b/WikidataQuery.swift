import AidesCore
import CryptoKit
import Foundation

/// One approved page or one explicitly selected item. No endpoint, language
/// fallback, secondary requests or caller-supplied query parameters.
struct WikidataQuery: Sendable {
    static let path = ["w", "api.php"]
    static let limit = 4 << 20
    private static let key = SymmetricKey(size: .bits256)
    let language: String
    let agent: Bool
    let qid: String?
    let keyword: String?
    let offset: Int
    let parameters: [URLQueryItem]
    private let scope: [String]

    static func validID(_ value: String) -> Bool {
        value.wholeMatch(of: /Q[1-9][0-9]{0,11}/) != nil
    }

    init(operation: String, input: CJ, sources: [String], now: Date = .now) throws {
        let invalid = ComponentAdapterError.invalid
        guard let fields = input.objectValue, let language = input["language"]?.stringValue,
              PublicCatalog.languages.contains(language), !sources.isEmpty else { throw invalid }
        self.language = language
        agent = operation.hasSuffix("agent")
        var query = ["format": "json"]
        switch operation {
        case "searchentities", "searchentitiesagent":
            guard Set(fields.keys).isSubset(of: ["language","query","cursor"]),
                  let raw = input["query"]?.stringValue, raw.utf8.count <= 200,
                  raw.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                  input["cursor"] == nil || input["cursor"]?.stringValue != nil else { throw invalid }
            let text = raw.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { throw invalid }
            keyword = text
            qid = nil
            scope = [operation,language,text] + sources.sorted()
            query["action"] = "wbsearchentities"
            query["type"] = "item"
            query["language"] = language
            query["uselang"] = language
            query["limit"] = "10"
            query["search"] = text
            if let cursor = input["cursor"]?.stringValue, !cursor.isEmpty {
                offset = try Self.open(cursor, scope: scope, now: now)
                query["continue"] = String(offset)
            } else {
                offset = 0
            }
        case "getentity", "getentityagent":
            guard fields.count == 2, let id = input["qid"]?.stringValue, Self.validID(id) else { throw invalid }
            qid = id
            keyword = nil
            scope = []
            offset = 0
            query["action"] = "wbgetentities"
            query["ids"] = id
            query["props"] = "info|labels|descriptions|sitelinks|claims"
            query["redirects"] = "no"
            query["languages"] = PublicCatalog.languages.joined(separator: "|")
            query["sitefilter"] = PublicCatalog.languages.map { $0 + "wiki" }.joined(separator: "|")
        default: throw invalid
        }
        parameters = query.keys.sorted().map { URLQueryItem(name: $0, value: query[$0]) }
    }

    // Sign only a returned offset. Neither the search text nor grant pins
    // travel in the token. Operation and live source pins bind the caller.
    func next(_ value: CJ, now: Date = .now) throws -> String {
        guard let position = value.intValue, position > offset, position <= 1000, keyword != nil
        else { throw ServiceTransportError.pagination }
        let initial = try ServiceEndpoint(official: "https://www.wikidata.org").url(segments: Self.path)
        var pages = ServicePagination(initial: initial)
        if offset > 0 { try pages.advance(cursor: String(offset)) }
        try pages.advance(cursor: String(position))
        let prefix = "\(position):\(Int(now.timeIntervalSince1970) + 900)"
        let data = try JSONEncoder().encode(scope + [prefix])
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: Self.key)
        return prefix + ":" + Data(mac).base64EncodedString()
    }

    private static func open(_ cursor: String, scope: [String], now: Date) throws -> Int {
        let parts = cursor.split(separator: ":", omittingEmptySubsequences: false)
        guard cursor.utf8.count <= 1024, parts.count == 3,
              let position = Int(parts[0]), (1...1000).contains(position),
              let expires = Int(parts[1]), Double(expires) > now.timeIntervalSince1970,
              let mac = Data(base64Encoded: String(parts[2])), mac.base64EncodedString() == parts[2],
              HMAC<SHA256>.isValidAuthenticationCode(mac,
                authenticating: try JSONEncoder().encode(scope + [parts.prefix(2).joined(separator: ":")]),
                using: key) else { throw ComponentAdapterError.invalid }
        return position
    }
}
