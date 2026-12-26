import AidesCore
import Foundation
import NIOHTTP1
import Testing
@testable import AidesServer

struct GroupH02WireTests {
    @Test func asanaUpdateIsNeverARead() throws {
        let api = try ServiceEndpoint(official: "https://app.asana.com/api/1.0")
        let command = ServiceCommand.replace(.object(["data": .object(["completed": .bool(true)])]))
        let update = try command.prepare(on: api, path: ["tasks", "12"], action: "update", headers: [:], profile: "asana")
        #expect(update.method == "PUT" && update.mutating)
        #expect(throws: ComponentAdapterError.denied) {
            try command.prepare(on: api, path: ["tasks", "12"], action: "read", headers: [:], profile: "asana")
        }
        #expect(throws: ComponentAdapterError.denied) {
            try command.prepare(on: api, path: ["projects", "12"], action: "update", headers: [:], profile: "asana")
        }
    }

    @Test func fixedStoreAndHeader() throws {
        let shop = try ServiceEndpoint(official: "https://example.myshopify.com")
        let foreign = try ServiceEndpoint(official: "https://shop.myshopify.com.example")
        let command = ServiceCommand.graphql("query Products { products(first: 1) { nodes { id } } }", variables: .object([:]))
        let path = GroupHTTP.shopPath
        let plan = try command.prepare(on: shop, path: path, action: "read", headers: [:], profile: "shopify")
        #expect(plan.method == "POST" && !plan.mutating)
        let headers = ["X-Shopify-Access-Token": "fixture"]
        _ = try ServiceTransport.fields(shop, url: shop.url(segments: path), method: "POST", headers: headers, size: 10)
        #expect(throws: ServiceTransportError.request) {
            try ServiceTransport.fields(foreign, url: foreign.url(segments: path), method: "POST", headers: headers, size: 10)
        }
        for bad in [ServiceCommand.graphql("mutation Change { update { ok } }", variables: .object([:])),
                    .post(.object([:])), .patch(.object([:])), .delete] {
            #expect(throws: ComponentAdapterError.denied) {
                try bad.prepare(on: shop, path: path, action: "read", headers: [:], profile: "shopify")
            }
        }
    }

    @Test func credentialPiecesCannotInjectHeaders() throws {
        #expect(try GroupHTTP.trello("publicKey:privateToken").authorization ==
                "OAuth oauth_consumer_key=\"publicKey\", oauth_token=\"privateToken\"")
        for invalid in [String(repeating: "k", count: 257) + ":test", "a:b:c", "a:", "a:b\r\nX-Other", "a:b\",attack"] {
            #expect(throws: ComponentAdapterError.denied) { try GroupHTTP.trello(invalid) }
        }
    }
}

extension GroupH02WireTests {
    @Test func healthRPCPreservesOpaqueCursorAndScope() throws {
        let endpoint = try ServiceEndpoint(official: "https://health.googleapis.com")
        let path = ["v4", "users", "me", "dataTypes", "exercise", "dataPoints:reconcile"]
        let query = [URLQueryItem(name: "filter", value: "time > 0"), .init(name: "pageSize", value: "25"),
                     .init(name: "pageToken", value: "p+/:reconcile"),
                     .init(name: "dataSourceFamily", value: "users/me/dataSourceFamilies/google-wearables")]
        let url = try GroupHTTP.healthURL(.get, endpoint: endpoint, path: path, query: query, scopes: ["activity"])
        #expect(url.path(percentEncoded: true).hasSuffix("/dataPoints:reconcile"))
        #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == query)
        #expect(throws: ComponentAdapterError.denied) {
            try GroupHTTP.healthURL(.get, endpoint: endpoint, path: path, query: query, scopes: ["sleep"])
        }
    }
}
