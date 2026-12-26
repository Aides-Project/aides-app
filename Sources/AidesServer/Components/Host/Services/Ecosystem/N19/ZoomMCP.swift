import AidesCore
import Foundation

/// These exact input and result projections require review against an
/// authenticated tools/list before enabling a real client. Never learn a pin
/// from a live conversation, and never substitute a REST access token.
struct ZoomMCP: Sendable {
    struct Review: Sendable {
        let oauth: MCPAuthorization
        let search, update: String
    }
    static let review: Review? = nil
    static let origin = "https://mcp.zoom.us"
    static let path = ["mcp","meeting","streamable"]
    static let scopes = ["search":"meeting:read:search","update":"meeting:update:meeting"]
    let owner: ZoomOwner
    let input: CJ
    let searchPin, updatePin: String
    let send: @Sendable (String,String,[String:CJ],Bool) async throws -> CJ

    struct Match: Sendable {
        let meeting: ZoomMeeting
        let occurrence: String
        var row: CJ {
            var fields = meeting.row.objectValue ?? [:]
            fields["occurrence"] = .string(occurrence)
            return .object(fields)
        }
    }

    func search(_ term: String) async throws -> ([Match],Bool) {
        let text = try ZoomMeeting.safe(term,limit:200)
        guard searchPin.wholeMatch(of: /[a-f0-9]{64}/) != nil else { throw ComponentAdapterError.unavailable }
        let call = try await send("search_meetings",searchPin,["query":.string(text),"page_size":.int(20)],true)
        let body: CJ
        if let result = call["structuredContent"] { body = result }
        else {
            guard let blocks = call["content"]?.arrayValue, blocks.count == 1,
                  blocks[0]["type"] == .string("text"), let raw = blocks[0]["text"]?.stringValue,
                  raw.utf8.count <= 262144 else { throw ComponentAdapterError.invalid }
            body = try ComponentJSONDocument.decode(Data(raw.utf8),path:"zoom-mcp",maxDepth:16)
        }
        guard call["isError"] == nil || call["isError"] == .bool(false),
              let meetings = body["meetings"]?.arrayValue, meetings.count <= 20,
              let cursor = body["next_page_token"]?.stringValue else { throw ComponentAdapterError.invalid }
        var seen = Set<String>()
        let rows: [Match] = try meetings.map { item in
            let meeting = try ZoomMeeting(item,owner:owner)
            let occurrence = item["occurrence_id"]?.stringValue ?? ""
            guard occurrence.isEmpty || occurrence.wholeMatch(of: /[0-9]{1,24}/) != nil,
                  seen.insert(meeting.id + "/" + occurrence).inserted else { throw ComponentAdapterError.invalid }
            return Match(meeting:meeting,occurrence:occurrence)
        }
        return (rows,!cursor.isEmpty)
    }

    func execute(_ action: String, now: Date = .now) async throws -> CJ {
        let term = try input.field(action == "search" ? "term" : "topic")
        let (matches, more) = try await search(term)
        if action == "search" {
            return .object(["items":.array(matches.map(\.row)),"partial":.bool(more)])
        }
        guard action == "shift", !more, updatePin.wholeMatch(of: /[a-f0-9]{64}/) != nil else {
            throw ComponentAdapterError.unavailable
        }
        let id = try ZoomMeeting.number(input["id"])
        let selected = matches.filter { $0.meeting.id == id && $0.row["occurrence"] == input["occurrence"] }
        guard selected.count == 1, let target = selected.first, let start = target.meeting.start, start > now,
              target.row.objectValue?.allSatisfy({ input[$0.key] == $0.value }) == true,
              (target.meeting.kind == 8 && !target.occurrence.isEmpty) ||
              (target.meeting.kind == 2 && target.occurrence.isEmpty) else { throw ComponentAdapterError.conflict }
        let date = try ZoomTime.proposed(input.field("move"),zone:target.meeting.zone,from:start,now:now)
        var args: [String:CJ] = ["meetingId":.string(id),"start_time":.string(date.ISO8601Format())]
        if !target.occurrence.isEmpty { args["occurrence_id"] = .string(target.occurrence) }
        let ack = try await send("meeting_update",updatePin,args,false)
        guard ack["isError"] == nil || ack["isError"] == .bool(false) else { throw ComponentAdapterError.unknown }
        let (fresh, partial) = try await search(term)
        let verified = fresh.filter { $0.meeting.id == id && $0.meeting.start == date &&
            $0.meeting.topic == term && $0.meeting.minutes == target.meeting.minutes &&
            $0.meeting.zone == target.meeting.zone && $0.meeting.kind == target.meeting.kind }
        let others = matches.filter { $0.meeting.id == id && $0.occurrence != target.occurrence }
        guard !partial, verified.count == 1, fresh.filter({ $0.meeting.id == id }).count == others.count + 1,
              others.allSatisfy({ old in fresh.contains(where:{ $0.row == old.row && $0.meeting.start != date }) }) else {
            throw ComponentAdapterError.unknown
        }
        return .object(["items":.array([.object(["id":.string(id),"start":.string(date.ISO8601Format()),
                                                "status":.string("rescheduled")])])])
    }
}
