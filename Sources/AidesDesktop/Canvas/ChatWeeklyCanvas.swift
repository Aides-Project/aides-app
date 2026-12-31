import AidesCore
import SwiftUI

/// A native presentation of the host's reading forecast. The
/// script still runs only in the host's isolated canvas session.
struct ChatWeeklyCanvas: View {
    let plan: WeeklyCanvasPlan
    let active: Bool
    let send: ((String, ComponentJSON) -> Void)?
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            minutes("weekday", L10n.text("Each weekday"), plan.weekday, max: 60)
            minutes("saturday", L10n.text("Saturday"), plan.saturday, max: 120)
            minutes("sunday", L10n.text("Sunday"), plan.sunday, max: 120)
        }
        .privacySensitive()
    }

    static func duration(_ value: Int) -> String {
        var parts = [String]()
        if value >= 60 { parts.append(L10n.text("\(value / 60) hr")) }
        let minutes = value % 60
        if minutes != 0 { parts.append(L10n.text("\(minutes) min")) }
        return parts.joined(separator: " ")
    }

    private func minutes(_ key: String, _ label: String, _ number: Int, max: Int) -> some View {
        let value = L10n.text("\(number) min")
        let labelSize = ChatReadingMetrics(typography).bodySize * 0.92
        let caption = Text(label).font(.system(size: labelSize))
        let amount = Text(value).monospacedDigit().font(.system(size: labelSize))
        let slider = Slider(value: Binding(get: { Double(number) }, set: { send?(key, .number($0)) }),
                            in: 10...Double(max), step: 5)
            .tint(palette.link)
            .disabled(!active)
            .accessibilityLabel(Text(label))
            .accessibilityValue(Text(value))
            .accessibilityIdentifier("weekly-forecast-" + key)
        return Group {
            if send != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        caption.fixedSize().frame(minWidth: labelSize * 6, alignment: .leading)
                        slider.frame(minWidth: 112)
                        amount.fixedSize().frame(minWidth: labelSize * 4.6, alignment: .trailing)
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
    @Environment(\.desktopPalette) private var palette
    let plan: WeeklyCanvasPlan

    var body: some View {
        SettingsPairLayout {
            Text(L10n.text("Next week’s reading time"))
                .font(.system(size: typography.contentSize, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(ChatWeeklyCanvas.duration(plan.total))
                .monospacedDigit().font(.system(size: typography.contentSize, weight: .medium))
                .foregroundStyle(palette.link)
                .accessibilityIdentifier("weekly-forecast-total")
        }
    }
}
