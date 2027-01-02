import AidesCore
import SwiftUI

/// Absolute display boundaries of the returned snapshot. They never start a
/// request, replace the binding or invalidate another card.
struct WidgetCacheTiming: Equatable {
    enum Age { case current, stale, unavailable }
    let stale: Date
    let unavailable: Date?

    init?(_ response: ComponentJSON) {
        guard let fields = response["widgetTiming"],
              case .number(let date) = fields["staleAt"], (0..<Date.distantFuture.timeIntervalSince1970).contains(date) else { return nil }
        stale = Date(timeIntervalSince1970: date)
        if case .number(let end) = fields["unavailableAt"], (date..<Date.distantFuture.timeIntervalSince1970).contains(end) {
            unavailable = Date(timeIntervalSince1970: end)
        } else { unavailable = nil }
    }

    var boundaries: [Date] { [stale, unavailable].compactMap { $0 } }

    func age(at date: Date) -> Age {
        if let unavailable, date >= unavailable { return .unavailable }
        return date >= stale ? .stale : .current
    }

    func mail(_ data: ComponentJSON?, at date: Date) -> ComponentJSON? {
        guard let data, age(at: date) != .current else { return data }
        return data.updating("stale", .bool(true))
    }
}

/// A finite schedule, at most two transitions. On restore the comparison
/// also uses the real wall clock, so a sleeping Mac never extends the lease.
struct WidgetCacheDisplay<Content: View>: View {
    let timing: WidgetCacheTiming?
    @ViewBuilder let content: (Date) -> Content
    @ViewState private var clock = Date.distantPast
    @ViewState private var adjusted = Date.distantPast

    var body: some View {
        content(max(clock, .now))
            .task(id: (timing?.boundaries ?? []) + [adjusted]) {
                guard let timing else { return }
                for date in timing.boundaries {
                    let delay = date.timeIntervalSinceNow
                    if delay > 0 {
                        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    }
                    guard !Task.isCancelled else { return }
                    clock = max(clock, date)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
                adjusted = .now
                clock = adjusted
            }
    }
}
