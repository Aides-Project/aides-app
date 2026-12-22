import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentReceiptTests {
    @MainActor
    private final class Fixture {
        let area = UUID(), binding = UUID(), connector = UUID()
        var rows = [ComponentJSON]()
        var requests = [ComponentClient.Payload]()
        var loseResponse = false
        var enabled = true
        var revision = 1
        lazy var client = ComponentClient(area: area) { [unowned self] fields in
            try self.reply(fields)
        }

        private func reply(_ fields: ComponentClient.Payload) throws -> ComponentJSON {
            self.requests.append(fields)
            switch fields["action"] {
            case .string("catalog"):
                return .object(["revision": .number(Double(self.revision)), "installations": .array([]),
                    "bindings": .array([
                        .object(["id": .string(self.binding.uuidString), "area": .string(self.area.uuidString),
                            "installation": .string("app"), "kind": .string("view"), "name": .string("Changes"),
                            "connector": .string(self.connector.uuidString), "connectorVersion": .number(2),
                            "enabled": .bool(true), "version": .number(5)]),
                        .object(["id": .string(self.connector.uuidString), "area": .string(self.area.uuidString),
                            "installation": .string("app"), "kind": .string("connector"),
                            "enabled": .bool(self.enabled), "version": .number(2)])
                    ])])
            case .string("receipts"):
                #expect(fields.count == 2 && fields["area"] == .string(self.area.uuidString))
                return .object(["items": .array(self.rows)])
            case .string("approve"):
                let original = try #require(self.rows.first { $0["id"] == fields["approval"] })
                #expect(fields["area"] == original["area"])
                #expect(fields["version"] == original["version"])
                #expect(fields["binding"] == original["binding"])
                let allowed: Set<String> = ["action","approval","allow","area","version","binding",
                                            "presentationVersion","hostCapabilities"]
                #expect(Set(fields.keys) == allowed)
                #expect(fields["hostCapabilities"] == HostCapability.advertisement)
                #expect(fields["presentationVersion"] == .number(2))
                self.rows.removeAll { $0["id"] == original["id"] }
                if self.loseResponse {
                    self.rows.append(original.updating("status", .string("unknown")).updating("expires", nil))
                    throw URLError(.networkConnectionLost)
                }
                return .object(["status": fields["allow"] == .bool(true) ? .string("ok") : .string("denied")])
            default:
                Issue.record("Unexpected component request")
                throw ServerError.invalidResponse
            }
        }

        func row(_ status: String = "waiting") -> ComponentJSON {
            .object(["id": .string(UUID().uuidString), "area": .string(area.uuidString),
                "binding": .string(binding.uuidString), "version": .number(5), "status": .string(status),
                "operation": .string("post"), "summary": .string("Synthetic summary"),
                "expires": status == "waiting" ? .number(Date.now.timeIntervalSince1970.rounded() + 200) : .null])
        }

        func open() async -> ComponentReceiptInbox {
            await client.refresh(force: true)
            let inbox = ComponentReceiptInbox(client: client)
            await inbox.reload()
            return inbox
        }

        var decisions: [ComponentClient.Payload] { requests.filter { $0["action"] == .string("approve") } }
    }

    @Test func receiptsRequireThisAreaAndAnActivePageAndConnector() async throws {
        let f = Fixture()
        let allowed = f.row()
        f.rows = [allowed, allowed, f.row("ok"), f.row().updating("area", .string(UUID().uuidString)),
            f.row().updating("version", .number(6)), f.row().updating("expires", .number(1)),
            f.row().updating("binding", .string(f.connector.uuidString)), f.row().updating("summary", .string(""))]
        let inbox = await f.open()
        #expect(inbox.items.count == 1)
        let row = try #require(inbox.items.first)
        #expect(row.id.uuidString == allowed.fieldID)
        f.enabled = false
        f.revision += 1
        let next = await f.open()
        #expect(inbox.items.isEmpty && next.items.isEmpty)
        await inbox.decide(row, allow: true)
        #expect(f.decisions.isEmpty)
    }

    @Test func lostDecisionResponseOnlyRefreshesAndUnknownCannotBeRetried() async throws {
        let f = Fixture()
        f.rows = [f.row()]
        f.loseResponse = true
        let inbox = await f.open()
        let row = try #require(inbox.items.first)
        await inbox.decide(row, allow: true)
        let unknown = try #require(inbox.items.first)
        #expect(unknown.id == row.id && unknown.status == .unknown)
        await inbox.decide(unknown, allow: true)
        await inbox.decide(unknown, allow: false)
        await inbox.decide(row, allow: true)
        await inbox.reload()
        #expect(f.decisions.count == 1)
        #expect(f.requests.last?["action"] == .string("receipts"))
    }

    @Test(arguments: [true, false])
    func reviewUsesOneDecisionAndOriginalIdentity(allow: Bool) async throws {
        let f = Fixture()
        f.rows = [f.row()]
        let inbox = await f.open()
        let row = try #require(inbox.items.first)
        async let first: Void = inbox.decide(row, allow: allow)
        async let second: Void = inbox.decide(row, allow: allow)
        _ = await (first, second)
        #expect(inbox.items.isEmpty && f.decisions.count == 1)
        #expect(f.decisions.first?["allow"] == .bool(allow))
        #expect(f.decisions.first?["approval"] == .string(row.id.uuidString))
    }
}

extension ComponentReceiptTests {
    @Test func connectorOnlyActivityUsesScopeAndNeverReplaysUnconfirmedDelivery() async throws {
        let area = UUID(), binding = UUID(), operation = UUID()
        let source = ComponentJSON.object(["kind": .string("connector"), "id": .string(binding.uuidString),
            "area": .string(area.uuidString), "version": .number(3), "enabled": .bool(true)])
        let rule = ComponentJSON.object(["id": .string(operation.uuidString), "binding": .string(binding.uuidString),
            "area": .string(area.uuidString), "version": .number(3), "status": .string("running")])
        let client = ComponentClient(area: area) { request in
            switch request["action"] {
            case .string("catalog"):
                return .object(["revision": .number(1), "activity": .bool(true),
                                "installations": .array([]), "bindings": .array([source])])
            case .string("activity"):
                return .object(["items": .array([]), "rules": .array([
                    rule, rule.updating("version", .number(4)), rule.updating("area", .string(UUID().uuidString))
                ])])
            default:
                Issue.record("Reading activity must not execute an operation.")
                throw ServerError.invalidResponse
            }
        }
        await client.refresh()
        let inbox = ComponentReceiptInbox(client: client)
        await inbox.reload()
        #expect(inbox.rules == [rule] && inbox.items.isEmpty)
        #expect(await client.confirmedStatus(of: .string(operation.uuidString), for: source) == nil)
        client.invalidate()
        #expect(inbox.rules.isEmpty)
    }
}

@Test func operationReviewRequiresExactFieldsIncludingNewlines() throws {
    let summary = "list\nexecute, read\n/bin/ls -1\n/sample\nShared\nproject\n{}"
    let detail = ComponentJSON.object([
        "operation": .string("list"), "effects": .array([.string("execute"), .string("read")]),
        "target": .string("/bin/ls -1\n/sample"), "account": .string("Shared"),
        "resources": .array([.string("project")]), "arguments": .string("{}")
    ])
    let checked = try #require(OperationReview(summary: summary, detail: detail))
    #expect(checked.destination == "/bin/ls -1\n/sample")
    #expect(OperationReview(summary: summary, detail: nil) == nil)
    #expect(OperationReview(summary: summary, detail: detail.updating("account", .string("Other"))) == nil)
}
