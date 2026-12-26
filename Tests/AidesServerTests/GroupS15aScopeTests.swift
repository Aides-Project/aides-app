import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS15aScopeTests {
    private func scope(_ fields: [String:CJ] = [:], caller: String = "view", profile: String = "ga4",
                       operation: String = "report", local: Bool? = nil, selector: String = "1/2",
                       subject: String = "sub123", scopes: Set<String> = ["read"]) throws -> GA4Scope {
        try GA4Scope(operation: operation, profile: profile, caller: caller, local: local,
            input: .object(["resource": .string(selector)].merging(fields) { _, right in right }),
            selector: selector, settings: .object(["resources": .array([.string("1/2"), .string("01/2")])]),
            subject: subject, scopes: scopes)
    }

    @Test func isolation() throws {
        _ = try scope()
        _ = try scope(caller: "widget")
        _ = try scope(caller: "agent", profile: "ga4agent", operation: "compare", local: true)
        #expect(throws: ComponentAdapterError.denied) { try scope(caller: "agent", local: true) }
        #expect(throws: ComponentAdapterError.denied) {
            try scope(caller: "agent", profile: "ga4agent", operation: "compare", local: false)
        }
        #expect(throws: ComponentAdapterError.denied) { try scope(subject: "oauth") }
        #expect(throws: ComponentAdapterError.denied) { try scope(scopes: ["read", "edit"]) }
        #expect(throws: ComponentAdapterError.denied) { try scope(selector: "01/2") }
        #expect(throws: ComponentAdapterError.denied) { try scope(selector: "3/2") }
        #expect(throws: ComponentAdapterError.denied) { try scope(["resource": .string("1/3")]) }
        #expect(throws: ComponentAdapterError.denied) { try scope(["dimensionFilter": .object([:])]) }
        #expect(throws: ComponentAdapterError.invalid) { try scope(["traffic": .string("all")], caller: "widget") }
        #expect(throws: ComponentAdapterError.invalid) { try scope(["page": .number(1.5)]) }
        #expect(throws: ComponentAdapterError.invalid) { try scope(["days": .int(30)]) }
    }

    @Test func propertyDaysAcrossDST() throws {
        let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let now = try GA4Days.parse("2026-03-13")
        let dates = try GA4Days(scope(), now: now, zone: zone)
        #expect([dates.start, dates.previousEnd, dates.middle, dates.end] ==
                ["2026-02-26", "2026-03-04", "2026-03-05", "2026-03-11"])
        let window = CJ.object(["timeZone": .string(zone.identifier), "currentEnd": .string(dates.end)])
        try GA4Days.verifyWindow(scope(), result: window, finished: now)
        #expect(throws: ComponentAdapterError.conflict) {
            try GA4Days.verifyWindow(scope(), result: window, finished: now.addingTimeInterval(8 * 3600))
        }
        let prior = try scope(["endDate": .string("2025-11-05"), "days": .int(14)])
        #expect(try GA4Days(prior, now: now, zone: zone).start == "2025-10-09")
        for day in ["2026-02-29", "2026-03-12", "2026-03-13", "2025-03-01", "yesterday", ""] {
            #expect(throws: ComponentAdapterError.invalid) {
                try GA4Days(scope(["endDate": .string(day)]), now: now, zone: zone)
            }
        }
    }
}
