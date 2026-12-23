import Foundation
import Testing
import Synchronization
import AidesCore
@testable import AidesDesktop

final class SyntheticCalendars: EventCalendarProvider, EventCalendarDatabase {
    struct State {
        var access: AppleAccess = .authorized
        var sources = [EventCalendar]()
        var rows = [CalendarOccurrence]()
        var prompts = [Bool]()
        var lists = 0
        var reads = 0
        var commits = [Bool]()
        var checks = 0
        var removeCalendarOnReadBack = false
        var failReadBack = false
        var revokeOnCommit = false
    }

    let state: Mutex<State>
    let fixture = SyntheticCalendarBinding()

    init(_ access: AppleAccess = .authorized) {
        state = Mutex(State(access: access, sources: [fixture.calendar]))
    }

    var access: AppleAccess { state.withLock { $0.access } }
    func authorize(writeOnly: Bool) async throws {
        state.withLock {
            $0.prompts.append(writeOnly)
            $0.access = writeOnly ? .writeOnly : .authorized
        }
    }
    func open() -> any EventCalendarDatabase { self }
    func calendars() -> [EventCalendar] {
        state.withLock { $0.lists += 1; return $0.sources }
    }

    func records(in calendar: EventCalendar, from: Date, to: Date) throws -> [CalendarOccurrence] {
        #expect(calendar == fixture.calendar)
        return state.withLock {
            $0.reads += 1
            if $0.removeCalendarOnReadBack && !$0.commits.isEmpty { $0.sources.removeAll() }
            return $0.rows.filter { $0.schedule.start < to && $0.schedule.end > from }
        }
    }

    func commit(in calendar: EventCalendar, existing: CalendarOccurrence?, edit: EventChanges?, future: Bool) throws -> String? {
        #expect(calendar == (access == .writeOnly ? .virtual : fixture.calendar))
        return try state.withLock { state in
            if let existing {
                guard let index = state.rows.firstIndex(of: existing) else { throw AppleFailure.conflict }
                state.rows.remove(at: index)
            }
            state.commits.append(future)
            if state.revokeOnCommit { state.access = .denied }
            guard let edit, let schedule = edit.schedule ?? existing?.schedule else { return nil }
            var row = existing ?? CalendarOccurrence(identifier: "private-id-\(state.commits.count)",
                occurrence: schedule.start, schedule: schedule, title: edit.title ?? "")
            row.schedule = schedule
            row.title = edit.title ?? row.title
            row.location = edit.location ?? row.location
            row.notes = edit.notes ?? row.notes
            if let minutes = edit.alarmMinutes { row.alarms = minutes == -1 ? [] : [minutes] }
            if let frequency = edit.frequency {
                row.recurring = true
                row.frequency = frequency
                row.count = edit.count
            }
            if !state.failReadBack { state.rows.append(row) }
            return row.identifier
        }
    }

    var grant: String {
        (access == .writeOnly ? EventCalendar.virtual : fixture.calendar).reference(
            fixture.call("selectSource", [:]), actions: access == .writeOnly ? ["create"] : Set(EventCalendar.operations))
    }

    func request(_ operation: String, _ input: [String: ComponentJSON], resource: String? = nil,
                 rejectAt: Int? = nil) -> AppleServiceRequest {
        let call = fixture.call(operation, input, resource: resource ?? grant)
        return AppleServiceRequest(invocation: call, expires: .now.addingTimeInterval(30)) { [self] in
            let index = state.withLock { $0.checks += 1; return $0.checks }
            if index == rejectAt { throw AppleFailure.revoked }
        }
    }

    func preview(future: Bool = false) throws -> [String: ComponentJSON] {
        let row = try #require(state.withLock { $0.rows.first })
        return ["id": .string(row.id(grant)), "revision": .string(row.revision(grant)),
                "currentTitle": .string(row.title), "currentStart": .string(EventSchedule.timestamp(row.schedule.start)),
                "currentEnd": .string(EventSchedule.timestamp(row.schedule.end)), "span": .string(future ? "future" : "this"),
                "currentTimeZone": .string(row.schedule.zone.identifier), "currentAllDay": .bool(row.schedule.allDay)]
    }
}

struct CalendarOperationsTests {
    let db = SyntheticCalendars()
    let range: [String: ComponentJSON] = ["start": .string("2026-03-07"), "end": .string("2026-03-10")]

    @Test func writeOnlyNeverEnumeratesOrReads() async throws {
        let db = SyntheticCalendars(.writeOnly)
        let engine = CalendarOperations(provider: db)
        let result = try await engine.execute(db.request("create", db.fixture.create))
        #expect(result == .object(["status": .string("submitted"), "readBack": .bool(false)]))
        await #expect(throws: AppleFailure.unauthorized) { try await engine.execute(db.request("list", range)) }
        #expect(db.state.withLock { $0.lists == 0 && $0.reads == 0 && $0.commits == [false] })
        let grant = db.grant
        db.state.withLock { $0.access = .authorized }
        await #expect(throws: AppleFailure.revoked) {
            try await engine.execute(db.request("create", db.fixture.create, resource: grant))
        }
    }

    @Test func occurrenceScopedCRUD() async throws {
        let engine = CalendarOperations(provider: db)
        var create = db.fixture.create
        create["frequency"] = .string("weekly")
        create["count"] = .number(4)
        create["alarmMinutes"] = .number(20)
        create["notes"] = .string("Private notes")
        let result = try await engine.execute(db.request("create", create))
        #expect(result == .object(["status": .string("verified"), "readBack": .bool(true)]))
        let first = try await engine.execute(db.request("list", range))
        let row = try #require(first["items"]?.arrayValue?.first)
        #expect(row["notes"] == nil && row["recurring"] == .bool(true) && row["writable"] == .bool(true))
        #expect(!String(describing: row).contains("private-id"))
        let detail = try await engine.execute(db.request("get", ["id": try #require(row["id"]), "start": try #require(row["start"])]))
        #expect(detail["notes"] == .string("Private notes") && detail["alarms"] == .array([.number(20)]))
        var patch = try db.preview(future: true)
        patch["title"] = .string("New title")
        patch["alarmMinutes"] = .number(-1)
        let changed = try await engine.execute(db.request("update", patch))
        #expect(changed["readBack"] == .bool(true))
        #expect(db.state.withLock { $0.rows.first?.alarms.isEmpty == true })
        await #expect(throws: AppleFailure.conflict) { try await engine.execute(db.request("update", patch)) }
        let removed = try await engine.execute(db.request("delete", db.preview()))
        #expect(removed["readBack"] == .bool(true))
        #expect(db.state.withLock { $0.rows.isEmpty && $0.commits == [false, true, false] })
    }

    @Test func filteringPagingAndBlankQuery() async throws {
        let engine = CalendarOperations(provider: db)
        let blank = try await engine.execute(db.request("list", ["start": .string(""), "end": .string("")]))
        #expect(blank == .object(["items": .array([])]))
        #expect(db.state.withLock { $0.reads == 0 && $0.lists == 0 })
        for name in ["Team 1", "Other", "Team 2"] {
            var create = db.fixture.create
            create["title"] = .string(name)
            _ = try await engine.execute(db.request("create", create))
        }
        var filter = range
        filter["query"] = .string("team")
        filter["limit"] = .number(1)
        let first = try await engine.execute(db.request("list", filter))
        #expect(first["next"] == .number(1))
        filter["offset"] = first["next"]
        let last = try await engine.execute(db.request("list", filter))
        #expect(last["items"]?.arrayValue?.first?["title"] == .string("Team 2"))
        #expect(last["next"] == nil)
    }

    @Test func stalePreviewAndUnmodifiableRecords() async throws {
        let engine = CalendarOperations(provider: db)
        _ = try await engine.execute(db.request("create", db.fixture.create))
        await #expect(throws: AppleFailure.unsupported) { try await engine.execute(db.request("delete", db.preview(future: true))) }
        var preview = try db.preview()
        preview["currentTitle"] = .string("Spoofed")
        await #expect(throws: AppleFailure.conflict) { try await engine.execute(db.request("delete", preview)) }
        let old = try db.preview()
        db.state.withLock { $0.rows[0].metadata = "externally changed" }
        await #expect(throws: AppleFailure.conflict) { try await engine.execute(db.request("delete", old)) }
        db.state.withLock { $0.rows[0].invitation = true }
        await #expect(throws: AppleFailure.unauthorized) { try await engine.execute(db.request("delete", db.preview())) }
        db.state.withLock { $0.rows[0].invitation = false; $0.rows[0].otherAlarms = true }
        await #expect(throws: AppleFailure.unauthorized) { try await engine.execute(db.request("delete", db.preview())) }
        #expect(db.state.withLock { $0.commits.count == 1 })
    }

    @Test func revokedSourceAndSameNameSubstitution() async throws {
        let engine = CalendarOperations(provider: db)
        let source = db.fixture.calendar
        db.state.withLock { $0.sources = [EventCalendar(sourceID: source.sourceID, calendarID: source.calendarID,
            source: source.source, title: source.title, writable: false)] }
        await #expect(throws: AppleFailure.unauthorized) { try await engine.execute(db.request("create", db.fixture.create)) }
        db.state.withLock { $0.sources = [EventCalendar(sourceID: "other", calendarID: "replacement",
            source: source.source, title: source.title, writable: true)] }
        await #expect(throws: AppleFailure.revoked) { try await engine.execute(db.request("list", range)) }
        db.state.withLock { $0.sources = [] }
        await #expect(throws: AppleFailure.revoked) { try await engine.execute(db.request("create", db.fixture.create)) }
        #expect(db.state.withLock { $0.commits.isEmpty && $0.reads == 0 })
    }

    @Test func unknownIsNeverRetried() async throws {
        for failure in ["revoked", "mismatch", "lease", "lostSource"] {
            let db = SyntheticCalendars()
            let engine = CalendarOperations(provider: db)
            db.state.withLock {
                $0.revokeOnCommit = failure == "revoked"
                $0.failReadBack = failure == "mismatch"
                $0.removeCalendarOnReadBack = failure == "lostSource"
            }
            let request = db.request("create", db.fixture.create, rejectAt: failure == "lease" ? 5 : nil)
            await #expect(throws: AppleFailure.unknown) { try await engine.execute(request) }
            #expect(db.state.withLock { $0.commits.count == 1 })
        }
    }

    @Test func rejectsBeforeCommit() async throws {
        let engine = CalendarOperations(provider: db)
        let request = db.request("create", db.fixture.create, rejectAt: 4)
        await #expect(throws: AppleFailure.revoked) { try await engine.execute(request) }
        let grant = db.fixture.calendar.reference(db.fixture.call("selectSource", [:]), actions: ["list"])
        await #expect(throws: AppleFailure.unauthorized) {
            try await engine.execute(db.request("create", db.fixture.create, resource: grant))
        }
        #expect(db.state.withLock { $0.commits.isEmpty })
    }
}
