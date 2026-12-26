import AidesCore
import Foundation

extension GoogleCalendarService {
    // Whole series requests target an explicitly inspected master. Never
    // substitute the master behind the user's back from an occurrence.
    func change() async throws -> CJ {
        guard !agent || operation != "cancel" else { throw ComponentAdapterError.denied }
        var previous: GoogleCalendarEvent?
        var args = ["calendarId":calendar]
        var headers = [String:String]()
        var target = path
        if operation != "create" {
            let id = try GoogleCalendarEvent.identifier(input["id"]?.stringValue)
            let event = try await get(id)
            try event.check(input,reply:operation == "reply")
            previous = event
            target.append(id)
            args["eventId"] = .string(id)
            if let tag = event.tag { headers["If-Match"] = tag }
        }
        let notify = [URLQueryItem(name:"sendUpdates",value:"all")]
        if operation == "cancel", let previous {
            let sent = try await send(.delete,target,notify,headers)
            try sent.requireSuccess()
            guard sent.status == 204 else { throw ComponentAdapterError.unknown }
            let check = try await send(.get,target,[],[:])
            // An inaccessible calendar also returns 404. It is not a receipt.
            if check.status == 404 { throw ComponentAdapterError.unknown }
            if check.status != 410 {
                let result = try Self.decode(check)
                guard result["id"] == .string(previous.id), result["status"] == .string("cancelled")
                else { throw ComponentAdapterError.unknown }
            }
            return receipt(previous,cancelled:true)
        }

        let accepted:CJ
        var expected:GoogleInterval?
        if operation == "reply" {
            guard let email = previous?.email, let reply = input["response"]?.stringValue,
                  ["accepted","tentative","declined"].contains(reply), previous?.response != reply
            else { throw ComponentAdapterError.invalid }
            if agent {
                args["responseStatus"] = .string(reply)
                args["notificationLevel"] = .string("ALL")
                accepted = try await tool("respond_to_event",args)
            } else {
                let patch = CJ.object(["attendeesOmitted":.bool(true),
                    "attendees":.array([.object(["email":.string(email),"responseStatus":.string(reply)])])])
                accepted = try Self.decode(await send(.patch(patch),target,notify,headers))
            }
        } else {
            let span = try GoogleInterval(input:input,allowDefault:false,query:false)
            expected = span
            if let previous {
                guard previous.time.day == span.day,
                      previous.time.from != span.from || previous.time.until != span.until,
                      !previous.master || span.day || !previous.zone.isEmpty else { throw ComponentAdapterError.invalid }
            }
            var body = try span.payload(zone:previous?.zone ?? "")
            if operation == "create" {
                guard let title = input["title"]?.stringValue, title.utf8.count <= 512,
                      !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
                else { throw ComponentAdapterError.invalid }
                body["summary"] = .string(title)
                args["summary"] = .string(title)
            }
            if agent {
                args["startTime"] = .string(span.start)
                args["endTime"] = .string(span.end)
                args["allDay"] = .bool(span.day)
                if let zone = previous?.zone, !zone.isEmpty { args["timeZone"] = .string(zone) }
                args["notificationLevel"] = .string("ALL")
                accepted = try await tool(operation == "create" ? "create_event" : "update_event",args)
            } else {
                let command:ServiceCommand = previous == nil ? .post(.object(body)) : .patch(.object(body))
                accepted = try Self.decode(await send(command,target,notify,headers))
            }
        }
        let id = try GoogleCalendarEvent.identifier(accepted["id"]?.stringValue)
        guard previous == nil || previous?.id == id else { throw ComponentAdapterError.unknown }
        let verified = try await get(id)
        guard verified.version != previous?.version, input["title"] == .string(verified.title),
              verified.guests == (previous?.guests ?? 0),
              verified.master == (previous?.master ?? false),
              verified.series == (previous?.series ?? "")
        else { throw ComponentAdapterError.unknown }
        if let expected {
            guard verified.time.day == expected.day, verified.time.from == expected.from,
                  verified.time.until == expected.until else { throw ComponentAdapterError.unknown }
        } else {
            guard verified.email == previous?.email, input["response"] == .string(verified.response),
                  verified.time.start == previous?.time.start, verified.time.end == previous?.time.end
            else { throw ComponentAdapterError.unknown }
        }
        return receipt(verified,cancelled:false)
    }

    private func receipt(_ event:GoogleCalendarEvent,cancelled:Bool) -> CJ {
        .object(["id":.string(event.id),"resource":calendar,"status":.string(cancelled ? "cancelled" : "verified")])
    }
}

extension EcoE01a {
    /// Show the proposed diff locally. Neither connection is used to read
    /// anything before approval. The adapter re-reads the exact ID afterwards.
    static func review(_ request:HostRequest) async throws -> String? {
        guard let route = routes.first(where:{ request.operation["id"] == .string($0.operation) &&
            request.profile == $0.profile }) else { throw ComponentAdapterError.denied }
        if route.action == "read" { return nil }
        let session = try await route.authorize(request,transport:.init())
        let account = try session.principal()
        guard let resource = request.selector, GoogleCalendarService.valid(resource),
              request.input["resource"] == .string(resource), account.entry == route.profile
        else { throw ComponentAdapterError.denied }
        let input = request.input
        let title = input["title"]?.stringValue ?? ""
        var lines = ["Google Calendar · \(account.name.debugDescription) · \(resource.debugDescription)",
                     "\(route.operation) · \(title.debugDescription)"]
        if route.operation != "create" {
            let id = try GoogleCalendarEvent.identifier(input["id"]?.stringValue)
            let version = try input.field("version")
            guard version.wholeMatch(of:/[a-f0-9]{64}/) != nil, input["notify"] == .string("all"),
                  let count = input["guests"]?.intValue else { throw ComponentAdapterError.invalid }
            let scope = input["scope"] == .string("series") ? "Entire series / 整个系列" : "One event / 单次日程"
            lines += ["\(scope) · \(id) · \(version)", "Notify all / 通知所有参与者 · \(count) guests / 位受邀者"]
            let old = try GoogleInterval(input.field("previousStart"),input.field("previousEnd"))
            lines.append("\(old.start) → \(old.end)")
        }
        switch route.operation {
        case "create","move":
            let new = try GoogleInterval(input:input,allowDefault:false,query:false)
            lines.append("New / 新时间 · \(new.start) → \(new.end) · Exclusive end / 不含结束时间")
        case "reply": lines.append("RSVP / 回复 · " + (try input.field("response")).debugDescription)
        case "cancel": lines.append("Cancel event / 取消日程")
        default: throw ComponentAdapterError.denied
        }
        if route.profile == "googlecalendaragent" {
            lines.append("No atomic revision check / 提交前仍可能发生并发修改")
        }
        return lines.joined(separator:"\n")
    }
}
