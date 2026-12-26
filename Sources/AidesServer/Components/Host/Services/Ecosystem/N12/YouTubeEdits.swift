import AidesCore
import Foundation

extension YouTubeLibrary {
    /// One approved change per invocation. Never batch, auto-retry, or
    /// compensate. ServiceSession marks ambiguous delivery/read-back unknown.
    func manage(_ operation: String) async throws -> CJ {
        if operation == "create" { return try await create() }
        guard ["preview","add","move","remove"].contains(operation) else { throw ComponentAdapterError.denied }
        let id = try input.field("playlist"), video = try input.field("video")
        guard Self.video(video) else { throw ComponentAdapterError.invalid }
        let list = try await playlist(id)
        if operation == "preview" { return try await preview(id,video,list) }
        guard list["revision"] == input["revision"], list["visibility"] == input["visibility"]
        else { throw ComponentAdapterError.conflict }
        let ref: CJ = .object(["kind":.string("youtube#video"),"videoId":.string(video)])
        var snippet: [String:CJ] = ["playlistId":.string(id),"resourceId":ref]
        if operation == "add" {
            let now = try await preview(id,video,list)
            guard now["preview"] == input["preview"], now["duplicates"] == input["duplicates"]
            else { throw ComponentAdapterError.conflict }
            let created = try await mutate(.post(.object(["snippet":.object(snippet)])))
            return try await verify(try created.field("id"),list:id,video:video)
        }
        let item = try input.field("item")
        guard let current = try await lookup(item,list:id),
              ["version","video","position"].allSatisfy({ current[$0] == input[$0] }),
              let tag = current["version"]?.stringValue,
              tag.wholeMatch(of:/[A-Za-z0-9_.=+-]{1,256}/) != nil else { throw ComponentAdapterError.conflict }
        let headers = ["If-Match":"\"" + tag + "\""]
        if operation == "remove" {
            let response = try await send(.delete,"playlistItems",["id":item],headers)
            try Self.check(response)
            guard response.status == 204, try await lookup(item,list:id,afterDelete:true) == nil
            else { throw ComponentAdapterError.unknown }
            return result(.object([:]),[current])
        }
        let raw = try input.field("destination")
        guard let index = Int(raw), (0..<5000).contains(index), String(index) == raw,
              input["position"] != .string(raw) else { throw ComponentAdapterError.invalid }
        snippet["position"] = .int(index)
        // Updating just snippet preserves any contentDetails.note.
        let response = try await mutate(.replace(.object(["id":.string(item),"snippet":.object(snippet)])),headers:headers)
        guard response["id"] == .string(item) else { throw ComponentAdapterError.unknown }
        return try await verify(item,list:id,video:video,position:raw)
    }

    private func create() async throws -> CJ {
        let title = try input.field("title")
        guard title.utf16.count <= 150, title.rangeOfCharacter(from:.controlCharacters) == nil,
              title.trimmingCharacters(in:.whitespacesAndNewlines) == title else { throw ComponentAdapterError.invalid }
        let body: CJ = .object(["snippet":.object(["title":.string(title)]),
                                "status":.object(["privacyStatus":.string("private")])])
        let created = try await mutate(.post(body),path:"playlists",part:"snippet,status")
        let list = try await playlist(try created.field("id"))
        guard list["visibility"] == .string("private"), list["title"] == .string(title)
        else { throw ComponentAdapterError.unknown }
        return result(.object([:]),[list])
    }

    private func preview(_ id: String, _ video: String, _ list: CJ) async throws -> CJ {
        let videos = try await get("videos",["part":"snippet,status","id":video])
        guard videos["items"]?.list.count == 1, let movie = videos["items"]?.list.first,
              movie["id"] == .string(video), let snippet = movie["snippet"],
              let visibility = movie["status"]?["privacyStatus"]?.stringValue,
              ["private","unlisted","public"].contains(visibility),
              movie["status"]?["uploadStatus"] == .string("processed")
        else { throw ComponentAdapterError.unavailable }
        let matches = try await get("playlistItems",["part":"snippet","playlistId":id,"videoId":video,"maxResults":"50"])
        let rows = try (matches["items"]?.list ?? []).map { try Self.itemRow($0,playlist:id,channel:owner) }
        guard rows.allSatisfy({ $0["video"] == .string(video) }) else { throw ComponentAdapterError.invalid }
        let count = String(rows.count) + (matches["nextPageToken"] == nil ? "" : "+")
        let basis: CJ = .array([.string(owner),list,.string(video),.string(try movie.field("etag")),.array(rows),.string(count)])
        var metadata: [String:CJ] = ["preview":.string(ComponentAdapterHost.digest(try JSONEncoder.sortedComponent(basis))),
                                     "duplicates":.string(count)]
        for key in ["revision","visibility","playlist"] { metadata[key] = list[key] }
        var row = metadata
        row["title"] = .string(try snippet.field("title"))
        row["creator"] = .string(try snippet.field("channelTitle"))
        row["video"] = .string(video)
        row["privacy"] = .string(visibility)
        row["target"] = list["title"]
        row["url"] = .string("https://www.youtube.com/watch?v=" + video)
        return result(.object([:]),[.object(row)],metadata:metadata)
    }

    private func mutate(_ command: ServiceCommand, path: String = "playlistItems", part: String = "snippet",
                        headers: Fields = [:]) async throws -> CJ {
        let response = try await send(command,path,["part":part],headers)
        try Self.check(response)
        guard [200,201].contains(response.status),
              let value = try? ComponentJSONDocument.decode(response.body,path:"youtube"),
              value["error"] == nil, value["id"]?.stringValue != nil else { throw ComponentAdapterError.unknown }
        return value
    }

    private func lookup(_ id: String, list: String, afterDelete: Bool = false) async throws -> CJ? {
        guard Self.entry(id) else { throw ComponentAdapterError.invalid }
        let response = try await send(.get,"playlistItems",["id":id,"part":"snippet"],[:])
        if afterDelete, response.status == 404, let doc = try? ComponentJSONDocument.decode(response.body,path:"youtube"),
           doc["error"]?["errors"]?.list.first?["reason"] == .string("playlistItemNotFound") { return nil }
        try Self.check(response)
        guard response.status == 200, let doc = try? ComponentJSONDocument.decode(response.body,path:"youtube"),
              let rows = doc["items"]?.arrayValue, doc["error"] == nil, doc["nextPageToken"] == nil
        else { throw ComponentAdapterError.invalid }
        if rows.isEmpty { return nil }
        guard rows.count == 1, let value = rows.first, value["id"] == .string(id) else { throw ComponentAdapterError.denied }
        return try Self.itemRow(value,playlist:list,channel:owner)
    }

    private func verify(_ id: String, list: String, video: String, position: String? = nil) async throws -> CJ {
        guard let actual = try await lookup(id,list:list), actual["video"] == .string(video),
              position == nil || actual["position"]?.stringValue == position else { throw ComponentAdapterError.unknown }
        return result(.object([:]),[actual])
    }
}
