import AidesCore
import SwiftUI

struct HealthReviewResult: View {
    let report: ComponentJSON
    let choices: [HealthReviewChoice]

    var body: some View {
        let columns = report.items("columns")
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 20)], alignment: .leading, spacing: 18) {
                ForEach(choices.indices, id: \.self) { index in
                    if columns.indices.contains(index) {
                        column(columns[index], choice: choices[index], primary: index == 0)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            }
            DisclosureGroup(ccText("How averages are calculated", "均值计算方法")) {
                Text(method).foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var method: String {
        switch report.text("metric") {
        case "sleep":
            ccText("Mean sleep per measured night, by source date or local wake date. Unknown or overlapping sleep is excluded. Span includes awake time.",
                   "按来源归属日或当地醒来日期，计算有效夜晚的平均睡着时长。时长未知或区间重叠的夜晚不计入均值。卧床跨度含清醒时间。")
        case "activity":
            ccText("Mean exercise time per active day, by local start date. Polar reports training duration. Google Health includes pauses.",
                   "按当地开始日统计有运动记录的日均运动时长。Polar 采用训练时长，Google Health 包含暂停时间。")
        default:
            ccText("Measurements are averaged within each local day, then across measured days.",
                   "先按测量当地日期计算每日均值，再对有效日取平均。")
        }
    }

    private func column(_ row: ComponentJSON, choice: HealthReviewChoice, primary: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if choices.count > 1 {
                Text(primary ? ccText("Primary", "主来源") : ccText("Separate", "对照来源"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            Text(verbatim: choice.label)
                .desktopUIFont(.headline).accessibilityAddTraits(.isHeader)
            if let fetched = row["fetched"]?.intValue {
                let time = Date(timeIntervalSince1970: Double(fetched))
                let stamp = time.formatted(.dateTime.locale(L10n.locale).month().day().hour().minute().timeZone())
                Text(verbatim: ccText("Last sync", "上次同步") + " " + stamp).foregroundStyle(DesktopSecondary())
            }
            if let notice = Self.notice(row.text("status")) { Text(notice).foregroundStyle(DesktopSecondary()) }
            if let wait = row["retryAfter"]?.intValue {
                Text(ccText("Retry after \(wait) s", "\(wait) 秒后重试"))
            }
            if ["ok", "partial"].contains(row.text("status")), let current = row["current"] {
                let unit = current.text("unit")
                if row.text("status") == "ok", let delta = row["delta"] {
                    let text = Self.measurement(delta, unit: unit, signed: true)
                    Text(verbatim: ccText("Change in average", "均值变化") + "  " + text)
                        .monospacedDigit().desktopUIFont(.headline)
                }
                period(current, title: ccText("Current", "本期"), primary: primary)
                if let previous = row["previous"] {
                    Divider()
                    period(previous, title: ccText("Previous", "前期"), primary: primary)
                }
            }
        }.accessibilityElement(children: .contain)
    }

    static func notice(_ status: String) -> String? {
        switch status {
        case "ok": nil
        case "partial": ccText("Incomplete results. No comparison calculated.", "结果不完整，未计算变化。")
        case "empty": ccText("No records in these periods.", "这两个区间没有记录。")
        case "rateLimited": ccText("Request limit reached.", "已达到请求上限。")
        case "offline": ccText("Source offline. Reconnect and refresh.", "来源离线，请连接后刷新。")
        case "timeout", "timedOut": ccText("Reading timed out. Refresh to try again.", "读取超时，请刷新重试。")
        case "denied": ccText("Check access to this metric.", "请检查此指标的授权。")
        default: ccText("Check the account or choose fewer days.", "请检查账户或缩短区间。")
        }
    }

    private func period(_ row: ComponentJSON, title: String, primary: Bool) -> some View {
        let days = row.items("days")
        let unit = row.text("unit")
        let valid = row["valid"]?.intValue ?? 0
        let missing = row["missing"]?.intValue ?? 0
        let unknown = row["unknown"]?.intValue ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            if let first = days.first, let last = days.last {
                NativeReportLine {
                    Text(title).desktopUIFont(.headline)
                    Text(verbatim: first.text("date") + " – " + last.text("date")).desktopUIFont(.caption)
                }
            }
            if valid > 0 {
                Text(verbatim: ccText("Average", "均值") + "  " + Self.measurement(row["mean"], unit: unit))
                    .monospacedDigit().desktopUIFont(.title3, weight: .medium)
            }
            if primary, valid > 0, let total = row["total"] {
                Text(verbatim: ccText("Total", "合计") + "  " + Self.measurement(total, unit: unit))
            }
            NativeReportLine {
                Text(ccText("Measured \(valid)/\(days.count)", "有效 \(valid)/\(days.count)"))
                if missing > unknown {
                    Text(ccText("Missing \(missing - unknown)", "缺测 \(missing - unknown)"))
                }
                if unknown > 0 { Text(ccText("Unknown \(unknown)", "未知 \(unknown)")) }
            }.desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            if valid > 0 { HealthReviewTrend(days: days, unit: unit) }
            DisclosureGroup(ccText("Daily details", "逐日明细")) {
                ForEach(days.indices, id: \.self) { index in
                    let day = days[index]
                    let values = day.items("items")
                    let value = values.isEmpty ? ccText("Missing", "缺测") : Self.measurement(day["value"], unit: unit)
                    VStack(alignment: .leading, spacing: 5) {
                        NativeReportLine {
                            Text(verbatim: day.text("date"))
                            Text(verbatim: value)
                        }.monospacedDigit().desktopUIFont(.headline)
                        ForEach(values.indices, id: \.self) { item in
                            Text(verbatim: detail(values[item])).desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                        Divider()
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
                }
            }
        }
    }

    static func measurement(_ value: ComponentJSON?, unit: String, signed: Bool = false) -> String {
        guard case let .number(number) = value, number.isFinite else { return ccText("Unknown", "未知") }
        let sign = number < 0 ? "−" : signed && number > 0 ? "+" : ""
        let magnitude = unit == "seconds" ? (abs(number) * 1000).rounded() / 1000 : abs(number)
        guard unit == "seconds" else {
            return sign + magnitude.formatted(.number.precision(.fractionLength(0...2)).locale(L10n.locale)) + " " + unit
        }
        guard let hours = Int(exactly: (magnitude / 3600).rounded(.down)),
              let minutes = Int(exactly: (magnitude / 60).rounded(.down).truncatingRemainder(dividingBy: 60))
        else { return ccText("Unknown", "未知") }
        let seconds = (magnitude.truncatingRemainder(dividingBy: 60) * 1000).rounded() / 1000
        var parts = [String]()
        if hours > 0 { parts.append(ccText("\(hours) h", "\(hours) 小时")) }
        if minutes > 0 { parts.append(ccText("\(minutes) min", "\(minutes) 分")) }
        if seconds > 0 || parts.isEmpty {
            let text = seconds.formatted(.number.precision(.fractionLength(0...3)).locale(L10n.locale))
            parts.append(ccText("\(text) s", "\(text) 秒"))
        }
        return sign + parts.joined(separator: " ")
    }

    private func detail(_ row: ComponentJSON) -> String {
        var fields = [String]()
        switch row.text("device") {
        case "manual": fields.append(ccText("Manual", "手填"))
        case "scale": fields.append(ccText("Scale", "体重秤"))
        case "Google wearable": fields.append(ccText("Google wearable", "Google 穿戴设备"))
        case "": break
        default: fields.append(row.text("device"))
        }
        if let sport = row["sport"]?.stringValue { fields.append(sport) }
        if let value = row["value"] {
            fields += [row.text("time"), Self.measurement(value, unit: row.text("unit"))]
        } else {
            fields.append([row["start"]?.stringValue, row["end"]?.stringValue].compactMap { $0 }.joined(separator: " → "))
            if let span = row["spanSeconds"] {
                fields.append(ccText("Asleep", "睡着") + " " + Self.measurement(row["asleepSeconds"], unit: "seconds"))
                fields.append(ccText("Span", "卧床跨度") + " " + Self.measurement(span, unit: "seconds"))
                for key in ["startOffsetSeconds", "endOffsetSeconds"] {
                    if let seconds = row[key]?.intValue {
                        fields.append((key == "startOffsetSeconds" ? ccText("Start trim", "起始修剪") :
                                        ccText("End trim", "结束修剪")) + " \(seconds) s")
                    }
                }
            }
            if case let .number(ms) = row["durationMillis"] {
                fields.append(Self.measurement(.number(ms / 1000), unit: "seconds"))
                if let minutes = row["offsetMinutes"]?.intValue, (-840...840).contains(minutes) {
                    fields.append("UTC" + (minutes < 0 ? "−" : "+") + String(format: "%02d:%02d", abs(minutes)/60, abs(minutes)%60))
                } else if row["device"] == nil && !row.text("start").hasSuffix("Z") &&
                            !row.text("start").dropFirst(19).contains(where: { $0 == "+" || $0 == "-" }) {
                    fields.append(ccText("Local offset unknown", "当地时差未知"))
                }
            }
            if let meters = row["distanceMeters"] { fields.append(Self.measurement(meters, unit: "m")) }
            if let rate = row["averageBpm"]?.intValue { fields.append(ccText("Training average \(rate) bpm", "训练平均 \(rate) 次/分")) }
        }
        if let revision = row["modified"]?.stringValue { fields.append(ccText("Updated", "更新") + " " + revision) }
        if !row.fieldID.isEmpty { fields.append("#" + row.fieldID) }
        return fields.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

private struct HealthReviewTrend: View {
    let days: [ComponentJSON]
    let unit: String
    @Environment(\.desktopPalette) private var palette
    @ViewState private var selection: Int?

    private func number(_ row: ComponentJSON) -> Double? {
        if case let .number(value) = row["value"] { return value }
        return nil
    }

    var body: some View {
        let peak = max(days.compactMap(number).max() ?? 0, 0.001)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .bottom, spacing: days.count > 30 ? 1 : 2) {
                ForEach(days.indices, id: \.self) { i in
                    let amount = number(days[i])
                    let ratio = (amount ?? 0) / peak
                    VStack(spacing: 3) {
                        Rectangle()
                            .fill(amount == nil ? palette.text.color : palette.focus)
                            .frame(height: amount == nil ? 1 : max(3, 60 * ratio))
                            .frame(maxWidth: .infinity, minHeight: 60, alignment: .bottom)
                        Rectangle()
                            .fill(selection == i ? palette.text.color : .clear)
                            .frame(height: 3)
                    }
                    .background(selection == i ? palette.selection.background : .clear)
                    .contentShape(Rectangle())
                    .onTapGesture { selection = i }
                    .accessibilityHidden(true)
                }
            }
            HStack {
                if let selection, days.indices.contains(selection) {
                    NativeReportLine {
                        Text(verbatim: days[selection].text("date"))
                        Text(verbatim: HealthReviewResult.measurement(days[selection]["value"], unit: unit))
                    }
                } else {
                    Text(ccText("Daily trend", "每日趋势"))
                }
                Spacer()
                Button { selection = max(0, (selection ?? days.count) - 1) } label: {
                    Image(systemName: "chevron.left")
                }.accessibilityLabel(ccText("Previous day", "前一天")).disabled(selection == 0)
                Button { selection = min(days.count - 1, (selection ?? -1) + 1) } label: {
                    Image(systemName: "chevron.right")
                }.accessibilityLabel(ccText("Next day", "后一天")).disabled(selection == days.count - 1)
            }.desktopUIFont(.caption).monospacedDigit()
        }.padding(.vertical, 4)
    }
}
