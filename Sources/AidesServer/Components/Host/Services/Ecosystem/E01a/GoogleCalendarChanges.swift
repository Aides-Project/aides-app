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
            if check.status != 410 && check.status != 404 {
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
