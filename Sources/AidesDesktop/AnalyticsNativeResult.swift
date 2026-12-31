import AidesCore
import SwiftUI

struct AnalyticsNativeResult: View {
    @Environment(\.desktopPalette) private var palette
    let page: ComponentPage
    let receipt: AnalyticsNativeReceipt
    let turn: (Int) -> Void
    let select: (String) -> Void
    let canSelect: (String) -> Bool
    private var value: ComponentJSON { receipt.value }
    private var ga: Bool { receipt.request.source == .ga4 }
    private var language: AppLanguage { page.copy.controlLanguage }
    private var missing: String { L10n.lookup("analytics.noData", language: language) }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Divider()
            if receipt.hasPeriods {
                Text(verbatim:value.text("resource")).textSelection(.enabled)
                NativeReportLine {
                    Text(verbatim: scope)
                    Text(verbatim: value.text("timeZone"))
                }.foregroundStyle(DesktopSecondary())
                if let query = value["keyword"]?.stringValue {
                    NativeReportLine {
                        Text(L10n.lookup("analytics.exactQuery", language: language))
                        Text(verbatim: query)
                    }
                }
                if receipt.status != "empty" {
                    ViewThatFits(in:.horizontal) {
                        HStack(alignment:.top,spacing:20) { periods }.fixedSize(horizontal:true,vertical:false)
                        VStack(alignment:.leading,spacing:10) { periods }
                    }
                }
                change
            }
            if let notice { Text(notice).foregroundStyle(DesktopWarning()) }
            if let retry = value["retryAfter"]?.intValue {
                Text(L10n.plural("analytics.retryAfter", count: retry, language: language))
            }
            if value.flag("sampled") { Text(L10n.lookup("analytics.sampled", language: language)) }
            if value.flag("thresholded") { Text(L10n.lookup("analytics.withheld", language: language)) }
            if value.flag("otherRow") { Text(L10n.lookup("analytics.otherRow", language: language)) }
            if value.flag("topRowsOnly") {
                Text(L10n.lookup("analytics.topRows", language: language)).foregroundStyle(DesktopSecondary())
            }
            Text(verbatim: L10n.text("Fetched \(value.text("fetched"))", id: "analytics.fetched", language: language))
                .foregroundStyle(DesktopSecondary()).desktopUIFont(.caption)
            if let index = receipt.page {
                NativeReportLine {
                    if index > 1 { Button(L10n.lookup("analytics.page.previous", language: language)) { turn(index-1) } }
                    let pageNumber = index.formatted(.number.locale(L10n.locale))
                    Text(L10n.text("Page \(pageNumber)", id: "analytics.page.number", language: language))
                        .monospacedDigit()
                    if let next = receipt.next { Button(L10n.lookup("analytics.page.next", language: language)) { turn(next) } }
                }
                if receipt.rows.isEmpty && receipt.status == "ok" {
                    Text(receipt.request.listing ? L10n.lookup("analytics.page.noResources", language: language) :
                         L10n.lookup("analytics.page.noDetails", language: language)).foregroundStyle(DesktopSecondary())
                }
            }
            if let node = page.resultNode(for:receipt.request.name) {
                let columns = node.strings("fields").map { PageColumn($0,in:node,page:page) }
                ForEach(receipt.rows.indices,id:\.self) { index in
                    row(receipt.rows[index],columns:columns)
                }
            }
        }
        .fixedSize(horizontal:false,vertical:true)
        .frame(maxWidth:.infinity,alignment:.leading)
        .privacySensitive()
    }

    private var scope: String {
        if !ga { return L10n.lookup("analytics.finalClicks", language: language) }
        return value.text("traffic") == "organic" ? "google / organic" : L10n.lookup("analytics.allTraffic", language: language)
    }

    private var notice: String? {
        switch receipt.status {
        case "ok": nil
        case "empty" where receipt.request.listing && (receipt.page ?? 1) > 1:
            L10n.lookup("analytics.page.noResources", language: language)
        case "empty" where receipt.request.listing: L10n.lookup("analytics.noResources", language: language)
        case "empty": L10n.lookup("analytics.noMeasurements", language: language)
        case "partial" where receipt.request.listing:
            L10n.lookup("analytics.someResources", language: language)
        case "partial": L10n.lookup("analytics.incomplete", language: language)
        case "offline": L10n.lookup("analytics.offline", language: language)
        case "rateLimited": L10n.lookup("analytics.rateLimited", language: language)
        default: L10n.lookup("analytics.unavailable", language: language)
        }
    }

    @ViewBuilder private var periods: some View {
        period("previous",title:L10n.lookup("analytics.previous", language: language))
        period("current",title:L10n.lookup("analytics.current", language: language))
    }

    private func format(_ number: ComponentJSON?, percent: Bool = false) -> String {
        guard case let .number(value) = number else { return missing }
        return percent ? value.formatted(.percent.precision(.fractionLength(2)).locale(L10n.locale)) :
            value.formatted(.number.precision(.fractionLength(0...2)).locale(L10n.locale))
    }

    private func period(_ key: String, title: String) -> some View {
        VStack(alignment:.leading,spacing:4) {
            Text(title).desktopUIFont(.headline).accessibilityAddTraits(.isHeader)
            Text(verbatim:value.text(key+"Start")+" – "+value.text(key+"End")).desktopUIFont(.caption)
            let label = ga ? L10n.lookup("analytics.sessions", language: language)
                           : L10n.lookup("analytics.clicks", language: language)
            metric(label, format(value[key]))
            if !ga {
                metric(L10n.lookup("analytics.impressions", language: language),format(value[key+"Impressions"]))
                metric(L10n.lookup("analytics.ctr", language: language),format(value[key+"CTR"],percent:true))
                metric(L10n.lookup("analytics.position", language: language),format(value[key+"Position"]))
            }
        }.padding(12).background(palette.shade.color,in:.rect(cornerRadius:10))
    }

    @ViewBuilder private var change: some View {
        if receipt.status == "ok", let previous = value["previous"]?.intValue,
           let delta = value["delta"]?.intValue {
            let signed = delta.formatted(.number.sign(strategy:.always()).locale(L10n.locale))
            let label = ga ? L10n.lookup("analytics.sessionChange", language: language)
                           : L10n.lookup("analytics.clickChange", language: language)
            metric(label, signed)
            if previous == 0 {
                Text(L10n.lookup("analytics.zeroBaseline", language: language)).foregroundStyle(DesktopSecondary())
            } else if case let .number(percent) = value["changePercent"] {
                metric(L10n.lookup("analytics.relativeChange", language: language),format(.number(percent / 100),percent:true))
            }
        }
    }

    private func metric(_ label: String, _ amount: String) -> some View {
        Text(verbatim:label + "  " + amount).monospacedDigit()
    }

    private func row(_ item: ComponentJSON, columns: [PageColumn]) -> some View {
        VStack(alignment:.leading,spacing:5) {
            ForEach(columns,id:\.key) { column in
                let field = item[column.key]
                let amount = column.numeric ? format(field,percent:column.format == "percent") : (field?.stringValue ?? missing)
                Text(verbatim:column.label + "  " + amount).monospacedDigit().textSelection(.enabled)
            }
            if receipt.request.listing {
                let id = item.text("resource")
                let action = canSelect(id) ? L10n.lookup("analytics.select", language: language)
                                           : L10n.lookup("analytics.reviewAccess", language: language)
                Button(action) { select(id) }
            }
        }
        .padding(12).frame(maxWidth:.infinity,alignment:.leading)
        .background(palette.shade.color,in:.rect(cornerRadius:10))
    }
}
