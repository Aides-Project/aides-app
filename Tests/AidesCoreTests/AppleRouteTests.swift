import AidesCore
import Foundation
import Testing

struct AppleRouteTests {
    struct Route: Decodable {
        let profile, operation, action: String
        let effects, callers: Set<String>
    }

    @Test func negotiateAppleIndependentlyOfLegacyHostAndPageVersions() {
        let apple = ComponentJSON.object(["apple": .number(1)])
        let legacy = ComponentJSON.object(["file": .number(1)])
        let old = HostCapability.capabilities(for: "0.8.0")
        #expect(old["apple"] == nil)
        #expect(HostCapability.accepts(legacy, advertised: old))
        #expect(!HostCapability.accepts(apple, advertised: old))
        for version in ["0.7.999", "0.8.1-rc.1", "0.8.01", "0.8.1.0", "1..0.0"] {
            #expect(!HostCapability.accepts(apple, advertised: HostCapability.capabilities(for: version)))
        }
        for version in ["0.8.1", "0.8.2", "0.10.0", "1.0.0"] {
            let advertised = HostCapability.capabilities(for: version)
            #expect(HostCapability.accepts(apple, advertised: advertised))
            #expect(HostCapability.accepts(legacy, advertised: advertised))
            #expect(!HostCapability.accepts(.object(["apple": .number(2)]), advertised: advertised))
            #expect(!HostCapability.accepts(.object(["apple.files": .number(1)]), advertised: advertised))
        }
    }

    @Test func sdkRouteParity() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ComponentContract/apple-routes.json")
        let rows = try JSONDecoder().decode([Route].self, from: Data(contentsOf: path))
        #expect(rows.count == 105)
        #expect(Set(rows.map(\.profile)).count == 15)
        #expect(Set(rows.map { [$0.profile, $0.operation] }).count == rows.count)
        #expect(rows.count == AppleRoute.all.count)
        for row in rows {
            let route = try #require(AppleRoute.resolve(profile: row.profile, operation: row.operation))
            #expect(route.action == row.action)
            #expect(route.effects == row.effects)
            #expect(route.callers == row.callers)
            #expect(route.callers.isDisjoint(with: ["automation", "script"]))
            #expect(route.requiresApproval == !row.effects.isSubset(of: ["read", "outbound"]))
        }
        for (profile, operation) in [("apple.calendar", "run"), ("apple.music", "play"),
                                     ("apple.shortcuts", "list"), ("apple.files", "selectSource"),
                                     ("apple.Calendar", "list"), ("calendar", "list")] {
            #expect(AppleRoute.resolve(profile: profile, operation: operation) == nil)
        }
    }

    @Test func recursiveInputRestrictions() throws {
        typealias JSON = ComponentJSON
        let route = try #require(AppleRoute.resolve(profile: "apple.calendar", operation: "create"))
        #expect(route.accepts(input: .object(["title": .string("Test"), "resource": .string("apple")])))
        #expect(!route.accepts(input: .object(["resource": .string("other")])))
        #expect(!route.accepts(input: .array([])))
        for name in ["deviceID", "Device", "TargetDevice", "path", "script", "URL", "payload", "caller",
                     "RESOURCE", "binding", "credential", "bookmark", "command", "operation", "approval"] {
            let value = JSON.object([name: .string("ignored")])
            #expect(!route.accepts(input: value))
            #expect(!route.accepts(input: .object(["rows": .array([value])])))
        }
        #expect(!route.accepts(input: .object(["rows": .array([.object(["resource": .string("apple")])])])))
        let deep = (1...8).reduce(JSON.null) { child, _ in .array([child]) }
        #expect(!route.accepts(input: .object(["row": deep])))
    }
}
