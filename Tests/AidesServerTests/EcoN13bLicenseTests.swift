import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN13bLicenseTests {
    private let instant = Date(timeIntervalSince1970: 1_800_000_000)

    private func routes(license: String = "test-only", credits: String = "fixture",
                        duration: TimeInterval = 60) -> [ServiceRoute] {
        let review = EcoN13b.Review(commercialMetadata: license, approvedCredits: credits,
                                   expires: instant.addingTimeInterval(duration))
        return EcoN13b.approvedRoutes(review, at: instant)
    }

    private func grant(_ catalog: [ServiceRoute], caller: String = "view") throws -> ServiceSourceGrant {
        let source = try #require(ComponentServiceSource.source("tmdb"))
        let operations: [CJ] = ["searchtitles", "titledetails"].map { operation in
            .object(["id": .string(operation), "availability": .array([.string(caller)]),
                     "connection": .string("tmdb"), "execution": .object([
                        "adapter": .string("host"), "capability": .string("service"),
                        "action": .string("read"), "profile": .object(["id": .string("tmdb")])
                     ])])
        }
        let definition = CJ.object([
            "connections": .array([.object(["id": .string("tmdb"), "origin": .string("https://api.themoviedb.org")])]),
            "operations": .array(operations)
        ])
        return try ServiceSourceGrant(source: source, component: "movies", definition: definition, catalog: catalog)
    }

    @Test func closedBeforeCredentialsAndAfterReviewExpires() throws {
        #expect(EcoN13b.routes.isEmpty)
        #expect(routes(license: "").isEmpty)
        #expect(routes(credits: " ").isEmpty)
        #expect(routes(duration: 0).isEmpty)
        #expect(routes(duration: -1).isEmpty)
        #expect(throws: ComponentAdapterError.denied) { try grant(ServiceHost.adapters.flatMap { $0.routes }) }
        for caller in ["agent", "automation", "widget", "script"] {
            #expect(throws: ComponentAdapterError.denied) { try grant(routes(), caller: caller) }
        }
    }

    @Test func approvedFixtureHasSeparateCredentialAndNoDurableOrModelUses() throws {
        let catalog = routes()
        #expect(catalog.map(\.operation) == ["searchtitles", "titledetails"])
        let allowed = try grant(catalog)
        #expect(allowed.scopes == ["metadata.read"])
        for route in catalog {
            #expect(route.callers == ["view"])
            #expect(route.uses == [.display])
            #expect(route.methods == ["token"])
            #expect(!route.requiresResource)
            guard case .official(let base) = route.endpoint else { Issue.record("Missing fixed base"); return }
            #expect(base == "https://api.themoviedb.org/3")
        }
        var fields: [String:CJ] = [
            "entry": .string("tmdb"), "declaration": .string("tmdb"), "method": .string("token"),
            "origin": .string("https://api.themoviedb.org"), "subject": .id(UUID()),
            "permissions": .array([.string("metadata.read")]), "privateNetwork": .bool(false), "name": .string("Fixture")
        ]
        for key in ["id", "installation", "workspace", "owner", "generation"] { fields[key] = .id(UUID()) }
        let account = try HostAccount.decode(.object(fields))
        try allowed.validate(account)
        let target = try ServiceEndpoint(official: "https://api.themoviedb.org/3")
        var destination = try target.url(segments: ["movie", "88"], query: [.init(name: "language", value: "en-US")])
        var headers = [String:String]()
        try ServiceCredentials.apply("synthetic", account: account, endpoint: target, url: &destination, headers: &headers)
        #expect(headers == ["Authorization": "Bearer synthetic"])
        #expect(destination.absoluteString == "https://api.themoviedb.org/3/movie/88?language=en-US")
        fields["entry"] = .string("trakt")
        #expect(throws: (any Error).self) { try allowed.validate(HostAccount.decode(.object(fields))) }
    }
}
