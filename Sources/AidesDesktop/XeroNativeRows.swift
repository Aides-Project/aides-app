import AidesCore
import SwiftUI

struct XeroNativeRows: View {
    let result: XeroNativeResult
    let language: AppLanguage
    let allowed: Set<String>
    let perform: (XeroNativeRequest) -> Void
    let useWeek: () -> Void

    private var status: String {
        switch result.status {
        case "ok":
            return result.next == nil
                ? L10n.text("Complete", id: "xero.result.complete", language: language)
                : L10n.text("More pages available", language: language)
        case "empty": return L10n.text("No matching records", language: language)
        case "partial" where result.operation == "organisations":
            return L10n.text("Incomplete list. Reload organisations before reviewing access.", language: language)
        case "partial" where result.operation == "week":
            return L10n.text("Incomplete results. The bill count is unknown.", language: language)
        case "partial": return L10n.text("Incomplete. Narrow the period before relying on totals.", language: language)
        case "forbidden":
            if result.operation == "profit" {
                return L10n.text("Report access denied. Check your Xero role and report permission. Approved invoices remain available.", language: language)
            }
            return L10n.text("Access denied. Check the organisation and permitted actions.", language: language)
        case "rateLimited":
            guard let delay = result.value["retryAfter"]?.intValue else { return L10n.text("Rate limited. Retry later.", language: language) }
            return L10n.plural("xero.rateLimit.retry", count: delay, language: language)
        case "offline": return L10n.text("Offline. Reconnect and retry.", language: language)
        case "disconnected":
            return L10n.text("Organisation disconnected. Reconnect under Settings → Accounts, then reload organisations.", language: language)
        default: return L10n.text("Unavailable. Retry the read or check the organisation.", language: language)
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(verbatim:status).desktopUIFont(.callout,weight:.medium)
            let fetched = result.value.text("fetched")
            Text(verbatim: L10n.text("Checked \(fetched)", language: language))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            if ["ok","empty","partial"].contains(result.status) {
                if !result.value.text("from").isEmpty {
                    let from = result.value.text("from"), to = result.value.text("to")
                    Text(verbatim: L10n.text("\(from) – \(to) UTC", language: language))
                        .desktopUIFont(.callout).monospacedDigit()
                }
                content
                if ["invoices","profit"].contains(result.operation) {
                    NativeReportLine {
                        Button(L10n.text("Previous", id: "xero.page.previous", language: language)) {
                            perform(.turn(result.page - 1))
                        }.disabled(result.page < 2)
                        let page = result.page.formatted(.number.locale(L10n.locale))
                        Text(verbatim: L10n.text("Page \(page)", language: language))
                        Button(L10n.text("Next", id: "xero.page.next", language: language)) {
                            if let next = result.next { perform(.turn(next)) }
                        }.disabled(result.next == nil)
                    }
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch result.operation {
        case "invoices","invoice":
            if result.operation == "invoice" {
                Text(L10n.text("Original invoice retrieved from Xero", language: language)).desktopUIFont(.headline)
            }
            ForEach(result.rows,id:\.fieldID) { row in invoice(row) }
        case "profit":
            Text(result.value.text("basis") == "cash" ? L10n.text("Cash basis", language: language) : L10n.text("Accrual basis", language: language))
                .desktopUIFont(.headline)
            let titles = result.value.strings("titles")
            ForEach(titles.indices,id:\.self) { index in Text(verbatim:titles[index]) }
            ForEach(result.rows.indices,id:\.self) { index in reportRow(result.rows[index]) }
        case "payables":
            ForEach(result.rows.indices,id:\.self) { index in
                let group = result.rows[index]
                let currency = group.text("currency")
                let count = group["count"]?.intValue.map {
                    L10n.plural("xero.outstanding.count", count: $0, language: language)
                }
                NativeReportLine {
                    Text(verbatim:currency + " " + group.text("balance")).desktopUIFont(.headline)
                    Text(verbatim: count ?? "—")
                }.monospacedDigit()
                Text(L10n.text("Largest balances", language: language)).desktopUIFont(.callout)
                ForEach(group.items("top"),id:\.fieldID) { row in invoice(row) }
            }
        case "week":
            if let count = result.value["count"]?.intValue {
                Text(verbatim: L10n.plural("xero.outstanding.due", count: count, language: language)).desktopUIFont(.headline)
            }
            if allowed.contains("invoices") {
                Button(L10n.text("Use these dates for payable invoices", language: language)) { useWeek() }
                Text(L10n.text("Invoice lists also include paid and voided bills.", language: language))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        default: EmptyView()
        }
    }

    private func invoice(_ row: ComponentJSON) -> some View {
        let side = row.text("side") == "payable" ? L10n.text("Payable", language: language) : L10n.text("Receivable", language: language)
        let state = switch row.text("state") {
        case "AUTHORISED": L10n.text("Authorised", language: language)
        case "PAID": L10n.text("Paid", id: "xero.invoice.status.paid", language: language)
        case "VOIDED": L10n.text("Voided", language: language)
        default: "—"
        }
        return VStack(alignment:.leading,spacing:4) {
            Divider()
            NativeReportLine {
                Text(verbatim:row.text("number").isEmpty ? row.fieldID : row.text("number")).desktopUIFont(.headline)
                Text(side)
                Text(state)
            }
            LabeledContent(L10n.text("Due", id: "xero.invoice.due", language: language)) { Text(verbatim:row.text("due")) }
            amount(row,"balance",L10n.text("Balance", id: "xero.invoice.balance", language: language))
            DisclosureGroup(L10n.text("Amounts in original currency", language: language)) {
                if !row.text("number").isEmpty {
                    Text(verbatim:row.fieldID).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
                amount(row,"total",L10n.text("Total", id: "xero.invoice.total", language: language))
                amount(row,"tax",L10n.text("Tax", language: language))
                amount(row,"paid",L10n.text("Paid", id: "xero.invoice.amount.paid", language: language))
                amount(row,"credited",L10n.text("Credited", language: language))
            }
            if result.operation != "invoice", allowed.contains("invoice") {
                Button(L10n.text("Read original in Xero", language: language)) { perform(.original(row.fieldID)) }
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
        let level = (depth + 1).formatted(.number.locale(L10n.locale))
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
            .accessibilityHint(summary ? L10n.text("Subtotal", language: language) : L10n.text("Level \(level)", language: language))
        }.padding(.leading,CGFloat(depth) * 12)
    }
}
