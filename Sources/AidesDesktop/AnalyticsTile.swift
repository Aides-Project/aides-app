import AidesCore
import SwiftUI

/// Only validated provider totals reach this projection. The two periods
/// are aggregates, not daily measurements, so no interpolated series is drawn.
@MainActor
struct AnalyticsWidgetFace {
    let title: String
    let size: WidgetGridSize
    let presentation: WidgetPresentation?
    let language: AppLanguage

    func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
        .init(title: title, size: size, state: state, message: message,
              presentation: presentation, language: language)
    }

    func result(_ report: AnalyticsTileReport, source: String, resource: String, missingView: Bool) -> WidgetFaceModel {
        let locale = L10n.locale
        let metric = source == "ga4" ? L10n.lookup("analytics.organicSessions", language: language)
                                     : L10n.lookup("analytics.webClicks", language: language)
        let warning = missingView ? L10n.text("Choose a compatible view in Area Settings.", language: language) : nil
        if report.current.count == nil && report.previous.count == nil && !report.partial {
            return status(.empty, warning ?? L10n.lookup("analytics.noMeasurementsEither", language: language))
        }
        func period(_ name: String, _ value: AnalyticsTileReport.Period) -> WidgetFaceRow {
            let count = value.count?.formatted(.number.locale(locale)) ?? L10n.lookup("analytics.noData", language: language)
            return .init(title: name, value: count, detail: value.start + " – " + value.end)
        }
        var rows = [period(metric, report.current), period(L10n.lookup("analytics.previous", language: language), report.previous)]
        if let delta = report.delta {
            let change = delta.formatted(.number.sign(strategy: .always(includingZero: false)).locale(locale))
            let percent = report.relativeChange.map { $0.formatted(.percent.precision(.fractionLength(1)).locale(locale)) }
            let value = change + (percent.map { " (\($0))" } ?? "")
            rows.append(.init(title: L10n.lookup("analytics.change", language: language), value: value))
        }
        rows.append(.init(title: L10n.lookup("analytics.source", language: language), value: resource, detail: report.zone))
        let notice = report.partial ? L10n.lookup("analytics.incompleteData", language: language) : warning
        return .init(title: title, size: size, rows: rows, message: notice, presentation: presentation, language: language)
    }
}

struct AnalyticsTileSummary: View {
    let report: AnalyticsTileReport
    let language: AppLanguage

    private var locale: Locale { L10n.locale }

    private func period(_ value: AnalyticsTileReport.Period, label: String) -> some View {
        let count = value.count?.formatted(.number.locale(locale)) ?? L10n.lookup("analytics.noData", language: language)
        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label + "  " + count).desktopUIFont(.headline).monospacedDigit()
            Text(verbatim: value.start + " – " + value.end).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }.accessibilityElement(children: .combine)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: report.zone).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            period(report.current, label: L10n.lookup("analytics.current", language: language))
            period(report.previous, label: L10n.lookup("analytics.previous", language: language))
            if let delta = report.delta {
                let amount = delta.formatted(.number.sign(strategy: .always(includingZero: false)).locale(locale))
                if let fraction = report.relativeChange {
                    let percent = fraction.formatted(.percent.precision(.fractionLength(1)).locale(locale))
                    Text(verbatim: L10n.text("Change \(amount)  (\(percent))",
                                              id: "analytics.amountPercentChange", language: language))
                        .monospacedDigit()
                } else {
                    Text(verbatim: L10n.text("Change \(amount)", id: "analytics.amountChange", language: language))
                        .monospacedDigit()
                    Text(L10n.lookup("analytics.zeroBaseline", language: language))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
            } else if report.partial {
                Text(L10n.lookup("analytics.changeUnavailable", language: language)).foregroundStyle(DesktopWarning())
                if report.sampled { Text(L10n.lookup("analytics.sampledNotice", language: language)) }
                if report.thresholded { Text(L10n.lookup("analytics.thresholds", language: language)) }
                if report.otherRow { Text(L10n.lookup("analytics.groupedRows", language: language)) }
            } else {
                Text(L10n.lookup("analytics.noMeasurementsEither", language: language))
                    .foregroundStyle(DesktopSecondary())
            }
            let stamp = report.fetched.formatted(.dateTime.year().month().day().hour().minute().timeZone().locale(locale))
            Text(verbatim: L10n.text("Updated \(stamp)", id: "analytics.updated", language: language))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
    }
}
