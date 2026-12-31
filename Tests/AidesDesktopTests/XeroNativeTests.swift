import AidesCore
import SwiftUI
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct XeroNativeTests {
    typealias J = ComponentJSON
    let tenant = UUID().uuidString.lowercased()
    let invoice = UUID().uuidString.lowercased()
    let other = UUID().uuidString.lowercased()
    let operations: Set<String> = Set(XeroNativeAccess.inputs.keys)

    func form(_ operation: String) throws -> ComponentActionForm {
        var form = ComponentActionForm()
        form.fields = .object(["resource":.string(tenant),"from":.string("2024-02-01"),"to":.string("2024-02-29"),
                               "side":.string("payable"),"basis":.string("cash"),"id":.string(invoice),"page":.string("1")])
        _ = try form.begin(.object(["id":.string(operation)]),row:.null,data:[:])
        form.result = .object(["source":.string("xero"),"status":.string("ok"),"fetched":.string("2024-02-21T00:00:00Z"),
                               "items":.array([]),"tenant":.string(tenant)])
        return form
    }

    func item(_ id: String) -> J {
        .object(["id":.string(id),"side":.string("payable"),"number":.string("same"),"currency":.string("JPY"),
                 "paid":.string("0"),"credited":.string("100"),"balance":.string("9900")])
    }

    @Test func invoiceCopyKeepsStatusAndAmountDistinct() {
        #expect(L10n.lookup("xero.invoice.status.paid", language: .simplifiedChinese) == "已付清")
        #expect(L10n.lookup("xero.invoice.amount.paid", language: .simplifiedChinese) == "已付")
        #expect(L10n.plural("xero.outstanding.due", count: 1, language: .english) == "1 outstanding bill due")
        #expect(L10n.plural("xero.outstanding.due", count: 2, language: .english) == "2 outstanding bills due")
        #expect(L10n.plural("xero.outstanding.due", count: 0, language: .simplifiedChinese) == "到期未清应付 0 笔")
    }

    @Test func invoiceMustBeOnThisPageInThisOrganisation() throws {
        var f = try form("invoices")
        f.result = f.result?.updating("side",.string("payable")).updating("from",f.fields["from"])
            .updating("to",f.fields["to"]).updating("items",.array([item(invoice),item(other)])).updating("next",.string("2"))
        func prepare(_ r: XeroNativeRequest) -> J? { r.prepare(f,allowed:operations,tenants:[tenant])?.1 }
        #expect(prepare(.original(invoice))?.text("id") == invoice)
        #expect(prepare(.original("same")) == nil)
        #expect(prepare(.read("invoice")) == nil)
        #expect(prepare(.turn(2))?.text("page") == "2")
        #expect(prepare(.turn(3)) == nil && prepare(.turn(0)) == nil)
        #expect(XeroNativeRequest.original(invoice).prepare(f,allowed:["invoice"],tenants:[tenant]) == nil)
        #expect(XeroNativeRequest.original(invoice).prepare(f,allowed:operations,tenants:[other]) == nil)
        f.result = f.result?.updating("tenant",.string(other))
        #expect(prepare(.original(invoice)) == nil)
        f.fields = f.fields.updating("resource",.string(other))
        #expect(f.result == nil)
        var original = try form("invoice")
        original.result = original.result?.updating("items",.array([item(other)]))
        #expect(XeroNativeResult(original) == nil)
        original.result = original.result?.updating("items",.array([item(invoice)]))
        #expect(XeroNativeResult(original)?.rows.first?.text("credited") == "100")
    }

    @Test func topThreePerCurrencyAreNeverEstimated() throws {
        var f = try form("payables")
        let top = [item(invoice),item(other),item(UUID().uuidString.lowercased())]
        let group = J.object(["currency":.string("JPY"),"count":.number(9),"balance":.string("123456789012345678.00000001"),
                              "top":.array(top)])
        f.result = f.result?.updating("from",f.fields["from"]).updating("to",f.fields["to"]).updating("items",.array([group]))
        #expect(XeroNativeResult(f)?.rows.first?["balance"] == group["balance"])
        #expect(XeroNativeResult(f)?.containsInvoice(other) == true)
        f.result = f.result?.updating("items",.array([group.updating("currency",.string("USD"))]))
        #expect(XeroNativeResult(f) == nil)
        f.result = f.result?.updating("items",.array([group])).updating("status",.string("partial"))
        #expect(XeroNativeResult(f) == nil)
        f.result = f.result?.updating("items",.array([]))
        #expect(XeroNativeResult(f)?.status == "partial")
    }

    @Test func profitPagesKeepBasisIntervalAndHierarchy() throws {
        var f = try form("profit")
        let rows = ["Section","Row","SummaryRow"].map { J.object(["kind":.string($0),"depth":.number(2)]) }
        f.result = f.result?.updating("from",f.fields["from"]).updating("to",f.fields["to"])
            .updating("basis",.string("cash")).updating("titles",.array([.string("P&L")]))
            .updating("items",.array(rows)).updating("next",.string("2"))
        #expect(XeroNativeResult(f)?.rows == rows)
        let next = try #require(XeroNativeRequest.turn(2).prepare(f,allowed:["profit"],tenants:[tenant]))
        #expect(next.1.text("basis") == "cash" && next.1.text("to") == "2024-02-29")
        f.result = f.result?.updating("basis",.string("accrual"))
        #expect(XeroNativeResult(f) == nil)
        f.result = .object(["source":.string("xero"),"fetched":.string("2024-02-21T00:00:00Z"),
                           "status":.string("forbidden"),"items":.array([])])
        #expect(XeroNativeResult(f)?.status == "forbidden")
        #expect(XeroNativeRequest.read("invoices").prepare(f,allowed:["invoices"],tenants:[tenant]) != nil)
        #expect(XeroNativeRequest.read("profit").prepare(f,allowed:["invoices"],tenants:[tenant]) == nil)
        #expect(!XeroNativePeriod.valid(f.fields.updating("to",.string("2024-02-30"))))
        #expect(!XeroNativePeriod.valid(f.fields.updating("to",.string("2025-02-01"))))
        #expect(XeroNativePeriod.month(f.fields,now:try #require(XeroNativePeriod.date("2024-02-08"))) == f.fields)
    }

    @Test func removedResourcesAndWrongConnectionsNeverReturn() throws {
        let id = J.string(UUID().uuidString)
        let view = J.object(["enabled":.bool(true),"kind":.string("view"),"entry":.string("xero"),"area":.string("A"),
                            "installation":.string("I"),"connector":.string("C"),"connectorVersion":.number(2)])
        let connector = J.object(["enabled":.bool(true),"kind":.string("connector"),"id":.string("C"),"entry":.string("xero"),
            "area":.string("A"),"installation":.string("I"),"version":.number(2),"connection":id,
            "resources":.array([.string(tenant),.string(other)])])
        let account = J.object(["id":id,"method":.string("oauth"),"entry":.string("xero"),"declaration":.string("xero"),
            "installation":.string("I"),"origin":.string("https://api.xero.com")])
        func resources(_ connection: J) -> [String]? {
            XeroNativeAccess.resources(view,connector:connection,account:account)
        }
        #expect(resources(connector) == [tenant,other])
        let widget = view.updating("kind",.string("widget"))
        #expect(XeroNativeAccess.resources(widget,connector:connector,account:account) == nil)
        #expect(XeroNativeAccess.resources(widget,connector:connector,account:account,kind:"widget") == [tenant,other])
        for key in ["area","installation","version","connection","entry","enabled","dataPurposes"] {
            #expect(resources(connector.updating(key,.array([]))) == nil)
        }
        #expect(resources(connector.updating("resources",.array([]))) == [])
        let rules = J.object([other:.array([.string("display")])])
        #expect(resources(connector.updating("resourcePurposes",rules)) == [other])
    }
}


extension XeroNativeTests {
    @Test func incompleteWeekCannotBeTreatedAsZero() throws {
        var week = try form("week")
        week.result = week.result?.updating("tenant",nil).updating("from",.string("2024-02-19"))
            .updating("to",.string("2024-02-25"))
        #expect(XeroNativeResult(week) == nil)
        week.result = week.result?.updating("status",.string("partial"))
        #expect(XeroNativeResult(week)?.status == "partial")
        week.result = week.result?.updating("count",.number(0))
            .updating("items",.array([.object(["count":.number(0)])]))
        #expect(XeroNativeResult(week) == nil)
        week.result = week.result?.updating("status",.string("ok"))
        #expect(XeroNativeResult(week)?.value["count"]?.intValue == 0)
    }

    @Test func directoryAndRecoverableFailures() throws {
        var directory = try form("organisations")
        let row = J.object(["id":.string(tenant),"name":.string("Demo")])
        let different = row.updating("id",.string(other))
        directory.result = directory.result?.updating("tenant",nil).updating("items",.array([row,different]))
        #expect(XeroNativeResult(directory)?.rows.count == 2)
        #expect(XeroNativeRequest.read("organisations").prepare(directory,allowed:["organisations"],tenants:[]) != nil)
        #expect(XeroNativeRequest.read("invoices").prepare(directory,allowed:["invoices"],tenants:[]) == nil)
        directory.result = directory.result?.updating("items",.array([row,row]))
        #expect(XeroNativeResult(directory) == nil)
        for status in ["forbidden","rateLimited","disconnected","offline","unavailable"] {
            directory.result = directory.result?.updating("status",.string(status)).updating("items",.array([]))
            #expect(XeroNativeResult(directory)?.status == status)
            directory.result = directory.result?.updating("items",.array([row]))
            #expect(XeroNativeResult(directory) == nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_XERO_RENDER"] == "1"))
    func renderNativeResults() throws {
        var original = try form("invoice")
        let row = item(invoice).updating("due",.string("2024-02-29"))
            .updating("state",.string("AUTHORISED")).updating("number",.string("Long demo bill · 演示发票 1234"))
        original.result = original.result?.updating("items",.array([row]))
        var profit = try form("profit")
        let rows = ["Section","Row","SummaryRow"].map { kind in
            J.object(["kind":.string(kind),"depth":.number(2),"label":.string("Operating costs · 营业成本"),
                      "value":.string("123456789.009")])
        }
        profit.result = profit.result?.updating("from",profit.fields["from"]).updating("to",profit.fields["to"])
            .updating("basis",.string("cash")).updating("titles",.array([.string("Demo P&L")]))
            .updating("items",.array(rows)).updating("next",.string("2"))
        var payables = try form("payables")
        let group = J.object(["currency":.string("JPY"),"count":.number(4),"balance":.string("39900"),
                              "top":.array([row,item(other),item(UUID().uuidString.lowercased())])])
        payables.result = payables.result?.updating("from",payables.fields["from"]).updating("to",payables.fields["to"])
            .updating("items",.array([group]))
        for form in [original,profit,payables] {
            let result = try #require(XeroNativeResult(form))
            for language in [AppLanguage.english, .simplifiedChinese] {
                for scheme in [ColorScheme.light,.dark] {
                    for size in [13,20] {
                        for width in [280,540] {
                            let view = XeroNativeRows(result:result,language: language,allowed:operations,
                                                      perform:{ _ in },useWeek:{})
                                .frame(width:CGFloat(width))
                                .environment(\.desktopTypography,DesktopTypography(ui:size))
                                .environment(\.colorScheme,scheme)
                            let image = try #require(ImageRenderer(content:view).cgImage)
                            #expect(image.width == width && image.height > 100)
                        }
                    }
                }
            }
        }
    }
}
