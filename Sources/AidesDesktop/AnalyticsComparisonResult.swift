import AidesCore
import SwiftUI

struct AnalyticsComparisonResult: View {
    let report: ComponentJSON

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if report.text("domain") == "mismatch" {
                warning(L10n.text("Different domains. Check the selected property and site before comparing."))
            } else if report.text("domain") == "unverified", report["columns"]?.objectValue?.count == 2 {
                warning(L10n.text("Site match unverified. Check the property and site URL."))
            }
            if report.text("status") == "partial" {
                warning(L10n.text("Some data is missing or incomplete."))
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 18) { columns }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 18) { columns }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var columns: some View {
        if let ga = report["columns"]?["ga4"] {
            column(ga, source: "GA4", title: L10n.text("Google organic sessions"))
        }
        if let sc = report["columns"]?["searchconsole"] {
            column(sc, source: "Search Console", title: L10n.text("Final clicks"))
        }
    }

    private func column(_ row: ComponentJSON, source: String, title: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: source).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            Text(title).desktopUIFont(.headline).accessibilityAddTraits(.isHeader)
            if let resource = row["resource"]?.stringValue {
                Text(verbatim: resource).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: row.text("timeZone")).foregroundStyle(DesktopSecondary())
                if row.text("status") != "empty" {
                    period(row, key: "current", title: L10n.text("Current", id: "analyticsComparisonResult.current"))
                    period(row, key: "previous", title: L10n.text("Previous", id: "analyticsComparisonResult.previous"))
                }
                if let delta = row["delta"]?.intValue {
                    let amount = delta.formatted(.number.sign(strategy: .always()).locale(L10n.locale))
                    if case let .number(change) = row["change"] {
                        let fraction = change.formatted(.percent.precision(.fractionLength(1)).locale(L10n.locale))
                        Text(verbatim: L10n.text("Change", id: "analyticsComparisonResult.change") + "  " + amount + "  (" + fraction + ")")
                    } else if row.flag("zeroBaseline") {
                        Text(verbatim: L10n.text("Change", id: "analyticsComparisonResult.change") + "  " + amount)
                        Text(L10n.text("Zero baseline. No percentage."))
                    }
                }
                Text(verbatim: L10n.text("Fetched") + "  " + row.text("fetched"))
                    .foregroundStyle(DesktopSecondary()).desktopUIFont(.caption)
            }
            if let problem = Self.notice(row) { warning(problem).foregroundStyle(DesktopSecondary()) }
        }
        .frame(idealWidth: 310, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func period(_ row: ComponentJSON, key: String, title: String) -> some View {
        let text = row[key]?.intValue?.formatted(.number.locale(L10n.locale)) ?? L10n.text("No data")
        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title + "  " + text).monospacedDigit()
            Text(verbatim: row.text(key + "Start") + " – " + row.text(key + "End"))
                .foregroundStyle(DesktopSecondary()).desktopUIFont(.callout)
        }
    }

    static func notice(_ row: ComponentJSON) -> String? {
        switch row.text("status") {
        case "ok": nil
        case "empty": L10n.text("No measurements in these periods.")
        case "partial" where row.flag("stale"): L10n.text("Data may be out of date.")
        case "partial" where row.flag("thresholded"): L10n.text("Some values were withheld.")
        case "partial" where row.flag("sampled"): L10n.text("Sampled data.")
        case "partial": L10n.text("Incomplete data. Try an earlier end date.")
        case "denied": L10n.text("Review source access and reconnect.")
        case "rateLimited": L10n.text("Rate limited. Try later.")
        case "offline": L10n.text("Offline. Check the connection.")
        case "invalid": L10n.text("Could not verify the report.")
        default: L10n.text("Unavailable. Try again later.")
        }
    }
}
