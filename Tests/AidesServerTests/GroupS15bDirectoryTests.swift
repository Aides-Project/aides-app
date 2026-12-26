import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension SearchConsoleSample {
    static let sites = """
    {"siteEntry":[
      {"siteUrl":"\(domain)","permissionLevel":"siteRestrictedUser"},
      {"siteUrl":"\(prefix)","permissionLevel":"siteOwner"},
      {"siteUrl":"http://www.example.org/","permissionLevel":"siteFullUser"},
      {"siteUrl":"sc-domain:other.org","permissionLevel":"siteUnverifiedUser"},
      {"siteUrl":"sc-creator-profile:example.org","permissionLevel":"siteOwner","platformProperty":{"handle":"hidden"}}
    ]}
    """

    static func response(_ body: String, status: Int = 200) -> ServiceResponse {
        ServiceResponse(status: status, headers: ["content-type": "application/json; charset=utf-8", "retry-after": "42"],
                        body: Data(body.utf8))
    }

    static func api(_ scope: SearchConsoleScope,
                    send: @escaping @Sendable (SearchConsoleAPI.Read) async throws -> ServiceResponse) throws -> SearchConsoleAPI {
        try SearchConsoleAPI(scope: scope, now: SearchConsoleWindow.parse("2026-03-14"), send: send)
    }
}

struct GroupS15bDirectoryTests {
    @Test func discoveryIsReadOnlyAndIncludesOnlySupportedSites() async throws {
        let scope = try SearchConsoleSample.scope("sites", site: nil)
        let directory = try SearchConsoleSample.api(scope) { request in
            guard case .sites = request else { throw ComponentAdapterError.failed }
            return SearchConsoleSample.response(SearchConsoleSample.sites)
        }
        let result = try await directory.directory()
        #expect(result["status"] == .string("ok"))
        let sites = try #require(result["items"]?.arrayValue)
        #expect(sites.map { $0["site"]?.text } == ["http://www.example.org/", SearchConsoleSample.prefix, SearchConsoleSample.domain])
        #expect(sites.last?["permission"] == .string("siteRestrictedUser"))
        let empty = try await SearchConsoleSample.api(scope) { _ in SearchConsoleSample.response("{}") }.directory()
        #expect(empty["status"] == .string("empty"))
        for body in [#"{"siteEntry":[],"siteEntry":[]}"#, #"{"siteEntry":null}"#,
                     #"{"error":{"code":403}}"#, #"{"nextPageToken":"unsupported"}"#,
                     SearchConsoleSample.sites.replacingOccurrences(of: "sc-domain:other.org", with: SearchConsoleSample.domain)] {
            let invalid = try SearchConsoleSample.api(scope) { _ in SearchConsoleSample.response(body) }
            await #expect(throws: ComponentAdapterError.invalid) { try await invalid.directory() }
        }
    }

    @Test func membershipIsRecheckedWithoutForwarding() async throws {
        let scope = try SearchConsoleSample.scope(site: SearchConsoleSample.prefix)
        let directory = try SearchConsoleSample.api(scope) { _ in SearchConsoleSample.response(SearchConsoleSample.sites) }
        #expect(try await directory.directory().isEmpty)
        for body in ["{}", SearchConsoleSample.sites.replacingOccurrences(of: "siteOwner", with: "siteUnverifiedUser"),
                     SearchConsoleSample.sites.replacingOccurrences(of: "/Path/", with: "/path/")] {
            let revoked = try SearchConsoleSample.api(scope) { _ in SearchConsoleSample.response(body) }
            await #expect(throws: ComponentAdapterError.denied) { try await revoked.directory() }
        }
        for status in [401, 403] {
            let revoked = try SearchConsoleSample.api(scope) { _ in SearchConsoleSample.response("private", status: status) }
            await #expect(throws: ComponentAdapterError.denied) { try await revoked.directory() }
        }
    }

    @Test func sitePagesAreBounded() async throws {
        let entries = (0...20).map { #"{"siteUrl":"sc-domain:site\#($0).org","permissionLevel":"siteOwner"}"# }
        let body = #"{"siteEntry":[\#(entries.joined(separator: ","))]}"#
        func directory(_ page: Int) throws -> SearchConsoleAPI {
            try SearchConsoleSample.api(SearchConsoleSample.scope("sites", ["page": .int(page)], site: nil)) { _ in
                SearchConsoleSample.response(body)
            }
        }
        let first = try await directory(1).directory()
        #expect(first["items"]?.list.count == 20 && first["next"] == .int(2))
        let last = try await directory(2).directory()
        #expect(last["items"]?.list.count == 1 && last["next"] == nil)
        await #expect(throws: ComponentAdapterError.conflict) { try await directory(3).directory() }
    }
}
