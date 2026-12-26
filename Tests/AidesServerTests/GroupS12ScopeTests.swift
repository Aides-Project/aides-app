import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum ShopFixture {
    static let domain = "sample-shop.myshopify.com"
    static func read(_ operation: String = "products", _ fields: [String:CJ] = [:],
                     caller: String = "view", domain: String = domain, subject: String = domain + ":123",
                     scopes: Set<String> = ["products", "inventory"],
                     map: [String:String] = ["products":"read_products", "inventory":"read_inventory"]) throws -> ShopRead {
        let endpoint = try ServiceEndpoint(bound: "https://" + Self.domain, privateNetwork: false)
        return try ShopRead(operation: operation, caller: caller,
            input: .object(fields.merging(["resource":.string(domain)]) { value, _ in value }),
            selector: domain, settings: .object(["resources": .array([.string(domain)])]),
            endpoint: endpoint, subject: subject, scopes: scopes, scopeMap: map)
    }
}

struct GroupS12ScopeTests {
    @Test func leastPrivilege() throws {
        #expect(try ShopFixture.read(scopes:["products"]).page == 1)
        #expect(try ShopFixture.read("locations", scopes:["inventory"]).kind == .locations)
        #expect(try ShopFixture.read("low", ["location":.string("2")], caller:"widget").threshold == 5)
        #expect(throws: ComponentAdapterError.denied) { try ShopFixture.read("low", ["location":.string("2")], scopes:["inventory"]) }
        #expect(throws: ComponentAdapterError.denied) { try ShopFixture.read("levels", ["item":.string("2")], caller:"widget") }
        for kind in ShopRead.Kind.allCases {
            #expect(kind.route.action == "read" && kind.route.uses == [.display])
            #expect(kind.route.scopes.isDisjoint(with: ["orders", "locations"]))
            for caller in ["agent", "automation"] {
                #expect(throws: ComponentAdapterError.denied) { try ShopFixture.read(kind.rawValue, caller:caller) }
            }
        }
    }

    @Test func tenantAndScopePin() throws {
        for domain in ["another.myshopify.com", "sample-shop.myshopify.com.example", "sample-shop.myshopify.com:443"] {
            #expect(throws: ComponentAdapterError.denied) { try ShopFixture.read(domain:domain, subject:domain + ":123") }
        }
        for subject in ["attacker.myshopify.com:123", ShopFixture.domain + ":0", ShopFixture.domain + ":1:2"] {
            #expect(throws: ComponentAdapterError.denied) { try ShopFixture.read(subject:subject) }
        }
        #expect(throws: ComponentAdapterError.denied) { try ShopFixture.read(map:["products":"read_orders","inventory":"read_inventory"]) }
        #expect(throws: ComponentAdapterError.denied) { try ShopFixture.read(scopes:["products", "write_inventory"]) }
        #expect(throws: ComponentAdapterError.denied) { try ShopFixture.read("products", ["resource":.string("another.myshopify.com")]) }
    }

    @Test func grantCannotIncludeModelOrStorage() throws {
        func grant(_ allowed: Set<DataPurpose>, expires: Date = .distantFuture) -> DataPurposeGrant {
            DataPurposeGrant(source:"synthetic", expiresAt:expires, platform:allowed,
                user:allowed, resource:allowed, selection:allowed, sensitivity:allowed)
        }
        let route = ShopRead.Kind.low.route
        try GroupS12.authorize(route, grant:grant([.display]), localModel:nil)
        for purpose in DataPurpose.allCases where purpose != .display {
            #expect(throws: ComponentAdapterError.denied) {
                try GroupS12.authorize(route, grant:grant([.display,purpose]), localModel:nil)
            }
        }
        #expect(throws: ComponentAdapterError.denied) {
            try GroupS12.authorize(route, grant:grant([.display],expires:.distantPast), localModel:nil)
        }
        #expect(throws: ComponentAdapterError.denied) {
            try GroupS12.authorize(route, grant:grant([.display]), localModel:false)
        }
    }

    @Test func fixedShape() throws {
        for operation in ["orders", "mutation", "inventoryAdjustQuantities"] {
            #expect(throws: ComponentAdapterError.denied) { try ShopFixture.read(operation) }
        }
        for key in ["query", "after", "headers", "location", "url"] {
            #expect(throws: ComponentAdapterError.denied) { try ShopFixture.read("products",[key:.string("x")]) }
        }
        for page: CJ in [.int(0), .int(11), .string("1"), .number(1.1)] {
            #expect(throws: ComponentAdapterError.invalid) { try ShopFixture.read("inventory",["page":page]) }
        }
        for item in ["0", "1/2", "03", "18446744073709551616", "gid://shopify/InventoryItem/1"] {
            #expect(throws: ComponentAdapterError.invalid) { try ShopFixture.read("levels",["item":.string(item)]) }
        }
        #expect(throws: ComponentAdapterError.invalid) { try ShopFixture.read("variants") }
        #expect(throws: ComponentAdapterError.invalid) { try ShopFixture.read("low", ["location":.string("2"),"threshold":.int(1000000)]) }
    }
}
