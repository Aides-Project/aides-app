import AidesCore
import Foundation

/// No scheduling unless the current principal owns this exact calendar,
/// the server advertises automatic scheduling and supplies a schedule tag.
struct CalMeeting: Sendable, Equatable {
    var role = "reader"
    var notify = "unknown"
    var response = ""
    var attendee: Int?
    var guests = 0
    var identity: String?

    init(_ event: CalEvent, addresses: Set<String>, scheduleTag: String?) {
        // Embedded mail alarms may send to additional recipients that do
        // not appear in the meeting's attendee list.
        guard !event.alarms.contains(where:{ $0.key == "ATTENDEE" ||
            ($0.key == "ACTION" && !["AUDIO","DISPLAY"].contains($0.value.uppercased())) }) else { return }
        if !event.scheduled {
            self.role = "organizer"
            self.notify = "none"
            return
        }
        let attendees = event.all("ATTENDEE")
        guests = attendees.count
        guard !addresses.isEmpty, let scheduleTag, DAVRow.strong(scheduleTag), !attendees.isEmpty,
              let owner = event["ORGANIZER"].flatMap(Self.address) else { return }
        let members = attendees.compactMap(Self.address)
        guard members.count == attendees.count, Set(members).count == members.count else { return }
        let mine = members.indices.filter { addresses.contains(members[$0]) }
        if addresses.contains(owner) {
            guard mine.isEmpty || (mine.count == 1 && members[mine[0]] == owner) else { return }
            let others = members.filter { $0 != owner }.sorted()
            let notify = others.joined(separator:", ")
            guard !others.isEmpty, notify.utf8.count <= 1024 else { return }
            self.notify = notify
            guests = others.count
            role = "organizer"
            identity = owner
        } else if mine.count == 1 {
            let i = mine[0]
            let status = attendees[i].params["PARTSTAT"]?.uppercased() ?? "NEEDS-ACTION"
            guard ["NEEDS-ACTION","ACCEPTED","TENTATIVE","DECLINED"].contains(status) else { return }
            role = "attendee"
            notify = owner
            identity = members[i]
            attendee = i
            response = status.lowercased()
        }
    }

    private static func address(_ line: CalLine) -> String? {
        guard (line.params["SCHEDULE-AGENT"] ?? "SERVER").uppercased() == "SERVER",
              line.params["SCHEDULE-FORCE-SEND"] == nil,
              line.params["SENT-BY"] == nil, line.params["DELEGATED-TO"] == nil,
              line.params["DELEGATED-FROM"] == nil, line.params["MEMBER"] == nil,
              (line.params["CUTYPE"] ?? "INDIVIDUAL").uppercased() == "INDIVIDUAL",
              line.value.utf8.count < 262, line.value.prefix(7).lowercased() == "mailto:" else { return nil }
        return DAVSchedule.mailbox(line.value.dropFirst(7))
    }
}

extension CalDocument {
    static func create(_ input: CJ, uid: UUID, now: Date) throws -> Self {
        let interval = try CalDocument.interval(input)
        guard let title = input["title"]?.stringValue, title.utf8.count <= 512,
              !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !title.unicodeScalars.contains(where:{ CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl })
        else { throw ComponentAdapterError.invalid }
        func field(_ date: Date) -> String {
            interval.day ? ";VALUE=DATE:" + CalStamp.basic(date,day:true) : ":" + CalStamp.universal(date)
        }
        return try CalDocument("""
        BEGIN:VCALENDAR
        VERSION:2.0
        PRODID:-//Aides//Calendar//EN
        BEGIN:VEVENT
        UID:\(uid.uuidString.lowercased())
        DTSTAMP:\(CalStamp.universal(now))
        DTSTART\(field(interval.from))
        DTEND\(field(interval.until))
        SUMMARY:\(CalLine.escape(title))
        SEQUENCE:0
        END:VEVENT
        END:VCALENDAR
        """)
    }

    static func interval(_ input: CJ) throws -> GoogleInterval {
        let span = try GoogleInterval(input:input,allowDefault:false,query:false)
        guard !span.start.contains("."), !span.end.contains(".") else { throw ComponentAdapterError.invalid }
        return span
    }

    func changing(_ operation: String, input: CJ, item: CalOccurrence, addresses: Set<String>,
                  scheduleTag: String?, now: Date) throws -> Self {
        let denied = ComponentAdapterError.denied
        let base = events[master]
        let event = events[item.index]
        let current = CalMeeting(event,addresses:addresses,scheduleTag:scheduleTag)
        let series = input["scope"] == .string("series")
        guard series ? base.recurring : input["scope"] == .string("single"),
              input["title"] == .string(event.title), input["previousStart"] == .string(item.start),
              input["previousEnd"] == .string(item.end), input["guests"] == .int(current.guests),
              input["notify"] == .string(current.notify), current.role != "reader",
              (operation == "reply" ? current.role == "attendee" : current.role == "organizer")
        else { throw denied }

        // A hidden exception must not introduce a different organizer or any
        // additional notification target, even when editing one occurrence.
        for candidate in events {
            let other = CalMeeting(candidate,addresses:addresses,scheduleTag:scheduleTag)
            guard current.identity == other.identity, current.role == other.role,
                  current.notify == other.notify, current.guests == other.guests else { throw denied }
        }
        var changed = self
        let single = !series && base.recurring
        var target = item.index
        if single && target == master {
            var exception = event
            exception.lines.removeAll { ["RRULE","EXDATE","RDATE"].contains($0.key) }
            let first = try event.required("DTSTART")
            let original = item.span.start.value(item.original,as:first)
            try exception.set(first.replacing(original,key:"RECURRENCE-ID"))
            try exception.set(first.replacing(original))
            if let end = event["DTEND"] { try exception.set(end.replacing(item.span.end.value(item.until,as:end))) }
            target = changed.events.count
            changed.events.append(exception)
        }
        var indices = series ? Array(changed.events.indices) : [target]
        let stamp = CalStamp.universal(now)
        switch operation {
        case "move":
            let replacement = try Self.interval(input)
            guard item.span.explicitEnd, replacement.day == item.span.start.day else { throw denied }
            if series {
                // A shifted DTSTART would disassociate preexisting overrides.
                // Require the original series and no such ambiguous references.
                guard target == master, item.original == item.span.start.date,
                      events.count == 1, base["RDATE"] == nil, base["EXDATE"] == nil,
                      !(base["RRULE"]?.value.uppercased().contains("BY") ?? false) ||
                        item.span.start.calendar.isDate(item.from,inSameDayAs:replacement.from) else { throw denied }
                indices = [master]
            }
            var updated = changed.events[target]
            let first = try updated.required("DTSTART"), last = try updated.required("DTEND")
            try updated.set(first.replacing(item.span.start.value(replacement.from,as:first)))
            try updated.set(last.replacing(item.span.end.value(replacement.until,as:last)))
            let check = try CalSpan(updated)
            guard check.start.date == replacement.from, check.end.date == replacement.until,
                  replacement.from != item.from || replacement.until != item.until else { throw denied }
            changed.events[target] = updated
        case "cancel":
            for i in indices { try changed.events[i].set(CalLine("STATUS:CANCELLED")) }
        case "reply":
            guard let answer = input["response"]?.stringValue, ["accepted","declined","tentative"].contains(answer),
                  current.response != answer else { throw denied }
            for i in indices where !changed.events[i].cancelled {
                let meeting = CalMeeting(changed.events[i],addresses:addresses,scheduleTag:scheduleTag)
                guard let index = meeting.attendee else { throw denied }
                let positions = changed.events[i].lines.indices.filter { changed.events[i].lines[$0].key == "ATTENDEE" }
                let line = changed.events[i].lines[positions[index]]
                var params = line.fields.filter {
                    !["PARTSTAT","RSVP","SCHEDULE-STATUS"].contains(String($0.prefix(while:{ $0 != "=" })).uppercased())
                }
                params.append("PARTSTAT=" + answer.uppercased())
                changed.events[i].lines[positions[index]] = try CalLine("ATTENDEE;" + params.joined(separator:";") + ":" + line.value)
            }
        default: throw denied
        }
        for i in indices {
            if operation != "reply" {
                guard let seq = Int(changed.events[i]["SEQUENCE"]?.value ?? "0"), (0..<Int(Int32.max)).contains(seq)
                else { throw denied }
                try changed.events[i].set(CalLine("SEQUENCE:\(seq + 1)"))
            }
            try changed.events[i].set(CalLine("DTSTAMP:" + stamp))
            if changed.events[i]["LAST-MODIFIED"] != nil { try changed.events[i].set(CalLine("LAST-MODIFIED:" + stamp)) }
        }
        return try CalDocument(changed.text)
    }
}
