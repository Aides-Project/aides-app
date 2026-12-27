import AidesCore
import SwiftUI

/// A native presentation of the host's reading forecast. The
/// script still runs only in the host's isolated canvas session.
struct ChatWeeklyCanvas: View {
    let plan: WeeklyCanvasPlan
    let active: Bool
    let send: ((String, ComponentJSON) -> Void)?
    @Environment(\.desktopTypography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            minutes("weekday", ccText("Each weekday", "工作日每天"), plan.weekday, max: 60)
            minutes("saturday", ccText("Saturday", "周六"), plan.saturday, max: 120)
            minutes("sunday", ccText("Sunday", "周日"), plan.sunday, max: 120)
        }
        .privacySensitive()
    }

    static func duration(_ value: Int) -> String {
        var parts = [String]()
        if value >= 60 { parts.append(ccText("\(value / 60) hr", "\(value / 60) 小时")) }
        let minutes = value % 60
        if minutes != 0 { parts.append(ccText("\(minutes) min", "\(minutes) 分钟")) }
        return parts.joined(separator: " ")
    }

    private func minutes(_ key: String, _ label: String, _ number: Int, max: Int) -> some View {
        let value = ccText("\(number) min", "\(number) 分钟")
        let caption = Text(label).desktopUIFont(.body)
        let amount = Text(value).monospacedDigit().desktopUIFont(.body)
        let slider = Slider(value: Binding(get: { Double(number) }, set: { send?(key, .number($0)) }),
                            in: 10...Double(max), step: 5)
            .disabled(!active)
            .accessibilityLabel(Text(label))
            .accessibilityValue(Text(value))
            .accessibilityIdentifier("weekly-forecast-" + key)
        return Group {
            if send != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        caption.fixedSize().frame(minWidth: typography.uiSize * 7, alignment: .leading)
                        slider.frame(minWidth: 112)
                        amount.fixedSize().frame(minWidth: typography.uiSize * 5, alignment: .trailing)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        HStack { caption; Spacer(); amount }
                        slider
                    }
                }
            } else {
                HStack { caption; Spacer(); amount }
            }
        }
    }
}

struct ChatWeeklyCanvasTitle: View {
    @Environment(\.desktopTypography) private var typography
    let plan: WeeklyCanvasPlan

    var body: some View {
        SettingsPairLayout {
            Text(ccText("Next week’s reading time", "下周预计用时"))
                .font(.system(size: typography.contentSize, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(ChatWeeklyCanvas.duration(plan.total))
                .monospacedDigit().font(.system(size: typography.contentSize, weight: .semibold))
                .accessibilityIdentifier("weekly-forecast-total")
        }
    }
}
