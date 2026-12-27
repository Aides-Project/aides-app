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
    private var chinese: Bool { page.copy.languages.first == "zh-Hans" }
    private func text(_ en: String, _ zh: String) -> String { chinese ? zh : en }
    private var missing: String { text("No data","无数据") }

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
                        Text(text("Exact query","完全匹配的关键词"))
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
                Text(text("Retry after \(retry) seconds.","请在 \(retry) 秒后重试。"))
            }
            if value.flag("sampled") { Text(text("Sampled data","数据经过采样")) }
            if value.flag("thresholded") { Text(text("Some values were withheld.","部分数值因阈值限制而隐藏。")) }
            if value.flag("otherRow") { Text(text("Some values are grouped as (other).","部分数值合并在（其他）行。")) }
            if value.flag("topRowsOnly") {
                Text(text("Only top rows are shown. Both totals are queried separately.",
                          "下方仅显示主要行，两期总量分别查询。")).foregroundStyle(DesktopSecondary())
            }
            Text(verbatim: text("Fetched ", "获取时间 ") + value.text("fetched"))
                .foregroundStyle(DesktopSecondary()).desktopUIFont(.caption)
            if let index = receipt.page {
                NativeReportLine {
                    if index > 1 { Button(text("Previous page","上一页")) { turn(index-1) } }
                    Text(text("Page \(index)","第 \(index) 页")).monospacedDigit()
                    if let next = receipt.next { Button(text("Next page","下一页")) { turn(next) } }
                }
                if receipt.rows.isEmpty && receipt.status == "ok" {
                    Text(receipt.request.listing ? text("No resources on this page.", "本页没有资源。") :
                         text("No detail rows on this page.","本页没有明细行。")).foregroundStyle(DesktopSecondary())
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
        if !ga { return text("Final Google web search clicks","已定稿的 Google 网页搜索点击量") }
        return value.text("traffic") == "organic" ? "google / organic" : text("All traffic","全部流量")
    }

    private var notice: String? {
        switch receipt.status {
        case "ok": nil
        case "empty" where receipt.request.listing && (receipt.page ?? 1) > 1:
            text("No resources on this page.", "本页没有资源。")
        case "empty" where receipt.request.listing: text("No accessible resources in this account.","此账号暂无可访问资源。")
        case "empty": text("No measurements for these periods.","这两个周期没有实测值。")
        case "partial" where receipt.request.listing:
            text("Only some resources were returned.", "仅返回部分资源。")
        case "partial": text("Incomplete results. Try an earlier end date.","结果不完整，请尝试更早的截止日期。")
        case "offline": text("Offline. Check your connection.","当前离线，请检查连接。")
        case "rateLimited": text("Rate limited.","已触及频率限制。")
        default: text("Source unavailable. Try later.","来源暂不可用，请稍后重试。")
        }
    }

    @ViewBuilder private var periods: some View {
        period("previous",title:text("Previous","前期"))
        period("current",title:text("Current","本期"))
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
            metric(ga ? text("Sessions","会话") : text("Clicks","点击"),format(value[key]))
            if !ga {
                metric(text("Impressions","曝光"),format(value[key+"Impressions"]))
                metric(text("CTR","点击率"),format(value[key+"CTR"],percent:true))
                metric(text("Avg. position","平均排名"),format(value[key+"Position"]))
            }
        }.padding(12).background(palette.shade.color,in:.rect(cornerRadius:10))
    }

    @ViewBuilder private var change: some View {
        if receipt.status == "ok", let previous = value["previous"]?.intValue,
           let delta = value["delta"]?.intValue {
            let signed = delta.formatted(.number.sign(strategy:.always()).locale(L10n.locale))
            metric(ga ? text("Session change","会话变化") : text("Click change","点击变化"),signed)
            if previous == 0 {
                Text(text("Zero baseline. No percentage.","基期为零，无法计算变化率。")).foregroundStyle(DesktopSecondary())
            } else if case let .number(percent) = value["changePercent"] {
                metric(text("Relative change","变化率"),format(.number(percent / 100),percent:true))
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
                Button(canSelect(id) ? text("Select","选择") : text("Review access…","复核访问权限…")) { select(id) }
            }
        }
        .padding(12).frame(maxWidth:.infinity,alignment:.leading)
        .background(palette.shade.color,in:.rect(cornerRadius:10))
    }
}
