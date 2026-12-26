import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN15bAccessTests {
    private let binding = UUID(), device = UUID()

    private func account() throws -> HostAccount {
        var fields: [String: CJ] = [
            "entry": .string("aeroapi"), "declaration": .string("aeroapi"), "method": .string("token"),
            "origin": .string("https://aeroapi.flightaware.com"), "name": .string("Synthetic"),
            "privateNetwork": .bool(false), "permissions": .array([.string("flights.read")])
        ]
        for field in ["id", "generation", "workspace", "owner", "installation", "subject"] {
            fields[field] = .id(UUID())
        }
        return try HostAccount.decode(.object(fields))
    }

    @Test func isolatedRightsAndApproval() throws {
        let principal = try account()
        let pin = try AeroLicense.pin(principal)
        let now = Date.now
        let receipt: [String: CJ] = [
            "source": .string("view"), "serviceView": .bool(true), "status": .string("dispatching"),
            "operation": .string("status"), "device": .id(device), "binding": .id(binding), "approver": .id(UUID())
        ]
        func grant(_ tier: AeroLicense.Tier = .standard, _ use: AeroLicense.Use = .business,
                   billing: Bool = true, display: Bool = true) -> AeroLicense {
            .init(tier: tier, use: use, accountPin: pin, billingReviewed: billing,
                  displayRights: display, expires: now.addingTimeInterval(60))
        }
        func check(_ grants: [AeroLicense], _ row: CJ?, _ owner: HostAccount, _ date: Date) throws {
            try EcoN15b.authorize(grants, account: owner, receipt: row, binding: binding, device: device, now: date)
        }

        #expect(EcoN15b.routes.isEmpty)
        #expect(EcoN15b.status.uses == [.display])
        #expect(EcoN15b.status.callers == ["view"])
        try check([grant()], .object(receipt), principal, now)
        try check([grant(.personal, .personalOrAcademic)], .object(receipt), principal, now)
        try check([grant(.premium, .businessToBusiness)], .object(receipt), principal, now)
        for invalid in [[], [grant(.personal)], [grant(.standard, .businessToBusiness)],
                        [grant(billing: false)], [grant(display: false)]] {
            #expect(throws: ComponentAdapterError.denied) { try check(invalid, .object(receipt), principal, now) }
        }
        #expect(throws: ComponentAdapterError.denied) { try check([grant()], nil, principal, now) }
        #expect(throws: ComponentAdapterError.denied) { try check([grant()], .object(receipt), account(), now) }
        #expect(throws: ComponentAdapterError.denied) {
            try check([grant()], .object(receipt), principal, now.addingTimeInterval(60))
        }
        for patch: [String: CJ] in [["status": .string("waiting")], ["status": .string("ok")],
            ["status": .string("denied")], ["approver": .null], ["source": .string("agent")],
            ["serviceView": .bool(false)], ["device": .id(UUID())], ["binding": .id(UUID())],
            ["chatGesture": .bool(true)]] {
            let altered = CJ.object(receipt.merging(patch) { _, value in value })
            #expect(throws: ComponentAdapterError.denied) { try check([grant()], altered, principal, now) }
        }
    }

    @Test func secretOnlyReachesFixedFlightPath() throws {
        let principal = try account()
        guard case .official(let base) = EcoN15b.status.endpoint else {
            Issue.record("Expected a fixed reviewed endpoint")
            return
        }
        let endpoint = try ServiceEndpoint(official: base)
        var target = try endpoint.url(segments: ["flights", "JL123"])
        var headers: [String: String] = [:]
        try ServiceCredentials.apply("opaque-fixture", account: principal, endpoint: endpoint,
                                     url: &target, headers: &headers)
        #expect(target.absoluteString == "https://aeroapi.flightaware.com/aeroapi/flights/JL123")
        #expect(headers == ["X-Apikey": "opaque-fixture"])
        var history = try endpoint.url(segments: ["history", "flights", "JL123"])
        var empty: [String: String] = [:]
        #expect(throws: ComponentAdapterError.denied) {
            try ServiceCredentials.apply("opaque-fixture", account: principal, endpoint: endpoint,
                                         url: &history, headers: &empty)
        }
        #expect(empty.isEmpty)
    }
}
