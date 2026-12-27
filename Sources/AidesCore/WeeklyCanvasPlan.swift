import Foundation

/// Adjustable goals, never updates to the historical reading record.
/// A plan is not a capability. It must accompany a separately authorized,
/// immutable host canvas when preparing a new report.
public struct WeeklyCanvasPlan: Sendable, Equatable, Codable {
    public let weekday, saturday, sunday: Int
    public var total: Int { weekday * 5 + saturday + sunday }

    public init?(weekday: Int, saturday: Int, sunday: Int) {
        guard (10...60).contains(weekday), (10...120).contains(saturday),
              (10...120).contains(sunday), [weekday, saturday, sunday].allSatisfy({ $0.isMultiple(of: 5) })
        else { return nil }
        self.weekday = weekday
        self.saturday = saturday
        self.sunday = sunday
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let plan = try Self(weekday: values.decode(Int.self, forKey: .weekday),
                                  saturday: values.decode(Int.self, forKey: .saturday),
                                  sunday: values.decode(Int.self, forKey: .sunday)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                     debugDescription: "Invalid reading goals"))
        }
        self = plan
    }

    public init?(state: ComponentJSON) {
        guard let weekday = state["weekday"]?.intValue, let saturday = state["saturday"]?.intValue,
              let sunday = state["sunday"]?.intValue, let plan = Self(weekday: weekday, saturday: saturday, sunday: sunday),
              state == plan.state else { return nil }
        self = plan
    }

    public var state: ComponentJSON {
        .object(["weekday": .number(Double(weekday)), "saturday": .number(Double(saturday)),
                 "sunday": .number(Double(sunday)), "total": .number(Double(total))])
    }

    /// Round the weekday mean and Sunday to five-minute slots and allocate
    /// the remainder to Saturday to keep the weekly total where feasible.
    public static func suggested(weekdayMinutes: Int, saturday: Int, sunday: Int) -> Self? {
        guard (0...7200).contains(weekdayMinutes), (0...1440).contains(saturday),
              (0...1440).contains(sunday) else { return nil }
        func slot(_ minutes: Int) -> Int { max(10, min(120, ((minutes + 2) / 5) * 5)) }
        let daily = max(10, min(60, ((weekdayMinutes + 12) / 25) * 5))
        let sun = slot(sunday)
        let sat = slot(weekdayMinutes + saturday + sunday - 5 * daily - sun)
        return Self(weekday: daily, saturday: sat, sunday: sun)
    }

    /// Only three rounded goals enter the isolated runner. No file name,
    /// dates, activities, prose, other selections or model-authored code.
    public func document(chinese: Bool, capturedAt: Date) -> CanvasDocument {
        let title = chinese ? "下周预计用时" : "Next week’s reading time"
        let summary = chinese ? "按本周时长分配下周目标，以 5 分钟为单位。"
            : "Goals based on this week’s reading, in five-minute steps."
        let guidance = chinese ? "调整每天的目标，只更新未保存的预览。" :
            "Adjust your daily goals to update the unsaved preview only."
        let controls: [CanvasControl] = [
            .init(id: "weekday", kind: .slider, label: chinese ? "工作日每天" : "Each weekday",
                  min: 10, max: 60, step: 5),
            .init(id: "saturday", kind: .slider, label: chinese ? "周六" : "Saturday",
                  min: 10, max: 120, step: 5),
            .init(id: "sunday", kind: .slider, label: chinese ? "周日" : "Sunday",
                  min: 10, max: 120, step: 5)
        ]
        let work = CanvasWork(title: title, purpose: summary, summary: summary, interaction: guidance,
                              controls: controls, initialState: state, script: """
            if (event) {
                state[event.id] = event.value;
            } else {
                state.weekday = input.weekday;
                state.saturday = input.saturday;
                state.sunday = input.sunday;
            }
            state.total = state.weekday * 5 + state.saturday + state.sunday;
            return {state};
            """)
        let scope = chinese ? "从所选阅读记录计算的下周目标" : "Goals derived from the selected reading log"
        let input = ComponentJSON.object(["weekday": .number(Double(weekday)), "saturday": .number(Double(saturday)),
                                          "sunday": .number(Double(sunday))])
        return CanvasDocument(work: work, snapshot: .init(basis: .verified, scope: scope, capturedAt: capturedAt, input: input))
    }

    /// Shape check for the native controls. Live source authorization is
    /// always checked separately by the server, including on each event.
    public init?(document: CanvasDocument) {
        guard document.snapshot.basis == .verified, let plan = Self(state: document.work.initialState),
              [false, true].contains(where: {
                  document == plan.document(chinese: $0, capturedAt: document.snapshot.capturedAt)
              }) else { return nil }
        self = plan
    }
}
