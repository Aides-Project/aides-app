import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN03cRouteTests {
    @Test func pinnedPersonasAndAllowedPaths() throws {
        let routes = EcoN03c.routes
        #expect(routes.map(\.operation) == ["pmids","keyedpmids"])
        let anonymous = try #require(routes.first)
        let keyed = try #require(routes.last)
        for route in routes {
            #expect(route.profile == "pubmed" && route.action == "read")
            #expect(route.inputs == ["query","offset"])
            #expect(route.callers == ["view","agent"])
            #expect(route.uses == [.display,.localModel])
            #expect(!route.requiresResource)
        }
        #expect(keyed.methods == ["token"] && keyed.scopes == ["pubmed.read"])
        #expect(throws: ComponentAdapterError.denied) {
            try anonymous.publicEndpoint(for: .object(["connection":.string("pubmed")]))
        }
        let target = try anonymous.publicEndpoint(for: .object([:]))
        let plan = try ServiceCommand.get.prepare(on:target, path:[], action:"read", headers:["Accept":"application/json"])
        for path in ["esearch.fcgi","esummary.fcgi"] {
            let url = try target.url(segments:[path], query:[.init(name:"term",value:"a+b&api_key=bad")])
            #expect(url.absoluteString == "https://eutils.ncbi.nlm.nih.gov/entrez/eutils/\(path)?term=a%2Bb%26api_key%3Dbad")
            try PublicServiceAPI.check(plan, endpoint:target, url:url, limit:1 << 20)
            let bad = try target.url(segments:[path], query:[.init(name:"api_key",value:"bad")])
            #expect(throws: ComponentAdapterError.denied) {
                try PublicServiceAPI.check(plan, endpoint:target, url:bad, limit:1 << 20)
            }
        }
        let forbidden = try target.url(segments:["efetch.fcgi"])
        #expect(throws: ComponentAdapterError.denied) {
            try PublicServiceAPI.check(plan, endpoint:target, url:forbidden, limit:1 << 20)
        }
    }

    @Test func keyInjectionOnlyAtApprovedAuthority() throws {
        var fields: [String:CJ] = ["entry":.string("pubmed"), "declaration":.string("pubmed"),
            "origin":.string(EcoN03c.origin), "method":.string("token"), "name":.string("Fixture"),
            "subject":.id(UUID()), "privateNetwork":.bool(false), "permissions":.array([.string("pubmed.read")])]
        for key in ["id","generation","workspace","installation","owner"] { fields[key] = .id(UUID()) }
        let account = try HostAccount.decode(.object(fields))
        let key = "fixture&value"
        func inject(_ origin: String, _ path: String) throws -> URL {
            let target = try ServiceEndpoint(official: origin + "/entrez/eutils")
            var url = try target.url(segments:[path], query:[.init(name:"db",value:"pubmed")])
            var headers = [String:String]()
            try ServiceCredentials.apply(key, account:account, endpoint:target, url:&url, headers:&headers)
            #expect(headers.isEmpty)
            return url
        }
        for path in ["esearch.fcgi","esummary.fcgi"] {
            let url = try inject(EcoN03c.origin,path)
            #expect(url.absoluteString.hasSuffix("?db=pubmed&api_key=fixture%26value"))
        }
        #expect(throws: ComponentAdapterError.denied) { try inject(EcoN03c.origin,"efetch.fcgi") }
        #expect(throws: ComponentAdapterError.denied) { try inject("https://example.org","esearch.fcgi") }
    }

    @Test func cooldownAppliesBeforeNextAttempt() async throws {
        let lane = PubMedLane(interval:.milliseconds(1))
        let reply = try await lane.perform {
            ServiceResponse(status:429, headers:["retry-after":"120"], body:Data())
        }
        #expect(reply.status == 429)
        await #expect(throws: PubMed.Failure.self) {
            try await lane.perform {
                Issue.record("Rate-limited operation must not send")
                throw CancellationError()
            }
        }
    }
}
