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
    let language: AppLanguage
    let select: (StripeNativeControls.Intent) -> Void

    var status: String {
        switch result.status {
        case "ok": L10n.text("Read complete", id: "stripe.read", language: language)
        case "empty": L10n.text("No matching records on this page", id: "stripe.empty", language: language)
        case "partial":
            L10n.text("Incomplete scan. Some records may be missing.", id: "stripe.partial", language: language)
        case "offline": L10n.text("Offline. Reconnect and try again.", id: "stripe.offline", language: language)
        case "rateLimited": L10n.text("Stripe temporarily limited requests.", id: "stripe.rateLimited", language: language)
        case "forbidden":
            L10n.text("Access denied. Check the sandbox key’s read permissions.", id: "stripe.denied", language: language)
        default: L10n.text("Stripe is unavailable. Try again later.", id: "stripe.unavailable", language: language)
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
                Text(L10n.text("Invoice reconciliation", id: "stripe.reconciliation", language: language)).desktopUIFont(.headline)
                Text(verbatim:L10n.text("\(code) minor units", id: "stripe.minorUnits", language: language))
            }
            amount(L10n.text("Paid on invoice", id: "stripe.paid", language: language),"invoicePaid")
            amount(L10n.text("Outstanding", id: "stripe.outstanding", language: language),"remaining")
            amount(L10n.text("Paid allocations across all pages", id: "stripe.allocated", language: language),"allocated")
            if let matched = value["matched"]?.boolValue {
                if matched {
                    Label(L10n.text("Allocations match the paid amount", id: "stripe.matched", language: language),systemImage:"checkmark.circle")
                } else {
                    Label(L10n.text("Paid amounts differ. Check the original invoice.", id: "stripe.mismatch", language: language),
                          systemImage:"exclamationmark.triangle").foregroundStyle(DesktopWarning())
                }
            } else {
                Text(verbatim:L10n.text("Allocation total and match are unknown.", id: "stripe.unknown", language: language))
                    .foregroundStyle(DesktopSecondary())
            }
        }
    }

    @ViewBuilder private var controls: some View {
        if let page = result.page, result.completeScan || result.status == "partial" {
            NativeReportLine {
                if page > 1 {
                    Button(L10n.text("Previous", id: "stripe.previous", language: language)) { select(.turn(page - 1)) }
                        .accessibilityIdentifier("stripe-previous")
                }
                Text(verbatim:L10n.text("Page \(page.formatted(.number.locale(L10n.locale)))", id: "stripe.page", language: language)).monospacedDigit()
                if let next = result.next {
                    Button(L10n.text("Next page", id: "stripe.next", language: language)) { select(.turn(next)) }
                        .accessibilityIdentifier("stripe-next")
                }
            }
            .buttonStyle(.desktopFlat)
        }
        if let first = result.rows.first, result.selecting(first.fieldID,allowed:allowed) != nil {
            let invoice = result.operation == "invoices"
            let label = invoice ? L10n.text("Fill invoice ID for allocations", id: "stripe.fillInvoice", language: language)
                                : L10n.text("Fill payment ID for charge attempts", id: "stripe.fillPayment", language: language)
            DesktopPicker(label, selection: Binding(
                get: { "" }, set: { select(.prefill($0)) }),
                options: result.rows.map { DesktopOption($0.fieldID, $0.fieldID) },
                placeholder: L10n.text("Choose an ID", id: "stripe.chooseId", language: language))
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
                Text(verbatim:L10n.plural("stripe.retry", count: seconds, language: language))
            }
            if let start = value["from"]?.stringValue, let end = value["to"]?.stringValue {
                Text(verbatim:L10n.text("Created \(start) – \(end) UTC", id: "stripe.created", language: language))
            }
            NativeReportLine {
                Text(L10n.text("Stripe sandbox", id: "stripe.sandbox", language: language))
                Text(verbatim:L10n.text("Checked \(value.text("fetched"))", id: "stripe.checked", language: language))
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
