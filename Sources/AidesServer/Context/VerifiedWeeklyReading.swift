import AidesCore
import Foundation

extension VerifiedReplyTable {
    var weeklyReading: VerifiedWeeklyReading? { VerifiedWeeklyReading(self) }
    func weeklySummary(chinese: Bool) -> String? { weeklyReading?.summary(chinese: chinese) }
    func weeklyReport(chinese: Bool) -> Data? { weeklyReading?.report(chinese: chinese) }
}

/// A single calendar week. Civil dates are labels in the source, never instants
/// to shift into the current host's or a paired reader's local time zone.
struct VerifiedWeeklyReading: Sendable {
    let dates: [String]
    let minutes: [Int?]
    private let activities: [String]?
    var total: Int { minutes.compactMap { $0 }.reduce(0, +) }
    var weekend: Int? {
        guard let saturday = minutes[5], let sunday = minutes[6] else { return nil }
        return saturday + sunday
    }
    var mean: String? {
        guard !minutes.contains(nil) else { return nil }
        return Self.rounded(Double(total) / 7)
    }
    var standardDeviation: String? {
        guard !minutes.contains(nil) else { return nil }
        let average = Double(total) / 7
        let squares = minutes.compactMap { $0 }.reduce(0.0) { sum, value in
            let delta = Double(value) - average
            return sum + delta * delta
        }
        return Self.rounded((squares / 7).squareRoot())
    }

    fileprivate init?(_ table: VerifiedReplyTable) {
        let fields = table.columns.map { $0.lowercased().trimmingCharacters(in: .whitespaces) }
        let day = fields.indices.filter { ["date", "day", "日期"].contains(fields[$0]) }
        let duration = fields.indices.filter { ["minutes", "分钟"].contains(fields[$0]) }
        let activity = fields.indices.filter { ["activity", "活动"].contains(fields[$0]) }
        guard day.count == 1, duration.count == 1, activity.count <= 1,
              fields.count == 2 + activity.count, (1...7).contains(table.rows.count) else { return nil }

        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = calendar
        format.timeZone = calendar.timeZone
        format.dateFormat = "yyyy-MM-dd"
        format.isLenient = false
        guard let first = format.date(from: table.rows[0][day[0]]),
              let monday = calendar.dateInterval(of: .weekOfYear, for: first)?.start else { return nil }
        let dates = (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: monday) }
            .map { format.string(from: $0) }
        guard dates.count == 7, dates.allSatisfy({ $0.utf8.count == 10 }) else { return nil }
        var seen = Set<Int>()
        var minutes = [Int?](repeating: nil, count: 7)
        var names = [String](repeating: "", count: 7)
        for row in table.rows {
            guard let index = dates.firstIndex(of: row[day[0]]), seen.insert(index).inserted else { return nil }
            if let column = activity.first { names[index] = row[column] }
            let cell = row[duration[0]]
            if cell.isEmpty { continue }
            // Storage numbers arrive as Double strings (e.g. "35.0"). Do not
            // round fractional minutes or accept underflow as a recorded zero.
            guard cell.wholeMatch(of: #/[0-9]{1,4}(?:\.0+)?/#) != nil,
                  let value = Int(cell.prefix(while: { $0 != "." })), value <= 1440 else { return nil }
            minutes[index] = value
        }
        guard minutes.contains(where: { $0 != nil }) else { return nil }
        self.dates = dates
        self.minutes = minutes
        self.activities = activity.isEmpty ? nil : names
    }

    private static func rounded(_ value: Double) -> String {
        let hundredths = Int((value * 100).rounded())
        let fraction = hundredths % 100
        guard fraction > 0 else { return String(hundredths / 100) }
        let tail = fraction.isMultiple(of: 10) ? String(fraction / 10) : String(format: "%02d", fraction)
        return "\(hundredths / 100).\(tail)"
    }

    fileprivate func summary(chinese: Bool) -> String {
        guard let mean, let weekend else {
            let absent = dates.indices.filter { minutes[$0] == nil }.map { dates[$0] }
            let count = 7 - absent.count
            return chinese
                ? "已记录 \(count) 天，小计 \(total) 分钟。缺少 \(absent.joined(separator: "、")) 的时长，未计算全周日均。"
                : "\(count) of 7 days recorded, subtotal \(total) minutes. No weekly average. Missing duration for \(absent.joined(separator: ", "))."
        }
        return chinese
            ? "这周共阅读 \(total) 分钟，日均 \(mean) 分钟。工作日合计 \(total - weekend) 分钟，周末合计 \(weekend) 分钟。"
            : "You read for \(total) minutes this week, averaging \(mean) minutes per day. Weekdays accounted for \(total - weekend) minutes and the weekend for \(weekend) minutes."
    }

    fileprivate func report(chinese: Bool) -> Data? {
        var lines = [chinese ? "# 阅读周报" : "# Weekly reading report", "",
                     "\(dates[0]) – \(dates[6])", "", summary(chinese: chinese), ""]
        if let standardDeviation {
            lines.append(chinese ? "每日时长的总体标准差为 \(standardDeviation) 分钟。" :
                         "Population standard deviation of daily reading time was \(standardDeviation) minutes.")
            lines.append("")
        }
        let heading = chinese ? "| 日期 |" : "| Date |"
        let activity = activities == nil ? "" : (chinese ? " 活动 |" : " Activity |")
        lines.append(heading + activity + (chinese ? " 分钟 |" : " Minutes |"))
        lines.append(activities == nil ? "| --- | ---: |" : "| --- | --- | ---: |")
        for index in dates.indices {
            let amount = minutes[index].map(String.init) ?? (chinese ? "缺失" : "Missing")
            let name = activities.map { " \(Self.literal($0[index])) |" } ?? ""
            lines.append("| \(dates[index]) |\(name) \(amount) |")
        }
        let bytes = Data((lines.joined(separator: "\n") + "\n").utf8)
        return ArtifactFormat.markdown.accepts(bytes) ? bytes : nil
    }

    // A cell can contain links, image references or HTML. Encode punctuation
    // as literal text, including pipes and backslashes, before writing Markdown.
    private static func literal(_ value: String) -> String {
        var output = ""
        for scalar in value.unicodeScalars {
            if (scalar.isASCII && !CharacterSet.alphanumerics.contains(scalar) && scalar != " ") ||
                CharacterSet.newlines.contains(scalar) {
                output += "&#\(scalar.value);"
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }
}
