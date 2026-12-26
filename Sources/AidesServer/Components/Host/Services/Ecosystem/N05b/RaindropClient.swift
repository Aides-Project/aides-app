import AidesCore
import Foundation

struct RaindropClient: Sendable {
    let generation: UUID
    let exchange: @Sendable (ServiceCommand, [String], [URLQueryItem]) async throws -> ServiceResponse
    static let size = 5

    func request(_ command: ServiceCommand, _ path: [String], query: [URLQueryItem] = []) async throws -> CJ {
        try Task.checkCancellation()
        let response = try await exchange(command, path, query)
        try Task.checkCancellation()
        try response.requireSuccess()
        guard [200,201].contains(response.status),
              let body = try? ComponentJSONDocument.decode(response.body, path: "raindrop",
                  unsignedNumberKeys: ["_id","$id","level","count"]),
              body["result"] == .bool(true) else { throw ComponentAdapterError.invalid }
        return body
    }

    /// Scope is always explicit. Never enumerate the entire account to
    /// recover a missing collection or infer membership from an item's name.
    func collectionName(_ id: Int) async throws -> String {
        let body = try await request(.get, ["collection",String(id)])
        guard let row = body["item"], row["_id"]?.intValue == id, row["access"]?["level"]?.intValue == 4,
              row["public"] == .bool(false), (row["collaborators"] ?? .null) == .null else {
            throw ComponentAdapterError.denied
        }
        return try RaindropValues.singleLine(row.field("title"), limit: 1024)
    }

    func bookmark(_ id: Int, collection: Int) async throws -> (RaindropBookmark, CJ) {
        let body = try await request(.get, ["raindrop",String(id)])
        guard let row = body["item"], row["_id"]?.intValue == id else { throw ComponentAdapterError.denied }
        return (try RaindropBookmark(row, collection: collection, generation: generation), row)
    }

    func current(_ input: CJ, collection: Int) async throws -> (RaindropBookmark, CJ) {
        let id = try RaindropValues.identifier(input["id"]?.stringValue)
        let (item, raw) = try await bookmark(id, collection: collection)
        guard input["version"] == .string(item.version) else { throw ComponentAdapterError.conflict }
        return (item,raw)
    }

    func browse(_ input: CJ, collection: Int) async throws -> CJ {
        let page = try RaindropValues.page(input)
        var query = [URLQueryItem(name:"page",value:String(page)),
                     URLQueryItem(name:"perpage",value:String(Self.size)),
                     URLQueryItem(name:"nested",value:"false")]
        if let term = input["search"]?.stringValue, !term.isEmpty {
            query.append(.init(name:"search",value:try RaindropValues.singleLine(term,limit:200)))
        }
        let name = try await collectionName(collection)
        let body = try await request(.get, ["raindrops",String(collection)], query: query)
        guard let rows = body["items"]?.arrayValue, rows.count <= Self.size else { throw ComponentAdapterError.invalid }
        var ids = Set<Int>(), safe = [CJ]()
        for row in rows {
            guard row["collection"]?["$id"]?.intValue == collection else { throw ComponentAdapterError.denied }
            guard let id = row["_id"]?.intValue, ids.insert(id).inserted else { throw ComponentAdapterError.invalid }
            if let item = try? RaindropBookmark(row, collection: collection, generation: generation) {
                safe.append(item.projection)
            }
        }
        let more = rows.count == Self.size && (body["count"]?.intValue ?? Int.max) > (page + 1) * Self.size
        let next = more && page < 999999 ? String(page + 1) : ""
        return .object(["collectionName":.string(name),"items":.array(safe),
                        "skipped":.int(rows.count-safe.count),"next":.string(next)])
    }

    /// A single-bookmark read carries its collection and version. The global
    /// highlights feed lacks both proofs, so it cannot authorize disclosure.
    func highlights(_ input: CJ, collection: Int) async throws -> CJ {
        let page = try RaindropValues.page(input)
        _ = try await collectionName(collection)
        let (item, raw) = try await current(input, collection: collection)
        guard let highlights = raw["highlights"]?.arrayValue else { throw ComponentAdapterError.invalid }
        let next = highlights.count > (page + 1) * Self.size ? String(page + 1) : ""
        var ids = Set<String>()
        let excerpts: [CJ] = try highlights.dropFirst(page * Self.size).prefix(Self.size).map { value in
            let key = try value.field("_id"), text = try value.field("text")
            guard key.wholeMatch(of: /[A-Za-z0-9_-]{1,96}/) != nil, ids.insert(key).inserted,
                  value["raindropRef"] == nil || value["raindropRef"]?.intValue == item.id,
                  let stamp = (value["lastUpdate"] ?? value["created"])?.stringValue else {
                throw ComponentAdapterError.invalid
            }
            let preview = text.unicodeScalars.count > 240 ? String(text.unicodeScalars.prefix(240)) + "…" : text
            return .object(["id":.string(key),"source":.string("Raindrop.io"),"collection":.string(String(collection)),
                            "link":.string(item.link),"bookmark":.string(String(item.id)),"text":.string(preview),
                            "updated":.string(try RaindropValues.timestamp(stamp)), "next":.string(next)])
        }
        return .object(["items":.array(excerpts)])
    }
}
