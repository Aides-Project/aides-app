import AidesCore
import EventKit
import Foundation

extension AppleRemindersAdapter {
    convenience init() {
        self.init(store: EventKitReminders(), picker: ReminderListPicker())
    }
}

/// EventKit values stay inside the store operation that fetched them. Only
/// value snapshots cross executors; no EKObject is reused after a user wait.
private actor EventKitReminders: SystemReminderStore {
    private struct Fetch {
        let store: EKEventStore
        let token: Any
        let continuation: CheckedContinuation<[SystemReminderRecord], any Error>
    }
    private var pending = [UUID: Fetch]()

    func access() -> AppleAccess {
        guard ApplePrivacy.permits(profile: "apple.reminders") else { return .unavailable }
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess: return .authorized
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied, .writeOnly: return .denied
        @unknown default: return .unavailable
        }
    }

    func authorize() async throws {
        try Task.checkCancellation()
        guard access() == .notDetermined else { throw AppleFailure.unauthorized }
        let store = EKEventStore()
        do {
            guard try await store.requestFullAccessToReminders(), access() == .authorized else {
                throw AppleFailure.unauthorized
            }
        } catch { throw AppleFailure.unauthorized }
    }

    private func requireAccess() throws {
        try Task.checkCancellation()
        guard access() == .authorized else { throw AppleFailure.revoked }
    }

    private nonisolated static func info(_ calendar: EKCalendar?) -> SystemReminderList? {
        guard let calendar, let source = calendar.source,
              !source.sourceIdentifier.isEmpty, !calendar.calendarIdentifier.isEmpty else { return nil }
        return .init(sourceID: source.sourceIdentifier, listID: calendar.calendarIdentifier,
                     source: source.title, title: calendar.title, writable: calendar.allowsContentModifications)
    }

    func lists() throws -> [SystemReminderList] {
        try requireAccess()
        let store = EKEventStore()
        return withExtendedLifetime(store) {
            store.calendars(for: .reminder).compactMap(Self.info)
        }
    }

    private func calendar(_ list: SystemReminderList, in store: EKEventStore) throws -> EKCalendar {
        guard list.writable, let calendar = store.calendar(withIdentifier: list.listID),
              calendar.allowedEntityTypes.contains(.reminder), Self.info(calendar) == list else {
            throw AppleFailure.revoked
        }
        return calendar
    }

    func fetch(in list: SystemReminderList, matching input: SystemReminderInput) async throws -> [SystemReminderRecord] {
        try requireAccess()
        let store = EKEventStore()
        let calendar = try self.calendar(list, in: store)
        let predicate: NSPredicate
        switch input.call.operation == "list" ? input.status : "all" {
        case "pending":
            predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: [calendar])
        case "done":
            predicate = store.predicateForCompletedReminders(withCompletionDateStarting: nil, ending: nil, calendars: [calendar])
        default:
            predicate = store.predicateForReminders(in: [calendar])
        }
        let id = UUID()
        let rows = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let token = store.fetchReminders(matching: predicate) { @Sendable items in
                    // An unexpected calendar, even with the same title, invalidates the whole response.
                    guard let items, items.allSatisfy({ Self.info($0.calendar) == list }) else {
                        Task { await self.finish(id, nil) }
                        return
                    }
                    // EventKit has no reminder predicate for scoped opaque IDs.
                    // Only inspect the matching record's schedule and title.
                    let rows = items.compactMap { item -> SystemReminderRecord? in
                        if input.call.operation != "list" &&
                            list.handle(input.call, item.calendarItemIdentifier) != input.id { return nil }
                        return SystemReminderRecord(event: item)
                    }
                    Task { await self.finish(id, rows) }
                }
                pending[id] = Fetch(store: store, token: token, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
        try requireAccess()
        return rows
    }

    private func finish(_ id: UUID, _ rows: [SystemReminderRecord]?) {
        guard let request = pending.removeValue(forKey: id) else { return }
        if let rows { request.continuation.resume(returning: rows) }
        else { request.continuation.resume(throwing: AppleFailure.unavailable) }
    }

    private func cancel(_ id: UUID) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.store.cancelFetchRequest(request.token)
        request.continuation.resume(throwing: AppleFailure.cancelled)
    }

    func commit(_ change: SystemReminderChange, in list: SystemReminderList) throws -> String {
        try requireAccess()
        let store = EKEventStore()
        defer { withExtendedLifetime(store) {} }
        let calendar = try calendar(list, in: store)
        let item: EKReminder
        if let prior = change.before {
            guard let current = store.calendarItem(withIdentifier: prior.nativeID) as? EKReminder,
                  Self.info(current.calendar) == list, SystemReminderRecord(event: current) == prior
            else { throw AppleFailure.conflict }
            item = current
        } else {
            item = EKReminder(eventStore: store)
            item.calendar = calendar
        }
        if let after = change.after {
            if change.operation == "complete" || change.operation == "reopen" {
                item.isCompleted = after.completed
            } else {
                try after.values.apply(to: item, replacing: change.before?.values)
            }
        }
        try requireAccess()
        guard Self.info(item.calendar) == list else { throw AppleFailure.revoked }
        do {
            if let prior = change.before, change.after == nil {
                try store.remove(item, commit: true)
                return prior.nativeID
            }
            try store.save(item, commit: true)
            return item.calendarItemIdentifier
        } catch {
            // EventKit does not expose a transaction receipt that would allow
            // a safe automatic retry following an interrupted commit.
            throw AppleFailure.unknown
        }
    }

    func readBack(_ nativeID: String, in list: SystemReminderList) throws -> SystemReminderRecord? {
        try requireAccess()
        let store = EKEventStore()
        defer { withExtendedLifetime(store) {} }
        _ = try calendar(list, in: store)
        guard let item = store.calendarItem(withIdentifier: nativeID) else {
            try requireAccess()
            return nil
        }
        guard let reminder = item as? EKReminder, Self.info(item.calendar) == list else { throw AppleFailure.conflict }
        return SystemReminderRecord(event: reminder)
    }
}

extension SystemReminderDue {
    init(event date: DateComponents?) {
        self.init()
        guard let date, let year = date.year, let month = date.month, let day = date.day else { return }
        self.date = String(format: "%04d-%02d-%02d", year, month, day)
        if let hour = date.hour {
            time = String(format: "%02d:%02d", hour, date.minute ?? 0)
            if let tz = date.timeZone { zone = tz == .gmt ? "UTC" : tz.identifier }
        }
    }
}

extension SystemReminderRecord {
    fileprivate init(event reminder: EKReminder) {
        let due = SystemReminderDue(event: reminder.dueDateComponents)
        var values = SystemReminderValues(title: reminder.title ?? "", priority: reminder.priority, due: due)
        let complexAlarms = values.readAlarms(reminder.alarms ?? [])
        let complexRules = values.readRules(reminder.recurrenceRules ?? [])
        let distinctStart = reminder.startDateComponents.map { SystemReminderDue(event: $0) != due } ?? false
        let complexDate = (reminder.dueDateComponents?.second ?? 0) != 0 || (!due.time.isEmpty && due.zone.isEmpty)
        let unsupportedSchedule = values.minutesBefore >= 0 && due.time.isEmpty ||
            values.frequency != "none" && (due.date.isEmpty || values.alarm != nil)
        self.init(nativeID: reminder.calendarItemIdentifier, values: values, completed: reminder.isCompleted,
                  modified: reminder.lastModifiedDate,
                  complex: complexAlarms || complexRules || distinctStart || complexDate || unsupportedSchedule)
    }
}

extension SystemReminderValues {
    /// Return true for schedules we can display but must not flatten on an edit.
    mutating func readAlarms(_ alarms: [EKAlarm]) -> Bool {
        guard let first = alarms.first else { return false }
        guard alarms.count == 1, first.structuredLocation == nil, first.type == .display else { return true }
        if let instant = first.absoluteDate {
            alarm = instant
        } else if let minutes = Int(exactly: -first.relativeOffset / 60), (0...525_600).contains(minutes) {
            minutesBefore = minutes
        } else { return true }
        return false
    }

    mutating func readRules(_ rules: [EKRecurrenceRule]) -> Bool {
        guard let rule = rules.first else { return false }
        switch rule.frequency {
        case .daily: frequency = "daily"
        case .weekly: frequency = "weekly"
        case .monthly: frequency = "monthly"
        case .yearly: frequency = "yearly"
        @unknown default: return true
        }
        interval = rule.interval
        return rules.count != 1 || rule.recurrenceEnd != nil || !(1...365).contains(interval) ||
            rule.daysOfTheWeek?.isEmpty == false || rule.daysOfTheMonth?.isEmpty == false ||
            rule.daysOfTheYear?.isEmpty == false || rule.weeksOfTheYear?.isEmpty == false ||
            rule.monthsOfTheYear?.isEmpty == false || rule.setPositions?.isEmpty == false
    }

    func makeRules() throws -> [EKRecurrenceRule]? {
        let kind: EKRecurrenceFrequency
        switch frequency {
        case "none": return nil
        case "daily": kind = .daily
        case "weekly": kind = .weekly
        case "monthly": kind = .monthly
        case "yearly": kind = .yearly
        default: throw AppleFailure.invalid
        }
        guard (1...365).contains(interval) else { throw AppleFailure.invalid }
        return [EKRecurrenceRule(recurrenceWith: kind, interval: interval, end: nil)]
    }

    func makeAlarms() -> [EKAlarm]? {
        if let alarm { return [EKAlarm(absoluteDate: alarm)] }
        if minutesBefore >= 0 { return [EKAlarm(relativeOffset: -Double(minutesBefore) * 60)] }
        return nil
    }

    fileprivate func apply(to item: EKReminder, replacing old: SystemReminderValues?) throws {
        if title != old?.title { item.title = title }
        if priority != old?.priority { item.priority = priority }
        if due != old?.due {
            let date = try due.components()
            // A relative alarm is measured from the start. A distinct existing
            // start date is classified as complex and never implicitly replaced.
            item.startDateComponents = date
            item.dueDateComponents = date
        } else if item.startDateComponents == nil &&
                    (minutesBefore >= 0 && minutesBefore != old?.minutesBefore ||
                     frequency != "none" && frequency != old?.frequency) {
            item.startDateComponents = try due.components()
        }
        if frequency != old?.frequency || interval != old?.interval {
            item.recurrenceRules = try makeRules()
        }
        if alarm != old?.alarm || minutesBefore != old?.minutesBefore {
            item.alarms = makeAlarms()
        }
    }
}
