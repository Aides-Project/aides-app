import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN11bWordPressComTests {
    private func account(_ address: String) throws -> HostAccount {
        let source = try #require(ComponentServiceSource.source("wordpress"))
        var fields: [String: CJ] = [
            "entry": .string(source.id), "declaration": .string(source.id), "origin": .string(source.origin),
            "endpoint": .string(address), "method": .string("appPassword"), "privateNetwork": .bool(false),
            "subject": .string("editor"), "name": .string("Test blog"), "permissions": .array([.string("read")])
        ]
        for key in ["id","generation","workspace","installation","owner"] { fields[key] = .id(UUID()) }
        return try HostAccount.decode(.object(fields))
    }

    @Test func noApplicationPasswordOrManualAliasForHostedServices() throws {
        let site = try account("https://editor.example.org/blog")
        #expect(try ServiceIdentityProbe(site).url().path == "/blog/wp-json/wp/v2/users/me")
        for alias in ["mywordpress.com", "wordpress.com.example.org"] {
            #expect(!ComponentServiceSource.reserves("https://" + alias))
        }
        for address in ["https://wordpress.com", "https://example.wordpress.com",
                        "https://PUBLIC-API.WORDPRESS.COM.:443/oauth2", "https://a.b.wordpress.com:8443/team"] {
            #expect(ComponentServiceSource.reserves(address))
            #expect(HostAccount.reservedService(entry:"alias", declaration:"alias", origin:address))
            #expect(HostAccount.reservedService(entry:"alias", declaration:"alias",
                                                origin:"https://alias.example.org", endpoint:address))
            #expect(throws:(any Error).self) { try ServiceIdentityProbe(account(address)) }
        }
        // Even a stale or imported manual account must fail at credential injection.
        let target = try ServiceEndpoint(bound:"https://public-api.wordpress.com", privateNetwork:false)
        var url = try target.url(segments:["wp-json","wp","v2","posts"])
        var headers: [String:String] = [:]
        let hosted = try account("https://public-api.wordpress.com")
        #expect(throws:ComponentAdapterError.denied) {
            try ServiceCredentials.apply("fixture",account:hosted,endpoint:target,url:&url,headers:&headers)
        }
        #expect(headers.isEmpty)
    }

    @Test(arguments:["","v2/"])
    func hostedIssuerAndAPIAreUnavailableToPublicClients(_ version: String) throws {
        let directory = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        let fixture = directory.appending(path:"Fixtures/OAuthService/" + version + "payload.json")
        let data = try Data(contentsOf:fixture)
        let profile = try #require(OAuthServiceSnapshot(payload:data).profiles.first)
        let original = String(decoding:data, as:UTF8.self)
        for origin in [profile.origin,profile.issuer] {
            let hosted = original.replacingOccurrences(of:origin, with:"https://public-api.wordpress.com")
            #expect(throws:StorageError.self) { try OAuthServiceSnapshot(payload:Data(hosted.utf8)) }
        }
    }
}
