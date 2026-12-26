import AidesCore
import CryptoKit
import Foundation

/// All endpoints are relative to the selected tenant. API 9 has a stable
/// task representation on both v9 and v10 servers. Never drop the version
/// header or replay a rejected mutation on another protocol.
struct PaperlessAPI: Sendable {
    typealias Exchange = @Sendable (ServiceCommand, [String], [URLQueryItem], [String:String], Int) async throws -> ServiceResponse
    let tag: Int
    let scope: String
    let input: CJ
    var endpoint: ServiceEndpoint? = nil
    let exchange: Exchange
    static let pageSize = 6
    static let docs = ["api","documents"]
    static let fields = "id,title,created,modified,correspondent,tags,user_can_change,deleted_at,root_document,versions"
    private static let key = SymmetricKey(size: .bits256)

    // References are short-lived host process attestations, never grants.
    // A caller cannot substitute a task from another tag, tenant or binding.
    func seal(_ purpose: String, _ fields: [String]) throws -> String {
        let message = try JSONEncoder().encode([scope,String(tag),purpose] + fields)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: Self.key)).base64EncodedString()
    }

    func request(_ path: [String], _ query: [String:String] = [:], command: ServiceCommand = .get,
                 limit: Int = 1 << 20) async throws -> ServiceResponse {
        try Task.checkCancellation()
        let items = query.sorted { $0.key < $1.key }.map { URLQueryItem(name:$0.key, value:$0.value) }
        let response = try await exchange(command, path, items, ["Accept":"application/json; version=9"], limit)
        try Task.checkCancellation()
        switch response.status {
        case 404, 410: throw ComponentAdapterError.conflict
        case 406: throw ComponentAdapterError.unavailable
        case 400: throw ComponentAdapterError.invalid
        case 429, 503: throw SyncFailure.rateLimited(seconds: response.retryAfter ?? 60)
        default: try response.requireSuccess()
        }
        guard response.status == 200, ["9","10"].contains(response.headers["x-api-version"]),
              response.headers["x-version"]?.isEmpty == false else { throw ComponentAdapterError.unavailable }
        guard response.body.count <= limit else { throw ComponentAdapterError.limit }
        return response
    }

    func json(_ path: [String], _ query: [String:String] = [:], command: ServiceCommand = .get) async throws -> CJ {
        let response = try await request(path, query, command: command)
        var data = Data(#"{"payload":"#.utf8)
        data.append(response.body)
        data.append(125)
        guard let doc = try? ComponentJSONDocument.decode(data, path:"paperless", unsignedNumberKeys:["id"]),
              doc.objectValue?.count == 1, let payload = doc["payload"] else { throw ComponentAdapterError.invalid }
        return payload
    }

    static func id(_ value: CJ?) throws -> Int {
        guard let number = value?.intValue, (1...Int(Int32.max)).contains(number)
        else { throw ComponentAdapterError.invalid }
        return number
    }

    static func decimal(_ text: String) throws -> Int {
        guard let id = Int(text), String(id) == text else { throw ComponentAdapterError.invalid }
        return try Self.id(.int(id))
    }

    static func day(_ text: String) throws -> String {
        let p = text.split(separator:"-").compactMap { Int($0) }
        guard text.wholeMatch(of:/[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil, p.count == 3, p[0] > 0,
              DateComponents(year:p[0],month:p[1],day:p[2]).isValidDate(in:Calendar(identifier:.gregorian))
        else { throw ComponentAdapterError.invalid }
        return text
    }

    func value(_ field: String, limit: Int = 200) throws -> String {
        guard let raw = input[field] else { return "" }
        guard let text = raw.stringValue, text.utf8.count <= limit, text.rangeOfCharacter(from:.controlCharacters) == nil
        else { throw ComponentAdapterError.invalid }
        return text.trimmingCharacters(in:.whitespaces)
    }

    func filters(count: Bool) throws -> [String:String] {
        let page = (input["page"] ?? .int(1)).intValue
        guard let page, (1...10000).contains(page) else { throw ComponentAdapterError.invalid }
        var query = ["page":String(page), "page_size":String(count ? 1 : Self.pageSize),
                     "fields":count ? "id,tags" : Self.fields, "ordering":"-id"]
        let tags = try value("tag")
        query["tags__id__all"] = try tags.isEmpty ? String(tag) : Set([tag, Self.decimal(tags)]).sorted().map(String.init).joined(separator:",")
        for (key,field) in [("search","query"),("title","title__icontains"),("correspondent","correspondent__name__icontains")] {
            let raw = try value(key)
            if !raw.isEmpty { query[field] = raw }
        }
        let from = try value("from"), to = try value("to")
        if !from.isEmpty { query["created__gte"] = try Self.day(from) }
        if !to.isEmpty { query["created__lte"] = try Self.day(to) }
        guard from.isEmpty || to.isEmpty || from <= to else { throw ComponentAdapterError.invalid }
        return query
    }

    func tags(_ row: CJ) throws -> [Int] {
        guard let list = row["tags"]?.arrayValue, list.count <= 128 else { throw ComponentAdapterError.invalid }
        let ids = try list.map { try Self.id($0) }
        guard Set(ids).count == ids.count, ids.contains(tag) else { throw ComponentAdapterError.denied }
        return ids.sorted()
    }

    func result(_ fields: [String:CJ]) -> CJ {
        var values = fields
        values["resource"] = .string(String(tag))
        values["asOf"] = .string(Date.now.ISO8601Format())
        return .object(values)
    }

    func search(count: Bool, agent: Bool) async throws -> CJ {
        let query = try filters(count:count)
        let page = input["page"]?.intValue ?? 1
        if agent && query.keys.allSatisfy({ ["page","page_size","fields","ordering","tags__id__all"].contains($0) })
            && query["tags__id__all"] == String(tag) { throw ComponentAdapterError.denied }
        let data = try await json(Self.docs, query)
        let size = count ? 1 : Self.pageSize
        guard let total = data["count"]?.intValue, (0...Int(Int32.max)).contains(total),
              let rows = data["results"]?.arrayValue, rows.count == max(0,min(total - (page - 1) * size, size))
        else { throw ComponentAdapterError.invalid }
        var seen = Set<Int>(), items = [CJ]()
        for row in rows {
            let id = try Self.id(row["id"])
            guard seen.insert(id).inserted else { throw ComponentAdapterError.invalid }
            let current = try tags(row)
            if let extra = try? Self.decimal(value("tag")), !current.contains(extra) { throw ComponentAdapterError.denied }
            if !count { items.append(try document(row, agent:agent)) }
        }
        if count {
            return result(["items":.array([.object(["tag":.int(tag),"count":.int(total)])])])
        }
        var fields: [String:CJ] = ["items":.array(items),"count":.int(total)]
        if page * size < total {
            guard page < 10000 else { throw ComponentAdapterError.limit }
            fields["next"] = .int(page + 1)
        }
        return result(fields)
    }

    func document(_ raw: CJ, agent: Bool = false) throws -> CJ {
        let id = try Self.id(raw["id"]), ids = try tags(raw)
        let day = try Self.day(raw.field("created")), modified = try raw.field("modified")
        guard raw["root_document"] == nil || raw["root_document"] == .null,
              raw["deleted_at"] == nil || raw["deleted_at"] == .null,
              let title = raw["title"]?.stringValue, title.utf8.count <= 1024, modified.utf8.count <= 64
        else { throw ComponentAdapterError.conflict }
        var row: [String:CJ] = ["id":.int(id), "title":.string(title), "created":.string(day),
                                "original":.string("/documents/\(id)/details")]
        if let party = raw["correspondent"], party != .null { row["correspondent"] = .int(try Self.id(party)) }
        if !agent {
            if let endpoint {
                let link = try endpoint.url(segments:["documents",String(id),"details"])
                row["original"] = .string(link.absoluteString)
            }
            let tokens = try versions(raw).map { try TaskBasis.fingerprint($0) }
            let tagList = ids.map(String.init).joined(separator:",")
            row["tags"] = .string(tagList)
            row["modified"] = .string(modified)
            row["version"] = .string(try seal("document",[String(id),modified,title,tagList] + tokens))
            row["editable"] = .bool(raw["user_can_change"] == .bool(true))
        }
        return .object(row)
    }

    func versions(_ raw: CJ) throws -> [CJ] {
        let root = try Self.id(raw["id"])
        guard let versions = raw["versions"] else { return [] }
        guard let files = versions.arrayValue, (1...128).contains(files.count) else { throw ComponentAdapterError.invalid }
        var seen = Set<Int>()
        for row in files {
            let id = try Self.id(row["id"])
            guard seen.insert(id).inserted, row["is_root"] == .bool(id == root),
                  let checksum = row["checksum"]?.stringValue, checksum.wholeMatch(of:/[a-fA-F0-9]{32,128}/) != nil
            else { throw ComponentAdapterError.invalid }
        }
        guard seen.contains(root) else { throw ComponentAdapterError.invalid }
        return files
    }

    func read(_ id: Int) async throws -> CJ {
        let raw = try await json(Self.docs + [String(id)], ["fields":Self.fields])
        guard raw["id"] == .int(id) else { throw ComponentAdapterError.conflict }
        _ = try document(raw)
        return raw
    }

    func selected() async throws -> CJ {
        let raw = try await read(Self.id(input["id"]))
        guard try document(raw)["version"] == input["version"] else { throw ComponentAdapterError.conflict }
        return raw
    }

    func listVersions() async throws -> CJ {
        let versions = try versions(await selected())
        guard !versions.isEmpty else { throw ComponentAdapterError.unavailable }
        let items = try versions.map { row -> CJ in
            let id = try Self.id(row["id"])
            let label = row["version_label"]?.text ?? ""
            guard label.utf8.count <= 256 else { throw ComponentAdapterError.limit }
            return .object(["revision":.int(id),"label":.string(label),"added":.string(try row.field("added"))])
        }
        return .object(["items":.array(items)])
    }
}
