import AidesCore
import Foundation

/// Only the bound HTTPS tenant is a service destination. The unauthenticated
/// discovery response and authenticated edit context must agree with the grant.
struct WordPressClient: Sendable {
    typealias Exchange = @Sendable (ServiceCommand, [String], [URLQueryItem]) async throws -> ServiceResponse
    let endpoint: ServiceEndpoint
    let username: String
    let user: String
    let discover: @Sendable () async throws -> ServiceResponse
    let send: Exchange

    static let root = ["wp-json", "wp", "v2"]

    static func decode(_ response: ServiceResponse, status: Int = 200) throws -> CJ {
        try response.requireSuccess()
        var bytes = Data(#"{"wp":"#.utf8)
        bytes.append(response.body)
        bytes.append(125)
        guard response.status == status,
              let doc = try? ComponentJSONDocument.decode(bytes, path: "wordpress",
                                                          unsignedNumberKeys: ["id", "author", "featured_media"]),
              doc.objectValue?.count == 1, let value = doc["wp"] else { throw ComponentAdapterError.invalid }
        return value
    }

    static func id(_ value: String) throws -> Int {
        guard value.wholeMatch(of: /[1-9][0-9]{0,14}/) != nil, let number = Int(value)
        else { throw ComponentAdapterError.invalid }
        return number
    }

    static func id(_ value: CJ?) throws -> String {
        guard let number = value?.intValue, (1...999_999_999_999_999).contains(number)
        else { throw ComponentAdapterError.invalid }
        return String(number)
    }

    func get(_ path: [String], _ query: [String:String]) async throws -> ServiceResponse {
        try await send(.get, Self.root + path, query.sorted { $0.key < $1.key }.map { .init(name:$0.key,value:$0.value) })
    }

    struct Identity: Sendable {
        let site, zone: String
        let publish, upload: Bool

        static func timeZone(_ name: String) throws -> TimeZone {
            guard let zone = TimeZone(identifier:name) else { throw ComponentAdapterError.invalid }
            return zone
        }
    }

    func identity() async throws -> Identity {
        let site = try endpoint.url().absoluteString
        let info = try Self.decode(await discover())
        func matches(_ address: String) -> Bool {
            (address.hasSuffix("/") ? address : address + "/") == (site.hasSuffix("/") ? site : site + "/")
        }
        guard endpoint.scheme == "https", try matches(info.field("home")), try matches(info.field("url")),
              info["namespaces"]?.strings.contains("wp/v2") == true,
              let zoneName = info["timezone_string"]?.stringValue else { throw ComponentAdapterError.denied }
        let zone: TimeZone
        if zoneName.isEmpty {
            let offset: Double?
            if case .number(let n) = info["gmt_offset"] { offset = n }
            else { offset = Double(info["gmt_offset"]?.text ?? "") }
            guard let offset, (-14...14).contains(offset), let seconds = Int(exactly:offset * 3600),
                  let fixed = TimeZone(secondsFromGMT:seconds) else { throw ComponentAdapterError.invalid }
            zone = fixed
        } else { zone = try Identity.timeZone(zoneName) }
        let me = try Self.decode(await get(["users","me"], ["context":"edit","_fields":"id,username,capabilities"]))
        guard try Self.id(me["id"]) == user, me["username"] == .string(username),
              let caps = me["capabilities"], caps["edit_posts"] == .bool(true)
        else { throw ComponentAdapterError.denied }
        return Identity(site:site, zone:zone.identifier, publish:caps["publish_posts"] == .bool(true),
                        upload:caps["upload_files"] == .bool(true))
    }

    func page(_ kind: String, page: String, limit: Int, filters: [String:String]) async throws -> ([CJ],String) {
        let number = try Self.id(page)
        guard number <= 10_000 else { throw ComponentAdapterError.limit }
        var query = filters
        query["page"] = page
        query["per_page"] = String(limit)
        let response = try await get([kind],query)
        let value = try Self.decode(response)
        guard let rows = value.arrayValue, rows.count <= limit,
              let total = response.headers["x-wp-totalpages"].flatMap(Int.init), total >= 0,
              (total == 0 && rows.isEmpty && number == 1) ||
                (number <= total && !rows.isEmpty && (number == total || rows.count == limit)),
              try Set(rows.map { try Self.id($0["id"]) }).count == rows.count
        else { throw ComponentAdapterError.invalid }
        return (rows, number < total ? String(number + 1) : "")
    }

    func terms(_ input: CJ) async throws -> CJ {
        let kind = try input.field("kind")
        guard ["categories","tags"].contains(kind) else { throw ComponentAdapterError.invalid }
        let (rows,next) = try await page(kind,page:input.field("page"),limit:20,
                                         filters:["_fields":"id,name","search":input["search"]?.text ?? ""])
        let items: [CJ] = try rows.map {
            .object(["id":.string(try Self.id($0["id"])), "title":.string(try $0.field("name"))])
        }
        return .object(["next":.string(next),"items":.array(items)])
    }

    func posts(_ input: CJ, site: Identity, widget: Bool) async throws -> CJ {
        let status = widget ? "pending,future" : try input.field("status")
        guard widget || ["draft","pending","future","publish","private"].contains(status)
        else { throw ComponentAdapterError.invalid }
        let author = input["author"]?.text ?? ""
        let selected = author.isEmpty ? user : author
        _ = try Self.id(selected)
        var filters = ["context":"edit","_fields":widget ? "id,title.raw,date,status,author" : WordPressPost.fields,
                       "status":status,"author":selected,"orderby":"modified","order":"desc"]
        if let search = input["search"]?.stringValue, !search.isEmpty { filters["search"] = search }
        if let category = input["category"]?.stringValue, !category.isEmpty {
            filters["categories"] = String(try Self.id(category))
        }
        let (rows,next) = try await page("posts",page:widget ? "1" : input.field("page"),
                                         limit:widget ? 6 : 3, filters:filters)
        let items: [CJ] = try rows.map { row in
            guard try Self.id(row["author"]) == selected,
                  status.split(separator:",").map(String.init).contains(row["status"]?.text ?? "")
            else { throw ComponentAdapterError.denied }
            if widget {
                guard let title = row["title"]?["raw"]?.stringValue else { throw ComponentAdapterError.invalid }
                return .object(["title":.string(String(title.prefix(180))), "date":.string(try row.field("date")),
                                "status":.string(try row.field("status"))])
            }
            let post = try WordPressPost(row,client:self)
            if let category = filters["categories"], !post.categories.contains(try Self.id(category)) {
                throw ComponentAdapterError.denied
            }
            return post.row
        }
        var header: [String:CJ] = ["items":.array(items),"site":.string(site.site),"zone":.string(site.zone),
                                   "next":.string(next)]
        if !widget { header["resource"] = .string(user) }
        return .object(header)
    }
}
