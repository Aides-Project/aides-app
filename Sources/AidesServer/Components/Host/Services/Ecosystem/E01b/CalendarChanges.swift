import AidesCore
import Foundation

extension OutlookCalendarGraph {
    static let replies = ["accepted":("accept","accepted"), "tentative":("tentativelyAccept","tentativelyAccepted"),
                          "declined":("decline","declined")]

    static func review(_ operation: String, _ input: CJ) throws -> String {
        let title = try input.field("title")
        guard title.utf8.count <= 2048, title.rangeOfCharacter(from:.controlCharacters) == nil else {
            throw ComponentAdapterError.invalid
        }
        let newTime: String
        if operation == "create" || operation == "move" {
            let range = try OutlookInterval(input,allowWeek:false)
            newTime = (range.civil ? "All day / 全天 " : "UTC ") + range.first + " → " + range.last
        } else { newTime = "" }
        if operation == "create" {
            return "+ " + title.debugDescription + " · " + newTime + "\nNo invitations / 不发送邀请"
        }
        let id = try OutlookEvent.key(input.field("id"))
        let version = try input.field("version")
        let scope = try input.field("scope")
        guard ["single","series"].contains(scope), version.wholeMatch(of:/[a-f0-9]{64}/) != nil,
              let count = input["guests"]?.intValue, (0...500).contains(count)
        else { throw ComponentAdapterError.invalid }
        let old = try OutlookInterval(input.field("previousStart"),input.field("previousEnd"),maximum:nil)
        let audience = scope == "series" ? "Entire series / 整个系列" : "One event / 本次"
        let effect: String
        switch operation {
        case "reply":
            let response = try input.field("response")
            guard replies[response] != nil else { throw ComponentAdapterError.invalid }
            effect = "Reply to organizer / 回复组织者 · " + response
        case "move","cancel":
            let action = operation == "move" ? "Reschedule / 改期 → " + newTime : "Cancel / 取消"
            effect = action + "\nGuests to notify / 可能通知的与会者 · \(count)" +
                (scope == "series" ? "\nExceptions can trigger more messages / 例外日程可能另发通知" : "")
        default: throw ComponentAdapterError.denied
        }
        return [title.debugDescription + " · " + old.first + " → " + old.last,audience,effect,id + " · " + version,
                "Rechecked before sending. Concurrent edits may race. / 发送前复核，仍可能遇到并发修改。"].joined(separator:"\n")
    }

    /// When moving a series, retain the recurrence's wall clock zone. Unknown
    /// Windows zones must be edited in Outlook to avoid changing DST behavior.
    static func patch(_ event: OutlookEvent, new: OutlookInterval) throws -> CJ {
        guard event.interval.civil == new.civil,
              event.interval.start != new.start || event.interval.end != new.end else { throw ComponentAdapterError.invalid }
        guard event.row["scope"] == .string("series") else { return .object(new.dates) }
        let microsoft = [
            "Pacific Standard Time":"America/Los_Angeles","Eastern Standard Time":"America/New_York",
            "Mountain Standard Time":"America/Denver","Central Standard Time":"America/Chicago",
            "China Standard Time":"Asia/Shanghai","Tokyo Standard Time":"Asia/Tokyo",
            "GMT Standard Time":"Europe/London","W. Europe Standard Time":"Europe/Berlin",
            "AUS Eastern Standard Time":"Australia/Sydney","India Standard Time":"Asia/Kolkata"
        ]
        let zone = try event.row.field("timeZone")
        guard let tz = TimeZone(identifier:microsoft[zone] ?? zone) else { throw ComponentAdapterError.denied }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier:"en_US_POSIX")
        formatter.calendar = Calendar(identifier:.gregorian)
        formatter.timeZone = new.civil ? .gmt : tz
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        func stamp(_ date: Date) throws -> CJ {
            let text = formatter.string(from:date)
            guard formatter.date(from:text) == date else { throw ComponentAdapterError.invalid }
            if !new.civil {
                var cal = Calendar(identifier:.gregorian)
                cal.timeZone = tz
                let hms = cal.dateComponents([.hour,.minute,.second],from:date)
                let base = cal.startOfDay(for:date).addingTimeInterval(-1)
                guard cal.nextDate(after:base,matching:hms,matchingPolicy:.strict,repeatedTimePolicy:.first) ==
                        cal.nextDate(after:base,matching:hms,matchingPolicy:.strict,repeatedTimePolicy:.last)
                else { throw ComponentAdapterError.invalid }
            }
            return .object(["dateTime":.string(text),"timeZone":.string(zone)])
        }
        guard formatter.string(from:event.interval.start).prefix(10) == formatter.string(from:new.start).prefix(10) else {
            throw ComponentAdapterError.invalid
        }
        return try .object(["start":stamp(new.start),"end":stamp(new.end)])
    }

    func change(_ operation: String, _ input: CJ, invocation: UUID) async throws -> CJ {
        guard write, input["resource"] == .string(resource) else { throw ComponentAdapterError.denied }
        _ = try Self.review(operation,input)
        guard try await calendar()["canEdit"] == .bool(true) else { throw ComponentAdapterError.denied }
        let events = root + ["events"]
        func receipt(_ id: String, cancelled: Bool = false) -> CJ {
            .object(["status":.string(cancelled ? "cancelled":"verified"),"resource":.string(resource),"id":.string(id)])
        }
        if operation == "create" {
            let range = try OutlookInterval(input,allowWeek:false)
            var body = range.dates
            body["subject"] = input["title"]
            body["isAllDay"] = .bool(range.civil)
            body["transactionId"] = .string(invocation.uuidString)
            let created = try OutlookOAuth.json(await send(.post(.object(body)),events,[],nil),status:201)
            let id = try OutlookEvent.key(created.field("id"))
            guard let result = try await fetch(id,writable:true), !result.cancelled, result.row["title"] == input["title"],
                  result.row["kind"] == .string("singleInstance"), result.row["guests"] == .int(0),
                  result.row["start"] == .string(range.first), result.row["end"] == .string(range.last) else {
                throw ComponentAdapterError.unknown
            }
            return receipt(id)
        }
        let id = try OutlookEvent.key(input.field("id"))
        guard let event = try await fetch(id,writable:true), !event.cancelled,
              ["version","title","guests","scope"].allSatisfy({ event.row[$0] == input[$0] }),
              event.row["start"] == input["previousStart"], event.row["end"] == input["previousEnd"]
        else { throw ComponentAdapterError.conflict }
        let path = events + [id]
        if operation == "reply" {
            guard event.row["invited"] == .bool(true), let response = Self.replies[try input.field("response")],
                  event.row["response"] != .string(response.1) else { throw ComponentAdapterError.denied }
            let reply = try await send(.post(.object(["sendResponse":.bool(true)])),path + [response.0],[],nil)
            try reply.requireSuccess()
            guard reply.status == 202 else { throw ComponentAdapterError.unknown }
            let after = try await fetch(id,writable:true,allowMissing:response.0 == "decline")
            // A declined invitation can disappear even if no response was
            // sent. Only attest to a response actually seen on the event.
            guard let after, !after.cancelled, after.row["response"] == .string(response.1),
                  after.row["version"] != input["version"] else { throw ComponentAdapterError.unknown }
            return receipt(id)
        }
        guard event.row["organizer"] == .bool(true) else { throw ComponentAdapterError.denied }
        if operation == "cancel" {
            let reply = try await send(.delete,path,[],nil)
            try reply.requireSuccess()
            guard reply.status == 204 else { throw ComponentAdapterError.unknown }
            let result = try await fetch(id,writable:true,allowMissing:true)
            guard result == nil || result?.cancelled == true else { throw ComponentAdapterError.unknown }
            return receipt(id,cancelled:true)
        }
        guard operation == "move" else { throw ComponentAdapterError.denied }
        let range = try OutlookInterval(input,allowWeek:false)
        let body = try Self.patch(event,new:range)
        let response = try OutlookOAuth.json(await send(.patch(body),path,[],nil))
        guard response["id"] == .string(id), let result = try await fetch(id,writable:true),
              !result.cancelled, result.row["start"] == .string(range.first), result.row["end"] == .string(range.last),
              result.row["version"] != input["version"], result.row["title"] == input["title"],
              result.row["guests"] == input["guests"], result.row["series"] == event.row["series"]
        else { throw ComponentAdapterError.unknown }
        return receipt(id)
    }
}
