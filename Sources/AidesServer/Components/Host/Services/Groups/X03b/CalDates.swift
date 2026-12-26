import Foundation

/// DATE stays a civil date. A floating time has no authoritative instant
/// without the collection timezone, so it cannot be used for a timed edit.
struct CalStamp: Sendable {
    let date: Date
    let day: Bool
    let zone: TimeZone
    static let utc = TimeZone(secondsFromGMT:0)!

    var calendar: Calendar {
        var cal = Calendar(identifier:.gregorian)
        cal.timeZone = zone
        cal.firstWeekday = 2
        cal.minimumDaysInFirstWeek = 4
        return cal
    }

    static func basic(_ date: Date, _ zone: TimeZone = utc, day: Bool = false) -> String {
        var cal = Calendar(identifier:.gregorian)
        cal.timeZone = zone
        let c = cal.dateComponents([.year,.month,.day,.hour,.minute,.second],from:date)
        let civil = String(format:"%04d%02d%02d",c.year!,c.month!,c.day!)
        return day ? civil : civil + String(format:"T%02d%02d%02d",c.hour!,c.minute!,c.second!)
    }
    static func universal(_ date: Date) -> String { basic(date) + "Z" }
    func value(_ at: Date, as field: CalLine) -> String {
        Self.basic(at,zone,day:day) + (field.value.hasSuffix("Z") ? "Z" : "")
    }
    func display(_ at: Date) -> String {
        let format = ISO8601DateFormatter()
        format.timeZone = zone
        format.formatOptions = day ? [.withFullDate] : [.withInternetDateTime]
        return format.string(from:at)
    }

    fileprivate init(_ date: Date, like source: CalStamp) {
        self.date = date
        day = source.day
        zone = source.zone
    }

    init(_ line: CalLine) throws {
        let day = line.params["VALUE"]?.uppercased() == "DATE"
        let id = line.params["TZID"]?.trimmingCharacters(in:CharacterSet(charactersIn:"\""))
        let zone: TimeZone
        let invalid = ComponentAdapterError.invalid
        guard day || (line.params["VALUE"] ?? "DATE-TIME").uppercased() == "DATE-TIME" else { throw invalid }
        if day || line.value.hasSuffix("Z") {
            guard id == nil else { throw invalid }
            zone = Self.utc
        } else {
            guard let id, let local = TimeZone(identifier:id) else { throw invalid }
            zone = local
        }
        let format = DateFormatter()
        format.locale = Locale(identifier:"en_US_POSIX")
        format.calendar = Calendar(identifier:.gregorian)
        // Validate the civil fields independently. DateFormatter in a local
        // zone selects the *last* instant of a repeated hour.
        format.timeZone = Self.utc
        format.dateFormat = day ? "yyyyMMdd" : "yyyyMMdd'T'HHmmss" + (id == nil ? "'Z'" : "")
        guard let date = format.date(from:line.value), format.string(from:date) == line.value else { throw invalid }
        self.day = day
        self.zone = zone
        guard id != nil else {
            self.date = date
            return
        }
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = Self.utc
        let fields = calendar.dateComponents([.year,.month,.day,.hour,.minute,.second],from:date)
        calendar.timeZone = zone
        // RFC 5545 §3.3.5: resolve folds to the first occurrence and
        // gaps using the pre-transition offset, preserving smaller units.
        guard let instant = calendar.date(from:fields) else { throw invalid }
        self.date = instant
    }
}

private struct CalDuration: Sendable {
    let days: Int
    let seconds: TimeInterval

    init(seconds: TimeInterval) {
        days = 0
        self.seconds = seconds
    }

    init(_ text: String, day: Bool) throws {
        let invalid = ComponentAdapterError.invalid
        if let weeks = text.wholeMatch(of:/P([0-9]{1,2})W/) {
            days = (Int(weeks.1) ?? 0) * 7
            seconds = 0
        } else {
            guard let m = text.wholeMatch(of:/P(?:([0-9]{1,3})D)?(?:T(?:([0-9]{1,4})H)?(?:([0-9]{1,6})M)?(?:([0-9]{1,8})S)?)?/),
                  !text.hasSuffix("T"), !day || !text.contains("T") else { throw invalid }
            days = Int(m.1 ?? "0") ?? 0
            seconds = Double((Int(m.2 ?? "0") ?? 0) * 3600 + (Int(m.3 ?? "0") ?? 0) * 60 + (Int(m.4 ?? "0") ?? 0))
        }
        guard days > 0 || seconds > 0 else { throw invalid }
    }

    // RFC 5545 §§3.3.6, 3.8.5.3: add nominal days at each occurrence,
    // then add the elapsed clock units. DTEND always gives exact seconds.
    func finish(from date: Date, calendar: Calendar) throws -> Date {
        if days == 0 { return date.addingTimeInterval(seconds) }
        guard let next = calendar.date(byAdding:.day,value:days,to:date) else { throw ComponentAdapterError.invalid }
        return next.addingTimeInterval(seconds)
    }

    // Keep starts whose longer local day overlaps the query. Two days
    // bound the possible difference between the two UTC offsets.
    var lookback: TimeInterval { seconds + (days == 0 ? 0 : Double(days + 2) * 86400) }
}

struct CalSpan: Sendable {
    let start, end: CalStamp
    let explicitEnd: Bool
    fileprivate let duration: CalDuration

    init(_ event: CalEvent) throws {
        let start = try CalStamp(event.required("DTSTART"))
        self.start = start
        explicitEnd = event["DTEND"] != nil
        if let finish = event["DTEND"] {
            end = try CalStamp(finish)
            duration = CalDuration(seconds:end.date.timeIntervalSince(start.date))
        } else {
            duration = try event["DURATION"].map { try CalDuration($0.value,day:start.day) }
                ?? CalDuration(seconds:start.day ? 86400 : 0)
            // Avoid serializing the computed instant through an ambiguous
            // local clock reading, e.g. PT1H ending on a second 01:30.
            end = try CalStamp(duration.finish(from:start.date,calendar:start.calendar),like:start)
        }
        let elapsed = end.date.timeIntervalSince(start.date)
        guard start.day == end.day, elapsed >= 0, (!start.day || elapsed > 0), elapsed <= 367 * 86400
        else { throw ComponentAdapterError.invalid }
    }
}

struct CalOccurrence: Sendable {
    let index: Int
    let original: Date
    let span: CalSpan
    let from: Date
    let until: Date
    var start: String { span.start.display(from) }
    var end: String { span.end.display(until) }
    var zone: String { span.start.day ? "DATE" : span.start.zone.identifier }
}

extension CalDocument {
    func occurrences(in window: GoogleInterval) throws -> [CalOccurrence] {
        let base = events[master]
        if base.cancelled { return [] }
        let span = try CalSpan(base)
        var dates: Set<Date> = [span.start.date], replaced = Set<Date>()
        var items = [CalOccurrence]()
        func append(_ index: Int, at original: Date, span: CalSpan, from: Date) throws {
            let until = try span.duration.finish(from:from,calendar:span.start.calendar)
            if from < window.until && (until > window.from || (until == from && from >= window.from)) {
                items.append(CalOccurrence(index:index,original:original,span:span,from:from,until:until))
            }
        }
        if let line = base["RRULE"] {
            let rule = try CalRule.parse(line.value,start:span.start)
            let lower = window.from.addingTimeInterval(-span.duration.lookback)
            guard span.start.date.distance(to:window.until) < 150 * 366 * 86400 else { throw ComponentAdapterError.limit }
            // Foundation counts only dates inside the requested range. For
            // COUNT rules evaluate from DTSTART so a later page cannot
            // resurrect an exhausted series.
            let counted = line.value.uppercased().contains("COUNT=")
            let begin = counted ? min(span.start.date, lower) : lower
            for date in rule.recurrences(of:span.start.date,in:begin..<window.until) {
                guard dates.count < 512 else { throw ComponentAdapterError.limit }
                if date >= lower { dates.insert(date) }
            }
        }
        for key in ["RDATE","EXDATE"] {
            for field in base.all(key) {
                let values = field.value.split(separator:",",omittingEmptySubsequences:false)
                guard values.count <= 512 else { throw ComponentAdapterError.limit }
                for value in values {
                    let stamp = try CalStamp(field.replacing(String(value)))
                    guard stamp.day == span.start.day else { throw ComponentAdapterError.invalid }
                    if key == "RDATE" { dates.insert(stamp.date) }
                    else { dates.remove(stamp.date) }
                }
            }
        }
        for i in events.indices where i != master {
            let event = events[i]
            let stamp = try CalStamp(event.required("RECURRENCE-ID"))
            guard stamp.day == span.start.day, replaced.insert(stamp.date).inserted else { throw ComponentAdapterError.invalid }
            dates.remove(stamp.date)
            if event.cancelled { continue }
            let override = try CalSpan(event)
            try append(i,at:stamp.date,span:override,from:override.start.date)
        }
        for date in dates { try append(master,at:date,span:span,from:date) }
        return items.sorted { $0.from < $1.from }
    }
}

private enum CalRule {
    static func parse(_ text: String, start: CalStamp) throws -> Calendar.RecurrenceRule {
        let invalid = ComponentAdapterError.invalid
        guard text.utf8.count <= 1024 else { throw invalid }
        var fields = [String:String]()
        for part in text.uppercased().split(separator:";",omittingEmptySubsequences:false) {
            let pair = part.split(separator:"=")
            guard pair.count == 2, fields.updateValue(String(pair[1]),forKey:String(pair[0])) == nil else { throw invalid }
        }
        let days: [String:Locale.Weekday] = ["MO":.monday,"TU":.tuesday,"WE":.wednesday,"TH":.thursday,
                                         "FR":.friday,"SA":.saturday,"SU":.sunday]
        let frequencies: [String:Calendar.RecurrenceRule.Frequency] =
            ["DAILY":.daily,"WEEKLY":.weekly,"MONTHLY":.monthly,"YEARLY":.yearly]
        guard let freq = frequencies[fields.removeValue(forKey:"FREQ") ?? ""],
              let interval = Int(fields.removeValue(forKey:"INTERVAL") ?? "1"), (1...366).contains(interval)
        else { throw invalid }
        var calendar = start.calendar
        if let wk = fields.removeValue(forKey:"WKST") {
            guard let index = ["SU","MO","TU","WE","TH","FR","SA"].firstIndex(of:wk) else { throw invalid }
            calendar.firstWeekday = index + 1
        }
        var end = Calendar.RecurrenceRule.End.never
        if let count = fields.removeValue(forKey:"COUNT") {
            guard let n = Int(count), (1...100000).contains(n) else { throw invalid }
            end = .afterOccurrences(n)
        } else if let value = fields.removeValue(forKey:"UNTIL") {
            let stop = try CalStamp(CalLine((start.day ? "UNTIL;VALUE=DATE:" : "UNTIL:") + value))
            guard start.day == stop.day, stop.date >= start.date else { throw invalid }
            end = .afterDate(stop.date)
        }
        var rule = Calendar.RecurrenceRule(calendar:calendar,frequency:freq,interval:interval,end:end,
                                           matchingPolicy:.strict,repeatedTimePolicy:.first)
        func numbers(_ key: String, _ range: ClosedRange<Int>) throws -> [Int] {
            guard let list = fields.removeValue(forKey:key) else { return [] }
            return try list.split(separator:",",omittingEmptySubsequences:false).map {
                guard let n = Int($0), range.contains(n), n != 0 else { throw invalid }
                return n
            }
        }
        rule.months = try numbers("BYMONTH",1...12).map { .init($0) }
        rule.daysOfTheMonth = try numbers("BYMONTHDAY",-31...31)
        rule.setPositions = try numbers("BYSETPOS",-366...366)
        if let list = fields.removeValue(forKey:"BYDAY") {
            rule.weekdays = try list.split(separator:",",omittingEmptySubsequences:false).map {
                guard let day = days[String($0.suffix(2))] else { throw invalid }
                if $0.count == 2 { return .every(day) }
                guard freq == .monthly || freq == .yearly, let n = Int($0.dropLast(2)), n != 0,
                      (-53...53).contains(n) else { throw invalid }
                return .nth(n,day)
            }
        }
        guard fields.isEmpty, freq != .weekly || rule.daysOfTheMonth.isEmpty,
              rule.setPositions.isEmpty || !rule.weekdays.isEmpty || !rule.daysOfTheMonth.isEmpty
        else { throw invalid }
        return rule
    }
}
