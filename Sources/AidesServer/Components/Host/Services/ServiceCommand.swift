import AidesCore
import Foundation

struct ServicePlan {
    let method: String
    let headers: [String: String]
    let body: Data?
    let mutating: Bool
}

/// Constructed by the trusted adapter after checking the selected resource,
/// tenant, version and provider-specific arguments. No Codable escape hatch.
enum ServiceCommand: Sendable {
    case get, head, options, propfind(depth: Int)
    case notionQuery(CJ), graphql(StaticString, variables: CJ)
    case query(CJ), graphqlMutation(StaticString, variables: CJ), replace(CJ), postBatch([CJ])
    case paperlessUpload(name: String, mime: String, data: Data, tag: Int)
    case dropboxDownload(CJ), dropboxUpload(CJ, data: Data)
    case post(CJ), patch(CJ), put(Data), delete, mkcol
    case aniListSearch(keyword: String, page: Int, perPage: Int), aniListMedia(id: Int)
    case nextcloudDAV(DAVRead)
    case bloggerPublish
    case googleBooksVolume
    case oneNoteCreate(title: String, text: String), oneNotePatch(target: String, text: String)
    case wordpressUpload(name: String, mime: String, data: Data, alt: String)
    case immichUpload(data: Data), immichRemove(id: String)
    case move(to: [String]), copy(to: [String])
    case traktUndo(Int64)

    func prepare(on endpoint: ServiceEndpoint, path: [String], action: String,
                 headers: [String: String], profile: String = "") throws -> ServicePlan {
        let denied = ComponentAdapterError.denied
        if ReportRead.profiles.contains(profile) {
            return try ReportRead.prepare(self, profile: profile, endpoint: endpoint, path: path, action: action, headers: headers)
        }
        if let catalog = PublicCatalog.hosts[endpoint.authority] {
            guard profile == catalog, endpoint.scheme == "https", !endpoint.privateNetwork,
                  action == "read", headers.isEmpty else { throw denied }
            if catalog == "anilist" {
                guard path.isEmpty, try endpoint.url().path.isEmpty else { throw denied }
                return try AniListRead.plan(self)
            }
            guard case .get = self else { throw denied }
            return ServicePlan(method: "GET", headers: PublicCatalog.headers, body: nil, mutating: false)
        }
        guard !PublicCatalog.hosts.values.contains(profile) else { throw denied }
        if profile == "blogger" {
            guard try endpoint.url().absoluteString == "https://www.googleapis.com", !endpoint.privateNetwork else {
                throw denied
            }
            switch self {
            case .get: break
            case .bloggerPublish:
                guard GroupHTTP.bloggerPath(path, for: .publish), headers.keys.allSatisfy({ $0.lowercased() == "if-match" }) else {
                    throw denied
                }
            case .post:
                guard action == "create", GroupHTTP.bloggerPath(path, for: .create) else { throw denied }
            case .patch:
                guard action == "update", GroupHTTP.bloggerPath(path, for: .edit) else { throw denied }
            default: throw denied
            }
        }
        if profile == "shopify" {
            guard case .graphql = self, action == "read", GroupHTTP.shop(endpoint),
                  path == GroupHTTP.shopPath, headers.isEmpty else { throw denied }
        }
        if ["stripe", "sentry", "xero"].contains(profile) {
            guard case .get = self, action == "read" else { throw denied }
        }
        if profile == "immich" {
            guard endpoint.scheme == "https" else { throw denied }
            switch self {
            case .get, .query: break
            case .immichUpload, .immichRemove, .post, .replace:
                guard headers.isEmpty else { throw denied }
            default: throw denied // In particular, never issue a generic DELETE for this profile.
            }
        }
        var allowed: Set<String> = ["accept", "if-match", "if-none-match", "if-modified-since",
                                    "prefer", "consistencylevel", "notion-version"]
        switch self {
        case .get:
            allowed.formUnion(["range", "if-range"])
            if profile == "xero", endpoint.authority == "api.xero.com", !endpoint.privateNetwork,
               try endpoint.url(segments: path).path.hasPrefix("/api.xro/2.0/") {
                allowed.insert("xero-tenant-id")
            }
            if ["data.sec.gov", "www.sec.gov"].contains(endpoint.authority) { allowed.insert("user-agent") }
            if endpoint.authority == "openlibrary.org", profile == "openlibrary", action == "read" {
                allowed.insert("user-agent")
            }
        case .dropboxDownload: allowed.insert("range")
        case .post, .patch: allowed.insert("idempotency-key")
        case .put: allowed.insert("content-type")
        default: break
        }
        if endpoint.authority == "api.zotero.org", profile == "zotero" {
            if action == "create" { allowed.insert("zotero-write-token") }
            if action == "update" { allowed.insert("if-unmodified-since-version") }
        }
        if profile == "trakt" || endpoint.authority == "api.trakt.tv" {
            guard profile == "trakt", !endpoint.privateNetwork,
                  try endpoint.url().absoluteString == TraktHTTP.api else { throw denied }
            let resource = try endpoint.url(segments: path).path(percentEncoded: true)
            switch self {
            case .get:
                guard resource != "/sync/history/remove" else { throw denied }
            case .post:
                guard resource != "/sync/history/remove", TraktHTTP.writes[resource]?.action == action else { throw denied }
            case .traktUndo:
                guard resource == "/sync/history/remove" else { throw denied }
            default: throw denied
            }
            allowed = TraktHTTP.required
        }
        var fields = [String: String]()
        for (name, value) in headers {
            let key = name.lowercased()
            guard allowed.contains(key), fields[key] == nil, !value.isEmpty,
                  value.utf8.allSatisfy({ (32...126).contains($0) }) else { throw denied }
            fields[key] = value
        }
        if profile == "trakt", !TraktHTTP.valid(fields) { throw denied }
        if let tag = fields["if-match"] {
            guard tag.wholeMatch(of: /"[^" ]*"/) != nil, fields["if-none-match"] == nil else { throw denied }
        }
        func plan(_ method: String, body: Data? = nil, writes: [String] = []) throws -> ServicePlan {
            guard writes.isEmpty || writes.contains(action) else { throw denied }
            if !writes.isEmpty {
                guard fields["if-modified-since"] == nil,
                      fields["if-none-match"] == nil || (action == "create" && fields["if-none-match"] == "*")
                else { throw denied }
            }
            return ServicePlan(method: method, headers: fields, body: body, mutating: !writes.isEmpty)
        }
        func json(_ value: CJ) throws -> Data {
            guard value.objectValue != nil else { throw ComponentAdapterError.invalid }
            fields["content-type"] = "application/json"
            return try JSONEncoder().encode(value)
        }
        switch self {
        case .nextcloudDAV(let read):
            return try read.plan(on: endpoint, path: path, action: action, headers: headers, profile: profile)
        case .aniListSearch, .aniListMedia: throw denied
        case .get: return try plan("GET")
        case .head: return try plan("HEAD")
        case .options: return try plan("OPTIONS")
        case .propfind(let depth):
            guard depth == 0 || depth == 1 else { throw denied }
            fields["depth"] = String(depth)
            fields["content-type"] = "application/xml; charset=utf-8"
            let properties = """
            <d:propfind xmlns:d="DAV:"><d:prop><d:displayname/><d:resourcetype/>
            <d:getcontentlength/><d:getcontenttype/><d:getlastmodified/><d:getetag/></d:prop></d:propfind>
            """
            return try plan("PROPFIND", body: Data(properties.utf8))
        case .notionQuery(let value):
            guard endpoint.authority == "api.notion.com", try endpoint.url().path == "/v1",
                  path == ["search"] || (path.count == 3 && path.first == "data_sources" && path.last == "query")
            else { throw denied }
            return try plan("POST", body: json(value))
        case .query(let value):
            let resource = try endpoint.url(segments: path).path(percentEncoded: true)
            switch (profile, endpoint.authority) {
            case ("dropbox", "api.dropboxapi.com"):
                if resource == "/2/users/get_current_account", value == .null {
                    fields["content-type"] = "application/json"
                    return try plan("POST", body: Data("null".utf8))
                }
                guard ["/2/files/list_folder", "/2/files/list_folder/continue", "/2/files/get_metadata",
                       "/2/files/search_v2", "/2/files/search/continue_v2", "/2/files/list_revisions"]
                    .contains(resource) else { throw denied }
            case ("googlecalendar", "www.googleapis.com"):
                guard action == "read", endpoint.scheme == "https", !endpoint.privateNetwork,
                      resource == "/calendar/v3/freeBusy", path == ["freeBusy"] else { throw denied }
            case ("airtable", "api.airtable.com"):
                guard resource.wholeMatch(of: /\/v0\/[A-Za-z0-9]+\/[A-Za-z0-9]+\/listRecords/) != nil else { throw denied }
            case ("immich", _):
                guard path == ["api", "search", "metadata"] || path == ["api", "search", "smart"] else { throw denied }
            default: throw denied
            }
            return try plan("POST", body: json(value))
        case .bloggerPublish:
            guard profile == "blogger" else { throw denied }
            return try plan("POST", body: Data(), writes: ["update"])
        case .googleBooksVolume:
            // Books mutations carry a single volumeId query item and no body.
            guard profile == "googlebookslibrary", action == "update", headers.isEmpty,
                  !endpoint.privateNetwork, try endpoint.url().absoluteString == "https://books.googleapis.com/books/v1",
                  path.count == 4, path.prefix(2) == ["mylibrary", "bookshelves"],
                  path[2].wholeMatch(of: /0|[1-9][0-9]{0,9}/) != nil,
                  ["addVolume", "removeVolume"].contains(path[3]) else { throw denied }
            return try plan("POST", body: Data(), writes: ["update"])
        case .oneNoteCreate, .oneNotePatch:
            guard profile == "onenote", headers.isEmpty, try endpoint.url().absoluteString == OneNoteWire.base else {
                throw denied
            }
            return try OneNoteWire.plan(self, path: path, action: action)
        case .wordpressUpload(let name, let mime, let data, let alt):
            guard profile == "wordpress", action == "create", endpoint.scheme == "https",
                  path == ["wp-json", "wp", "v2", "media"], headers.isEmpty else { throw denied }
            return try WordPressMediaUpload.plan(name: name, mime: mime, data: data, alt: alt)
        case .immichUpload(let data):
            guard profile == "immich", action == "create", path == ["api", "assets"] else { throw denied }
            return try ImmichWrite.upload(data)
        case .immichRemove(let id):
            guard profile == "immich", ImmichWrite.membership(path), ImmichWrite.validID(id) else { throw denied }
            return try plan("DELETE", body: json(.object(["ids": .array([.string(id)])])), writes: ["update"])
        case .replace(let value):
            if profile == "immich" {
                guard ImmichWrite.membership(path), let id = value["ids"]?.list.first?.stringValue,
                      ImmichWrite.validID(id), value == .object(["ids": .array([.string(id)])]) else { throw denied }
            }
            if !["toggl", "youtubepublic", "youtube", "immich", "zotero", "raindrop"].contains(profile) {
                guard try GroupHTTP.replacing(profile: profile, on: endpoint, path: path) else { throw denied }
            }
            return try plan("PUT", body: json(value), writes: ["update"])
        case .postBatch(let entries):
            guard profile == "zotero", endpoint.authority == "api.zotero.org",
                  try endpoint.url(segments: path).path.wholeMatch(of: /\/(users|groups)\/[0-9]+\/items/) != nil,
                  (1...50).contains(entries.count), entries.allSatisfy({ $0.objectValue != nil }),
                  fields["zotero-write-token"] != nil else { throw denied }
            fields["content-type"] = "application/json"
            return try plan("POST", body: JSONEncoder().encode(entries), writes: ["create"])
        case .paperlessUpload(let name, let mime, let data, let tag):
            guard profile == "paperless", (1...2_147_483_647).contains(tag), path == ["api", "documents", "post_document"],
                  name.wholeMatch(of: /[A-Za-z0-9_-][A-Za-z0-9_. -]{0,127}/) != nil,
                  ["application/pdf", "image/jpeg", "image/png", "image/tiff"].contains(mime),
                  !data.isEmpty, data.count <= 32 << 20 else { throw denied }
            let boundary = "Aides-" + UUID().uuidString
            var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"document\"; filename=\"\(name)\"\r\n".utf8)
            body.append(Data("Content-Type: \(mime)\r\n\r\n".utf8))
            body.append(data)
            body.append(Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"tags\"\r\n\r\n\(tag)".utf8))
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            fields["content-type"] = "multipart/form-data; boundary=" + boundary
            return try plan("POST", body: body, writes: ["create"])
        case .dropboxDownload(let value), .dropboxUpload(let value, _):
            guard profile == "dropbox", endpoint.authority == "content.dropboxapi.com",
                  value.objectValue != nil, !endpoint.privateNetwork else { throw denied }
            let encoded = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
            fields["dropbox-api-arg"] = encoded.utf16.map { unit in
                unit < 128 ? String(Unicode.Scalar(unit)!) : String(format: "\\u%04X", unit)
            }.joined()
            if case .dropboxUpload(_, let data) = self {
                guard path == ["2", "files", "upload"] else { throw denied }
                fields["content-type"] = "application/octet-stream"
                return try plan("POST", body: data, writes: ["create", "update"])
            }
            guard path == ["2", "files", "download"] else { throw denied }
            return try plan("POST", body: Data())
        case .graphql(let literal, let variables), .graphqlMutation(let literal, let variables):
            // No operation names, fragments, strings or syntax from runtime
            // input. Bind all caller data through the variables object only.
            let query = literal.description.trimmingCharacters(in: .whitespacesAndNewlines)
            var writes = [String]()
            if case .graphqlMutation = self {
                guard profile == "linear", endpoint.authority == "api.linear.app",
                      try endpoint.url(segments: path).path == "/graphql",
                      query.firstMatch(of: /^mutation\b/) != nil else { throw denied }
                writes = ["create", "update", "delete"]
            } else {
                guard query.firstMatch(of: /^query\b/) != nil,
                      query.firstMatch(of: /\b(mutation|subscription|fragment)\b/) == nil else { throw denied }
            }
            guard (profile == "shopify" ? path == GroupHTTP.shopPath : path.last == "graphql"),
                  variables.objectValue != nil, query.last == "}",
                  !query.contains("#"), !query.contains("\"") else { throw denied }
            var depth = 0
            for index in query.indices {
                if query[index] == "{" { depth += 1 }
                if query[index] == "}" {
                    depth -= 1
                    guard depth > 0 || (depth == 0 && index == query.indices.last) else { throw denied }
                }
            }
            guard depth == 0 else { throw denied }
            return try plan("POST", body: json(.object(["query": .string(query), "variables": variables])), writes: writes)
        case .post(let value):
            if profile == "immich" {
                guard action == "create", path == ["api", "albums"], let name = value["albumName"]?.stringValue,
                      !name.isEmpty, value == .object(["albumName": .string(name)]) else { throw denied }
            }
            return try plan("POST", body: json(value), writes: ["create", "send", "update"])
        case .patch(let value):
            return try plan("PATCH", body: json(value), writes: ["update"])
        case .put(let bytes):
            if action == "create" {
                guard fields["if-match"] == nil else { throw denied }
                fields["if-none-match"] = "*"
            } else if fields["if-match"] == nil { throw denied }
            return try plan("PUT", body: bytes, writes: ["create", "update"])
        case .delete: return try plan("DELETE", writes: ["delete"])
        case .mkcol: return try plan("MKCOL", writes: ["create"])
        case .move(let to), .copy(let to):
            guard !to.isEmpty, !path.isEmpty, to != path else { throw denied }
            fields["destination"] = try endpoint.url(segments: to).absoluteString
            fields["overwrite"] = "F"
            if case .move = self { return try plan("MOVE", writes: ["update"]) }
            return try plan("COPY", writes: ["create"])
        case .traktUndo(let id):
            // A watch record is distinct from a media ID. Encoding CJ.number
            // here can round an Int64 to a different watch record.
            guard profile == "trakt", id > 0 else { throw denied }
            return try plan("POST", body: JSONEncoder().encode(["ids": [id]]), writes: ["update"])
        }
    }
}
