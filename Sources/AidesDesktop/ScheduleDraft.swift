import AidesCore
import SwiftUI

/// The picker holds a civil hour and minute on a fixed UTC day. Changing
/// the rule zone never normalizes a missing hour or shifts the clock face.
struct ScheduleDraft {
    static let clock = AutomationDraftClock(zone: .gmt)
    private(set) var zoneID: String?
    private(set) var sourceRevision: Int?
    var failed = false
    var time: Date
    var hhmm: String { Self.clock.wallTime(time) }
    var ready: Bool { zoneID.flatMap(TimeZone.init(identifier:)) != nil && !failed }
    var fromProfile: Bool { sourceRevision != nil }

    init(now: Date = .now, device: TimeZone = .current) {
        time = Date(timeIntervalSinceReferenceDate: 0)
        setTime(AutomationDraftClock(zone: device).wallTime(now))
    }

    mutating func setTime(_ value: String) {
        let parts = value.split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0...23).contains(hour), (0...59).contains(minute) else { return }
        time = Date(timeIntervalSinceReferenceDate: Double(3600 * hour + 60 * minute))
    }

    mutating func select(_ id: String) {
        failed = TimeZone(identifier: id) == nil
        sourceRevision = nil
        zoneID = id
    }

    mutating func initialize(_ setting: AboutMeValue, device: TimeZone) {
        guard zoneID == nil else { return }
        if let id = setting.value {
            guard AboutMeField.validZone(id) else { failed = true; return }
            select(id)
            sourceRevision = setting.revision
        } else { select(device.identifier) }
    }

    func preview(weekday: Int, after now: Date = .now) -> Date? {
        guard let zoneID, let zone = TimeZone(identifier: zoneID), ready else { return nil }
        return ScheduleWallTime.next(hhmm, weekday: weekday == 0 ? nil : weekday, zone: zone, after: now)
    }
}

extension AutomationDraftClock {
    /// Build only the active trigger's time fields. A record without its own
    /// time uses the opening device's clock, even after editing a schedule.
    func ruleFields(trigger: String, recordTime: Date, schedule: ScheduleDraft,
                    weekday: Int) -> [String: ComponentJSON]? {
        guard trigger == "schedule" else {
            var fields: [String: ComponentJSON] = ["timeZone": .string(zone.identifier)]
            if trigger == "record" { fields["time"] = .string(wallTime(recordTime)) }
            return fields
        }
        guard schedule.ready, let id = schedule.zoneID else { return nil }
        var fields: [String: ComponentJSON] = ["timeZone": .string(id), "schedule": .string(schedule.hhmm)]
        if let revision = schedule.sourceRevision { fields["scheduleZoneRevision"] = .number(Double(revision)) }
        if weekday > 0 { fields["weekday"] = .number(Double(weekday)) }
        return fields
    }
}

struct ScheduleEditorClock: View {
    let workspace: Workspace
    let device: TimeZone
    @Binding var draft: ScheduleDraft
    @ViewState private var changing = false
    @ViewState private var generation = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if draft.failed {
                Text(ccText("Check the time zone before authorizing this schedule.", "授权前请重新核对这条任务的时区。"))
                    .foregroundStyle(DesktopWarning())
                Button(L10n.text("Retry")) { draft = reset(); generation += 1 }
            } else if let id = draft.zoneID {
                SettingsDetail(ccText("Schedule time zone", "规则时区"), value: id)
                if draft.fromProfile {
                    Text(ccText("Workspace default", "工作区默认时区")).foregroundStyle(DesktopSecondary())
                }
                SettingsField(ccText("Time", "时间")) {
                    DatePicker(id, selection: $draft.time, displayedComponents: .hourAndMinute)
                        .environment(\.timeZone, .gmt).labelsHidden()
                        .accessibilityIdentifier("schedule-civil-time")
                }
            } else { ProgressView().controlSize(.small) }
            SettingsActions(alignment: .leading) {
                Button(ccText("Change time zone", "更改时区")) { changing.toggle() }
                Button(ccText("Use this Mac’s time zone", "仅这条使用本机时区")) {
                    draft.select(device.identifier)
                    changing = false
                }.accessibilityIdentifier("schedule-device-zone")
            }
            if changing {
                ScheduleZoneChoice(selected: draft.zoneID ?? "") { id in draft.select(id); changing = false }
            }
            Text(ccText("Only this schedule will use this choice. Its component may also use it to determine dates.",
                        "此选择只用于这条任务。组件也可能按此时区判断日期。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        .task(id: generation) {
            guard draft.zoneID == nil, !draft.failed, let session = ChatSession(workspace) else { return }
            guard let id = workspace.currentWorkspaceID else { draft.select(device.identifier); return }
            do {
                let record: AboutMeValue = try await workspace.authenticated().get(["about-me", id.uuidString, "schedule-zone"])
                guard !Task.isCancelled, session == ChatSession(workspace), workspace.currentWorkspaceID == id else { return }
                draft.initialize(record, device: device)
            } catch {
                guard !Task.isCancelled, session == ChatSession(workspace), draft.zoneID == nil else { return }
                if case ServerError.response(let status, _) = error, [404,405].contains(status) {
                    draft.select(device.identifier)
                } else { draft.failed = true }
            }
        }
    }

    private func reset() -> ScheduleDraft {
        var value = ScheduleDraft()
        value.time = draft.time
        return value
    }
}
