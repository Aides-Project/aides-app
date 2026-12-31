import AidesCore
import Foundation

enum AgendaFilter: String, CaseIterable {
    case week, all, scheduled, overdue, undated

    var title: String {
        switch self {
        case .week: L10n.text("Week view")
        case .all: L10n.text("All tasks")
        case .scheduled: L10n.text("Scheduled")
        case .overdue: L10n.text("Overdue")
        case .undated: L10n.text("No deadline")
        }
    }
    var request: String { self == .week ? "all" : rawValue }
}

struct AgendaWeek {
    struct Entry: Identifiable {
        struct ID: Hashable {
            let page: String
            let record: Data
            let day: Date?
        }
        enum Content {
            case task(scheduled: String, deadline: String, overdue: Bool)
            case allDay
            case time(Date)
            case range(Date?, Date?)
        }

        let id: ID
        let originalTitle: String
        let content: Content
        let sort: Date?
        let completed: Bool

        // Keep only the fields admitted for display, not a provider row or a
        // rendered string that would need another read to change language.
        var title: String { originalTitle.isEmpty ? L10n.text("Untitled") : originalTitle }

        var detail: String {
            switch content {
            case let .task(scheduled, deadline, overdue):
                var lines = [String]()
                if completed { lines.append(L10n.text("Completed")) }
                if overdue { lines.append(L10n.text("Overdue")) }
                if !scheduled.isEmpty { lines.append(L10n.text("Planned for \(day(scheduled))")) }
                lines.append(deadline.isEmpty ? L10n.text("No deadline") : L10n.text("Deadline \(day(deadline))"))
                return lines.joined(separator: "\n")
            case .allDay: return L10n.text("All day")
            case let .time(instant): return time(instant)
            case let .range(start, end):
                let from = start.map(time) ?? "…"
                let until = end.map(time) ?? "…"
                return L10n.text("\(from) – \(until)", id: "agenda.range")
            }
        }

        private func day(_ text: String) -> String {
            // Only format a civil day. Preserve provider timestamps including
            // their exact time and zone rather than interpreting their prefix.
            guard let day = CivilDate.parse(text) else { return text }
            return day.formatted(.dateTime.year().month(.abbreviated).day().locale(L10n.locale))
        }

        private func time(_ date: Date) -> String {
            date.formatted(.dateTime.hour().minute().timeZone(.specificName(.short)).locale(L10n.locale))
        }
    }

    let days: [Date]
    let through: Date
    let filter: AgendaFilter

    init(start: Date, filter: AgendaFilter) {
        let calendar = CivilDate.calendar
        let first = calendar.startOfDay(for: start)
        let marks = (0...7).compactMap { calendar.date(byAdding: .day, value: $0, to: first) }
        days = Array(marks.prefix(7))
        through = marks.last ?? first
        self.filter = filter
    }

    func entries(_ row: ComponentJSON, from source: AgendaSource, now: Date = .now) throws -> [Entry] {
        let calendar = CivilDate.calendar
        let title = row.text("title")
        let record = Data(row.fieldID.utf8)
        func entry(_ day: Date?, sort: Date?, content: Entry.Content, completed: Bool = false) -> Entry {
            Entry(id: .init(page: source.id, record: record, day: day), originalTitle: title,
                  content: content, sort: sort, completed: completed)
        }
        func date(_ text: String) throws -> Date {
            guard let parsed = CivilDate.parse(text) else { throw ServerError.invalidResponse }
            return calendar.startOfDay(for: parsed)
        }
        if source.provider.isTask {
            // Keep a plan date separate from a deadline. In particular the
            // Google Tasks day must never become an instant at midnight.
            let scheduled = row.text("scheduled")
            let local = source.provider == .tasks
            let deadline = row.text(local ? "due" : "deadline")
            let completed = local ? row.text("status") == "done" : row.flag("completed")
            let plan = scheduled.isEmpty ? nil : try date(String(scheduled.prefix(10)))
            let due = deadline.isEmpty ? nil : try date(String(deadline.prefix(10)))
            let overdue = !completed && (local ? (due.map { $0 < calendar.startOfDay(for: now) } ?? false)
                                         : (row["overdue"]?.boolValue ?? (filter == .overdue && due != nil)))
            let dates = [plan, due].compactMap { $0 }
            let day = filter == .week ? dates.first(where: days.contains) : dates.first
            switch filter {
            case .week where day == nil, .scheduled where plan == nil, .overdue where !overdue, .undated where due != nil:
                return []
            default: break
            }
            let content = Entry.Content.task(scheduled: scheduled, deadline: deadline, overdue: overdue)
            return [entry(day, sort: day, content: content, completed: completed)]
        }

        if source.provider == .calendar {
            let day = try date(row.text("date"))
            let clock = row.text("time")
            if clock.isEmpty {
                return days.contains(day) ? [entry(day, sort: nil, content: .allDay)] : []
            }
            let parts = clock.split(separator: ":").compactMap { Int($0) }
            var zone = calendar
            if !row.text("timeZone").isEmpty {
                guard let value = TimeZone(identifier: row.text("timeZone")) else { throw ServerError.invalidResponse }
                zone.timeZone = value
            }
            var civil = calendar.dateComponents([.year, .month, .day], from: day)
            guard parts.count == 2 else { throw ServerError.invalidResponse }
            civil.hour = parts[0]
            civil.minute = parts[1]
            guard let instant = zone.date(from: civil), zone.date(instant, matchesComponents: civil) else {
                throw ServerError.invalidResponse
            }
            let key = calendar.startOfDay(for: instant)
            return days.contains(key) ? [entry(key, sort: instant, content: .time(instant))] : []
        }

        let allDay = row.flag("allDay")
        let first: Date
        let end: Date
        if allDay && source.provider != .applecalendar {
            first = try date(row.text("start"))
            end = try date(row.text("end"))
        } else {
            let start = try instant(row.text("start"))
            let stop = try instant(row.text("end"))
            if allDay {
                guard let zone = TimeZone(identifier: row.text("timeZone")) else { throw ServerError.invalidResponse }
                let schedule = try EventSchedule(start: start, end: stop, zone: zone, allDay: true)
                    .floating(in: calendar.timeZone)
                first = schedule.start
                end = schedule.end
            } else {
                first = start
                end = stop
            }
        }
        guard first < end else { throw ServerError.invalidResponse }
        return zip(days, days.dropFirst() + [through]).compactMap { day, next in
            guard first < next && end > day else { return nil }
            if allDay { return entry(day, sort: nil, content: .allDay) }
            return entry(day, sort: first, content: .range(first < day ? nil : first, end > next ? nil : end))
        }
    }

    private func instant(_ text: String) throws -> Date {
        guard let fraction = text.firstMatch(of: /\.([0-9]{1,9})/) else { return try EventSchedule.instant(text) }
        guard text.prefix(19).endIndex == fraction.range.lowerBound,
              let interval = Double("0." + fraction.1) else { throw ServerError.invalidResponse }
        var whole = text
        whole.removeSubrange(fraction.range)
        return try EventSchedule.instant(whole).addingTimeInterval(interval)
    }
}
