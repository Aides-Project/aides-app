import AidesCore
import EventKit
import Foundation

struct CalendarEventKit: EventCalendarProvider {
    var access: AppleAccess {
        guard ApplePrivacy.permits(profile: "apple.calendar") else { return .unavailable }
        switch EKEventStore.authorizationStatus(for: .event) {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .fullAccess: return .authorized
        case .writeOnly: return .writeOnly
        @unknown default: return .unavailable
        }
    }

    func authorize(writeOnly: Bool) async throws {
        guard access == .notDetermined || (!writeOnly && access == .writeOnly) else {
            throw AppleFailure.unauthorized
        }
        let store = EKEventStore()
        let (stream, reply) = AsyncStream.makeStream(of: Bool.self)
        let finish: @Sendable (Bool, (any Error)?) -> Void = { granted, error in
            reply.yield(granted && error == nil)
            reply.finish()
        }
        try Task.checkCancellation()
        if writeOnly { store.requestWriteOnlyAccessToEvents(completion: finish) }
        else { store.requestFullAccessToEvents(completion: finish) }
        defer { withExtendedLifetime(store) {} }
        for await granted in stream {
            guard granted else { throw AppleFailure.unauthorized }
            return
        }
        throw AppleFailure.cancelled
    }

    func open() -> any EventCalendarDatabase { EventKitDatabase() }
}

private final class EventKitDatabase: EventCalendarDatabase {
    private let store = EKEventStore()

    private func describe(_ calendar: EKCalendar) -> EventCalendar? {
        guard let source = calendar.source, !calendar.calendarIdentifier.isEmpty, !source.sourceIdentifier.isEmpty
        else { return nil }
        return EventCalendar(sourceID: source.sourceIdentifier, calendarID: calendar.calendarIdentifier,
                             source: source.title, title: calendar.title,
                             writable: calendar.allowsContentModifications && !calendar.isSubscribed)
    }

    func calendars() -> [EventCalendar] {
        guard CalendarEventKit().access == .authorized else { return [] }
        return store.calendars(for: .event).compactMap(describe)
    }

    private func resolve(_ source: EventCalendar) throws -> EKCalendar {
        if source == .virtual {
            guard CalendarEventKit().access == .writeOnly, let calendar = store.defaultCalendarForNewEvents
            else { throw AppleFailure.revoked }
            return calendar
        }
        guard CalendarEventKit().access == .authorized,
              let calendar = store.calendar(withIdentifier: source.calendarID),
              describe(calendar) == source else { throw AppleFailure.revoked }
        return calendar
    }

    private func snapshot(_ event: EKEvent) throws -> CalendarOccurrence {
        guard let identifier = event.eventIdentifier, !identifier.isEmpty,
              let start = event.startDate, let end = event.endDate else { throw AppleFailure.conflict }
        let zone = event.isAllDay ? TimeZone.current : event.timeZone ?? .current
        var row = CalendarOccurrence(identifier: identifier, occurrence: event.occurrenceDate ?? start,
            schedule: EventSchedule(start: start, end: end, zone: zone, allDay: event.isAllDay),
            title: event.title ?? "", location: event.location ?? "", notes: event.notes ?? "")
        row.recurring = event.hasRecurrenceRules
        row.detached = event.isDetached
        row.invitation = event.hasAttendees || event.organizer != nil
        row.editable = event.status != .canceled
        for alarm in event.alarms ?? [] {
            guard alarm.type == .display || alarm.type == .audio,
                  alarm.absoluteDate == nil, alarm.structuredLocation == nil,
                  let minutes = Int(exactly: -alarm.relativeOffset / 60), (0...40320).contains(minutes)
            else { row.otherAlarms = true; continue }
            row.alarms.append(minutes)
        }
        row.alarms.sort()
        let rules = event.recurrenceRules ?? []
        if let rule = rules.first {
            row.frequency = EventChanges.Frequency(rule.frequency)
            row.count = rule.recurrenceEnd?.occurrenceCount
        }
        let metadata = [event.calendarItemIdentifier, String(event.lastModifiedDate?.timeIntervalSinceReferenceDate ?? 0),
            String(event.creationDate?.timeIntervalSinceReferenceDate ?? 0), String(event.status.rawValue),
            String(event.availability.rawValue), event.timeZone?.identifier ?? "", event.url?.absoluteString ?? ""]
        row.metadata = EventCalendar.digest(metadata + rules.map(Self.ruleFingerprint))
        return row
    }

    private static func ruleFingerprint(_ rule: EKRecurrenceRule) -> String {
        let days = (rule.daysOfTheWeek ?? []).map { "\($0.dayOfTheWeek.rawValue):\($0.weekNumber)" }
        let fields = [rule.daysOfTheMonth, rule.daysOfTheYear, rule.weeksOfTheYear, rule.monthsOfTheYear, rule.setPositions]
        return EventCalendar.digest([String(rule.frequency.rawValue), String(rule.interval),
            String(rule.firstDayOfTheWeek), String(rule.recurrenceEnd?.occurrenceCount ?? 0),
            String(rule.recurrenceEnd?.endDate?.timeIntervalSinceReferenceDate ?? 0),
            days.joined(separator: ",")] + fields.map { ($0 ?? []).map(\.stringValue).joined(separator: ",") })
    }

    private func enumerate(in source: EventCalendar, from: Date, to: Date,
                           visit: @escaping (EKEvent) throws -> Void) throws {
        guard source != .virtual else { throw AppleFailure.unauthorized }
        let calendar = try resolve(source)
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: [calendar])
        var failure: (any Error)?
        store.enumerateEvents(matching: predicate) { [self] event, stop in
            do {
                try Task.checkCancellation()
                guard let owner = event.calendar, describe(owner) == source else { throw AppleFailure.conflict }
                try visit(event)
            } catch {
                failure = error
                stop.pointee = true
            }
        }
        if let failure { throw failure }
        try Task.checkCancellation()
        guard CalendarEventKit().access == .authorized else { throw AppleFailure.revoked }
    }

    func records(in source: EventCalendar, from: Date, to: Date) throws -> [CalendarOccurrence] {
        var records = [CalendarOccurrence]()
        var remaining = 16 << 20
        try enumerate(in: source, from: from, to: to) { [self] event in
            let row = try snapshot(event)
            remaining -= row.title.utf8.count + row.location.utf8.count + row.notes.utf8.count
            guard remaining >= 0, records.count < 10000 else { throw AppleFailure.tooLarge }
            records.append(row)
        }
        return records
    }

    // Never use event(withIdentifier:) for a recurring event. It identifies
    // the first occurrence, which may not be the one the user approved.
    private func current(_ original: CalendarOccurrence, source: EventCalendar) throws -> EKEvent {
        let start = original.schedule.start
        var selected: EKEvent?
        try enumerate(in: source, from: start.addingTimeInterval(-1), to: start.addingTimeInterval(1)) { event in
            guard event.eventIdentifier == original.identifier, event.startDate == start,
                  (event.occurrenceDate ?? start) == original.occurrence else { return }
            guard selected == nil else { throw AppleFailure.conflict }
            selected = event
        }
        guard let event = selected, event.refresh(), let calendar = event.calendar, describe(calendar) == source,
              try snapshot(event) == original else { throw AppleFailure.conflict }
        return event
    }

    func commit(in source: EventCalendar, existing: CalendarOccurrence?,
                edit: EventChanges?, future: Bool) throws -> String? {
        // Re-open after the last async lease check. A stale, deleted EKEvent
        // saved from a previous snapshot could silently recreate a record.
        let live = EventKitDatabase()
        return try live.perform(in: source, existing: existing, edit: edit, future: future)
    }

    private func perform(in source: EventCalendar, existing: CalendarOccurrence?,
                         edit: EventChanges?, future: Bool) throws -> String? {
        guard source.writable else { throw AppleFailure.unauthorized }
        let event: EKEvent
        if let existing {
            guard existing.safeToChange, source != .virtual else { throw AppleFailure.unauthorized }
            event = try current(existing, source: source)
        } else {
            guard edit?.title != nil, edit?.schedule != nil, !future else { throw AppleFailure.invalid }
            event = EKEvent(eventStore: store)
            event.calendar = try resolve(source)
        }
        if let edit {
            if let title = edit.title { event.title = title }
            if let value = edit.notes { event.notes = value.isEmpty ? nil : value }
            if let value = edit.location { event.location = value.isEmpty ? nil : value }
            if let schedule = edit.schedule {
                event.isAllDay = schedule.allDay
                event.timeZone = schedule.allDay ? nil : schedule.zone
                event.startDate = schedule.start
                event.endDate = schedule.end
            }
            if let minutes = edit.alarmMinutes {
                event.alarms = minutes < 0 ? [] : [EKAlarm(relativeOffset: -Double(minutes) * 60)]
            }
            if let frequency = edit.frequency, let count = edit.count {
                guard (2...365).contains(count), existing == nil else { throw AppleFailure.invalid }
                event.addRecurrenceRule(EKRecurrenceRule(recurrenceWith: frequency.native, interval: 1,
                                                        end: EKRecurrenceEnd(occurrenceCount: count)))
            }
        }
        let span: EKSpan = future ? .futureEvents : .thisEvent
        try Task.checkCancellation()
        guard CalendarEventKit().access == (source == .virtual ? .writeOnly : .authorized)
        else { throw AppleFailure.revoked }
        do {
            if edit != nil {
                try store.save(event, span: span, commit: true)
                return source == .virtual ? nil : event.eventIdentifier
            }
            try store.remove(event, span: span, commit: true)
            return nil
        } catch {
            // Framework errors can contain private object names and addresses.
            throw AppleFailure.unknown
        }
    }
}

private extension EventChanges.Frequency {
    init?(_ value: EKRecurrenceFrequency) {
        switch value {
        case .daily: self = .daily
        case .weekly: self = .weekly
        case .monthly: self = .monthly
        case .yearly: self = .yearly
        @unknown default: return nil
        }
    }

    var native: EKRecurrenceFrequency {
        switch self {
        case .daily: .daily
        case .weekly: .weekly
        case .monthly: .monthly
        case .yearly: .yearly
        }
    }
}
