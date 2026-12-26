import AidesCore
import Foundation
import Testing
@testable import AidesServer

private enum ShopReplay {
    static let first = #"{"hasNextPage":true,"endCursor":"ABCD=="}"#
    static let last = #"{"hasNextPage":false,"endCursor":null}"#
    static let date = "2026-01-02T08:09:10Z"
    static let warehouse = #""warehouse":{"id":"gid://shopify/Location/1","name":"East","isActive":true},"#
    static func page(_ nodes: [String], info: String = last, parent: String? = nil,
                     prefix: String = "") -> ServiceResponse {
        let rows = #""rows":{"nodes":[\#(nodes.joined(separator:","))],"pageInfo":\#(info)}"#
        let data = parent.map { #""parent":{\#($0),\#(rows)}"# } ?? rows
        return ShopFixture.response(#"{"data":{"shop":{"myshopifyDomain":"sample-shop.myshopify.com"},\#(prefix)\#(data)}}"#)
    }

    static func level(_ location: Int, available: Int?, onHand: Int? = 6) -> String {
        let counts = [
            available.map { #"{"name":"available","quantity":\#($0)}"# },
            onHand.map { #"{"name":"on_hand","quantity":\#($0)}"# }
        ].compactMap { $0 }.joined(separator:",")
        return #"{"location":{"id":"gid://shopify/Location/\#(location)","name":"Shelf","isActive":true},"updatedAt":"\#(date)","isActive":true,"quantities":[\#(counts)]}"#
    }

    static func variant(_ id: Int, _ level: String, tracked: Bool = true) -> String {
        #"{"id":"gid://shopify/ProductVariant/\#(id)","displayName":"Towel","updatedAt":"\#(date)","product":{"id":"gid://shopify/Product/10"},"inventoryItem":{"id":"gid://shopify/InventoryItem/\#(id+10)","tracked":\#(tracked),"sku":"abc","inventoryLevel":\#(level)}} "#
    }

    static func run(_ read: ShopRead, with response: ServiceResponse, next: ServiceResponse? = nil) async throws -> CJ {
        let endpoint = try ServiceEndpoint(bound:"https://" + read.shop, privateNetwork:false)
        return try await read.load(endpoint:endpoint, budget:ShopBudget(), check:{}) { command in
            let plan = try command.prepare(on:endpoint, path:GroupHTTP.shopPath, action:"read", headers:[:], profile:"shopify")
            let json = try JSONDecoder().decode(CJ.self, from:#require(plan.body))
            if json["variables"]?["after"] == .null { return response }
            #expect(json["variables"]?["after"] == .string("ABCD=="))
            return try #require(next)
        }
    }
}

struct GroupS12CatalogTests {
    private typealias Reply = ShopReplay

    @Test func sameSKUAndMissingQuantity() async throws {
        let rows = [Reply.variant(1,Reply.level(1,available:-2)),Reply.variant(2,Reply.level(1,available:0)),
                    Reply.variant(3,Reply.level(1,available:5)),Reply.variant(4,Reply.level(1,available:nil)),
                    Reply.variant(5,Reply.level(1,available:-1),tracked:false),Reply.variant(6,"null"),
                    Reply.variant(7,Reply.level(1,available:3,onHand:nil))]
        let data = Reply.page(rows, prefix:Reply.warehouse)
        let read = try ShopFixture.read("low", ["location":.string("1")], caller:"widget")
        let result = try await Reply.run(read, with:data)
        #expect(result["status"] == .string("partial"))
        #expect(result["checked"] == .int(7) && result["unknown"] == .int(3) && result["untracked"] == .int(1))
        let items = try #require(result["items"]?.arrayValue)
        #expect(items.map { $0["id"] } == [.string("1"), .string("2"), .string("7")])
        #expect(items.map { $0["available"] } == [.int(-2), .int(0), .int(3)])
        #expect(items.allSatisfy { $0["sku"] == .string("abc") })
        #expect(items.last?["onHand"] == nil)
        let custom = try ShopFixture.read("low", ["location":.string("1"),"threshold":.int(0)])
        let negative = try await Reply.run(custom, with:data)
        #expect(negative["items"]?.arrayValue?.count == 1)
    }

    @Test func separateWarehouses() async throws {
        let read = try ShopFixture.read("levels", ["item":.string("3")])
        let data = Reply.page([Reply.level(1,available:12,onHand:15), Reply.level(2,available:-1,onHand:2)],
                              parent:#""id":"gid://shopify/InventoryItem/3","tracked":true"#)
        let result = try await Reply.run(read, with:data)
        #expect(result["status"] == .string("ok"))
        let items = try #require(result["items"]?.arrayValue)
        #expect(items.map { $0["id"] } == [.string("1"),.string("2")])
        #expect(items.map { $0["available"] } == [.int(12),.int(-1)])
        #expect(items.map { $0["onHand"] } == [.int(15),.int(2)])
        let noStock = Reply.page([],parent:#""id":"gid://shopify/InventoryItem/3","tracked":false"#)
        let none = try await Reply.run(read, with:noStock)
        #expect(none["tracked"] == .bool(false))
        #expect(none["status"] == .string("empty"))
    }

    @Test func hiddenOrMismatchedLocation() async throws {
        let read = try ShopFixture.read("low", ["location":.string("1")])
        let nodes = [Reply.variant(2,Reply.level(2,available:1))]
        for prefix in [Reply.warehouse, #""warehouse":null,"#] {
            await #expect(throws: ComponentAdapterError.denied) {
                try await Reply.run(read, with:Reply.page(nodes,prefix:prefix))
            }
        }
        await #expect(throws: ComponentAdapterError.denied) {
            try await Reply.run(ShopFixture.read("variants",["product":.string("1")]),
                                with:Reply.page(nodes,parent:#""id":"gid://shopify/Product/1""#))
        }
    }

    @Test func cursorsAndProjection() async throws {
        let read = try ShopFixture.read("products", ["page":.int(2)])
        let product = #"{"id":"gid://shopify/Product/1","title":"Soap","status":"ACTIVE","updatedAt":"2026-01-02T08:09:10.345Z","email":"hidden"}"#
        let other = product.replacingOccurrences(of:"Product/1",with:"Product/2")
        let first = Reply.page([product],info:Reply.first)
        let output = try await Reply.run(read,with:first,next:Reply.page([other]))
        #expect(output["page"] == .int(2) && output["next"] == nil)
        let item = try #require(output["items"]?.arrayValue?.first)
        #expect(item["id"] == .string("2") && item["email"] == nil)
        #expect(item["url"] == .string("https://sample-shop.myshopify.com/admin/products/2"))
        await #expect(throws: ComponentAdapterError.conflict) {
            try await Reply.run(read, with:first, next:Reply.page([product]))
        }
        await #expect(throws: ServiceTransportError.pagination) {
            try await Reply.run(read, with:first, next:Reply.page([other],info:Reply.first))
        }
        await #expect(throws: ComponentAdapterError.invalid) {
            try await Reply.run(read,with:Reply.page([product],info:#"{"hasNextPage":true,"endCursor":"https://another.invalid"}"#))
        }
    }

    @Test func catalogNavigation() async throws {
        let variant = Reply.page([Reply.variant(11,"null")],parent:#""id":"gid://shopify/Product/10""#)
        let detail = try await Reply.run(ShopFixture.read("variants",["product":.string("10")]),with:variant)
        #expect(detail["items"]?.arrayValue?.first?["item"] == .string("21"))
        let stock = Reply.page([#"{"id":"gid://shopify/InventoryItem/21","sku":null,"tracked":true,"updatedAt":"2026-01-02T08:09:10Z"}"#])
        let item = try await Reply.run(ShopFixture.read("inventory"),with:stock)
        #expect(item["items"]?.arrayValue?.first?["title"] == .string("21"))
        let location = Reply.page([#"{"id":"gid://shopify/Location/1","isActive":true,"name":"East","address":"hidden"}"#])
        let places = try await Reply.run(ShopFixture.read("locations"),with:location)
        #expect(places["items"]?.arrayValue?.first?["location"] == .string("1"))
        #expect(places["items"]?.arrayValue?.first?["address"] == nil)
    }

    @Test func lateRevocationDiscardsResults() async throws {
        actor Lease {
            private var active = true
            func check() throws { guard active else { throw ComponentAdapterError.denied } }
            func revoke() { active = false }
        }
        let read = try ShopFixture.read()
        let endpoint = try ServiceEndpoint(bound:"https://" + read.shop, privateNetwork:false)
        for response in [Reply.page([]), ShopFixture.response("",status:429)] {
            let lease = Lease()
            await #expect(throws: ComponentAdapterError.denied) {
                try await read.load(endpoint:endpoint, budget:ShopBudget(), check:{ try await lease.check() }) { _ in
                    await lease.revoke()
                    return response
                }
            }
        }
    }

    @Test func offlineRetryAndRevocation() async throws {
        let read = try ShopFixture.read()
        let endpoint = try ServiceEndpoint(bound:"https://" + read.shop, privateNetwork:false)
        let budget = ShopBudget()
        for failure in [ServiceTransportError.timeout,.connection] {
            let result = try await read.load(endpoint:endpoint,budget:budget, check:{}) { _ in throw failure }
            #expect(result["status"] == .string("offline"))
        }
        let recovered = try await read.load(endpoint:endpoint,budget:budget, check:{}) { _ in Reply.page([]) }
        #expect(recovered["status"] == .string("empty"))
        await #expect(throws: ComponentAdapterError.denied) {
            try await read.load(endpoint:endpoint,budget:budget, check:{}) { _ in throw ComponentAdapterError.denied }
        }
        let limit = try await read.load(endpoint:endpoint,budget:budget, check:{}) { _ in ShopFixture.response("",status:503) }
        #expect(limit["status"] == .string("rateLimited") && limit["retryAfter"] == .int(5))
    }
}
