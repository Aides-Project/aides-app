import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension ShopFixture {
    static func response(_ body: String, status: Int = 200) -> ServiceResponse {
        ServiceResponse(status:status, headers:["content-type":"application/json"], body:Data(body.utf8))
    }
}

struct GroupS12QueryTests {
    @Test func staticGraphQL() throws {
        let target = try ServiceEndpoint(bound:"https://" + ShopFixture.domain, privateNetwork:false)
        for kind in ShopRead.Kind.allCases {
            var fields = [String:CJ]()
            if kind == .variants { fields["product"] = .string("8") }
            if kind == .levels { fields["item"] = .string("8") }
            if kind == .low { fields["location"] = .string("8") }
            let command = try ShopFixture.read(kind.rawValue, fields).command(after:"ABC==")
            let plan = try command.prepare(on:target, path:GroupHTTP.shopPath, action:"read", headers:[:], profile:"shopify")
            #expect(!plan.mutating && plan.method == "POST")
            let body = try JSONDecoder().decode(CJ.self, from:#require(plan.body))
            let source = try #require(body["query"]?.stringValue)
            #expect(source.hasPrefix("query(") && source.contains("shop{myshopifyDomain}"))
            #expect(!source.contains("ABC") && !source.contains("orders") && !source.contains("mutation"))
            #expect(body["variables"]?["after"] == .string("ABC=="))
            if kind == .low || kind == .levels {
                #expect(body["variables"]?["names"] == .array([.string("available"),.string("on_hand")]))
            }
        }
        let mutation = ServiceCommand.graphql("mutation {inventoryAdjustQuantities{userErrors{message}}}",variables:.object([:]))
        #expect(throws: ComponentAdapterError.denied) {
            try mutation.prepare(on:target, path:GroupHTTP.shopPath, action:"read", headers:[:], profile:"shopify")
        }
    }

    @Test func neverUsePartialGraphData() async throws {
        let budget = ShopBudget()
        let good = #"{"shop":{"myshopifyDomain":"sample-shop.myshopify.com"}}"#
        for code in ["ACCESS_DENIED", "INTERNAL_SERVER_ERROR"] {
            let error: ComponentAdapterError = code == "ACCESS_DENIED" ? .denied : .failed
            await #expect(throws: error) {
                try await budget.fetch(shop:ShopFixture.domain) {
                    ShopFixture.response(#"{"data":\#(good),"errors":[{"extensions":{"code":"\#(code)"},"message":"hidden"}]}"#)
                }
            }
        }
        await #expect(throws: ComponentAdapterError.invalid) {
            try await budget.fetch(shop:ShopFixture.domain) {
                ShopFixture.response(#"{"data":{"shop":{"myshopifyDomain":"sample-shop.myshopify.com"},"number":1.1}}"#)
            }
        }
        await #expect(throws: ComponentAdapterError.denied) {
            try await budget.fetch(shop:"different.myshopify.com") { ShopFixture.response(#"{"data":\#(good)}"#) }
        }
        await #expect(throws: ComponentAdapterError.denied) {
            try await budget.fetch(shop:ShopFixture.domain) { ShopFixture.response("", status:401) }
        }
    }

    @Test func costAndRetryAfter() async throws {
        let cost = #"{"cost":{"requestedQueryCost":209,"actualQueryCost":null,"throttleStatus":{"currentlyAvailable":5,"restoreRate":50.0}}}"#
        let budget = ShopBudget()
        await #expect(throws: ShopBackoff(seconds:5)) {
            try await budget.fetch(shop:ShopFixture.domain) {
                ShopFixture.response(#"{"extensions":\#(cost),"errors":[{"extensions":{"code":"THROTTLED"}}]}"#)
            }
        }
        await #expect(throws: ShopBackoff.self) {
            try await budget.fetch(shop:ShopFixture.domain) { throw ComponentAdapterError.invalid }
        }
        await #expect(throws: ShopBackoff(seconds:60)) {
            try await budget.fetch(shop:"other.myshopify.com") {
                ServiceResponse(status:429, headers:["retry-after":"60"], body:Data())
            }
        }
    }
}
