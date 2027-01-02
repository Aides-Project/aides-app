import AidesCore
import Foundation
import Synchronization

/// Only a validated, foreground widget read can return these host-owned
/// boundaries. They are not component fields, a receipt, or an instruction to
/// invoke an operation. The winner of cachedSync and the private cache sets them.
enum WidgetReadTiming {
    static let rssAge: TimeInterval = 3_600
    static let rssLifetime: TimeInterval = 86_400

    private final class Slot: Sendable {
        let value = Mutex<CJ?>(nil)
    }
    @TaskLocal private static var current: Slot?

    static func today(ending: Int) {
        current?.value.withLock { $0 = .object(["staleAt": .int(ending)]) }
    }

    static func rss(stored: Date) {
        current?.value.withLock {
            $0 = .object(["staleAt": .number(stored.timeIntervalSince1970 + rssAge),
                          "unavailableAt": .number(stored.timeIntervalSince1970 + rssLifetime)])
        }
    }

    static func project(_ read: () async throws -> CJ) async rethrows -> CJ {
        let slot = Slot()
        let result = try await $current.withValue(slot) { try await read() }
        guard let timing = slot.value.withLock({ $0 }), result["status"] == .string("ok"),
              result["data"] != nil, var fields = result.objectValue else { return result }
        fields["widgetTiming"] = timing
        return .object(fields)
    }
}
