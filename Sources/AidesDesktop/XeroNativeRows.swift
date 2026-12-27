import AidesCore
import SwiftUI

struct XeroNativeRows: View {
    let result: XeroNativeResult
    let chinese: Bool
    let allowed: Set<String>
    let perform: (XeroNativeRequest) -> Void
    let useWeek: () -> Void

    private func text(_ en: String, _ zh: String) -> String { chinese ? zh : en }

    private var status: String {
        switch result.status {
        case "ok":
            return result.next == nil ? text("Complete","完整") : text("More pages available","还有下一页")
        case "empty": return text("No matching records","没有符合条件的记录")
        case "partial" where result.operation == "organisations":
            return text("Incomplete list. Reload organisations before reviewing access.","组织列表不完整，请重新载入后再复核访问权限。")
        case "partial" where result.operation == "week":
            return text("Incomplete results. The bill count is unknown.", "结果不完整，应付笔数未知。")
        case "partial": return text("Incomplete. Narrow the period before relying on totals.","结果不完整。请缩短查询期间后再核对汇总。")
        case "forbidden":
            if result.operation == "profit" {
                return text("Report access denied. Check your Xero role and report permission. Approved invoices remain available.",
                            "报表访问被拒绝。请核对 Xero 角色和报表权限。仍可查看已授权的发票。")
            }
            return text("Access denied. Check the organisation and permitted actions.","访问被拒绝。请核对组织和获准操作。")
        case "rateLimited":
            guard let delay = result.value["retryAfter"]?.intValue else { return text("Rate limited. Retry later.","已限流。请稍后重试。") }
            return text("Rate limited. Retry in \(delay) seconds.","已限流。请在 \(delay) 秒后重试。")
        case "offline": return text("Offline. Reconnect and retry.","已离线。请恢复连接后重试。")
        case "disconnected":
            return text("Organisation disconnected. Reconnect under Settings → Accounts, then reload organisations.",
                        "组织已断开。请在设置 → 账户中重新连接，再载入组织列表。")
        default: return text("Unavailable. Retry the read or check the organisation.","暂不可用。请重试或核对组织。")
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(verbatim:status).desktopUIFont(.callout,weight:.medium)
            Text(verbatim:text("Checked ", "查询时间 ") + result.value.text("fetched"))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            if ["ok","empty","partial"].contains(result.status) {
                if !result.value.text("from").isEmpty {
                    Text(verbatim:result.value.text("from") + " – " + result.value.text("to") + " UTC")
                        .desktopUIFont(.callout).monospacedDigit()
                }
                content
                if ["invoices","profit"].contains(result.operation) {
                    NativeReportLine {
                        Button(text("Previous","上一页")) { perform(.turn(result.page - 1)) }.disabled(result.page < 2)
                        Text(verbatim:text("Page \(result.page)","第 \(result.page) 页"))
                        Button(text("Next","下一页")) { if let next = result.next { perform(.turn(next)) } }
                            .disabled(result.next == nil)
                    }
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch result.operation {
        case "invoices","invoice":
            if result.operation == "invoice" {
                Text(text("Original invoice retrieved from Xero","已从 Xero 重新读取发票原件")).desktopUIFont(.headline)
            }
            ForEach(result.rows,id:\.fieldID) { row in invoice(row) }
        case "profit":
            Text(result.value.text("basis") == "cash" ? text("Cash basis","收付实现制") : text("Accrual basis","权责发生制"))
                .desktopUIFont(.headline)
            let titles = result.value.strings("titles")
            ForEach(titles.indices,id:\.self) { index in Text(verbatim:titles[index]) }
            ForEach(result.rows.indices,id:\.self) { index in reportRow(result.rows[index]) }
        case "payables":
            ForEach(result.rows.indices,id:\.self) { index in
                let group = result.rows[index]
                let currency = group.text("currency")
                let count = group["count"]?.intValue.map(String.init) ?? "—"
                NativeReportLine {
                    Text(verbatim:currency + " " + group.text("balance")).desktopUIFont(.headline)
                    Text(text("\(count) outstanding","\(count) 笔未清"))
                }.monospacedDigit()
                Text(text("Largest balances","余额最高的账单")).desktopUIFont(.callout)
                ForEach(group.items("top"),id:\.fieldID) { row in invoice(row) }
            }
        case "week":
            if let count = result.value["count"]?.intValue {
                Text(verbatim:text("\(count) outstanding bills due","到期未清应付 \(count) 笔")).desktopUIFont(.headline)
            }
            if allowed.contains("invoices") {
                Button(text("Use these dates for payable invoices","将此区间用于应付发票")) { useWeek() }
                Text(text("Invoice lists also include paid and voided bills.","发票列表也包含已付和已作废的账单。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        default: EmptyView()
        }
    }

    private func invoice(_ row: ComponentJSON) -> some View {
        let side = row.text("side") == "payable" ? text("Payable","应付") : text("Receivable","应收")
        let state = switch row.text("state") {
        case "AUTHORISED": text("Authorised","已批准")
        case "PAID": text("Paid","已付清")
        case "VOIDED": text("Voided","已作废")
        default: "—"
        }
        return VStack(alignment:.leading,spacing:4) {
            Divider()
            NativeReportLine {
                Text(verbatim:row.text("number").isEmpty ? row.fieldID : row.text("number")).desktopUIFont(.headline)
                Text(side)
                Text(state)
            }
            LabeledContent(text("Due","到期日")) { Text(verbatim:row.text("due")) }
            amount(row,"balance",text("Balance","未清余额"))
            DisclosureGroup(text("Amounts in original currency","原币明细")) {
                if !row.text("number").isEmpty {
                    Text(verbatim:row.fieldID).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
                amount(row,"total",text("Total","总额"))
                amount(row,"tax",text("Tax","税额"))
                amount(row,"paid",text("Paid","已付"))
                amount(row,"credited",text("Credited","已抵扣"))
            }
            if result.operation != "invoice", allowed.contains("invoice") {
                Button(text("Read original in Xero","重读 Xero 原件")) { perform(.original(row.fieldID)) }
                    .accessibilityHint(Text(verbatim:row.fieldID))
            }
        }.monospacedDigit()
    }

    private func amount(_ row: ComponentJSON, _ key: String, _ label: String) -> some View {
        LabeledContent(label) {
            Text(verbatim:row[key]?.stringValue.map { row.text("currency") + " " + $0 } ?? "—")
        }
    }

    private func reportRow(_ row: ComponentJSON) -> some View {
        let kind = row.text("kind")
        let depth = min(8,max(0,row["depth"]?.intValue ?? 0))
        let summary = kind == "SummaryRow"
        return VStack(alignment:.leading) {
            if summary { Divider() }
            HStack(alignment:.firstTextBaseline) {
                Text(verbatim:row.text("label"))
                Spacer(minLength:8)
                if kind != "Section" {
                    Text(verbatim:row["value"]?.stringValue ?? "—").monospacedDigit()
                }
            }
            .desktopUIFont(.body,weight:kind == "Row" ? .regular : .semibold)
            .accessibilityElement(children:.combine)
            .accessibilityHint(summary ? text("Subtotal","小计") : text("Level \(depth + 1)","第 \(depth + 1) 层"))
        }.padding(.leading,CGFloat(depth) * 12)
    }
}
