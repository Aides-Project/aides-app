import AidesCore
import SwiftUI

/// All values use the place's time zone and the adapter's normalized units.
/// The UTC offset stays visible so repeated hours are distinguishable.
struct WeatherReadings: View {
    let report: WeatherDisplay
    let copy: ComponentCopy
    let widget: Bool
    let image: CGImage

    private var data: ComponentJSON { report.values }
    private func label(_ key: String) -> String { copy.message("ui.weather." + key) ?? "—" }

    private func timestamp(_ row: ComponentJSON, _ key: String) -> String {
        report.timestamp(row.text(key), dayOnly: key == "day")
    }

    private func measure(_ row: ComponentJSON, _ key: String) -> String {
        guard case let .number(number) = row[key] else { return "—" }
        let unit = switch key {
        case "temp","feels","high","low": data.text("unit")
        case "chance","humidity": "%"
        case "direction": "°"
        case "wind": " km/h"
        case "visibility": " km"
        case "rainRate": " mm/h"
        default: ""
        }
        return number.formatted(.number.locale(L10n.locale).precision(.fractionLength(0...2))) + unit
    }

    func summary(_ row: ComponentJSON) -> String {
        let condition = row.text("condition")
        let title = AppleRoute.weatherConditionLabel(condition).flatMap { copy.message($0) } ?? condition
        if row["day"] != nil {
            return [title, label("low") + " " + measure(row,"low"), label("high") + " " + measure(row,"high")]
                .joined(separator: "\n")
        }
        let temperature = [copy.message("ui.weather.temp"), measure(row, "temp")].compactMap { $0 }.joined(separator: " ")
        return title + "\n" + temperature
    }

    private func values(_ row: ComponentJSON, _ keys: [String]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 12, alignment: .topLeading)],
                  alignment: .leading, spacing: 10) {
            ForEach(keys, id: \.self) { key in
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: label(key)).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    Text(verbatim: ["sunrise","sunset"].contains(key) ? timestamp(row,key) : measure(row,key))
                        .desktopUIFont(.body, weight: .medium).monospacedDigit()
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var alerts: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !report.alerts.isEmpty {
                Label(label("alertTitle"), systemImage: "exclamationmark.triangle")
                    .desktopUIFont(.headline).foregroundStyle(DesktopWarning())
                ForEach(report.alerts.indices, id: \.self) { index in
                    let alert = report.alerts[index]
                    if index != 0 { Divider() }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: alert.source).desktopUIFont(.body, weight: .semibold)
                        Text(verbatim: alert.summary).desktopUIFont(.body)
                        Text(verbatim: [alert.region,alert.severity].compactMap { $0 }.joined(separator: "\n"))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        WeatherReference(title: label("details"), url: alert.details, report: report)
                            .accessibilityHint(Text(verbatim: alert.source))
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .contain)
                }
            }
            let status = data.text("alertAvailability")
            if status != "available" || report.alerts.isEmpty {
                let key = status == "available" ? "noAlerts" :
                    (status == "unsupported" ? "alertsUnsupported" : "alertsUnavailable")
                Text(verbatim: label(key)).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
        .lineLimit(nil)
    }

    private func forecast(_ key: String) -> some View {
        let daily = key == "daily"
        let rows = data.items(key)
        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: label(key)).desktopUIFont(.title3, weight: .semibold)
            if rows.isEmpty {
                Text(verbatim: label("noForecast")).foregroundStyle(DesktopSecondary())
            } else {
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    DisclosureGroup {
                        values(row, daily ? ["uv","wind","direction","sunrise","sunset"] :
                            ["feels","humidity","uv","wind","direction","visibility"])
                            .padding(.vertical, 8)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: timestamp(row,daily ? "day" : "time"))
                                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                            Text(verbatim: summary(row)).desktopUIFont(.body, weight: .medium)
                            Text(verbatim: label("chance") + " " + measure(row,"chance")).desktopUIFont(.callout)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Divider()
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Image(image, scale: 1, label: Text(verbatim: report.name))
                    .resizable().scaledToFit().frame(maxWidth: 142, maxHeight: 24, alignment: .leading)
                WeatherReference(title: label("legal"), url: report.legal, report: report)
                    .desktopUIFont(.callout)
            }
            alerts
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: label("now") + " " + timestamp(data,"time"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                Text(verbatim: summary(data)).desktopUIFont(widget ? .title3 : .title2, weight: .semibold)
            }
            if !widget {
                values(data, ["feels","humidity","uv","rainRate","wind","direction","visibility"])
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: label(data.text("cacheState")))
                Text(verbatim: data.text("timeZone"))
                Text(verbatim: label("updated") + " " + timestamp(data,"updatedAt"))
                if !widget {
                    DisclosureGroup(ccText("Forecast timing", "预报时效")) {
                        Text(verbatim: label("checked") + " " + timestamp(data,"fetchedAt"))
                        Text(verbatim: label("expires") + " " + timestamp(data,"expiresAt"))
                    }
                    Text(verbatim: label("missing"))
                }
            }
            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            if !widget {
                Divider()
                forecast("hourly")
                forecast("daily")
            }
        }
        .lineLimit(nil)
        .environment(\.layoutDirection, copy.direction)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(widget ? "weather-widget" : "weather-view")
    }
}
