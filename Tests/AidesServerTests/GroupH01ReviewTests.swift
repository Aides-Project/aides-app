import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH01ReviewTests {
    private func review(_ product: ReviewedRelay.Product, shop: String? = nil,
                        expiry: Date = .now.addingTimeInterval(3600)) throws -> EcosystemOAuthReview {
        try EcosystemOAuthReview(family:.relay,component:product.component,repositoryID:100,
            scopeMap:["read":"items:read"],reviewID:product.rawValue + ".testing.1",
            endpoint:shop,expiresAt:expiry)
    }

    @Test func productPinsAndAuthorityReservations() throws {
        for product in ReviewedRelay.Product.allCases {
            let id = product.rawValue
            let grant = try review(product,shop:product == .shopify ? "https://store.myshopify.com" : nil)
            #expect(EcosystemOAuthReview.requiresReview(id))
            #expect(ComponentOAuthService.matches(entry:id,declaration:id,origin:product.origin))
            #expect(ComponentOAuthService.required(entry:"alias",declaration:"alternate",origin:product.origin + ".:443"))
            #expect(grant.permits(id:id,origin:product.origin,declaration:id,scopes:["read"]))
            for other in ReviewedRelay.Product.allCases where other != product {
                #expect(!grant.permits(id:other.rawValue,origin:other.origin,declaration:other.rawValue,scopes:["read"]))
                #expect(!grant.permits(id:id,origin:product.origin,declaration:other.rawValue,scopes:["read"]))
            }
        }
        #expect(throws:ComponentAdapterError.invalid) { try review(.jira,expiry:.distantPast) }
        #expect(throws:ComponentAdapterError.invalid) { try review(.feishu,shop:"https://open.larksuite.com") }
    }

    @Test func shopCannotChangeBetweenAuthorizationAndUse() async throws {
        let base = "https://test-shop.myshopify.com"
        for address in [base + ":443",base + "/orders",base + ".example.org","https://shop@store.myshopify.com",
                        "https://shop.child.myshopify.com","https://shop.myshopify.com?param=x"] {
            #expect(throws:ComponentAdapterError.invalid) { try review(.shopify,shop:address) }
        }
        let expiry = Date.now.addingTimeInterval(3600)
        let grant = try review(.shopify,shop:base,expiry:expiry)
        let second = try review(.shopify,shop:"https://other.myshopify.com",expiry:expiry)
        let other = try second.digest()
        #expect(try grant.digest() != other)
        let provider = try OAuthProvider(id:"shopify",origin:"https://shopify.invalid",declaration:"shopify",
            authorize:"https://auth.example.org/authorize",token:"https://auth.example.org/token",
            client:.registered("example"),scopes:["read"],ecosystem:grant,
            requested:grant.requested,verify:{ _ in "test-shop.myshopify.com:321" })
        let callback = try OAuthCallback(provider:provider,port:52499,expiry:.now + .seconds(30))
        defer { callback.close() }
        var fields: [String:CJ] = ["entry":.string("shopify"),"declaration":.string("shopify"),
            "origin":.string(provider.origin),"endpoint":.string(base),"name":.string("Fixture"),
            "method":.string("oauth"),"permissions":.array([.string("read")]),
            "subject":.string("oauth"),"privateNetwork":.bool(false)]
        for key in ["id","generation","workspace","installation","owner"] { fields[key] = .id(UUID()) }
        let request = try HostAccount.decode(.object(fields))
        let (_,registration) = try await provider.begin(request,callback:callback,transport:ServiceTransport())
        var verified = registration
        verified.verifiedSubject = "test-shop.myshopify.com:321"
        fields["subject"] = .string("test-shop.myshopify.com:321")
        let active = try HostAccount.decode(.object(fields))
        func secret(_ ttl: Int, refresh: String? = nil) throws -> HostAccountSecret {
            try HostAccountSecret(access:"fixture",refresh:refresh,
                expiresAt:Int(Date.now.timeIntervalSince1970) + ttl,oauth:verified)
        }
        let credential = try secret(600)
        #expect(provider.accepts(credential,for:active))
        #expect(try !provider.accepts(secret(90000),for:active))
        #expect(try !provider.accepts(secret(600,refresh:"different"),for:active))
        fields["endpoint"] = .string("https://other.myshopify.com")
        #expect(try !provider.accepts(credential,for:HostAccount.decode(.object(fields))))
        fields["endpoint"] = .string(base)
        fields["privateNetwork"] = .bool(true)
        #expect(try !provider.accepts(credential,for:HostAccount.decode(.object(fields))))
    }
}
