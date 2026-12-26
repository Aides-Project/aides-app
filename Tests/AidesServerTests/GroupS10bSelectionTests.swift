import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum GoogleHealthFixture {
    static func select(_ metric: HealthSelection.Metric = .sleep, fields: [String:CJ] = [:],
                       scopes: Set<String>? = nil, resources: [String]? = nil, selector: String? = nil,
                       caller: String = "view", subject: String = "synthetic:42",
                       allowed: Set<DataPurpose> = [.display], expiry: Date = .distantFuture) throws -> HealthSelection {
        let grant = DataPurposeGrant(source: "synthetic", expiresAt: expiry, platform: allowed,
                                     user: allowed, resource: allowed, selection: allowed, sensitivity: allowed)
        let values: [String:CJ] = ["from":.string("2026-03-01"),"to":.string("2026-03-31"),
                                   "resource":.string(metric.rawValue)]
        let selected = (resources ?? [metric.rawValue]).map(CJ.string)
        return try HealthSelection(operation: metric.operation, input: .object(values.merging(fields) { _,new in new }),
            caller: caller, selector: selector ?? metric.rawValue, settings: .object(["resources":.array(selected)]),
            subject: subject, scopes: scopes ?? [metric.rawValue], grant: grant)
    }
}

struct GroupS10bSelectionTests {
    @Test func explicitPerMetricAndDisplayConsent() throws {
        for route in HealthSelection.routes {
            #expect(route.methods == ["oauth"] && route.callers == ["view"] && route.uses == [.display])
            #expect(route.action == "read" && route.requiresResource && route.scopes.count == 1)
        }
        for caller in ["widget","agent","automation"] {
            #expect(throws: ComponentAdapterError.denied) { try GoogleHealthFixture.select(caller: caller) }
        }
        for purpose in DataPurpose.allCases where purpose != .display {
            #expect(throws: ComponentAdapterError.denied) { try GoogleHealthFixture.select(allowed: [.display,purpose]) }
        }
        #expect(throws: ComponentAdapterError.denied) { try GoogleHealthFixture.select(expiry: .distantPast) }
        #expect(throws: ComponentAdapterError.denied) { try GoogleHealthFixture.select(subject: "google-only") }
        #expect(throws: ComponentAdapterError.denied) { try GoogleHealthFixture.select(scopes: ["sleep","drive"]) }
        #expect(throws: ComponentAdapterError.denied) { try GoogleHealthFixture.select(selector: "activity") }
        let retained: Set<String> = ["sleep","activity"]
        #expect(throws: ComponentAdapterError.denied) { try GoogleHealthFixture.select(.weight, scopes: retained) }
        #expect(throws: ComponentAdapterError.denied) { try GoogleHealthFixture.select(.weight, resources: Array(retained)) }
        _ = try GoogleHealthFixture.select(.sleep, scopes: retained)
        _ = try GoogleHealthFixture.select(.activity, scopes: retained)
    }

    @Test func pinnedQueriesAndCivilDates() throws {
        for metric in HealthSelection.Metric.allCases {
            let input = try GoogleHealthFixture.select(metric)
            let query = input.query(cursor: "next")
            let field = metric.timeField
            #expect(query.first?.value == "\(field) >= \"2026-03-01\" AND \(field) < \"2026-03-31\"")
            #expect(query.last?.name == "pageToken" && query.last?.value == "next")
            let family = query.first { $0.name == "dataSourceFamily" }
            #expect(family?.value == (metric == .weight ? nil : "users/me/dataSourceFamilies/google-wearables"))
            #expect(input.path == ["v4","users","me","dataTypes",metric.dataType,
                                   metric == .weight ? "dataPoints" : "dataPoints:reconcile"])
        }
        for day in ["2026-03-01","2026-02-30","2026-03-32","2026-05-31","2026-03-30 OR true"] {
            #expect(throws: ComponentAdapterError.invalid) { try GoogleHealthFixture.select(fields: ["to":.string(day)]) }
        }
        _ = try GoogleHealthFixture.select(fields: ["to":.string("2026-05-30")])
        for key in ["url","filter","pageToken","dataSourceFamily","unit","origin"] {
            #expect(throws: ComponentAdapterError.invalid) { try GoogleHealthFixture.select(fields: [key:.string("x")]) }
        }
        #expect(throws: ComponentAdapterError.invalid) { try GoogleHealthFixture.select(.weight, fields: ["unit":.string("g")]) }
        #expect(throws: ComponentAdapterError.invalid) { try GoogleHealthFixture.select(.weight, fields: ["origin":.string("watch")]) }
    }
}
