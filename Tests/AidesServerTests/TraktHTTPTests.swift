import Foundation
import NIOHTTP1
import Testing
@testable import AidesServer

struct TraktHTTPTests {
    let headers = ["trakt-api-key": "client._~-1", "trakt-api-version": "2", "Content-Type": "application/json"]

    @Test func allowsOnlyReviewedClientHeaders() throws {
        let target = try ServiceEndpoint(official: "https://api.trakt.tv")
        let url = try target.url(segments: ["users", "settings"])
        var fields = headers
        fields["Authorization"] = "Bearer synthetic"
        let wire = try ServiceTransport.fields(target, url: url, method: "GET", headers: fields, size: nil)
        #expect(wire.first(name: "user-agent") == "Aides")
        #expect(wire.first(name: "trakt-api-key") == "client._~-1")
        #expect(wire.first(name: "trakt-api-version") == "2")
        #expect(wire.first(name: "Content-Type") == "application/json")
        for (key, value) in [("trakt-api-key", "bad\nheader"), ("trakt-api-key", String(repeating: "a", count: 257)),
                             ("trakt-api-version", "3"), ("Content-Type", "text/plain"), ("TRAKT-API-KEY", "dup"),
                             ("user-agent", "Caller"), ("X-Api-Key", "foreign")] {
            var bad = fields
            bad[key] = value
            #expect(throws: ServiceTransportError.request) {
                try ServiceTransport.fields(target, url: url, method: "GET", headers: bad, size: nil)
            }
        }
        for host in ["other.test", "api.trakt.tv:8443", "api.trakt.tv.example"] {
            let foreign = try ServiceEndpoint(official: "https://" + host)
            #expect(throws: ServiceTransportError.request) {
                try ServiceTransport.fields(foreign, url: foreign.url(), method: "GET", headers: fields, size: nil)
            }
        }
        let bound = try ServiceEndpoint(bound: "https://api.trakt.tv", privateNetwork: true)
        #expect(throws: ServiceTransportError.request) {
            try ServiceTransport.fields(bound, url: url, method: "GET", headers: fields, size: nil)
        }
    }

    @Test func authorizationUsesDistinctPostPathsWithoutBearer() throws {
        let target = try ServiceEndpoint(official: "https://auth.trakt.tv")
        var fields = headers
        fields["Accept"] = "application/json"
        for operation in ["token", "revoke"] {
            let url = try target.url(segments: ["oauth", operation])
            let request = try ServiceTransport.fields(target, url: url, method: "POST", headers: fields, size: 16)
            #expect(request.first(name: "User-Agent") == "Aides")
            #expect(request.first(name: "Authorization") == nil)
            var bad = fields
            bad["Authorization"] = "Bearer synthetic"
            #expect(throws: ServiceTransportError.request) {
                try ServiceTransport.fields(target, url: url, method: "POST", headers: bad, size: 16)
            }
            #expect(throws: ServiceTransportError.request) {
                try ServiceTransport.fields(target, url: url, method: "GET", headers: fields, size: nil)
            }
        }
        for suffix in ["/oauth/token?key=value", "/oauth/revoke/", "/oauth/device/token", "/users/settings"] {
            let url = try target.validate("https://auth.trakt.tv" + suffix)
            #expect(throws: ServiceTransportError.request) {
                try ServiceTransport.fields(target, url: url, method: "POST", headers: fields, size: 16)
            }
        }
    }

    @Test func pagingFieldsAreAClosedSet() {
        #expect(TraktHTTP.pagination == ["x-pagination-page", "x-pagination-limit",
                                          "x-pagination-page-count", "x-pagination-item-count"])
    }
}
