import AidesCore
import Foundation

/// A device-local snapshot of one occurrence. Neither EventKit identifiers
/// nor a reusable cross-grant fingerprint may leave the executing Mac.
struct CalendarOccurrence: Equatable, Sendable {
    let identifier: String
    let occurrence: Date
    var schedule: EventSchedule
    var title: String
    var location = ""
    var notes = ""
    var alarms = [Int]()
    var otherAlarms = false
    var recurring = false
    var detached = false
    var invitation = false
    var editable = true
    var metadata = ""
    var frequency: EventChanges.Frequency?
    var count: Int?

    func id(_ resource: String) -> String {
        EventCalendar.digest([resource, identifier, String(occurrence.timeIntervalSinceReferenceDate)])
    }

    func revision(_ resource: String) -> String {
        EventCalendar.digest([id(resource), metadata, title, location, notes,
            String(schedule.start.timeIntervalSinceReferenceDate), String(schedule.end.timeIntervalSinceReferenceDate),
            schedule.zone.identifier, String(schedule.allDay), String(recurring), String(detached),
            String(invitation), String(describing: alarms), String(otherAlarms)])
    }

    var safeToChange: Bool {
        editable && !invitation && !otherAlarms && !identifier.isEmpty && title.utf8.count <= 512 &&
            location.utf8.count <= 512 && notes.utf8.count <= 8192 && alarms.count <= 256 &&
            title.rangeOfCharacter(from: .controlCharacters) == nil
    }

    func projection(_ call: AppleInvocation, in source: EventCalendar, detail: Bool) throws -> ComponentJSON {
        let actions = try EventCalendar.actions(call.resource)
        let writable = source.writable && safeToChange && !actions.isDisjoint(with: ["update", "delete"])
        var fields: [String: ComponentJSON] = [
            "id": .string(id(call.resource)), "revision": .string(revision(call.resource)),
            "title": .string(title.calendarPrefix(512)), "location": .string(location.calendarPrefix(512)),
            "start": .string(EventSchedule.timestamp(schedule.start)), "end": .string(EventSchedule.timestamp(schedule.end)),
            "timeZone": .string(schedule.zone.identifier), "allDay": .bool(schedule.allDay),
            "recurring": .bool(recurring || detached), "invitation": .bool(invitation), "writable": .bool(writable)
        ]
        if detail {
            fields["notes"] = .string(notes.calendarPrefix(8192))
            fields["alarms"] = .array(alarms.prefix(256).map { .number(Double($0)) })
            fields["otherAlarms"] = .bool(otherAlarms || alarms.count > 256)
        }
        return .object(fields)
    }

    func require(_ preview: EventPreview, resource: String) throws {
        guard safeToChange else { throw AppleFailure.unauthorized }
        guard revision(resource) == preview.revision, title == preview.title, schedule.start == preview.start,
              schedule.end == preview.end, schedule.zone.identifier == preview.zone, schedule.allDay == preview.allDay
        else { throw AppleFailure.conflict }
        guard !preview.future || (recurring && !detached) else { throw AppleFailure.unsupported }
    }

    func matches(_ edit: EventChanges) -> Bool {
        if let value = edit.title, value != title { return false }
        if let value = edit.notes, value != notes { return false }
        if let value = edit.location, value != location { return false }
        if let minutes = edit.alarmMinutes, otherAlarms || alarms != (minutes < 0 ? [] : [minutes]) { return false }
        if let value = edit.schedule, value != schedule { return false }
        if let value = edit.frequency, !recurring || value != frequency || edit.count != count { return false }
        return true
    }
}

extension String {
    func calendarPrefix(_ limit: Int) -> String {
        guard utf8.count > limit else { return self }
        var end = utf8.index(startIndex, offsetBy: limit)
        while end.samePosition(in: unicodeScalars) == nil { end = utf8.index(before: end) }
        return String(self[..<end])
    }
}

/// One short-lived EventKit store per read or commit. The backend owns
/// framework objects and may never transfer them to a different store.
protocol EventCalendarDatabase {
    func calendars() -> [EventCalendar]
    func records(in calendar: EventCalendar, from: Date, to: Date) throws -> [CalendarOccurrence]
    func commit(in calendar: EventCalendar, existing: CalendarOccurrence?,
                edit: EventChanges?, future: Bool) throws -> String?
}

protocol EventCalendarProvider: Sendable {
    var access: AppleAccess { get }
    func authorize(writeOnly: Bool) async throws
    func open() -> any EventCalendarDatabase
}

/// EventKit calls are synchronous. Keep enumeration, matching and commits off
/// the main actor. Only the native source picker runs on the UI thread.
actor CalendarOperations {
    let provider: any EventCalendarProvider

    init(provider: any EventCalendarProvider) { self.provider = provider }

    func choices(write: Bool) throws -> [EventCalendar] {
        try Task.checkCancellation()
        guard provider.access == .authorized else { throw AppleFailure.unauthorized }
        let calendars = provider.open().calendars().filter { !write || $0.writable }
        guard provider.access == .authorized else { throw AppleFailure.revoked }
        guard !calendars.isEmpty else { throw AppleFailure.unavailable }
        return calendars
    }

    private func resolve(_ call: AppleInvocation, database: any EventCalendarDatabase) throws -> EventCalendar {
        let actions = try EventCalendar.actions(call.resource)
        guard actions.contains(call.operation) else { throw AppleFailure.unauthorized }
        let available: [EventCalendar]
        switch provider.access {
        case .writeOnly where actions == ["create"]:
            available = [.virtual]
        case .authorized:
            available = database.calendars()
        default: throw AppleFailure.unauthorized
        }
        let matches = available.filter { $0.reference(call, actions: actions) == call.resource }
        guard matches.count == 1, let source = matches.first else { throw AppleFailure.revoked }
        guard !call.mutation || source.writable else { throw AppleFailure.unauthorized }
        return source
    }

    private func candidates(_ database: any EventCalendarDatabase, _ source: EventCalendar,
                            at start: Date) throws -> [CalendarOccurrence] {
        try database.records(in: source, from: start.addingTimeInterval(-1),
                             to: start.addingTimeInterval(1)).filter { $0.schedule.start == start }
    }

    private func find(_ db: any EventCalendarDatabase, _ source: EventCalendar, _ resource: String,
                      id: String, start: Date) throws -> CalendarOccurrence {
        let found = try candidates(db, source, at: start).filter { $0.id(resource) == id }
        guard found.count == 1, let record = found.first else { throw AppleFailure.conflict }
        return record
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        let call = request.invocation
        let operation = try EventRequest(call)
        try await request.check()
        guard try EventCalendar.actions(call.resource).contains(call.operation) else { throw AppleFailure.unauthorized }
        guard provider.access == .authorized || (provider.access == .writeOnly && call.operation == "create")
        else { throw AppleFailure.unauthorized }
        if case .empty = operation { return .object(["items": .array([])]) }
        let database = provider.open()
        let source = try resolve(call, database: database)
        try await request.check()
        guard provider.access == (source == .virtual ? .writeOnly : .authorized) else { throw AppleFailure.revoked }

        let result: ComponentJSON
        switch operation {
        case .empty: throw AppleFailure.invalid
        case let .list(start, end, query, offset, limit):
            let items = try database.records(in: source, from: start, to: end).filter {
                $0.schedule.start < end && $0.schedule.end > start &&
                    (query.isEmpty || $0.title.localizedStandardContains(query) || $0.location.localizedStandardContains(query))
            }.sorted {
                ($0.schedule.start, $0.identifier, $0.occurrence) < ($1.schedule.start, $1.identifier, $1.occurrence)
            }
            let page = try items.dropFirst(offset).prefix(limit).map { try $0.projection(call, in: source, detail: false) }
            var fields = ["items": ComponentJSON.array(page)]
            if items.count > offset + limit { fields["next"] = .number(Double(offset + limit)) }
            result = .object(fields)
        case let .get(id, start):
            result = try find(database, source, call.resource, id: id, start: start)
                .projection(call, in: source, detail: true)
        case .create(let changes):
            return try await write(request, source: source, preview: nil, edit: changes)
        case .update(let preview, let changes):
            return try await write(request, source: source, preview: preview, edit: changes)
        case .delete(let preview):
            return try await write(request, source: source, preview: preview, edit: nil)
        }
        try await request.check()
        guard provider.access == .authorized, try resolve(call, database: provider.open()) == source
        else { throw AppleFailure.revoked }
        return result
    }

    private func write(_ request: AppleServiceRequest, source: EventCalendar,
                       preview: EventPreview?, edit: EventChanges?) async throws -> ComponentJSON {
        let call = request.invocation
        var changes = edit
        if let schedule = changes?.schedule { changes?.schedule = try schedule.floating(in: .current) }
        let access: AppleAccess = source == .virtual ? .writeOnly : .authorized
        try await request.check()
        guard provider.access == access else { throw AppleFailure.revoked }
        let db = provider.open()
        guard try resolve(call, database: db) == source else { throw AppleFailure.revoked }
        var before: CalendarOccurrence?
        if let preview {
            let record = try find(db, source, call.resource, id: preview.id, start: preview.start)
            try record.require(preview, resource: call.resource)
            before = record
        }
        try await request.check()
        guard provider.access == access else { throw AppleFailure.revoked }
        let saved = try db.commit(in: source, existing: before, edit: changes, future: preview?.future == true)
        do {
            try await request.check()
            guard provider.access == access else { throw AppleFailure.unknown }
            if source == .virtual {
                // A successful save does not authorize a read, even for our own new event.
                return .object(["status": .string("submitted"), "readBack": .bool(false)])
            }
            guard let start = changes?.schedule?.start ?? before?.schedule.start else { throw AppleFailure.unknown }
            let fresh = provider.open()
            guard try resolve(call, database: fresh) == source else { throw AppleFailure.unknown }
            let records = try candidates(fresh, source, at: start)
            if let changes {
                guard let saved, !saved.isEmpty else { throw AppleFailure.unknown }
                let found = records.filter { $0.identifier == saved }
                guard found.count == 1, found.first?.matches(changes) == true else { throw AppleFailure.unknown }
            } else {
                guard let before, !records.contains(where: { $0.identifier == before.identifier })
                else { throw AppleFailure.unknown }
            }
            try await request.check()
            // The list may have been deleted, renamed or made read-only while
            // EventKit was enumerating the read-back. Never replay this write.
            guard provider.access == access, try resolve(call, database: provider.open()) == source
            else { throw AppleFailure.unknown }
            return .object(["status": .string("verified"), "readBack": .bool(true)])
        } catch {
            // Once EventKit accepted the write, loss of the lease, cancellation
            // or an unverifiable local read-back must never cause a replay.
            throw AppleFailure.unknown
        }
    }
}
