import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS13Tests {
    static let now = Date(timeIntervalSince1970: 1_735_689_600)

    static func scope(_ op: String, _ more: [String: CJ] = [:], caller: String = "view",
                      subject: String = "11:20") throws -> HubSpotScope {
        try HubSpotScope(operation: op, caller: caller, subject: subject, selector: "11",
            input: .object(["resource": .string("11")].merging(more) { _, value in value }), now: now)
    }

    @Test func strictPortalAndOperations() throws {
        for op in HubSpotScope.Operation.allCases {
            let route = op.route
            #expect(route.action == "read" && route.methods == ["oauth"] && route.scopes == ["read"])
            #expect(route.uses == [.display])
            #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(nil) }
        }
        for bad in ["111:20", "11:0", "11:2:3", "011:9", "11:"] {
            #expect(throws: ComponentAdapterError.denied) { try Self.scope("pipelines", subject: bad) }
        }
        for caller in ["agent", "widget", "automation"] {
            #expect(throws: ComponentAdapterError.denied) { try Self.scope("pipelines", caller: caller) }
        }
        for op in ["create", "manage_crm_objects", "email"] {
            #expect(throws: ComponentAdapterError.denied) { try Self.scope(op) }
        }
        #expect(throws: ComponentAdapterError.denied) { try Self.scope("tasks", ["resource": .string("22")]) }
        #expect(throws: ComponentAdapterError.denied) { try Self.scope("deals", ["after": .string("10")]) }
        #expect(throws: ComponentAdapterError.invalid) { try Self.scope("contacts", ["deal": .string("10")]) }
        #expect(throws: ComponentAdapterError.invalid) { try Self.scope("stages", ["pipeline": .string("../")]) }
    }

    @Test func strictFilterDatesAndWeek() throws {
        let args: [String: CJ] = ["pipeline": .string("custom-p"), "stage": .string("S_1")]
        let window = try Self.scope("followup", args).result([])
        #expect(window["start"] == .string("2024-12-30"))
        #expect(window["end"] == .string("2025-01-05"))
        let valid: [String: CJ] = ["start": .string("2024-02-29"), "end": .string("2024-03-01"), "owner": .string("33")]
        let all = args.merging(valid) { _, v in v }
        #expect(try Self.scope("deals", all).period?.duration == 172_800)
        for (field, value): (String, CJ) in [("start", .string("2024-02-30")), ("end", .string("2023-04-01")),
            ("end", .string("")), ("page", .int(0)), ("page", .int(6)), ("owner", .string("Name"))] {
            let bad = all.merging([field: value]) { _, v in v }
            #expect(throws: ComponentAdapterError.invalid) { try Self.scope("deals", bad) }
        }
    }
}
