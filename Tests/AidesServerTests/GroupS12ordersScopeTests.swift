@testable import AidesCore
@testable import AidesServer
import Foundation
import Testing

enum OrderFixture {
    static let shop = "demo.myshopify.com"
    static func installation(_ handles: [String] = ["read_orders"], store: String = shop) -> CJ {
        .object(["shop":.object(["myshopifyDomain":.string(store)]),
                 "currentAppInstallation":.object(["accessScopes":.array(handles.map { .object(["handle":.string($0)]) })])])
    }

    static func scope(_ fields: [String:CJ] = [:], caller: String = "view", selector: String = shop,
                      endpoint: String = "https://" + shop, subject: String = shop + ":9",
                      scopes: Set<String> = ["orders"], allowed: Set<DataPurpose> = [.display],
                      expiry: Date = .distantFuture, resources: [String] = [shop],
                      now: String = "2026-04-01T00:00:00Z") throws -> ShopOrderScope {
        let input = ["resource":CJ.string(shop)].merging(fields) { _, new in new }
        let grant = DataPurposeGrant(source: "synthetic", expiresAt: expiry, platform: allowed,
                                     user: allowed, resource: allowed, selection: allowed, sensitivity: allowed)
        return try ShopOrderScope(input: .object(input), selector: selector,
            settings: .object(["resources":.array(resources.map(CJ.string))]), caller: caller, grant: grant,
            endpoint: ServiceEndpoint(bound: endpoint, privateNetwork: false), subject: subject,
            scopes: scopes, now: Date(now, strategy: .iso8601))
    }
}

struct GroupS12ordersScopeTests {
    @Test func requireProtectedReviewAndExactRemotePermission() throws {
        func review(_ scope: String = "read_orders", approved: Bool = true) -> ReviewedRelay {
            var row = ReviewedRelay(product: .shopify, clientID: "test-shopify", endpoint: "https://" + OrderFixture.shop,
                scopeMap: ["orders":scope], repositoryID: 1, expires: .now.addingTimeInterval(300),
                testing: true, gateway: "https://relay.example", revision: 1, checks: Set(ReviewedRelay.Check.allCases))
            row.protectedOrdersReviewed = approved
            return row
        }
        let shop = OrderFixture.shop
        try ShopOrderScope.review([review()], shop: shop)
        for rows in [[], [review(approved: false)], [review("read_products")], [review("read_all_orders")],
                     [review("write_orders")], [review(),review()]] {
            #expect(throws: ComponentAdapterError.denied) { try ShopOrderScope.review(rows, shop: shop) }
        }
        #expect(throws: ComponentAdapterError.denied) { try ShopOrderScope.review([review()], shop: "other.myshopify.com") }
        #expect(throws: ComponentAdapterError.denied) { try ShopOrderScope.review([review()], shop: shop, now: .distantFuture) }
    }

    @Test func exactLiveScopesForThisInstallationAndSelection() throws {
        let orders = try OrderFixture.scope()
        let full = try OrderFixture.scope(scopes: ["products","inventory","orders"])
        let active = OrderFixture.installation(["read_inventory","read_orders","read_products"])
        try orders.requireInstallation(OrderFixture.installation())
        try full.requireInstallation(active)
        #expect(throws: ComponentAdapterError.denied) { try orders.requireInstallation(active) }
        for handles in [[], ["read_products","read_inventory"], ["write_orders"], ["read_all_orders"],
                        ["read_orders","read_orders"], ["read_inventory","read_orders","read_orders"],
                        ["read_products","read_inventory","write_orders"], ["read_products","read_orders","read_all_orders"],
                        ["read_orders","read_inventory","read_products","read_locations"], ["read_orders "]] {
            let data = OrderFixture.installation(handles)
            #expect(throws: ComponentAdapterError.denied) { try full.requireInstallation(data) }
            #expect(throws: ComponentAdapterError.denied) { try orders.requireInstallation(data) }
        }
        let shop = try #require(OrderFixture.installation()["shop"])
        for data: CJ in [OrderFixture.installation(store:"other.myshopify.com"),
                         .object(["shop":shop]), .object(["shop":shop,"currentAppInstallation":.null]),
                         .object(["shop":shop,"currentAppInstallation":.object(["accessScopes":.array([.null])])])] {
            #expect(throws: ComponentAdapterError.denied) { try orders.requireInstallation(data) }
        }
    }

    @Test func nativeConsentAndAccountBinding() throws {
        let route = ShopOrderScope.route
        #expect(route.callers == ["view"] && route.uses == [.display] && route.requiresResource)
        #expect(route.methods == ["oauth"] && route.scopes == ["orders"] && route.action == "read")
        _ = try OrderFixture.scope(scopes: ["orders","products","inventory","locations"])
        for scopes: Set<String> in [[],["products","inventory"],["orders","read_all_orders"],["orders","write_orders"]] {
            #expect(throws: ComponentAdapterError.denied) { try OrderFixture.scope(scopes: scopes) }
        }
        for caller in ["agent","widget","automation"] {
            #expect(throws: ComponentAdapterError.denied) { try OrderFixture.scope(caller: caller) }
        }
        for purpose in DataPurpose.allCases where purpose != .display {
            #expect(throws: ComponentAdapterError.denied) { try OrderFixture.scope(allowed: [.display,purpose]) }
        }
        #expect(throws: ComponentAdapterError.denied) { try OrderFixture.scope(expiry: .distantPast) }
        #expect(throws: ComponentAdapterError.denied) { try OrderFixture.scope(resources: []) }
        #expect(throws: ComponentAdapterError.denied) { try OrderFixture.scope(selector: "other.myshopify.com") }
        #expect(throws: ComponentAdapterError.denied) { try OrderFixture.scope(["resource":.string("other.myshopify.com")]) }
        #expect(throws: ComponentAdapterError.denied) { try OrderFixture.scope(endpoint: "https://other.myshopify.com") }
        for subject in ["oauth","other.myshopify.com:9","demo.myshopify.com:0","demo.myshopify.com:12:34"] {
            #expect(throws: ComponentAdapterError.denied) { try OrderFixture.scope(subject: subject) }
        }
    }

    @Test func boundedWindowAndNoCallerQueryOrCursor() throws {
        let scope = try OrderFixture.scope()
        #expect(scope.filter == "created_at:>='2026-01-31T00:00:00Z' AND created_at:<'2026-04-01T00:00:00Z'")
        let leap = try OrderFixture.scope(["days":.int(1),"page":.int(10)], now: "2024-03-01T00:00:00Z")
        #expect(leap.from.ISO8601Format() == "2024-02-29T00:00:00Z" && leap.page == 10)
        for fields: [String:CJ] in [["days":.int(0)],["days":.int(61)],["days":.string("1")],["days":.number(1.5)],
                                    ["page":.int(0)],["page":.int(11)],["after":.string("x")],
                                    ["query":.string("mutation")],["from":.string("2020-01-01")]] {
            #expect(throws: ComponentAdapterError.invalid) { try OrderFixture.scope(fields) }
        }
    }
}
