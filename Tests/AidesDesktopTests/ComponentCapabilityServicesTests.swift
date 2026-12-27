import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentCapabilityServicesTests {
    typealias Services = ComponentCapabilityServices

    private func package(entry: String, component: String, origin: String) -> ComponentJSON {
        let declaration = ComponentJSON.object(["id": .string(entry), "origin": .string(origin)])
        let operation = ComponentJSON.object(["connection": .string(entry),
            "execution": .object(["adapter": .string("host")])])
        return .object(["source": .string("github"), "official": .bool(true),
            "manifest": .object(["id": .string(component)]),
            "connectors": .object([entry: .object(["connections": .array([declaration]),
                                                 "operations": .array([operation])])])])
    }

    @Test func refusalIsScopedAndCannotBeInferredFromDisplayCopy() {
        let item = package(entry: "example", component: "untitled", origin: "https://example.com")
            .updating("description", .string("Pending approval"))
        var options = ComponentAccountAccess(pairedCallbacks: true, profiles: [])
        #expect(Services.resolve(nil, item: item, entry: "example") == .unknown)
        #expect(Services.resolve(options, item: item, entry: "example") == .unknown)
        options.availability = "missingReview"
        #expect(Services.resolve(options, item: item, entry: "example") == .approval)
        #expect(Services.resolve(options, item: item, entry: "other") == .unknown)
        options.availability = "untrustedComponent"
        #expect(Services.resolve(options, item: item, entry: "example") == .unavailable)
        for status in ["available", "new-host-value", "offline"] {
            options.availability = status
            #expect(Services.resolve(options, item: item, entry: "example") == .unknown)
        }
    }

    @Test func manualCredentialsRequireTheScopedHostOffer() {
        let item = package(entry: "readwise", component: "readwise", origin: "https://readwise.io")
        var options = ComponentAccountAccess(pairedCallbacks: true, profiles: [])
        #expect(Services.resolve(options, item: item, entry: "readwise") == .unknown)
        options.manualScopes = ["highlights.read"]
        #expect(Services.resolve(options, item: item, entry: "readwise") == .connect)
        let other = package(entry: "readwise", component: "different", origin: "https://readwise.io")
        #expect(Services.resolve(options, item: other, entry: "readwise") == .unknown)
        options.availability = "missingReview"
        #expect(Services.resolve(options, item: item, entry: "readwise") == .approval)
    }

    @Test func declinedBrowserFlowDoesNotSuppressSeparateTokenPath() {
        let item = package(entry: CloudflareConnection.entry, component: "cloudflare", origin: CloudflareConnection.origin)
        let access = ComponentAccountAccess(pairedCallbacks: true, profiles: [], availability: "missingReview")
        let state = Services.resolve(access, item: item, entry: CloudflareConnection.entry)
        #expect(state == .tokenOnly)
        let mixed = Services(["one": state, "two": .approval, "three": .unknown])
        #expect(mixed.canConnect(entry: "one"))
        #expect(!mixed.canConnect(entry: "two"))
        #expect(!mixed.canConnect(entry: "three"))
        #expect(!mixed.canConnect(entry: "absent"))
        #expect(mixed.limit(entry: "absent") == nil)
        #expect(mixed.serviceLimit != nil)
        #expect(Services(["one": .connect]).serviceLimit == nil)
    }

    @Test func approvalNoticeIsScopedToNewConnectionsOnly() {
        let overview = ccText("New connections are awaiting service approval.", "新连接仍在等待服务方批准。")
        let mixed = ccText("Some new connections are awaiting service approval.", "部分新连接仍在等待服务方批准。")
        let waiting = Services(["one": .approval, "two": .approval])
        #expect(Services(["one": .approval]).serviceLimit == overview)
        #expect(waiting.serviceLimit == overview)
        #expect(waiting.limit(entry: "one") == ccText("Waiting for service approval", "等待服务方批准"))
        #expect(Services(["one": .approval, "two": .connect]).serviceLimit == mixed)
    }
}
