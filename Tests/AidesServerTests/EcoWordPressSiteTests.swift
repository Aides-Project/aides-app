import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoWordPressSiteTests {
    private let root = "https://site.test:8443/blog"

    private func account(_ provider: String = "wordpress", expired: Bool = false) throws -> HostAccount {
        let source = try #require(ComponentServiceSource.source(provider))
        var fields: [String: CJ] = ["entry": .string(provider), "declaration": .string(provider),
            "origin": .string(source.origin), "method": .string(source.method), "name": .string("Fixture"),
            "subject": .string("author"), "privateNetwork": .bool(false), "endpoint": .string(root),
            "permissions": .array([.string("posts.read")])]
        for key in ["id", "installation", "owner", "generation", "workspace"] { fields[key] = .id(UUID()) }
        if expired { fields["expiresAt"] = .int(1) }
        return try HostAccount.decode(.object(fields))
    }

    @Test func discoveryIsMinimalAndOutsideCredentialScope() throws {
        let user = try account()
        let site = try ServiceEndpoint.selfHosted(user)
        var url = try ServiceSession.wordpressSiteURL(for: user, at: site)
        #expect(url.absoluteString == root + "/wp-json/?_fields=home,url,timezone_string,gmt_offset,namespaces")
        var fields = [String: String]()
        #expect(throws: ComponentAdapterError.denied) {
            try ServiceCredentials.apply("fixture", account: user, endpoint: site, url: &url, headers: &fields)
        }
        #expect(fields.isEmpty)
    }

    @Test func discoveryRefusesOtherOriginsTenantsPrivateScopesAndExpiredGrants() throws {
        let user = try account()
        for (base, isPrivate) in [
            ("https://other.test:8443/blog", false), ("https://site.test/blog", false),
            (root + "2", false), (root + "/wp-json", false), (root, true)
        ] {
            let site = try ServiceEndpoint(bound: base, privateNetwork: isPrivate)
            #expect(throws: ComponentAdapterError.denied) {
                try ServiceSession.wordpressSiteURL(for: user, at: site)
            }
        }
        let site = try ServiceEndpoint.selfHosted(user)
        for wrong in [try account("paperless"), try account(expired: true)] {
            #expect(throws: ComponentAdapterError.denied) {
                try ServiceSession.wordpressSiteURL(for: wrong, at: site)
            }
        }
    }
}
