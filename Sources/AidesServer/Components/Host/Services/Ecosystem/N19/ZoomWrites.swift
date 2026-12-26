import AidesCore
import Foundation

extension ZoomAPI {
    func write(_ op: String) async throws -> CJ {
        if op == "create" { return try await create() }
        let id = try ZoomMeeting.number(input["id"])
        let body = try await get(id)
        let meeting = try ZoomMeeting(body,owner:owner)
        try meeting.checkSelection(input)
        let series = input["scope"] == .string("series")
        let occurrence = input["occurrence"]?.stringValue ?? ""
        guard (series && meeting.kind == 8 && occurrence.isEmpty) ||
              (input["scope"] == .string("single") && ((meeting.kind == 2) == occurrence.isEmpty)),
              body["status"] == .string("waiting"), body["settings"]?["use_pmi"] != .bool(true) else {
            throw ComponentAdapterError.denied
        }
        var query = [URLQueryItem]()
        var start = meeting.start
        var original = [ZoomMeeting.Slot]()
        if meeting.kind == 8 {
            original = try ZoomMeeting.slots(body)
            if series {
                guard input["start"] == meeting.row["start"], input["uuid"] == meeting.row["uuid"] else {
                    throw ComponentAdapterError.conflict
                }
            } else {
                guard let slot = original.first(where:{ $0.id == occurrence }),
                      input["start"] == slot.row["start"] else { throw ComponentAdapterError.conflict }
                query.append(.init(name:"occurrence_id",value:occurrence))
                start = slot.start
            }
        }
        guard let start, start > now else { throw ComponentAdapterError.conflict }
        if op == "cancel" {
            query.append(.init(name:"cancel_meeting_reminder",value:"true"))
            let reply = try await send(.delete,["meetings",id],query)
            try reply.requireSuccess()
            guard reply.status == 204 else { throw ComponentAdapterError.unknown }
            let check = try await send(.get,["meetings",id],[])
            if occurrence.isEmpty {
                guard check.status == 404, OAuthStandardService.isJSON(check),
                      try ComponentJSONDocument.decode(check.body,path:"absence")["code"] == .int(3001) else {
                    throw ComponentAdapterError.unknown
                }
            } else {
                let after = try Self.decode(check)
                let current = try ZoomMeeting(after,owner:owner)
                guard current.kind == 8, current.id == id,
                      try ZoomMeeting.slots(after) == original.filter({ $0.id != occurrence }) else {
                    throw ComponentAdapterError.unknown
                }
            }
            return receipt(id, "cancelled", start)
        }
        guard op == "reschedule" else { throw ComponentAdapterError.denied }
        let date = try ZoomTime.proposed(input.field("move"),zone:meeting.zone,from:start,now:now)
        var fields: [String:CJ] = ["start_time":.string(date.ISO8601Format())]
        if series {
            fields["type"] = .int(8)
            fields["recurrence"] = try Self.recurrence(body)
        }
        let reply = try await send(.patch(.object(fields)),["meetings",id],query)
        try reply.requireSuccess()
        guard reply.status == 204 else { throw ComponentAdapterError.unknown }
        let after = try await get(id)
        let current = try ZoomMeeting(after,owner:owner)
        guard current.id == id, current.kind == meeting.kind, current.topic == meeting.topic,
              current.minutes == meeting.minutes, current.zone == meeting.zone else { throw ComponentAdapterError.unknown }
        if occurrence.isEmpty {
            guard current.start == date else { throw ComponentAdapterError.unknown }
            if series, try Self.recurrence(after) != fields["recurrence"] { throw ComponentAdapterError.unknown }
        } else {
            let slots = try ZoomMeeting.slots(after)
            let others = original.filter { $0.id != occurrence }
            guard slots.count == original.count, others.allSatisfy({ slots.contains($0) }),
                  slots.filter({ !others.contains($0) }).map(\.start) == [date] else {
                throw ComponentAdapterError.unknown
            }
        }
        return receipt(id,"rescheduled",date)
    }

    // Copy only documented recurrence options for an explicit series edit.
    static func recurrence(_ value: CJ) throws -> CJ {
        guard let fields = value["recurrence"]?.objectValue, let kind = fields["type"]?.intValue,
              (1...3).contains(kind), Set(fields.keys).isSubset(of:[
                "type","repeat_interval","weekly_days","monthly_day","monthly_week","monthly_week_day",
                "end_times","end_date_time"]) else { throw ComponentAdapterError.invalid }
        for (key, field) in fields {
            switch key {
            case "weekly_days":
                guard field.text.wholeMatch(of: /[1-7](,[1-7]){0,6}/) != nil else { throw ComponentAdapterError.invalid }
            case "end_date_time": _ = try ZoomTime.parse(field.text)
            default: guard let n = field.intValue, (-1...100).contains(n) else { throw ComponentAdapterError.invalid }
            }
        }
        return .object(fields)
    }

    func create() async throws -> CJ {
        let topic = try ZoomMeeting.safe(input.field("topic"),limit:200)
        let zone = try input.field("zone")
        let date = try ZoomTime.proposed(input.field("start"),zone:zone,from:nil,now:now)
        guard let minutes = Int(try input.field("minutes")), (1...1440).contains(minutes) else {
            throw ComponentAdapterError.invalid
        }
        let body: CJ = .object(["topic":.string(topic), "type":.int(2), "start_time":.string(date.ISO8601Format()),
            "timezone":.string(zone), "duration":.int(minutes), "settings":.object(["use_pmi":.bool(false),
            "waiting_room":.bool(true), "join_before_host":.bool(false)])])
        let created = try Self.decode(await send(.post(body),["users","me","meetings"],[]),expected:201)
        let id = try ZoomMeeting.number(created["id"])
        guard created["host_id"] == .string(owner.user) else { throw ComponentAdapterError.unknown }
        let current = try await ZoomMeeting(get(id),owner:owner)
        guard current.id == id, current.kind == 2, current.topic == topic, current.minutes == minutes,
              current.start == date, current.zone == zone else { throw ComponentAdapterError.unknown }
        return receipt(id,"created",date)
    }

    func receipt(_ id: String, _ action: String, _ date: Date) -> CJ {
        .object(["items":.array([.object(["id":.string(id), "status":.string(action),
                                          "start":.string(date.ISO8601Format())])])])
    }
}
