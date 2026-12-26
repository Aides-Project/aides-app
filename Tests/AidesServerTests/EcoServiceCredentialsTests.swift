import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoServiceCredentialsTests {
    private func account(_ id: String) throws -> HostAccount {
        let source = try #require(ComponentServiceSource.source(id))
        var fields: [String: CJ] = ["entry": .string(id), "declaration": .string(id),
            "origin": .string(source.origin), "method": .string(source.method), "name": .string("Fixture"),
            "subject": .string("123"), "privateNetwork": .bool(false), "permissions": .array([.string("read")])]
        for key in ["id", "installation", "owner", "generation", "workspace"] { fields[key] = .id(UUID()) }
        if source.bound { fields["endpoint"] = .string("https://fixture.test:8443/site") }
        return try HostAccount.decode(.object(fields))
    }

    @Test func exactCredentialShape() throws {
        for (id, path, header, value) in [
            ("immich", "api/assets", "X-Api-Key", "fixture"),
            ("paperless", "api/documents", "Authorization", "Token fixture"),
            ("wordpress", "wp-json/wp/v2/posts", "Authorization", "Basic " + Data("123:fixture".utf8).base64EncodedString()),
            ("readwise", "api/v2/books", "Authorization", "Token fixture"),
            ("raindrop", "rest/v1/collections", "Authorization", "Bearer fixture"),
            ("reader", "api/v3/list", "Authorization", "Token fixture"),
            ("toggl", "api/v9/me", "Authorization", "Basic " + Data("fixture:api_token".utf8).base64EncodedString()),
            ("zotero", "users/123/items", "Zotero-API-Key", "fixture"),
            ("usda", "fdc/v1/foods/search", "X-Api-Key", "fixture")
        ] {
            let user = try account(id)
            let target = try ServiceEndpoint(bound: user.endpoint ?? user.origin, privateNetwork: false)
            var url = try target.url(segments: path.components(separatedBy: "/"))
            var headers = [String: String]()
            try ServiceCredentials.apply("fixture", account: user, endpoint: target, url: &url, headers: &headers)
            #expect(headers == [header: value])
            #expect(!url.absoluteString.contains("=fixture"))
            #expect(throws: ComponentAdapterError.denied) {
                try ServiceCredentials.apply("fixture", account: user, endpoint: target, url: &url, headers: &headers)
            }
        }
    }

    @Test func historyCanOnlyReadSensorStateOrHistory() throws {
        let user = try account("homehistory")
        let target = try ServiceEndpoint.selfHosted(user)
        func check(_ path: [String], _ method: String) throws {
            var url = try target.url(segments: path)
            var fields = [String: String]()
            try ServiceCredentials.apply("fixture", account: user, endpoint: target,
                                         url: &url, headers: &fields, method: method)
            #expect(fields["Authorization"] == "Bearer fixture")
        }
        try check(["api", "states", "sensor.study_1"], "GET")
        try check(["api", "history", "period", "2026-01-01"], "GET")
        #expect(throws: ComponentAdapterError.denied) { try check(["api", "states", "sensor.study_1"], "POST") }
        #expect(throws: ComponentAdapterError.denied) { try check(["api", "states", "light.study"], "GET") }
        #expect(throws: ComponentAdapterError.denied) { try check(["api", "states", "sensor.x", "extra"], "GET") }
    }

    @Test func cannotRedirectSecretOrCrossTenant() throws {
        let user = try account("paperless")
        for root in ["https://fixture.test:8443/site2", "https://fixture.test/site", "https://other.test:8443/site"] {
            let target = try ServiceEndpoint(official: root)
            var url = try target.url(segments: ["api", "documents"])
            var fields = [String: String]()
            #expect(throws: ComponentAdapterError.denied) {
                try ServiceCredentials.apply("fixture", account: user, endpoint: target, url: &url, headers: &fields)
            }
            #expect(fields.isEmpty)
        }
    }

    @Test func queryCredentialIsInjectedOnce() throws {
        let user = try account("googlebooks")
        let target = try ServiceEndpoint(official: "https://books.googleapis.com/books/v1")
        var url = try target.url(segments: ["volumes"], query: [.init(name: "q", value: "a+b")])
        var headers = [String: String]()
        try ServiceCredentials.apply("test+key", account: user, endpoint: target, url: &url, headers: &headers)
        #expect(headers.isEmpty)
        #expect(url.query(percentEncoded: true) == "q=a%2Bb&key=test%2Bkey")
        #expect(throws: ComponentAdapterError.denied) {
            try ServiceCredentials.apply("fixture", account: user, endpoint: target, url: &url, headers: &headers)
        }
    }
}
