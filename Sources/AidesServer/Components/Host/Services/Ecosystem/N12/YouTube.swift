import AidesCore
import Foundation

/// The public key connector cannot call any of these routes, even though
/// both services share a host. No model, persistent cache or scheduled caller.
enum EcoN12: ServiceAdapter {
    static let origin = "https://youtube.googleapis.com"
    static let routes: [ServiceRoute] = {
        func route(_ name: String, _ keys: Set<String>, _ action: String = "read") -> ServiceRoute {
            ServiceRoute(profile:"youtube", operation:name, action:action, origin:origin,
                endpoint:.official(origin + "/youtube/v3"), methods:["oauth"],
                scopes:action == "read" ? ["read"] : ["read","write"],
                callers:name == "uploads" ? ["view","widget"] : ["view"],
                inputs:keys.union(["resource"]), uses:[.display])
        }
        let item: Set<String> = ["playlist","visibility","revision","video","item","version","position"]
        return [
            route("subscriptions",["page"]), route("uploads",["channel","page"]),
            route("playlists",["page"]), route("items",["query","page"]),
            route("preview",["playlist","video"]), route("create",["title"],"create"),
            route("add",["playlist","visibility","revision","video","preview","duplicates"],"create"),
            route("move",item.union(["destination"]),"update"), route("remove",item,"delete")
        ]
    }()

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, account = try session.principal()
        guard account.entry == "youtube", account.declaration == "youtube", account.origin == origin,
              account.method == "oauth", account.scopes.isSubset(of:["read","write"]),
              request.binding.entry == "youtube", let channel = request.selector,
              request.settings["resources"] == .array([.string(channel)]),
              request.input["resource"] == .string(channel),
              request.input.objectValue?.values.allSatisfy({ $0.stringValue != nil }) == true
        else { throw ComponentAdapterError.denied }
        let api = YouTubeLibrary(owner:channel,input:request.input,widget:request.caller == "widget") {
            command, path, fields, headers in
            let query = fields.sorted(by:{ $0.key < $1.key }).map { URLQueryItem(name:$0.key,value:$0.value) }
            let response = try await session.send(command,path:[path],query:query,headers:headers,limit:524288)
            if [400,401,403,404,429].contains(response.status) {
                switch command {
                case .post, .replace, .delete: session.rejectSpecializedMutation()
                default: break
                }
            }
            return response
        }
        return try await api.perform(session.route.operation)
    }
}

struct YouTubeLibrary: Sendable {
    typealias Fields = [String:String]
    typealias Exchange = @Sendable (ServiceCommand,String,Fields,Fields) async throws -> ServiceResponse
    let owner: String
    let input: CJ
    var widget = false
    let send: Exchange

    func perform(_ operation: String) async throws -> CJ {
        guard Self.channel(owner), !widget || operation == "uploads" else { throw ComponentAdapterError.denied }
        let identity = try await get("channels",["mine":"true","part":"id"])
        guard identity["items"]?.list.count == 1, identity["nextPageToken"] == nil,
              identity["items"]?.list.first?["id"] == .string(owner) else { throw ComponentAdapterError.denied }
        switch operation {
        case "subscriptions": return try await subscriptions()
        case "uploads": return try await uploads()
        case "playlists": return try await playlists()
        case "items":
            let id = try input.field("query"), list = try await playlist(id)
            return try await items(id, list:list)
        default: return try await manage(operation)
        }
    }

    static func channel(_ id: String) -> Bool { id.wholeMatch(of:/UC[A-Za-z0-9_-]{22}/) != nil }
    static func ordinary(_ id: String) -> Bool { id.wholeMatch(of:/PL[A-Za-z0-9_-]{1,126}/) != nil }
    static func video(_ id: String) -> Bool { id.wholeMatch(of:/[A-Za-z0-9_-]{11}/) != nil }
    static func entry(_ id: String) -> Bool { id.wholeMatch(of:/[A-Za-z0-9_.=-]{1,256}/) != nil }

    static func check(_ response: ServiceResponse) throws {
        if response.status == 403,
           let error = try? ComponentJSONDocument.decode(response.body,path:"youtube"),
           let reasons = error["error"]?["errors"]?.list.compactMap({ $0["reason"]?.stringValue }),
           !Set(reasons).isDisjoint(with:["quotaExceeded","dailyLimitExceeded","userRateLimitExceeded","rateLimitExceeded"]) {
            throw ComponentAdapterError.limit
        }
        if response.status == 429 { throw ComponentAdapterError.limit }
        if response.status == 404 { throw ComponentAdapterError.unavailable }
        if response.status == 400 { throw ComponentAdapterError.invalid }
        try response.requireSuccess()
    }

    func get(_ path: String, _ params: Fields) async throws -> CJ {
        let response = try await send(.get,path,params,[:])
        try Self.check(response)
        guard response.status == 200, let doc = try? ComponentJSONDocument.decode(response.body,path:"youtube"),
              let rows = doc["items"]?.arrayValue, rows.count <= 50, doc["error"] == nil,
              Set(rows.compactMap { $0["id"]?.stringValue }).count == rows.count
        else { throw ComponentAdapterError.invalid }
        return doc
    }

    func page(_ path: String, _ params: Fields) async throws -> CJ {
        var fields = params
        let token = input["page"]?.text ?? ""
        let count = widget ? 4 : 10
        fields["maxResults"] = String(count)
        if !token.isEmpty {
            guard !widget, token.wholeMatch(of:/[a-zA-Z0-9_+=\/-]{1,512}/) != nil
            else { throw ComponentAdapterError.invalid }
            fields["pageToken"] = token
        }
        let doc = try await get(path,fields)
        guard let rows = doc["items"]?.arrayValue, rows.count <= count else { throw ComponentAdapterError.limit }
        if let next = doc["nextPageToken"] {
            guard next.text.wholeMatch(of:/[a-zA-Z0-9_+=\/-]{1,512}/) != nil,
                  next.text != token else { throw ComponentAdapterError.invalid }
        }
        return doc
    }

    func result(_ doc: CJ, _ rows: [CJ], metadata: [String:CJ] = [:]) -> CJ {
        var values = metadata
        values["source"] = .string("YouTube")
        values["items"] = .array(rows)
        if !widget { values["next"] = doc["nextPageToken"] }
        return .object(values)
    }

    func subscription(_ row: CJ) throws -> (String,CJ) {
        guard let snippet = row["snippet"], snippet["channelId"] == .string(owner),
              let target = snippet["resourceId"], target["kind"] == .string("youtube#channel"),
              let id = target["channelId"]?.stringValue, Self.channel(id) else { throw ComponentAdapterError.denied }
        return (id,.object(["channel":.string(id),"title":.string(try snippet.field("title")),
            "time":.string(try snippet.field("publishedAt")),"url":.string("https://www.youtube.com/channel/" + id)]))
    }

    private func subscriptions() async throws -> CJ {
        let doc = try await page("subscriptions",["part":"snippet","mine":"true","order":"alphabetical"])
        return try result(doc,(doc["items"]?.list ?? []).map { try subscription($0).1 })
    }

    private func uploads() async throws -> CJ {
        let id = try input.field("channel")
        guard Self.channel(id) else { throw ComponentAdapterError.invalid }
        if id != owner || widget {
            let sub = try await get("subscriptions",["part":"snippet","mine":"true","forChannelId":id])
            guard sub["items"]?.list.count == 1, let row = sub["items"]?.list.first,
                  try subscription(row).0 == id else { throw ComponentAdapterError.denied }
        }
        let info = try await get("channels",["id":id,"part":"contentDetails"])
        guard info["items"]?.list.count == 1, let channel = info["items"]?.list.first,
              channel["id"] == .string(id),
              let uploads = channel["contentDetails"]?["relatedPlaylists"]?["uploads"]?.stringValue,
              uploads.wholeMatch(of:/UU[A-Za-z0-9_-]{22}/) != nil else { throw ComponentAdapterError.denied }
        return try await items(uploads,channel:id)
    }

    static func listRow(_ row: CJ, owner: String) throws -> CJ {
        let id = try row.field("id")
        guard ordinary(id), let snippet = row["snippet"], snippet["channelId"] == .string(owner),
              let status = row["status"]?["privacyStatus"]?.stringValue,
              ["public","private","unlisted"].contains(status) else { throw ComponentAdapterError.denied }
        return .object(["playlist":.string(id),"title":.string(try snippet.field("title")),
            "time":.string(try snippet.field("publishedAt")),"visibility":.string(status),
            "url":.string("https://www.youtube.com/playlist?list=" + id),"revision":.string(try row.field("etag"))])
    }

    func playlist(_ id: String) async throws -> CJ {
        guard Self.ordinary(id) else { throw ComponentAdapterError.denied }
        let doc = try await get("playlists",["part":"snippet,status","id":id])
        guard doc["items"]?.list.count == 1, let row = doc["items"]?.list.first,
              row["id"] == .string(id) else { throw ComponentAdapterError.denied }
        return try Self.listRow(row,owner:owner)
    }

    private func playlists() async throws -> CJ {
        let doc = try await page("playlists",["part":"snippet,status","mine":"true"])
        var rows = [CJ]()
        for row in (doc["items"]?.list ?? []) {
            let id = try row.field("id")
            if Self.ordinary(id) { rows.append(try Self.listRow(row,owner:owner)) }
        }
        return result(doc,rows)
    }

    static func itemRow(_ row: CJ, playlist: String, channel: String) throws -> CJ {
        let id = try row.field("id")
        guard entry(id), let snippet = row["snippet"], snippet["playlistId"] == .string(playlist),
              snippet["channelId"] == .string(channel), let position = snippet["position"]?.intValue, position >= 0,
              let ref = snippet["resourceId"], ref["kind"] == .string("youtube#video"),
              let videoID = ref["videoId"]?.stringValue, video(videoID) else { throw ComponentAdapterError.denied }
        return .object(["item":.string(id),"playlist":.string(playlist),"position":.string(String(position)),
            "version":.string(try row.field("etag")),"title":.string(try snippet.field("title")),
            "creator":snippet["videoOwnerChannelTitle"] ?? .string(""),
            "video":.string(videoID),"url":.string("https://www.youtube.com/watch?v=" + videoID),
            "time":.string(try snippet.field("publishedAt"))])
    }

    private func items(_ id: String, list: CJ? = nil, channel: String? = nil) async throws -> CJ {
        let doc = try await page("playlistItems",["part":"snippet","playlistId":id])
        var rows = try (doc["items"]?.list ?? []).map { try Self.itemRow($0,playlist:id,channel:channel ?? owner) }
        if widget {
            rows = rows.map { row in
                .object((row.objectValue ?? [:]).filter { ["title","creator","url","time"].contains($0.key) })
            }
        }
        var details = list?.objectValue ?? [:]
        if !widget, channel != nil, let next = doc["nextPageToken"] {
            details["paging"] = .array([.object(["next":next])])
        }
        return result(doc,rows,metadata:details)
    }
}
