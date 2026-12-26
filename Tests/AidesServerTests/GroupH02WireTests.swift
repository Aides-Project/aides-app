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
        let shop = try ServiceEndpoint(official: "https://a.myshopify.com")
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

    @Test func requireExactReviewedShopOrigin() throws {
        func allowed(_ origin: String) -> Bool {
            guard let endpoint = try? ServiceEndpoint(official: origin) else { return false }
            return GroupHTTP.shop(endpoint)
        }
        for label in ["a", "0", "az", "a-1", String(repeating: "x", count: 63)] {
            #expect(allowed("https://\(label).myshopify.com"))
        }
        for label in ["", "A", "-a", "a-", "a.b", "a_b", "%61", String(repeating: "x", count: 64)] {
            #expect(!allowed("https://\(label).myshopify.com"))
        }
        for invalid in ["http://a.myshopify.com", "https://myshopify.com", "https://a.myshopify.com.evil.test",
                        "https://evil.test/a.myshopify.com", "https://user@a.myshopify.com",
                        "https://a.myshopify.com@evil.test", "https://a.myshopify.com:443",
                        "https://a.myshopify.com/", "https://a.myshopify.com/admin", "https://a.myshopify.com?x=1"] {
            #expect(!allowed(invalid))
        }
        let local = try ServiceEndpoint(bound: "https://a.myshopify.com", privateNetwork: true)
        #expect(!GroupHTTP.shop(local))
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

extension GroupH02WireTests {
    @Test func accountingHeadersAreBoundToTheSelection() throws {
        let selected = UUID().uuidString.lowercased(), id = UUID().uuidString.lowercased()
        let input = CJ.object(["resource": .string(selected), "id": .string(id)])
        let headers = ["accept": "application/json", "xero-tenant-id": selected]
        let path = ["api.xro", "2.0", "Invoices", id]
        try GroupHTTP.xeroRead(operation: "invoice", input: input, selector: selected, path: ["connections"],
                               query: [], headers: ["accept": "application/json"])
        try GroupHTTP.xeroRead(operation: "invoice", input: input, selector: selected, path: path,
                               query: [], headers: headers)
        for other in [["connections"], ["api.xro", "2.0", "Invoices"], ["api.xro", "2.0", "Invoices", selected]] {
            #expect(throws: ComponentAdapterError.denied) {
                try GroupHTTP.xeroRead(operation: "invoice", input: input, selector: selected, path: other,
                                       query: [], headers: headers)
            }
        }
        #expect(throws: ComponentAdapterError.denied) {
            try GroupHTTP.xeroRead(operation: "invoice", input: input, selector: selected, path: path,
                                   query: [], headers: ["accept": "application/json", "xero-tenant-id": id])
        }
        let filters = ["fromDate", "toDate", "standardLayout", "paymentsOnly"].map { URLQueryItem(name: $0, value: "test") }
        let report = ["api.xro", "2.0", "Reports", "ProfitAndLoss"]
        try GroupHTTP.xeroRead(operation: "profit", input: input, selector: selected, path: report, query: filters,
                               headers: headers)
        #expect(throws: ComponentAdapterError.denied) {
            try GroupHTTP.xeroRead(operation: "profit", input: input, selector: selected, path: report,
                                   query: filters + [filters[0]], headers: headers)
        }
    }
}
