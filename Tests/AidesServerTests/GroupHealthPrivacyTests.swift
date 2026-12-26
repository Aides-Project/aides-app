import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupHealthPrivacyTests {
    private func allows(_ route: ServiceRoute, report: Bool, package: String = "health",
                        connector: String? = nil, profile: String? = nil,
                        page: String? = nil, widget: Bool = false, child: Bool = false,
                        fields: [String:CJ] = [:], automatic: Bool = true,
                        effects: [String] = ["read","outbound"], callers: [String] = ["view"]) -> Bool {
        let binding = ComponentBinding(area: UUID(), component: "fixture", kind: widget ? .widget : .view,
                                       entry: page ?? route.profile)
        let op = CJ.object(["id": .string(route.operation), "connection": .string(route.profile),
            "effects": .array(effects.map(CJ.string)), "availability": .array(callers.map(CJ.string)),
            "execution": .object(["adapter": .string("host"), "capability": .string("service"),
                "action": .string(route.action), "profile": .object(["id": .string(profile ?? route.profile)])])])
        let payload = CJ.object(fields.merging(["operation": .string(route.operation), "readOnly": .bool(automatic)]) { a, _ in a })
        return HealthPrivacy.allows(op, package: package, connector: connector ?? route.profile, source: .page(binding),
                                    payload: payload, nativeReport: report, child: child)
    }

    @Test func onlyTheTrustedReportMayReadHealthData() {
        for route in GroupS10a.routes + GroupS10b.routes {
            #expect(allows(route, report: true))
            #expect(!allows(route, report: false))
            #expect(!allows(route, report: false, fields: ["healthReview": .bool(true)]))
            #expect(!allows(route, report: false, automatic: false))
            #expect(!allows(route, report: true, package: "different"))
            #expect(!allows(route, report: true, widget: true))
            #expect(!allows(route, report: true, child: true))
            #expect(!allows(route, report: true, connector: "different"))
            #expect(!allows(route, report: true, page: "different"))
            #expect(!allows(route, report: true, automatic: false))
            #expect(!allows(route, report: true, effects: ["read","write"]))
            #expect(!allows(route, report: true, callers: ["view","agent"]))
            for key in ["chatGesture","selectionSource","requestDigest","contactHandoff"] {
                #expect(!allows(route, report: true, fields: [key:.string("synthetic")]))
            }
            for prefix in ["", "oauth.", "oauth.v2."] {
                for suffix in ["", "agent"] {
                    #expect(!allows(route, report: false, package: "different", connector: "other",
                                    profile: prefix + route.profile + suffix))
                }
            }
        }
    }

    @Test func unrelatedViewsDoNotReceiveReportPrivilegesOrRestrictions() throws {
        let route = try #require(GroupS10a.routes.first)
        #expect(allows(route, report: false, package: "different", connector: "other", profile: "other"))
        #expect(!allows(route, report: true, package: "different", connector: "other", profile: "other"))
        #expect(!allows(route, report: false, profile: "other"))
    }
}
