import AidesCore
import Foundation

extension VerifiedWeeklyReading {
    var readingPlan: WeeklyCanvasPlan? {
        guard !minutes.contains(nil), let saturday = minutes[5], let sunday = minutes[6] else { return nil }
        return .suggested(weekdayMinutes: total - saturday - sunday, saturday: saturday, sunday: sunday)
    }
}
