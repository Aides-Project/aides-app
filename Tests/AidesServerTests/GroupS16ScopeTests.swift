import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum SentrySample {
    static let sha = String(repeating: "a", count: 40)
    static let resource = "12/34/production"
    static let mapped = resource + "/team/web/space/my-app/dpl_test/" + sha
    static func scope(_ name: String = "issues", _ fields: [String: String] = [:],
                      resource: String = resource, caller: String = "view", grant: String? = nil,
                      uses: [String] = ["display"], scopes: Set<String> = ["event.read"]) throws -> SentryScope {
        var input = fields.mapValues(CJ.string)
        input["resource"] = .string(resource)
        return try SentryScope(name, input: .object(input), selector: resource,
            settings: .object(["resources": .array([.string(grant ?? resource)]),
                               "resourcePurposes": .object([resource: .array(uses.map(CJ.string))])]),
            caller: caller, scopes: scopes, subject: "12")
    }
}

struct GroupS16ScopeTests {
    typealias F = SentrySample

    @Test func interactiveReadOnly() throws {
        #expect(SentryScope.routes.count == 3)
        for route in SentryScope.routes {
            #expect(route.methods == ["token"] && route.scopes == ["event.read"])
            #expect(route.action == "read" && route.uses == [.display])
            #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(nil) }
            for caller in ["automation", "agent"] {
                #expect(throws: ComponentAdapterError.denied) { try F.scope(route.operation, caller: caller) }
            }
        }
        #expect(try F.scope("trend", caller: "widget").days == 7)
        #expect(throws: ComponentAdapterError.denied) { try F.scope(caller: "widget") }
        #expect(throws: ComponentAdapterError.denied) { try F.scope(uses: ["storage"]) }
        #expect(throws: ComponentAdapterError.denied) { try F.scope(scopes: ["event.read", "event.write"]) }
        for name in ["resolve", "deploy", "releases", "delete"] {
            #expect(throws: ComponentAdapterError.denied) { try F.scope(name) }
        }
        for field in ["url", "cursor", "query", "shortIdLookup", "project", "environment"] {
            #expect(throws: ComponentAdapterError.denied) { try F.scope("issues", [field: "1"]) }
        }
    }

    @Test func rejectUnboundAndUntrustedValues() throws {
        #expect(SentryScope.validID("10000000000000000000"))
        #expect(!SentryScope.validID("100000000000000000000"))
        #expect(throws: ComponentAdapterError.denied) { try F.scope(grant: "12/55/production") }
        for bad in ["11/34/prod", "12/-1/prod", "12/00/prod", "12/34/", "12/34/None", "12/34/a?x",
                    "12/34/prod/demo/..", F.mapped + "/x", F.mapped.replacingOccurrences(of: "dpl_", with: ".")] {
            #expect(throws: ComponentAdapterError.denied) { try F.scope(resource: bad) }
        }
        for bad in [["page": "0"], ["page": "21"], ["days": "365"], ["version": "latest"],
                    ["version": "v1.0.0 OR project:55"], ["version": "abc@example.org"]] {
            #expect(throws: ComponentAdapterError.invalid) { try F.scope("issues", bad) }
        }
        #expect(throws: ComponentAdapterError.invalid) { try F.scope("detail") }
        #expect(throws: ComponentAdapterError.invalid) { try F.scope("detail", ["id": "A-10"]) }
    }

    @Test func exactProjectAndSHALinksOnly() throws {
        let scope = try F.scope("issues", ["version": "app@1.0.2+3"], resource: F.mapped)
        let links = scope.association(release: "app@" + F.sha)
        #expect(links["github"] == .string("https://github.com/team/web/commit/" + F.sha))
        #expect(links["vercel"] == .string("https://vercel.com/space/my-app/dpl_test"))
        #expect(scope.association(release: String(repeating: "b", count: 40))["vercel"] == nil)
        #expect(scope.association(release: "app@1.0.2+3")["association"] == .string("none"))
        #expect(try F.scope().association(release: F.sha)["github"] == nil)
        #expect(scope.association(release: nil)["association"] == .string("none"))
    }
}
