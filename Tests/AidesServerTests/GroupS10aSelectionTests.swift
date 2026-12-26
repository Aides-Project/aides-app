import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum PolarSample {
    static let subject = "polar-" + String(repeating: "x", count: 43)
    static func request(_ metric: String = "sleep", from: String = "2025-03-01", to: String = "2025-03-31",
                        fields: [String:CJ] = [:], selector: String? = nil, scopes: Set<String>? = nil,
                        caller: String = "view", subject: String = subject, allowed: Set<DataPurpose> = [.display],
                        expiry: Date = .distantFuture, resources: [String]? = nil) throws -> PolarSelection {
        let grant = DataPurposeGrant(source: "synthetic", expiresAt: expiry, platform: allowed,
                                     user: allowed, resource: allowed, selection: allowed, sensitivity: allowed)
        let input: [String:CJ] = ["from": .string(from), "to": .string(to), "resource": .string(metric)]
        return try PolarSelection(operation: metric, input: .object(input.merging(fields) { _, new in new }),
            caller: caller, selector: selector ?? metric,
            settings: .object(["resources":.array((resources ?? [metric]).map(CJ.string))]),
            subject: subject, scopes: scopes ?? [metric], grant: grant)
    }
}

struct GroupS10aSelectionTests {
    @Test func nativeOnlyConsentAndScope() throws {
        for route in PolarSelection.routes {
            #expect(route.methods == ["oauth"] && route.callers == ["view"])
            #expect(route.uses == [.display] && route.scopes == [route.operation])
            #expect(route.requiresResource && route.action == "read")
            #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(nil) }
        }
        for caller in ["widget", "agent", "automation"] {
            #expect(throws: ComponentAdapterError.denied) { try PolarSample.request(caller: caller) }
        }
        for purpose in DataPurpose.allCases where purpose != .display {
            #expect(throws: ComponentAdapterError.denied) { try PolarSample.request(allowed: [.display,purpose]) }
        }
        #expect(throws: ComponentAdapterError.denied) { try PolarSample.request(allowed: []) }
        #expect(throws: ComponentAdapterError.denied) { try PolarSample.request(expiry: .distantPast) }
        #expect(throws: ComponentAdapterError.denied) { try PolarSample.request(subject: "oauth") }
        #expect(throws: ComponentAdapterError.denied) { try PolarSample.request(scopes: ["training"]) }
        #expect(throws: ComponentAdapterError.denied) { try PolarSample.request("training", scopes: ["sleep"]) }
        #expect(throws: ComponentAdapterError.denied) { try PolarSample.request(selector: "training") }
        #expect(throws: ComponentAdapterError.denied) { try PolarSample.request(resources: ["training"]) }
        #expect(throws: ComponentAdapterError.invalid) { try PolarSample.request(fields: ["heartRate": .string("yes")]) }
        #expect(throws: ComponentAdapterError.invalid) { try PolarSample.request(fields: ["features": .string("routes")]) }
        #expect(throws: ComponentAdapterError.invalid) { try PolarSample.request("training", fields: ["heartRate": .bool(true)]) }
    }

    @Test func civilDaysAndHalfOpenBoundaries() throws {
        let a = try PolarSample.request(from: "2024-02-28", to: "2024-03-01")
        #expect(a.days == ["2024-02-28","2024-02-29","2024-03-01"])
        let b = try PolarSample.request("training", from: "2025-01-01", to: "2025-04-01")
        #expect(b.days.count == 91 && !b.heartRate)
        for day in ["2025-02-29","2025-02-28","2025-03-01","2025-05-31","2025-03-02&features=routes"] {
            #expect(throws: ComponentAdapterError.invalid) { try PolarSample.request(to: day) }
        }
    }
}
