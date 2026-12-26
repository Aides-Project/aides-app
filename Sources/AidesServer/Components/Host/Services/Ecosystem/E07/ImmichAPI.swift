import AidesCore
import CryptoKit
import Foundation

/// The only path-bearing values are UUIDs from a bound resource, a server
/// response or a sealed selection. Never follow URLs embedded in metadata.
struct ImmichAPI: Sendable {
    typealias Exchange = @Sendable (ServiceCommand, [String], [URLQueryItem], Int) async throws -> ServiceResponse
    let resource: String
    let user: String
    let albumID: String
    let destinationID: String?
    let authority: String
    let exchange: Exchange

    static func uuid(_ raw: String) throws -> String {
        guard raw.wholeMatch(of: /[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/) != nil
        else { throw ComponentAdapterError.invalid }
        return raw
    }

    static func identifiers(_ resource: String) throws -> [String] {
        let parts = try resource.components(separatedBy:"/").map(Self.uuid)
        guard (2...3).contains(parts.count), Set(parts).count == parts.count
        else { throw ComponentAdapterError.denied }
        return parts
    }

    init(resource: String, authority: String, exchange: @escaping Exchange) throws {
        let parts = try Self.identifiers(resource)
        guard !authority.isEmpty else { throw ComponentAdapterError.denied }
        self.resource = resource
        self.user = parts[0]
        self.albumID = parts[1]
        self.destinationID = parts.count == 3 ? parts[2] : nil
        self.authority = authority
        self.exchange = exchange
    }

    func send(_ command: ServiceCommand, _ path: [String], query: [URLQueryItem] = [],
              limit: Int = 512 << 10) async throws -> ServiceResponse {
        try Task.checkCancellation()
        let response = try await exchange(command, ["api"] + path, query, limit)
        try Task.checkCancellation()
        guard response.body.count <= limit else { throw ComponentAdapterError.limit }
        switch response.status {
        case 404,410: throw ComponentAdapterError.conflict
        case 429,503: throw SyncFailure.rateLimited(seconds:response.retryAfter ?? 60)
        case 200,201: return response
        default:
            try response.requireSuccess()
            throw ComponentAdapterError.invalid
        }
    }

    func json(_ path: [String], command: ServiceCommand = .get, query: [URLQueryItem] = []) async throws -> CJ {
        let response = try await send(command,path,query:query)
        var data = Data(#"{"result":"#.utf8)
        data.append(response.body)
        data.append(125)
        guard OAuthStandardService.isJSON(response),
              let value = try? ComponentJSONDocument.decode(data,path:"immich",maxDepth:20),
              value.objectValue?.count == 1, let result = value["result"] else { throw ComponentAdapterError.invalid }
        return result
    }

    func identify() async throws -> Int {
        let version = try await json(["server","version"])
        guard let major = version["major"]?.intValue, let minor = version["minor"]?.intValue,
              minor >= 0, (version["patch"]?.intValue ?? -1) >= 0,
              (major == 2 && minor >= 6) || major == 3 else { throw ComponentAdapterError.unavailable }
        guard try await json(["users","me"])["id"] == .string(user) else { throw ComponentAdapterError.denied }
        return major
    }

    struct Album: Equatable, Codable, Sendable {
        let id: String
        let name: String
        let updated: String
        let writable: Bool
    }

    func album(_ id: String, major: Int) async throws -> Album {
        let query: [URLQueryItem] = major == 2 ? [.init(name:"withoutAssets",value:"true")] : []
        let info = try await json(["albums",Self.uuid(id)],query:query)
        guard info["id"] == .string(id), let shared = info["shared"]?.boolValue,
              let link = info["hasSharedLink"]?.boolValue, let users = info["albumUsers"]?.arrayValue,
              let name = info["albumName"]?.stringValue, Self.validName(name),
              let date = info["updatedAt"]?.stringValue, Self.timestamp(date)
        else { throw ComponentAdapterError.invalid }
        let owner: String
        if major == 2 {
            owner = try Self.uuid(info.field("ownerId"))
        } else {
            guard let first = users.first, first["role"] == .string("owner"), let person = first["user"]
            else { throw ComponentAdapterError.denied }
            owner = try Self.uuid(person.field("id"))
        }
        let others = major == 2 ? users[...] : users.dropFirst()
        guard owner == user || shared && others.contains(where:{ $0["user"]?["id"] == .string(user) })
        else { throw ComponentAdapterError.denied }
        return Album(id:id,name:name,updated:date,writable:owner == user && !link && !shared && others.isEmpty)
    }

    static func validName(_ name: String) -> Bool {
        (1...256).contains(name.utf8.count) && name.rangeOfCharacter(from:.controlCharacters) == nil &&
        !name.unicodeScalars.contains { $0.properties.isBidiControl } && !name.contains(where:\.isNewline)
    }

    static func timestamp(_ date: String) -> Bool {
        guard date.utf8.count <= 40, date.hasSuffix("Z") || date.hasSuffix("+00:00") else { return false }
        return (try? Date(date,strategy:.iso8601)) != nil ||
               (try? Date(date,strategy:Date.ISO8601FormatStyle(includingFractionalSeconds:true))) != nil
    }

    struct Asset: Codable, Equatable, Sendable {
        let id: String
        let owner: String
        let updated: String
        let checksum: String
        let created: String
        let online: Bool

        init(_ value: CJ) throws {
            guard value["visibility"] == .string("timeline"), value["type"] == .string("IMAGE"),
                  value["isTrashed"] == .bool(false), let offline = value["isOffline"]?.boolValue,
                  let created = value["fileCreatedAt"]?.stringValue, ImmichAPI.timestamp(created),
                  let updated = value["updatedAt"]?.stringValue, ImmichAPI.timestamp(updated),
                  let hash = value["checksum"]?.stringValue, hash.count <= 64,
                  let data = Data(base64Encoded:hash), [20,32].contains(data.count)
            else { throw ComponentAdapterError.denied }
            self.id = try ImmichAPI.uuid(value.field("id"))
            self.owner = try ImmichAPI.uuid(value.field("ownerId"))
            self.updated = updated
            self.checksum = hash
            self.created = created
            self.online = !offline
        }
    }

    static func day(_ day: String) throws -> String {
        let fields = day.components(separatedBy:"-").compactMap { Int($0) }
        guard day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil, fields.count == 3,
              fields[0] > 0, DateComponents(year:fields[0],month:fields[1],day:fields[2])
                .isValidDate(in:Calendar(identifier:.gregorian)) else { throw ComponentAdapterError.invalid }
        return day
    }

    /// Use the v2.6/v3 album-confined metadata API. Never fall back to a
    /// library-wide query or a smart search. Pagination tokens are page numbers.
    func search(_ album: String, filters: CJ = .object([:]), id: String? = nil) async throws -> ([Asset],Int) {
        let page = filters["page"]?.intValue ?? 1
        let from = filters["from"]?.stringValue ?? "", to = filters["to"]?.stringValue ?? ""
        let tag = filters["tag"]?.stringValue ?? ""
        guard (1...10000).contains(page), from.isEmpty || to.isEmpty || from <= to,
              album == albumID || album == destinationID else { throw ComponentAdapterError.invalid }
        let size = id == nil ? 12 : 1
        var args: [String:CJ] = [
            "albumIds":.array([.string(album)]),"type":.string("IMAGE"),"visibility":.string("timeline"),
            "withDeleted":.bool(false),"withPeople":.bool(false),"withExif":.bool(false),
            "withStacked":.bool(false),"page":.int(page),"size":.int(size)
        ]
        if !from.isEmpty { args["takenAfter"] = .string(try Self.day(from) + "T00:00:00.000Z") }
        if !to.isEmpty { args["takenBefore"] = .string(try Self.day(to) + "T23:59:59.999Z") }
        if !tag.isEmpty { args["tagIds"] = .array([.string(try Self.uuid(tag))]) }
        if let id { args["id"] = .string(try Self.uuid(id)) }
        let result = try await json(["search","metadata"],command:.query(.object(args)))
        guard let assets = result["assets"], let rows = assets["items"]?.arrayValue, rows.count <= size,
              assets["count"] == .int(rows.count), let next = assets["nextPage"],
              next == .null || (id == nil && !rows.isEmpty && next == .string(String(page + 1)))
        else { throw ComponentAdapterError.invalid }
        let values = try rows.map(Asset.init)
        guard Set(values.map(\.id)).count == values.count,
              values.allSatisfy({ asset in
                  let day = String(asset.created.prefix(10))
                  return (id == nil || asset.id == id) && (from.isEmpty || day >= from) && (to.isEmpty || day <= to)
              }) else { throw ComponentAdapterError.conflict }
        return (values,next == .null ? 0 : page + 1)
    }
}
