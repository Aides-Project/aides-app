import Foundation
import AidesCore
import Testing
@testable import AidesServer

extension OrderFixture {
    static func node(_ id: String = "123", _ fields: [String:CJ] = [:]) -> CJ {
        let row: [String:CJ] = ["id":.string("gid://shopify/Order/" + id),"number":.int(1001),
            "createdAt":.string("2026-01-31T00:00:00Z"),"updatedAt":.string("2026-03-31T00:00:00Z"),
            "displayFinancialStatus":.string("PARTIALLY_REFUNDED"),"displayFulfillmentStatus":.string("ON_HOLD"),
            "currentTotalPriceSet":money("1000000000000000.05","CAD"),
            "note":.string("excluded"),"customer":.object(["email":.string("excluded")])]
        return .object(row.merging(fields) { _, new in new })
    }

    static func money(_ amount: String, _ currency: String) -> CJ {
        .object(["shopMoney":.object(["amount":.string(amount),"currencyCode":.string(currency)])])
    }

    static func data(_ nodes: [CJ], store: String = shop, more: Bool = false, cursor: String = "YQ==") -> CJ {
        .object(["shop":.object(["myshopifyDomain":.string(store)]),
                 "orders":.object(["nodes":.array(nodes),"pageInfo":.object([
                    "hasNextPage":.bool(more),"endCursor":nodes.isEmpty ? .null : .string(cursor)])])])
    }
}

struct GroupS12ordersPageTests {
    typealias F = OrderFixture
    @Test func exactDecimalAndDistinctOrdersSharingNumber() throws {
        let scope = try F.scope()
        let page = try ShopOrderPage(F.data([F.node(),F.node("124",["displayFinancialStatus":.null,
            "currentTotalPriceSet":F.money("0","JPY")])]), scope: scope, before: scope.to)
        #expect(page.items.count == 2 && page.ids == ["123","124"] && page.after == nil)
        #expect(page.items[0] == .object(["id":.string("123"),"number":.int(1001),
            "createdAt":.string("2026-01-31T00:00:00Z"),"updatedAt":.string("2026-03-31T00:00:00Z"),
            "payment":.string("PARTIALLY_REFUNDED"),"fulfillment":.string("ON_HOLD"),
            "amount":.string("1000000000000000.05"),"currency":.string("CAD"),
            "url":.string("https://demo.myshopify.com/admin/orders/123")]))
        #expect(page.items[1]["payment"] == nil && page.items[1]["amount"] == .string("0"))
        #expect(page.oldest == scope.from)
    }

    @Test func rejectOutOfRangeDatesRedactionAndInjectedValues() throws {
        let scope = try F.scope()
        for date in ["2026-01-30T23:59:59Z","2026-04-01T00:00:00Z","2026-02-30T00:00:00Z","yesterday"] {
            let node = F.node("123",["createdAt":.string(date),"updatedAt":.string("2026-04-02T00:00:00Z")])
            #expect(throws: ComponentAdapterError.invalid) { try ShopOrderPage(F.data([node]), scope: scope, before: scope.to) }
        }
        for fields: [String:CJ] in [["number":.string("1001")],["id":.string("gid://shopify/Product/123")],
                                   ["displayFinancialStatus":.string("private")],["displayFulfillmentStatus":.null],
                                   ["currentTotalPriceSet":.null],["currentTotalPriceSet":F.money("1e2","CAD")],
                                   ["currentTotalPriceSet":F.money("25","private")]] {
            #expect(throws: ComponentAdapterError.invalid) {
                try ShopOrderPage(F.data([F.node("123",fields)]), scope: scope, before: scope.to)
            }
        }
    }

    @Test func rejectWrongShopAndMalformedPages() throws {
        let scope = try F.scope()
        #expect(throws: ComponentAdapterError.denied) {
            try ShopOrderPage(F.data([F.node()],store: "other.myshopify.com"), scope: scope, before: scope.to)
        }
        let late = F.node("124",["createdAt":.string("2026-02-01T00:00:00Z")])
        for data in [F.data([F.node(),F.node()]), F.data([F.node(),late]), F.data([],more: true),
                     F.data([F.node()],more: true,cursor: "https://untrusted.invalid"),
                     F.data((1...26).map { F.node(String($0)) })] {
            #expect(throws: ComponentAdapterError.invalid) { try ShopOrderPage(data, scope: scope, before: scope.to) }
        }
    }
}
