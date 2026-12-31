import AidesCore
import SwiftUI

/// A calendar date has no time zone. Use UTC for both ends of the editor
/// to avoid shifting the civil day when the Mac changes time zones.
enum ComponentConfigurationDate {
    static let utc = TimeZone(secondsFromGMT: 0)!

    static func parse(_ stored: ComponentJSON?, instant: Bool) -> Date? {
        guard let raw = stored?.stringValue else { return nil }
        if instant { return ISO8601DateFormatter().date(from: raw) }
        let formatter = PageField.formatter(zone: utc)
        guard raw.utf8.count == 10, !raw.hasPrefix("0000"),
              let result = formatter.date(from: raw), formatter.string(from: result) == raw else { return nil }
        return result
    }

    static func stored(_ date: Date, instant: Bool, zone: TimeZone = utc) -> ComponentJSON {
        .string(instant ? date.ISO8601Format() : PageField.formatter(zone: zone).string(from: date))
    }
}

struct ComponentDateSetting: View {
    let title: String
    let identifier: String
    let instant: Bool
    @Binding var value: ComponentJSON?
    @Environment(\.timeZone) private var zone
    @Environment(\.desktopTypography) private var typography

    var body: some View {
        ComponentSettingRow(title) {
            SettingsActions {
                if let selected = ComponentConfigurationDate.parse(value, instant: instant) {
                    DatePicker(title, selection: Binding(get: { selected }, set: { date in
                        value = ComponentConfigurationDate.stored(date, instant: instant)
                    }), displayedComponents: instant ? [.date, .hourAndMinute] : .date)
                    .labelsHidden()
                    .controlSize(typography.uiSize >= 17 ? .large : .regular)
                    .environment(\.timeZone, instant ? zone : ComponentConfigurationDate.utc)
                    .environment(\.calendar, Calendar(identifier: .gregorian))
                    .desktopUIFont(.body, monospacedDigit: true)
                    .desktopSelectionControl()
                    .accessibilityIdentifier(identifier)
                } else {
                    if value == nil {
                        ComponentSettingText(ccText("Not set", "未设置"), .detail)
                    } else {
                        Text(verbatim: ccText("Invalid date", "日期无效"))
                            .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    }
                    let label = instant ? ccText("Use now", "设为现在") : ccText("Use today", "设为今天")
                    Button(label) {
                        value = ComponentConfigurationDate.stored(Date(), instant: instant, zone: zone)
                    }
                    .accessibilityLabel(title + ", " + label)
                    .accessibilityIdentifier(identifier + "-set")
                }
                if value != nil {
                    Button(L10n.text("Clear")) { value = nil }
                        .accessibilityLabel(ccText("Clear \(title)", "清除\(title)"))
                        .accessibilityIdentifier(identifier + "-clear")
                }
            }
        }
    }
}
