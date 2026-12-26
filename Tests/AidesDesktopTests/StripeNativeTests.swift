import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct StripeNativeTests {
    typealias J = ComponentJSON
    let account = "acct_Test42"

    func submit(_ name: String, _ rows: [J] = [], _ extra: [String:J] = [:]) throws -> ComponentActionForm {
        var form = ComponentActionForm()
        let inputs = try #require(StripeNativeAccess.inputs[name])
        form.fields = .object(["resource":.string(account),"from":.string(""),"to":.string(""),"currency":.string(""),
            "page":.string("1"),"allocationPage":.string("2"),"chargePage":.string("2"),
            "invoice":.string("in_A"),"payment":.string("pi_A"),"invoiceState":.string("partialOverdue"),
            "paymentState":.string("all"),"subscriptionState":.string("all")])
        let action = J.object(["id":.string(name),"operation":.string(name),
                               "input":.object(inputs.mapValues { .string("$state." + $0) })])
        _ = try form.begin(action,row:.null,data:[:])
        var result: [String:J] = ["source":.string("stripe"),"environment":.string("sandbox"),"unit":.string("minor"),
            "fetched":.string("2026-11-30T02:00:00Z"),"items":.array(rows),"status":.string(rows.isEmpty ? "empty" : "ok")]
        if inputs["from"] != nil { result["from"] = .string("2026-11-01"); result["to"] = .string("2026-11-30") }
        form.result = .object(result.merging(extra) { _, new in new })
        return form
    }

    var header: [String:J] {
        ["invoicePaid":.number(600),"remaining":.number(400),"allocated":.number(600),"matched":.bool(true),
         "currency":.string("JPY")]
    }

    @Test func allocationsAndMissingData() throws {
        let first = J.object(["id":.string("inpay_1"),"invoice":.string("in_A"),"currency":.string("JPY"),
                              "paid":.number(200),"payment":.string("pi_A")])
        let second = first.updating("id",.string("inpay_2")).updating("paid",.number(400))
        let form = try submit("allocations",[first,second],header)
        let read = try #require(StripeNativeResult(form,account:account))
        #expect(read.output["matched"] == .bool(true))
        #expect(read.turning(to:1)?.text("allocationPage") == "1")
        #expect(read.turning(to:3) == nil)
        for bad in [second.updating("invoice",.string("in_B")), second.updating("currency",.string("EUR")),first] {
            let invalid = try submit("allocations",[first,bad],header)
            #expect(StripeNativeResult(invalid,account:account) == nil)
        }
        var total = header
        total["allocated"] = .number(0)
        let inconsistent = try submit("allocations",[],total)
        #expect(StripeNativeResult(inconsistent,account:account) == nil)
        total["matched"] = .bool(false)
        let empty = try submit("allocations",[],total)
        #expect(StripeNativeResult(empty,account:account)?.output["matched"] == .bool(false))
        total["status"] = .string("partial")
        total["allocated"] = nil
        total["matched"] = nil
        let partial = try submit("allocations",[first],total)
        let unknown = try #require(StripeNativeResult(partial,account:account))
        #expect(unknown.output["allocated"] == nil && unknown.output["matched"] == nil)
        for invalid in [J.number(0.5),.number(-1),.number(9_007_199_254_740_992),.string("500")] {
            total["remaining"] = invalid
            let bad = try submit("allocations",[],total)
            #expect(StripeNativeResult(bad,account:account) == nil)
        }
    }

    @Test func pagingAndPrefillUseOnlyCurrentRows() throws {
        for (name,prefix,detail,field,page) in [("invoices","in_","allocations","invoice","allocationPage"),
                                             ("payments","pi_","charges","payment","chargePage")] {
            let rows = (1...10).map { J.object(["id":.string(prefix + String($0)), "currency":.string("USD")]) }
            var form = try submit(name,rows,["next":.string("2")])
            let result = try #require(StripeNativeResult(form,account:account))
            let next = try #require(result.turning(to:2))
            #expect(next.text("page") == "2" && next.text("from") == "2026-11-01" && next.text("to") == "2026-11-30")
            #expect(result.turning(to:0) == nil && result.turning(to:3) == nil)
            #expect(result.selecting(prefix + "3",allowed:[name]) == nil)
            #expect(result.selecting(prefix + "99",allowed:[name,detail]) == nil)
            let staged = try #require(result.selecting(prefix + "3",allowed:[name,detail]))
            #expect(staged.text(field) == prefix + "3" && staged.text(page) == "1")
            #expect(StripeNativeResult(form,account:"acct_Other") == nil)
            let old = form.result
            form.fields = next
            form.result = old
            #expect(StripeNativeResult(form,account:account) == nil)
        }
    }

    @Test func failuresNeverCarryRowsOrTotals() throws {
        for name in StripeNativeAccess.inputs.keys {
            for state in ["forbidden","offline","rateLimited","unavailable"] {
                var status = ["status":J.string(state)]
                if state == "rateLimited" { status["retryAfter"] = .number(120) }
                let form = try submit(name,[],status)
                let read = try #require(StripeNativeResult(form,account:account))
                #expect(read.status == state && read.rows.isEmpty && read.turning(to:1) == nil)
                for key in ["next","invoicePaid","account","customer"] {
                    let bad = try submit(name,[],status.merging([key:.number(1)]) { _, new in new })
                    #expect(StripeNativeResult(bad,account:account) == nil)
                }
            }
        }
    }

    @Test func aggregatesAndDetailIdentity() throws {
        let row = J.object(["currency":.string("JPY"),"remaining":.number(1500),"count":.number(2),"partialCount":.number(1)])
        let valid = try submit("overdue",[row])
        #expect(StripeNativeResult(valid,account:account)?.rows == [row])
        let privateRow = try submit("overdue",[row.updating("id",.string("in_A"))])
        #expect(StripeNativeResult(privateRow,account:account) == nil)
        let wrong = try submit("charges",[.object(["currency":.string("JPY"),"payment":.string("pi_B"),"id":.string("ch_1")])])
        #expect(StripeNativeResult(wrong,account:account) == nil)
        let sub = try submit("subscriptions",[.object(["currency":.string("USD"),"id":.string("sub_A")])])
        #expect(StripeNativeResult(sub,account:account)?.operation == "subscriptions")
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_TEST_STRIPE_WIDGET"] != nil))
    func bilingualPresentation() throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_STRIPE_WIDGET"])
        func json(_ file: String) throws -> J {
            try JSONDecoder().decode(J.self,from:Data(contentsOf:URL(filePath:path).appending(path:file + ".json")))
        }
        let tables = try ["en":json("locales/en"), "zh-Hans":json("locales/zh-Hans")]
        let raw = try json("views/stripe")
        for code in tables.keys {
            let page = try ComponentPage(raw,tables:tables,preferences:[code])
            #expect(StripeNativeAccess.accepts(page))
            #expect(page.content.items("actions").count == 6 && !page.title.hasPrefix("@"))
            for name in StripeNativeAccess.inputs.keys {
                let action = try #require(page.action(name))
                let state = try #require(page.content["state"]?.updating("resource",.string(account)))
                let params = try ComponentPage.parameters(action,state:state,row:.null)
                #expect(params.text("resource") == account)
            }
        }
    }
}

extension StripeNativeTests {
    @Test func editsResetOnlyRelevantPages() {
        let state = J.object(["resource":.string(account),"page":.string("3"),
                              "allocationPage":.string("2"),"chargePage":.string("7")])
        for (field,key) in [("invoice","allocationPage"),("payment","chargePage"),("from","page"),
                            ("currency","page"),("subscriptionState","page")] {
            let changed = StripeNativeAccess.edit(state.updating(field,.string("x")),previous:state)
            #expect(changed == state.updating(field,.string("x")).updating(key,.string("1")))
        }
        #expect(StripeNativeAccess.edit(state.updating("resource",.string("acct_B")),previous:state) == state)
    }
}
