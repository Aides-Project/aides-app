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
            DisclosureGroup(L10n.text("How averages are calculated")) {
                Text(method).foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var method: String {
        switch report.text("metric") {
        case "sleep":
            L10n.text("Mean sleep per measured night, by source date or local wake date. Unknown or overlapping sleep is excluded. Span includes awake time.")
        case "activity":
            L10n.text("Mean exercise time per active day, by local start date. Polar reports training duration. Google Health includes pauses.")
        default:
            L10n.text("Measurements are averaged within each local day, then across measured days.")
        }
    }

    private func column(_ row: ComponentJSON, choice: HealthReviewChoice, primary: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if choices.count > 1 {
                Text(primary ? L10n.text("Primary") : L10n.text("Separate"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            Text(verbatim: choice.label)
                .desktopUIFont(.headline).accessibilityAddTraits(.isHeader)
            if let fetched = row["fetched"]?.intValue {
                let time = Date(timeIntervalSince1970: Double(fetched))
                let stamp = time.formatted(.dateTime.locale(L10n.locale).month().day().hour().minute().timeZone())
                Text(verbatim: L10n.text("Last sync") + " " + stamp).foregroundStyle(DesktopSecondary())
            }
            if let notice = Self.notice(row.text("status")) { Text(notice).foregroundStyle(DesktopSecondary()) }
            if let wait = row["retryAfter"]?.intValue {
                Text(L10n.text("Retry after \(wait) s"))
            }
            if ["ok", "partial"].contains(row.text("status")), let current = row["current"] {
                let unit = current.text("unit")
                if row.text("status") == "ok", let delta = row["delta"] {
                    let text = Self.measurement(delta, unit: unit, signed: true)
                    Text(verbatim: L10n.text("Change in average") + "  " + text)
                        .monospacedDigit().desktopUIFont(.headline)
                }
                period(current, title: L10n.text("Current", id: "analyticsComparisonResult.current"), primary: primary)
                if let previous = row["previous"] {
                    Divider()
                    period(previous, title: L10n.text("Previous", id: "analyticsComparisonResult.previous"), primary: primary)
                }
            }
        }.accessibilityElement(children: .contain)
    }

    static func notice(_ status: String) -> String? {
        switch status {
        case "ok": nil
        case "partial": L10n.text("Incomplete results. No comparison calculated.")
        case "empty": L10n.text("No records in these periods.")
        case "rateLimited": L10n.text("Request limit reached.")
        case "offline": L10n.text("Source offline. Reconnect and refresh.")
        case "timeout", "timedOut": L10n.text("Reading timed out. Refresh to try again.")
        case "denied": L10n.text("Check access to this metric.")
        default: L10n.text("Check the account or choose fewer days.")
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
                Text(verbatim: L10n.text("Average") + "  " + Self.measurement(row["mean"], unit: unit))
                    .monospacedDigit().desktopUIFont(.title3, weight: .medium)
            }
            if primary, valid > 0, let total = row["total"] {
                Text(verbatim: L10n.text("Total") + "  " + Self.measurement(total, unit: unit))
            }
            NativeReportLine {
                Text(L10n.text("Measured \(valid)/\(days.count)"))
                if missing > unknown {
                    Text(L10n.text("Missing \(missing - unknown)"))
                }
                if unknown > 0 { Text(L10n.text("Unknown \(unknown)")) }
            }.desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            if valid > 0 { HealthReviewTrend(days: days, unit: unit) }
            DisclosureGroup(L10n.text("Daily details")) {
                ForEach(days.indices, id: \.self) { index in
                    let day = days[index]
                    let values = day.items("items")
                    let value = values.isEmpty ? L10n.text("Missing") : Self.measurement(day["value"], unit: unit)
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
        guard case let .number(number) = value, number.isFinite else { return L10n.text("Unknown") }
        let sign = number < 0 ? "−" : signed && number > 0 ? "+" : ""
        let magnitude = unit == "seconds" ? (abs(number) * 1000).rounded() / 1000 : abs(number)
        guard unit == "seconds" else {
            return sign + magnitude.formatted(.number.precision(.fractionLength(0...2)).locale(L10n.locale)) + " " + unit
        }
        guard let hours = Int(exactly: (magnitude / 3600).rounded(.down)),
              let minutes = Int(exactly: (magnitude / 60).rounded(.down).truncatingRemainder(dividingBy: 60))
        else { return L10n.text("Unknown") }
        let seconds = (magnitude.truncatingRemainder(dividingBy: 60) * 1000).rounded() / 1000
        var parts = [String]()
        if hours > 0 { parts.append(L10n.text("\(hours) h")) }
        if minutes > 0 { parts.append(L10n.text("\(minutes) min", id: "healthReviewResult.min")) }
        if seconds > 0 || parts.isEmpty {
            let text = seconds.formatted(.number.precision(.fractionLength(0...3)).locale(L10n.locale))
            parts.append(L10n.text("\(text) s"))
        }
        return sign + parts.joined(separator: " ")
    }

    private func detail(_ row: ComponentJSON) -> String {
        var fields = [String]()
        switch row.text("device") {
        case "manual": fields.append(L10n.text("Manual", id: "healthReview.manual"))
        case "scale": fields.append(L10n.text("Scale"))
        case "Google wearable": fields.append(L10n.text("Google wearable"))
        case "": break
        default: fields.append(row.text("device"))
        }
        if let sport = row["sport"]?.stringValue { fields.append(sport) }
        if let value = row["value"] {
            fields += [row.text("time"), Self.measurement(value, unit: row.text("unit"))]
        } else {
            fields.append([row["start"]?.stringValue, row["end"]?.stringValue].compactMap { $0 }.joined(separator: " → "))
            if let span = row["spanSeconds"] {
                fields.append(L10n.text("Asleep") + " " + Self.measurement(row["asleepSeconds"], unit: "seconds"))
                fields.append(L10n.text("Span") + " " + Self.measurement(span, unit: "seconds"))
                for key in ["startOffsetSeconds", "endOffsetSeconds"] {
                    if let seconds = row[key]?.intValue {
                        fields.append((key == "startOffsetSeconds" ? L10n.text("Start trim") :
                                        L10n.text("End trim")) + " \(seconds) s")
                    }
                }
            }
            if case let .number(ms) = row["durationMillis"] {
                fields.append(Self.measurement(.number(ms / 1000), unit: "seconds"))
                if let minutes = row["offsetMinutes"]?.intValue, (-840...840).contains(minutes) {
                    fields.append("UTC" + (minutes < 0 ? "−" : "+") + String(format: "%02d:%02d", abs(minutes)/60, abs(minutes)%60))
                } else if row["device"] == nil && !row.text("start").hasSuffix("Z") &&
                            !row.text("start").dropFirst(19).contains(where: { $0 == "+" || $0 == "-" }) {
                    fields.append(L10n.text("Local offset unknown"))
                }
            }
            if let meters = row["distanceMeters"] { fields.append(Self.measurement(meters, unit: "m")) }
            if let rate = row["averageBpm"]?.intValue { fields.append(L10n.text("Training average \(rate) bpm")) }
        }
        if let revision = row["modified"]?.stringValue { fields.append(L10n.text("Updated", id: "healthReviewResult.updated") + " " + revision) }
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
                    Text(L10n.text("Daily trend"))
                }
                Spacer()
                Button { selection = max(0, (selection ?? days.count) - 1) } label: {
                    Image(systemName: "chevron.backward")
                }.accessibilityLabel(L10n.text("Previous day")).disabled(selection == 0)
                Button { selection = min(days.count - 1, (selection ?? -1) + 1) } label: {
                    Image(systemName: "chevron.forward")
                }.accessibilityLabel(L10n.text("Next day")).disabled(selection == days.count - 1)
            }.desktopUIFont(.caption).monospacedDigit()
        }.padding(.vertical, 4)
    }
}
