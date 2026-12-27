import AidesCore
import SwiftUI

struct StripeNativeControls {
    enum Intent {
        case turn(Int)
        case prefill(String)
    }
    let allowed: Set<String>
    let result: StripeNativeResult?
    let select: (Intent) -> Void
}

/// The generic row table cannot tell a failed scan from an empty one. Keep
/// status, coverage and whole-invoice amounts adjacent to the relevant form.
struct StripeNativeSummary: View {
    let result: StripeNativeResult
    let allowed: Set<String>
    let chinese: Bool
    let select: (StripeNativeControls.Intent) -> Void

    private func copy(_ english: String, _ simplified: String) -> String { chinese ? simplified : english }

    var status: String {
        switch result.status {
        case "ok": copy("Read complete", "已读取")
        case "empty": copy("No matching records on this page", "本页没有匹配记录")
        case "partial":
            copy("Incomplete scan. Some records may be missing.", "扫描不完整，可能缺少记录。")
        case "offline": copy("Offline. Reconnect and try again.", "当前离线。请联网后重试。")
        case "rateLimited": copy("Stripe temporarily limited requests.", "Stripe 已暂时限制请求。")
        case "forbidden":
            copy("Access denied. Check the sandbox key’s read permissions.", "访问被拒。请检查沙箱密钥的读取权限。")
        default: copy("Stripe is unavailable. Try again later.", "Stripe 暂时不可用，请稍后重试。")
        }
    }

    private var value: ComponentJSON { result.output }

    @ViewBuilder private func amount(_ title: String, _ key: String) -> some View {
        if let minor = value[key]?.intValue {
            HStack(alignment:.firstTextBaseline) {
                Text(verbatim:title).foregroundStyle(DesktopSecondary())
                Spacer(minLength:8)
                Text(verbatim:String(minor)).monospacedDigit().textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var reconciliation: some View {
        if result.operation == "allocations", let code = value["currency"]?.stringValue {
            Divider()
            NativeReportLine {
                Text(copy("Invoice reconciliation", "发票核对")).desktopUIFont(.headline)
                Text(verbatim:copy(code + " minor units", code + " 最小货币单位"))
            }
            amount(copy("Paid on invoice","发票已付"),"invoicePaid")
            amount(copy("Outstanding","未付余额"),"remaining")
            amount(copy("Paid allocations across all pages","全部页面的已付分摊合计"),"allocated")
            if let matched = value["matched"]?.boolValue {
                if matched {
                    Label(copy("Allocations match the paid amount","分摊合计与发票已付金额一致"),systemImage:"checkmark.circle")
                } else {
                    Label(copy("Paid amounts differ. Check the original invoice.","金额不一致，请核对发票原件。"),
                          systemImage:"exclamationmark.triangle").foregroundStyle(DesktopWarning())
                }
            } else {
                Text(verbatim:copy("Allocation total and match are unknown.","分摊合计与核对结果未知。"))
                    .foregroundStyle(DesktopSecondary())
            }
        }
    }

    @ViewBuilder private var controls: some View {
        if let page = result.page, result.completeScan || result.status == "partial" {
            NativeReportLine {
                if page > 1 {
                    Button(copy("Previous","上一页")) { select(.turn(page - 1)) }
                        .accessibilityIdentifier("stripe-previous")
                }
                Text(verbatim:copy("Page \(page)", "第 \(page) 页")).monospacedDigit()
                if let next = result.next {
                    Button(copy("Next page", "下一页")) { select(.turn(next)) }
                        .accessibilityIdentifier("stripe-next")
                }
            }
            .buttonStyle(.desktopFlat)
        }
        if let first = result.rows.first, result.selecting(first.fieldID,allowed:allowed) != nil {
            let invoice = result.operation == "invoices"
            let label = invoice ? copy("Fill invoice ID for allocations","为分摊核对填入发票 ID")
                                : copy("Fill payment ID for charge attempts","为扣款尝试填入支付 ID")
            DesktopPicker(label, selection: Binding(
                get: { "" }, set: { select(.prefill($0)) }),
                options: result.rows.map { DesktopOption($0.fieldID, $0.fieldID) },
                placeholder: copy("Choose an ID", "选择 ID"))
            .accessibilityIdentifier("stripe-prefill")
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            if result.completeScan {
                Label(status,systemImage:result.rows.isEmpty ? "magnifyingglass" : "checkmark.circle")
            } else {
                Label(status,systemImage:"exclamationmark.triangle").foregroundStyle(DesktopWarning())
            }
            if let seconds = value["retryAfter"]?.intValue {
                Text(verbatim:copy("Retry after \(seconds) seconds.", "请在 \(seconds) 秒后重试。"))
            }
            if let start = value["from"]?.stringValue, let end = value["to"]?.stringValue {
                Text(verbatim:copy("Created ", "创建时间 ") + start + " – " + end + " UTC")
            }
            NativeReportLine {
                Text(copy("Stripe sandbox", "Stripe 沙箱"))
                Text(verbatim:copy("Checked ", "查询时间 ") + value.text("fetched"))
            }.desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            reconciliation
            controls
        }
        .fixedSize(horizontal:false,vertical:true)
        .frame(maxWidth:.infinity,alignment:.leading)
        .privacySensitive()
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("stripe-result-" + result.operation)
    }
}
