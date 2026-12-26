import AidesCore
import Foundation

enum EcoN20b: ServiceAdapter {
    static let origin = "https://books.googleapis.com"
    static let routes: [ServiceRoute] = {
        func library(_ operation: String, _ keys: Set<String>, write: Bool = false) -> ServiceRoute {
            ServiceRoute(profile: "googlebookslibrary", operation: operation, action: write ? "update" : "read",
                         origin: origin, endpoint: .official(origin + "/books/v1"), methods: ["oauth"],
                         scopes: ["library"], callers: ["view"], inputs: keys,
                         requiresResource: operation != "shelves", uses: [.display])
        }
        let change: Set<String> = ["resource","volume","visibility","revision","shelf"]
        return [
            ServiceRoute(profile: "googlebooks", operation: "search", action: "read", origin: origin,
                         endpoint: .official(origin + "/books/v1"), methods: ["token"], scopes: ["search"],
                         callers: ["view"], inputs: ["query","language","start"], requiresResource: false, uses: [.display]),
            library("shelves", []), library("volumes", ["resource","start"]),
            library("review", ["resource","volume"]), library("add", change, write: true),
            library("remove", change, write: true)
        ]
    }()

    static func execute(_ session: ServiceSession) async throws -> CJ {
        try GoogleBooksDistribution.require()
        let route = session.route, request = session.request, account = try session.principal()
        guard account.origin == origin, request.binding.entry == route.profile,
              account.entry == route.profile, account.declaration == route.profile,
              request.operation["connection"] == .string(route.profile), request.caller == "view",
              route.methods == [account.method], account.scopes == route.scopes,
              request.input.objectValue?.values.allSatisfy({ $0.stringValue != nil }) == true
        else { throw ComponentAdapterError.denied }
        if route.requiresResource {
            guard let id = request.selector, request.input["resource"] == .string(id),
                  request.settings["resources"] == .array([.string(id)]) else { throw ComponentAdapterError.denied }
        } else if request.selector != nil { throw ComponentAdapterError.denied }
        let client = GoogleBooksClient(generation: account.generation) { command, path, parameters in
            let query = parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            let reply = try await session.send(command, path: path, query: query, limit: 512 * 1024)
            if case .googleBooksVolume = command, [400,401,403,404,429].contains(reply.status) {
                session.rejectSpecializedMutation()
            }
            return reply
        }
        let result = try await client.perform(route.operation, request.input)
        guard try JSONEncoder.sortedComponent(result).count <= 32 * 1024 else { throw ComponentAdapterError.limit }
        return result
    }
}

struct GoogleBooksClient: Sendable {
    let generation: UUID
    let send: @Sendable (ServiceCommand, [String], [String:String]) async throws -> ServiceResponse
    static let shelves = ["mylibrary","bookshelves"]
    static let size = 10

    func perform(_ operation: String, _ input: CJ) async throws -> CJ {
        try Task.checkCancellation()
        guard let route = EcoN20b.routes.first(where: { $0.operation == operation }),
              let fields = input.objectValue, route.inputs.isSuperset(of: fields.keys),
              fields.values.allSatisfy({ $0.stringValue != nil }) else { throw ComponentAdapterError.invalid }
        switch operation {
        case "search": return try await volumes(input, shelf: nil)
        case "shelves": return try await list()
        default:
            guard let shelf = fields["resource"]?.stringValue,
                  shelf.wholeMatch(of: /0|[1-9][0-9]{0,9}/) != nil else { throw ComponentAdapterError.denied }
            if operation == "volumes" { return try await volumes(input, shelf: shelf) }
            return try await change(operation, input, shelf: shelf)
        }
    }

    static func check(_ response: ServiceResponse) throws {
        switch response.status {
        case 400: throw ComponentAdapterError.invalid
        case 404: throw ComponentAdapterError.unavailable
        case 429: throw ComponentAdapterError.limit
        case 403:
            let error = try? ComponentJSONDocument.decode(response.body, path: "books")
            let reason = error?["error"]?["errors"]?.list.first?["reason"]?.text
            if let reason, ["quotaExceeded","dailyLimitExceeded","rateLimitExceeded","userRateLimitExceeded"].contains(reason) {
                throw ComponentAdapterError.limit
            }
            throw ComponentAdapterError.denied
        default: try response.requireSuccess()
        }
    }

    func get(_ path: [String], _ parameters: [String:String]) async throws -> CJ {
        try Task.checkCancellation()
        let response = try await send(.get, path, parameters)
        try Task.checkCancellation()
        try Self.check(response)
        guard response.status == 200, OAuthStandardService.isJSON(response),
              let doc = try? ComponentJSONDocument.decode(response.body, path: "books"),
              doc.objectValue != nil, doc["error"] == nil else { throw ComponentAdapterError.invalid }
        return doc
    }

    /// Both ISBN checksums include the check digit. A title query is never
    /// silently converted to an identifier based solely on its length.
    static func isbn(_ text: String) -> String? {
        let value = text.uppercased().filter { $0 != "-" && $0 != " " }
        guard value.wholeMatch(of: /[0-9]{9}[0-9X]|97[89][0-9]{10}/) != nil else { return nil }
        var sum = 0
        for (i, digit) in value.enumerated() {
            let weight = value.count == 10 ? 10 - i : (i.isMultiple(of: 2) ? 1 : 3)
            sum += (digit.wholeNumberValue ?? 10) * weight
        }
        return sum.isMultiple(of: value.count == 10 ? 11 : 10) ? value : nil
    }

    private func volumes(_ input: CJ, shelf: String?) async throws -> CJ {
        let raw = input["start"]?.text ?? "0"
        guard let start = Int(raw), String(start) == raw, (0...999990).contains(start) else {
            throw ComponentAdapterError.invalid
        }
        var params = ["startIndex": raw, "maxResults": String(Self.size),
            "fields": "totalItems,items(id,volumeInfo(title,subtitle,authors,publisher,publishedDate,language,industryIdentifiers),accessInfo(country))"]
        let path: [String]
        if let shelf {
            path = Self.shelves + [shelf,"volumes"]
            params["showPreorders"] = "true"
        } else {
            guard var query = input["query"]?.stringValue, query.count <= 200 else { throw ComponentAdapterError.invalid }
            try HostAccount.validate(query, limit: 800)
            if query.lowercased().hasPrefix("isbn:") {
                guard let isbn = Self.isbn(String(query.dropFirst(5))) else { throw ComponentAdapterError.invalid }
                query = "isbn:" + isbn
            }
            let language = input["language"]?.text ?? ""
            if !language.isEmpty {
                guard language.wholeMatch(of: /[a-z]{2}/) != nil else { throw ComponentAdapterError.invalid }
                params["langRestrict"] = language
            }
            path = ["volumes"]
            params["q"] = query
            params["printType"] = "books"
        }
        let page = try await get(path, params)
        guard let total = page["totalItems"]?.intValue, total >= 0,
              let rows = page["items"]?.arrayValue ?? (page["items"] == nil && total <= start ? [] : nil),
              !rows.isEmpty || total <= start, rows.count <= Self.size,
              total > 0 || rows.isEmpty else { throw ComponentAdapterError.invalid }
        let results = try rows.map(Self.volume)
        let status: CJ = .object(["start":.int(start), "total":.int(total),
                                  "checked":.string(Date.now.ISO8601Format())])
        return .object(["items":.array(results), "summary":.array([status])])
    }

    static func validVolume(_ id: String) -> Bool { id.wholeMatch(of: /[A-Za-z0-9_-]{1,64}/) != nil }

    static func volume(_ row: CJ) throws -> CJ {
        guard let id = row["id"]?.stringValue, validVolume(id), let info = row["volumeInfo"],
              let title = info["title"]?.stringValue, !title.isEmpty else { throw ComponentAdapterError.invalid }
        // The canonical book page enforces region-specific preview rights.
        // Do not forward provider-supplied URLs, cover images or preview text.
        var item: [String:CJ] = ["volume":.string(id), "title":.string(title),
                                "link":.string("https://books.google.com/books?id=" + id)]
        for name in ["subtitle","publisher","publishedDate","language"] {
            if let text = info[name]?.stringValue, !text.isEmpty { item[name] = .string(text) }
        }
        if let authors = info["authors"]?.strings, !authors.isEmpty { item["authors"] = .string(authors.joined(separator:", ")) }
        for identifier in info["industryIdentifiers"]?.list ?? [] {
            guard let raw = identifier["identifier"]?.stringValue, let code = isbn(raw),
                  identifier["type"] == .string("ISBN_" + String(code.count)) else { continue }
            item["isbn" + String(code.count)] = .string(code)
        }
        if let country = row["accessInfo"]?["country"]?.stringValue,
           country.wholeMatch(of: /[A-Z]{2}/) != nil { item["country"] = .string(country) }
        return .object(item)
    }
}
