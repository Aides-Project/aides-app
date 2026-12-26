import AidesCore
import Foundation

/// One human submission selects one immutable GET. Never follow provider links,
/// including /isbn redirects. Search ISBN against the matching edition fields.
struct OpenLibraryQuery: Sendable {
    static let pageSize = 8
    static let inputs: Set<String> = ["mode", "query", "page", "language", "publisher"]
    private static let fields = "key,title,author_name,edition_count,first_publish_year,editions,editions.key,editions.title,editions.isbn,editions.language,editions.publisher,editions.publish_date"

    enum Scope: Sendable {
        case works(isbn: String?)
        case editions(work: String)
        case edition(id: String)
    }
    let scope: Scope
    let page: Int
    let path: [String]
    let parameters: [URLQueryItem]
    var offset: Int { (page - 1) * Self.pageSize }

    init(_ input: CJ) throws {
        let invalid = ComponentAdapterError.invalid
        guard let fields = input.objectValue, Set(fields.keys).isSubset(of: Self.inputs),
              fields.values.allSatisfy({ $0.stringValue != nil }),
              let mode = fields["mode"]?.stringValue else { throw invalid }
        func value(_ key: String, _ length: Int) throws -> String {
            let raw = fields[key]?.stringValue ?? ""
            guard raw.count <= length, raw.utf8.count <= length * 4,
                  raw.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
            return raw.trimmingCharacters(in: .whitespaces)
        }
        let query = try value("query", 160)
        let language = try value("language", 3).lowercased()
        let publisher = try value("publisher", 80)
        let raw = try value("page", 4)
        guard let number = Int(raw.isEmpty ? "1" : raw), (1...1000).contains(number),
              raw.isEmpty || raw == String(number), !query.isEmpty else { throw invalid }
        page = number
        let limit = URLQueryItem(name: "limit", value: String(Self.pageSize))
        switch mode {
        case "editions":
            guard Self.valid(query, work: true), language.isEmpty, publisher.isEmpty else { throw invalid }
            scope = .editions(work: query)
            path = ["works", query, "editions.json"]
            parameters = [limit, .init(name: "offset", value: String((number - 1) * Self.pageSize))]
        case "edition":
            guard Self.valid(query, work: false), language.isEmpty, publisher.isEmpty, number == 1 else { throw invalid }
            scope = .edition(id: query)
            path = ["books", query + ".json"]
            parameters = []
        case "isbn", "author", "title":
            func phrase(_ text: String) throws -> String {
                guard text.contains(where: { $0.isLetter || $0.isNumber }),
                      !text.contains("\""), !text.contains("\\") else { throw invalid }
                return "\"" + text + "\""
            }
            var expression: String
            if mode == "isbn" {
                guard let isbn = Self.isbn(query) else { throw invalid }
                scope = .works(isbn: isbn)
                expression = "isbn:" + isbn
            } else {
                scope = .works(isbn: nil)
                expression = mode + ":" + (try phrase(query))
            }
            if !language.isEmpty {
                guard language.wholeMatch(of: /[a-z]{3}/) != nil else { throw invalid }
                expression += " AND language:" + language
            }
            if !publisher.isEmpty { expression += " AND publisher:" + (try phrase(publisher)) }
            path = ["search.json"]
            parameters = [.init(name: "q", value: expression), .init(name: "fields", value: Self.fields),
                          limit, .init(name: "page", value: String(number))]
        default: throw invalid
        }
    }

    static func valid(_ id: String, work: Bool) -> Bool {
        id.wholeMatch(of: /OL[1-9][0-9]{0,14}[WM]/) != nil && id.hasSuffix(work ? "W" : "M")
    }

    static func isbn(_ raw: String) -> String? {
        guard raw.utf8.count <= 32 else { return nil }
        let code = raw.filter { $0 != " " && $0 != "-" }.uppercased()
        if code.wholeMatch(of: /[0-9]{9}[0-9X]/) != nil, !code.allSatisfy({ $0 == "0" }) {
            var sum = 0
            for (i, digit) in code.enumerated() { sum += (10 - i) * (digit.wholeNumberValue ?? 10) }
            return sum.isMultiple(of: 11) ? code : nil
        }
        guard code.wholeMatch(of: /97[89][0-9]{10}/) != nil, !code.hasPrefix("9790") else { return nil }
        var sum = 0
        for (i, digit) in code.utf8.enumerated() { sum += (i.isMultiple(of: 2) ? 1 : 3) * Int(digit - 48) }
        return sum.isMultiple(of: 10) ? code : nil
    }
}
