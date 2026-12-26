import AidesCore
import Foundation

struct TraktAPI: Sendable {
    let subject: String
    let generation: UUID
    let now: Date
    let send: @Sendable ([String], [URLQueryItem], ServiceCommand?) async throws -> ServiceResponse
    static let invalid = ComponentAdapterError.invalid
    static let conflict = ComponentAdapterError.conflict

    static func decode(_ reply: ServiceResponse, history: Bool = false) throws -> CJ {
        switch reply.status {
        case 200,201: break
        case 401: throw ComponentAdapterError.denied
        case 402,403,420,423,426: throw TraktAccess.restricted
        case 404: throw TraktAccess.notFound
        case 429: throw TraktAccess.rateLimited
        case 500...599: throw TraktAccess.unavailable
        default: try reply.requireSuccess(); throw invalid
        }
        guard OAuthStandardService.isJSON(reply) else { throw invalid }
        // ComponentJSONDocument accepts only object roots. Keep its duplicate
        // member and numeric checks for both Trakt arrays and objects.
        var envelope = Data(#"{"payload":"#.utf8)
        envelope.append(reply.body)
        envelope.append(125)
        let document = try ComponentJSONDocument.decode(envelope, path: "trakt", maxDepth: 24,
            unsignedNumberKeys: ["trakt","id","season","number","play_count"])
        guard document.objectValue?.count == 1, let value = document["payload"],
              value.arrayValue != nil || value.objectValue != nil else { throw invalid }
        guard history else { return value }
        // CJ stores numbers as Double. Decode IDs again without rounding, then
        // keep them as decimal strings until the dedicated undo command.
        struct Play: Decodable { let id: Int64 }
        let ids = try JSONDecoder().decode([Play].self, from: reply.body)
        guard let rows = value.arrayValue, rows.count == ids.count,
              Set(ids.map(\.id)).count == ids.count else { throw invalid }
        return .array(try zip(rows, ids).map { row, play in
            guard var fields = row.objectValue, play.id > 0 else { throw invalid }
            fields["id"] = .string(String(play.id))
            return .object(fields)
        })
    }

    static let extended = URLQueryItem(name: "extended", value: "full")

    func get(_ path: [String], _ query: [URLQueryItem] = []) async throws -> CJ {
        try Self.decode(await send(path, query, nil))
    }

    func settings() async throws -> CJ {
        let value = try await get(["users","settings"])
        guard try TraktIdentity.subject(value) == subject else { throw ComponentAdapterError.denied }
        return value
    }

    struct Page {
        let rows: [CJ]
        let next: Int?
        let total: Int?
    }

    func page(_ path: [String], number: Int, limit: Int = 10, extra: [URLQueryItem] = []) async throws -> Page {
        guard (1...9999).contains(number) else { throw Self.invalid }
        let query = extra + [Self.extended, .init(name:"page", value:String(number)), .init(name:"limit", value:String(limit))]
        let response = try await send(path, query, nil)
        let body = try Self.decode(response, history: path.starts(with: ["sync","history"]))
        guard let rows = body.arrayValue, rows.count <= limit,
              response.headers["x-pagination-page"] == String(number),
              response.headers["x-pagination-limit"] == String(limit) else { throw Self.invalid }
        if path == ["sync","progress","up_next"] {
            // Trakt explicitly documents placeholder counts here.
            return Page(rows: rows, next: rows.isEmpty ? nil : number + 1, total: nil)
        }
        guard let total = response.headers["x-pagination-item-count"].flatMap(Int.init),
              let pages = response.headers["x-pagination-page-count"].flatMap(Int.init),
              (0...100_000_000).contains(total), pages == (total + limit - 1) / limit || (total == 0 && pages == 1),
              rows.count == min(limit, max(0, total - (number - 1) * limit)) else { throw Self.invalid }
        return Page(rows: rows, next: number < pages ? number + 1 : nil, total: total)
    }

    static func number(_ value: String?, range: ClosedRange<Int> = 1...9_007_199_254_740_991) throws -> Int {
        guard let value, let integer = Int(value), range.contains(integer), String(integer) == value else { throw invalid }
        return integer
    }

    static func id(_ value: CJ?) throws -> String {
        guard let n = value?["ids"]?["trakt"]?.intValue, n > 0, n <= 9_007_199_254_740_991 else { throw invalid }
        return String(n)
    }

    static func instant(_ text: String?) throws -> Date {
        guard let text, let date = (try? Date(text, strategy: .iso8601.time(includingFractionalSeconds:true)))
            ?? (try? Date(text, strategy: .iso8601)) else { throw invalid }
        return date
    }

    static func result(_ items: [CJ], next: Int? = nil, status: String? = nil, unknown: Int? = nil) -> CJ {
        var output: [String:CJ] = [
            "items": .array(items), "status": .string(status ?? (items.isEmpty ? "empty" : "ok"))
        ]
        if let next { output["next"] = .string(String(next)) }
        if let unknown { output["unknown"] = .int(unknown) }
        return .object(output)
    }

    func stamp(_ row: [String:CJ]) throws -> String {
        try TaskBasis.fingerprint([CJ.string(subject), .string(generation.uuidString), .object(row)])
    }
}
