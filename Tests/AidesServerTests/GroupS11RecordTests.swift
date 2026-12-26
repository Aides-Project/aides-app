import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension StripeSample {
    static func row(_ object: String, _ id: String, _ status: String, _ fields: [String:CJ] = [:]) -> CJ {
        .object(fields.merging(["id": .string(id), "object": .string(object), "status": .string(status),
                                "created": .int(1_736_900_000), "livemode": .bool(false),
                                "currency": .string("jpy")]) { first, _ in first })
    }
    static func invoice(_ id: String = "in_1", _ fields: [String:CJ] = [:]) -> CJ {
        row("invoice", id, "open", fields.merging([
            "amount_due": .int(4000), "amount_paid": .int(2000), "amount_remaining": .int(2000),
            "total_taxes": .array([.object(["amount": .int(300)]),.object(["amount": .int(100)])]),
            "collection_method": .string("send_invoice"), "due_date": .int(1_736_940_000),
            "customer_email": .string("nobody@example.invalid"), "description": .string("private")]) { first, _ in first })
    }
}

struct GroupS11RecordTests {
    @Test func balanceAndTaxStayInMinorUnits() throws {
        let query = try StripeSample.query("invoices", ["state": .string("partialOverdue")])
        let invoice = try StripeRecord(StripeSample.invoice(), query: query)
        #expect(invoice.include && invoice.currency == "JPY")
        #expect(invoice.fields["tax"] == .int(400))
        #expect(invoice.fields["remaining"] == .int(2000))
        #expect(invoice.fields["customer_email"] == nil && invoice.fields["description"] == nil)
        for changes: [String:CJ] in [["amount_paid": .int(0)], ["amount_remaining": .int(0)],
                                     ["due_date": .int(query.now)], ["collection_method": .string("charge_automatically"),
                                                                    "due_date": .null]] {
            let row = try StripeRecord(StripeSample.invoice("in_2", changes), query: query)
            #expect(!row.include)
        }
    }

    @Test func missingAndMalformedMoneyCannotBecomeZero() throws {
        let query = try StripeSample.query("invoices")
        for value in [CJ.bool(true), .string("3"), .null, .int(-1), .number(1.1), .int(9_007_199_254_740_992)] {
            #expect(throws: ComponentAdapterError.invalid) {
                try StripeRecord(StripeSample.invoice("in_X", ["amount_remaining":value]), query: query)
            }
        }
        #expect(throws: ComponentAdapterError.limit) { try StripeRecord.sum(9_007_199_254_740_991, 1) }
        #expect(throws: ComponentAdapterError.denied) {
            try StripeRecord(StripeSample.invoice("in_X", ["livemode": .bool(true)]), query: query)
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try StripeRecord(StripeSample.invoice("in_X", ["due_date": .null]), query: query)
        }
    }
}
