import AidesCore
import SwiftUI

/// A count can span currencies, a monetary balance cannot. Preserve exact
/// integer units and all currencies in the separately gated detail popover.
struct StripeWidgetFace {
    let title: String
    let size: WidgetGridSize
    let presentation: WidgetPresentation?
    let language: AppLanguage

    static func safeTitle(_ title: String, base: String, fallback: String) -> String {
        title == base && !base.contains("acct_") ? base : fallback
    }

    func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
        .init(title: title, size: size, state: state, message: message,
              presentation: presentation, language: language)
    }

    func result(_ report: StripeTileReport) -> WidgetFaceModel {
        let sandbox = L10n.text("Sandbox", id: "stripe.sandboxShort", language: language)
        let period = "\(report.from) – \(report.to) UTC"
        let warning = L10n.text("Partial results", id: "stripe.incomplete", language: language)
        guard !report.balances.isEmpty else {
            if report.partial { return status(.error, "\(sandbox)\n\(warning)") }
            return status(.empty, L10n.text("Sandbox\nNone overdue in 30 UTC days", id: "stripe.noneOverdue", language: language))
        }
        let total = report.balances.reduce(0) { $0 + $1.count }
        var rows = [WidgetFaceRow(title: L10n.text("Sandbox 30d UTC", id: "stripe.shortPeriod", language: language),
                                  value: L10n.plural("stripe.overdueTotal", count: total, language: language), detail: period)]
        let limit = presentation?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)
        for item in report.balances.prefix(limit - 1) {
            let unit = L10n.text("\(item.id) minor units", id: "stripe.minorUnits", language: language)
            let count = L10n.plural("stripe.overdue", count: item.count, language: language)
            rows.append(WidgetFaceRow(title: unit, value: String(item.remaining), detail: count))
        }
        return .init(title: title, size: size, rows: rows, message: report.partial ? warning : nil,
                     presentation: presentation, language: language)
    }
}

struct StripeTileSummary: View {
    let report: StripeTileReport
    let language: AppLanguage

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            Text(verbatim:"\(report.from) – \(report.to) UTC").desktopUIFont(.caption)
            if report.partial {
                Text(verbatim:L10n.text("Partial results for scanned invoices only. Check a shorter period.", id: "stripe.scanned", language: language))
                    .foregroundStyle(DesktopWarning())
            } else if report.balances.isEmpty {
                Text(verbatim:L10n.text("No overdue invoices created in this period.", id: "stripe.noOverdue", language: language)).foregroundStyle(DesktopSecondary())
            }
            ForEach(report.balances) { row in
                VStack(alignment:.leading,spacing:2) {
                    NativeReportLine {
                        Text(verbatim:row.id)
                        Text(verbatim:L10n.plural("stripe.overdue", count: row.count, language: language))
                    }.desktopUIFont(.headline)
                    Text(verbatim:L10n.plural("stripe.balance", count: row.remaining, language: language))
                        .desktopUIFont(.callout)
                }.monospacedDigit().accessibilityElement(children:.combine)
            }
            let stamp = report.fetched.formatted(.dateTime.year().month().day().hour().minute().second()
                .timeZone().locale(L10n.locale))
            Text(verbatim:L10n.text("Updated \(stamp)", id: "stripe.updated", language: language)).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }.fixedSize(horizontal:false,vertical:true)
    }
}
