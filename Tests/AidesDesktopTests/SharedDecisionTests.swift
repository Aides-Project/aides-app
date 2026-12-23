import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct SharedDecisionTests {
    @MainActor private final class Host {
        typealias Value = ComponentJSON
        let area = UUID(), origin = UUID(), host = UUID(), reviewer = UUID(), page = UUID(), operation = UUID()
        let fingerprint = String(repeating: "a", count: 64)
        var status = "waiting"
        var corrupt: String?
        var requests: [ComponentClient.Payload] = []
        var result: Value?
        let expires = Date.now.addingTimeInterval(200).timeIntervalSince1970.rounded()
        lazy var client = ComponentClient(area: area) { [unowned self] request in
            self.requests.append(request)
            switch request["action"] {
            case .string("catalog"):
                return .object(["revision": .number(1), "activity": .bool(true), "installations": .array([]),
                    "bindings": .array([self.binding, .object(["id": .string("connector"), "kind": .string("connector"),
                        "area": .string(self.area.uuidString), "installation": .string("app"),
                        "enabled": .bool(true), "version": .number(2)])])])
            case .string("activity"):
                let pending = ["waiting", "unknown"].contains(self.status)
                return .object(["items": .array(pending ? [self.item] : []), "recent": .array(pending ? [] : [self.item])])
            case .string("approve"):
                #expect(request["approval"] == .string(self.operation.uuidString))
                #expect(request["binding"] == self.binding["id"] && request["version"] == .number(3))
                #expect(request["input"] == nil && request["device"] == nil)
                if request["inspect"] == .bool(true) {
                    #expect(request["allow"] == nil && request["pickup"] == nil)
                    return self.inspection
                }
                if request["pickup"] == .bool(true) {
                    #expect(request["allow"] == nil && request["cancel"] == nil)
                    defer { self.result = nil }
                    return .object(["status": .string(self.status)]).updating("data", self.result)
                }
                if request["cancel"] == .bool(true) {
                    #expect(request["allow"] == .bool(false))
                    self.status = "cancelled"
                } else {
                    #expect(request["reviewDigest"] == .string(self.fingerprint))
                    self.status = request["allow"] == .bool(true) ? "ok" : "denied"
                }
                return .object(["status": .string(self.status)])
            default: throw ServerError.invalidResponse
            }
        }
        var binding: Value {
            .object(["id": .string(page.uuidString), "area": .string(area.uuidString), "installation": .string("app"),
                "name": .string("Synthetic"), "kind": .string("view"), "version": .number(3),
                "enabled": .bool(true), "connector": .string("connector"), "connectorVersion": .number(2)])
        }
        var item: Value {
            .object(["id": .string(operation.uuidString), "area": .string(area.uuidString), "binding": .string(page.uuidString),
                "status": .string(status), "summary": .string("translate"), "operation": .string("translate"),
                "originDevice": .string(origin.uuidString), "executionDevice": .string(host.uuidString),
                "needsReview": .bool(true), "modelRunning": .bool(status == "unknown"),
                "version": .number(3), "expires": .number(expires)])
                .updating("approver", status == "waiting" ? nil : .string(reviewer.uuidString))
        }
        var inspection: Value {
            let review = Value.object(["operation": .string("translate"), "target": .string("model"),
                "account": .string("account"), "arguments": .string("{}"), "effects": .array([.string("outbound")])])
            let reply = item.updating("summary", .string("translate\noutbound\nmodel\naccount\n\n{}"))
                .updating("review", review).updating("reviewDigest", .string(fingerprint))
            return corrupt.map { reply.updating($0, .string(UUID().uuidString)) } ?? reply
        }
        func open() async -> ComponentReceiptInbox {
            await client.refresh()
            let inbox = ComponentReceiptInbox(client: client)
            await inbox.reload()
            return inbox
        }
        var decisions: [ComponentClient.Payload] { requests.filter { $0["allow"] != nil } }
    }

    @Test(arguments: [false, true])
    func reviewBindsExactPresentationAndSendsOnlyOneDecision(_ allow: Bool) async throws {
        let host = Host()
        let inbox = await host.open()
        let row = try #require(inbox.items.first)
        #expect(row.detail == nil && row.needsReview)
        #expect(host.requests.count == 2)
        await inbox.decide(row, allow: allow)
        #expect(host.decisions.isEmpty)
        let stamp = host.client.activityStamp
        await inbox.inspect(row)
        let opened = try #require(inbox.reviewing)
        #expect(host.client.activityStamp == stamp)
        #expect(opened.item.devices == DecisionDevices(origin: host.origin, executor: host.host))
        #expect(opened.detail == host.inspection["review"])
        async let a: Void = inbox.decide(row, allow: allow, review: opened)
        async let b: Void = inbox.decide(row, allow: allow, review: opened)
        _ = await (a,b)
        #expect(host.decisions.count == 1)
        #expect(host.client.activityStamp != stamp)
        #expect(inbox.reviewing == nil && inbox.items.isEmpty)
        let receipt = try #require(inbox.history.first)
        #expect(receipt.text("status") == (allow ? "ok" : "denied"))
        #expect(DecisionDevices(receipt).approver == host.reviewer)
    }

    @Test(arguments: ["summary", "review", "originDevice", "executionDevice", "approval", "status", "reviewDigest"])
    func changedOrMissingDetailsNeverEnableADecision(_ field: String) async throws {
        let host = Host()
        host.corrupt = field
        let inbox = await host.open()
        let row = try #require(inbox.items.first)
        await inbox.inspect(row)
        #expect(inbox.reviewing == nil && inbox.message != nil)
        await inbox.decide(row, allow: true)
        #expect(host.decisions.isEmpty)
    }

    @Test(arguments: ["dismiss", "revoked", "denied", "ok", "unknown"])
    func staleSheetCannotSubmitOrCancel(_ event: String) async throws {
        let host = Host()
        let inbox = await host.open()
        let row = try #require(inbox.items.first)
        await inbox.inspect(row)
        let opened = try #require(inbox.reviewing)
        switch event {
        case "dismiss": inbox.dismiss()
        case "revoked": host.client.invalidate()
        default: host.status = event; await inbox.reload()
        }
        #expect(inbox.reviewing == nil)
        await inbox.decide(row, allow: false, review: opened)
        await inbox.cancelModel(row)
        #expect(host.decisions.isEmpty)
        if event == "unknown" {
            await inbox.cancelModel(try #require(inbox.items.first))
            #expect(host.decisions.count == 1 && host.status == "cancelled")
        }
    }

    @Test func originatingPageCollectsOnlyOptedInResultsWithoutVoting() async throws {
        let host = Host()
        let inbox = await host.open()
        let review = ComponentJSON.object(["approval": .string(host.operation.uuidString)])
        let pending = review.updating("pickup", .bool(true))
        #expect(await host.client.pickup(review, binding: host.binding, visible: { true }, interval: .zero) == nil)
        #expect(await host.client.pickup(pending, binding: host.binding, visible: { false }, interval: .zero) == nil)
        #expect(host.requests.count == 2)
        host.status = "ok"
        host.result = .object(["items": .array([])])
        let first = await host.client.pickup(pending, binding: host.binding, visible: { inbox.isCurrent }, interval: .zero)
        #expect(first?["data"]?.items("items") == [] && first?.pickupNotice == nil)
        let next = await host.client.pickup(pending, binding: host.binding, visible: { true }, interval: .zero)
        #expect(next?["data"] == nil && next?.pickupNotice != nil)
        #expect(host.decisions.isEmpty)
    }
}
