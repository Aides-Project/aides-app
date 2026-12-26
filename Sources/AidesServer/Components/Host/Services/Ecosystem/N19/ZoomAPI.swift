import AidesCore
import Foundation

struct ZoomAPI: Sendable {
    let owner: ZoomOwner
    let input: CJ
    let now: Date
    let send: @Sendable (ServiceCommand,[String],[URLQueryItem]) async throws -> ServiceResponse

    static func decode(_ response: ServiceResponse, expected: Int = 200) throws -> CJ {
        if response.status == 429 { throw ComponentAdapterError.limit }
        if response.status == 404 { throw ComponentAdapterError.unavailable }
        try response.requireSuccess()
        guard response.status == expected, OAuthStandardService.isJSON(response) else {
            throw ComponentAdapterError.invalid
        }
        let data = try ComponentJSONDocument.decode(response.body,path:"zoom",maxDepth:24)
        guard data.objectValue != nil, data["error"] == nil, data["code"] == nil else {
            throw ComponentAdapterError.invalid
        }
        return data
    }

    func execute(_ op: String) async throws -> CJ {
        let me = try await send(.get,["users","me"],[])
        try owner.check(Self.decode(me))
        switch op {
        case "agenda","next": return try await agenda(widget:op == "next")
        case "join","detail":
            let id = try ZoomMeeting.number(input["id"])
            let body = try await get(id)
            let meeting = try ZoomMeeting(body,owner:owner)
            guard meeting.id == id, meeting.topic == input["topic"]?.stringValue else {
                throw ComponentAdapterError.conflict
            }
            if op == "join" {
                // Never relay provider URLs. Launch the neutral, fixed entry with
                // an explicit gesture, prompting for a passcode in Zoom itself.
                return .object(["id":.string(id), "link":.string("https://zoom.us/j/" + id)])
            }
            let slots = try meeting.kind == 8 ? ZoomMeeting.slots(body) : []
            return .object(["items":.array([meeting.row]),"slots":.array(slots.map(\.row))])
        case "summary","transcript","recordings": return try await materials(op)
        case "create","reschedule","cancel": return try await write(op)
        default: throw ComponentAdapterError.denied
        }
    }

    func get(_ id: String) async throws -> CJ {
        try Self.decode(await send(.get,["meetings",id],[]))
    }

    func agenda(widget: Bool) async throws -> CJ {
        let range = input["range"]?.stringValue ?? "upcoming_meetings"
        guard ["upcoming_meetings","previous_meetings","scheduled"].contains(range) else {
            throw ComponentAdapterError.invalid
        }
        var cursor = input["cursor"]?.stringValue ?? ""
        var seen = Set<String>(), rows = [String:ZoomMeeting]()
        for _ in 0..<(widget ? 4 : 1) {
            var query = [URLQueryItem(name:"type",value:range), URLQueryItem(name:"page_size",value:"20")]
            if !cursor.isEmpty {
                guard Self.validCursor(cursor), seen.insert(cursor).inserted else { throw ComponentAdapterError.invalid }
                query.append(.init(name:"next_page_token",value:cursor))
            }
            let page = try Self.decode(await send(.get,["users","me","meetings"],query))
            guard let list = page["meetings"]?.arrayValue, list.count <= 20,
                  let next = page["next_page_token"]?.stringValue, next.isEmpty || Self.validCursor(next),
                  !seen.contains(next) else { throw ComponentAdapterError.invalid }
            cursor = next
            for item in list {
                let meeting = try ZoomMeeting(item,owner:owner)
                let key = meeting.id + "/" + (meeting.start?.ISO8601Format() ?? meeting.uuid)
                guard rows[key] == nil || rows[key]?.row == meeting.row else { throw ComponentAdapterError.conflict }
                rows[key] = meeting
            }
            if cursor.isEmpty { break }
        }
        var ordered = rows.values.sorted {
            if $0.start == $1.start { return $0.id < $1.id }
            return ($0.start ?? .distantFuture) < ($1.start ?? .distantFuture)
        }
        if range == "previous_meetings" { ordered.reverse() }
        if widget { ordered = Array(ordered.filter { ($0.start ?? .distantPast) >= now }.prefix(1)) }
        return .object(["items":.array(ordered.map(\.row)), "asOf":.string(now.ISO8601Format()),
                        "next":.string(widget ? "" : cursor), "partial":.bool(!cursor.isEmpty)])
    }

    static func validCursor(_ cursor: String) -> Bool {
        cursor.wholeMatch(of: #/[A-Za-z0-9+._~/-]{1,1024}={0,2}/#) != nil
    }

    func materials(_ operation: String) async throws -> CJ {
        let uuid = try input.field("uuid")
        let id = try ZoomMeeting.number(input["id"])
        // The shared transport excludes encoded slashes. Never substitute a
        // meeting number here, which would select a different (latest) instance.
        guard uuid.wholeMatch(of: /[A-Za-z0-9_+-]{1,128}={0,2}/) != nil else {
            throw ComponentAdapterError.unavailable
        }
        let path = operation == "summary" ? "meeting_summary" : operation
        let response = try await send(.get,["meetings",uuid,path],[])
        func output(_ state: String, _ text: String = "") -> CJ {
            .object(["items":.array([.object(["status":.string(state),"content":.string(text)])])])
        }
        if response.status == 404 { return output("unavailable") }
        let body = try Self.decode(response)
        switch operation {
        case "summary":
            guard body["meeting_host_id"] == .string(owner.user), body["meeting_uuid"] == .string(uuid),
                  try ZoomMeeting.number(body["meeting_id"]) == id else { throw ComponentAdapterError.denied }
            guard let text = (body["summary_content"] ?? body["edited_summary"]?["summary_overview"]
                              ?? body["summary_overview"])?.stringValue, !text.isEmpty else { return output("pending") }
            let limited = text.utf8.count > 12000
            let preview = String(decoding:text.utf8.prefix(12000),as:UTF8.self)
            let visible = preview.components(separatedBy:.newlines).map { line in
                line.isEmpty ? "" : ((try? ZoomMeeting.safe(line,limit:12000)) ?? "•••")
            }.joined(separator:"\n")
            return output(limited ? "partial" : "ready", visible)
        case "recordings":
            guard body["host_id"] == .string(owner.user), body["uuid"] == .string(uuid),
                  try ZoomMeeting.number(body["id"]) == id, let files = body["recording_files"]?.arrayValue,
                  files.count <= 128 else { throw ComponentAdapterError.denied }
            let entries: [String] = try files.compactMap { file in
                guard file["status"] == .string("completed") else { return nil }
                let type = try file.field("file_type")
                guard type.wholeMatch(of: /[A-Za-z0-9_]{1,32}/) != nil, let size = file["file_size"]?.intValue,
                      size >= 0 else { throw ComponentAdapterError.invalid }
                return type + " · " + String(size) + " B"
            }
            return output(entries.isEmpty ? "pending" : (entries.count == files.count ? "ready" : "partial"),
                          entries.joined(separator:"\n"))
        case "transcript":
            guard body["host_id"] == .string(owner.user), body["account_id"] == .string(owner.account),
                  body["meeting_id"] == .string(uuid), let ready = body["can_download"]?.boolValue else {
                throw ComponentAdapterError.denied
            }
            if ready { return output("ready") }
            return output(body["download_restriction_reason"] == .string("NOT_READY") ? "pending" : "unavailable")
        default: throw ComponentAdapterError.denied
        }
    }
}
