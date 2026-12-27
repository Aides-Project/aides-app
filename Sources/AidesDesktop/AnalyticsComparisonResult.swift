import AidesCore
import SwiftUI

struct AnalyticsComparisonResult: View {
    let report: ComponentJSON

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if report.text("domain") == "mismatch" {
                warning(ccText("Different domains. Check the selected property and site before comparing.",
                               "两个域名不匹配。请先复核所选属性和站点。"))
            } else if report.text("domain") == "unverified", report["columns"]?.objectValue?.count == 2 {
                warning(ccText("Site match unverified. Check the property and site URL.",
                               "无法确认站点匹配，请核对属性和站点网址。"))
            }
            if report.text("status") == "partial" {
                warning(ccText("Some data is missing or incomplete.", "部分数据缺失或不完整。"))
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
            column(ga, source: "GA4", title: ccText("Google organic sessions", "Google 自然搜索会话数"))
        }
        if let sc = report["columns"]?["searchconsole"] {
            column(sc, source: "Search Console", title: ccText("Final clicks", "已定稿点击数"))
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
                    period(row, key: "current", title: ccText("Current", "本期"))
                    period(row, key: "previous", title: ccText("Previous", "前期"))
                }
                if let delta = row["delta"]?.intValue {
                    let amount = delta.formatted(.number.sign(strategy: .always()).locale(L10n.locale))
                    if case let .number(change) = row["change"] {
                        let fraction = change.formatted(.percent.precision(.fractionLength(1)).locale(L10n.locale))
                        Text(verbatim: ccText("Change", "变化") + "  " + amount + "  (" + fraction + ")")
                    } else if row.flag("zeroBaseline") {
                        Text(verbatim: ccText("Change", "变化") + "  " + amount)
                        Text(ccText("Zero baseline. No percentage.", "基期为零，无法计算变化率。"))
                    }
                }
                Text(verbatim: ccText("Fetched", "获取时间") + "  " + row.text("fetched"))
                    .foregroundStyle(DesktopSecondary()).desktopUIFont(.caption)
            }
            if let problem = Self.notice(row) { warning(problem).foregroundStyle(DesktopSecondary()) }
        }
        .frame(idealWidth: 310, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func period(_ row: ComponentJSON, key: String, title: String) -> some View {
        let text = row[key]?.intValue?.formatted(.number.locale(L10n.locale)) ?? ccText("No data", "无数据")
        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title + "  " + text).monospacedDigit()
            Text(verbatim: row.text(key + "Start") + " – " + row.text(key + "End"))
                .foregroundStyle(DesktopSecondary()).desktopUIFont(.callout)
        }
    }

    static func notice(_ row: ComponentJSON) -> String? {
        switch row.text("status") {
        case "ok": nil
        case "empty": ccText("No measurements in these periods.", "这两个周期均无实测数据。")
        case "partial" where row.flag("stale"): ccText("Data may be out of date.", "数据可能已过期。")
        case "partial" where row.flag("thresholded"): ccText("Some values were withheld.", "部分数据因阈值限制而隐藏。")
        case "partial" where row.flag("sampled"): ccText("Sampled data.", "数据经过采样。")
        case "partial": ccText("Incomplete data. Try an earlier end date.", "数据不完整，请尝试更早的截止日期。")
        case "denied": ccText("Review source access and reconnect.", "请复核来源权限并重新连接。")
        case "rateLimited": ccText("Rate limited. Try later.", "已触及频率限制，请稍后再试。")
        case "offline": ccText("Offline. Check the connection.", "当前离线，请检查连接。")
        case "invalid": ccText("Could not verify the report.", "无法核验报表。")
        default: ccText("Unavailable. Try again later.", "暂不可用，请稍后再试。")
        }
    }
}
