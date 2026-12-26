import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct CardDAVDeliveryTests {
    typealias J = ComponentJSON

    @MainActor
    final class Replay {
        let base = ContactDeliveryTests.Fixture()
        let first = UUID()
        let account = UUID().uuidString
        let action = J.object(["id": .string("emails"), "operation": .string("emails")])
        let input = J.object(["id": .string("opaque-card"), "resource": .string("book-a")])
        let rows: [J] = [
            .object(["index": .number(1), "label": .string("Home"), "value": .string("private@example.test")]),
            .object(["index": .number(2), "label": .string("Café"), "value": .string("chosen@example.test")])
        ]
        var read: CardDAVRead!
        var recheck: J?
        var invitation: ((J) -> J)?
        var discoveries = 0
        var lockAfter = 10
        var delayPreview = false
        var source: J { base.source }
        var calls: [J] { base.calls }
        var client: ComponentClient { base.client }
        var result: J { .object(["status": .string("ok"), "data": .object(["items": .array(rows)])]) }
        var proof: J { result.updating("cardHandoff", .bool(true)) }

        func newRead(input: J? = nil) -> CardDAVRead? {
            CardDAVRead(client: client, binding: source, action: action, row: self.input,
                        input: input ?? self.input, request: first, pending: .object([
                            "status": .string("waiting"), "approval": .string(first.uuidString),
                            "review": .object(["operation": .string("emails")])
                        ]))
        }

        func setup() async throws {
            try await base.setup()
            let original = base.source
            base.source = original.updating("entry", .string("carddav"))
            let uses = J.array([.string("display"), .string("storage")])
            let bindings = base.catalog.items("bindings").map { item -> J in
                if item == original { return source }
                guard item["id"] == source["connector"] else { return item }
                return item.updating("entry", .string("carddav")).updating("apple", nil)
                    .updating("operations", .array([.string("emails")])).updating("connection", .string(account))
                    .updating("resources", .array([.string("book-a")])).updating("dataPurposes", uses)
                    .updating("resourcePurposes", .object(["book-a": uses])).updating("selectionRestricted", .bool(true))
            }
            let email = J.object([
                "id": .string("emails"), "connection": .string("carddav"), "availability": .array([.string("view")]),
                "resources": .array([.string("book")]), "effects": .array([.string("read"), .string("outbound")]),
                "execution": .object(["adapter": .string("host"), "version": .number(1), "capability": .string("service"),
                                      "profile": .object(["id": .string("carddav")]), "action": .string("read")])
            ])
            let connection = J.object(["id": .string("carddav"), "origin": .string("https://carddav.invalid")])
            let connector = J.object(["operations": .array([email]), "connections": .array([connection]),
                                      "purposeUses": .object(["emails": uses])])
            let installs = base.catalog.items("installations").map { item -> J in
                let view = item["manifest"]?.items("views").first?.fieldID
                if item["id"] != source["installation"] {
                    return item.updating("manifest", item["manifest"]?.updating("id", .string(view == "imap" ? "email" : "calendar")))
                }
                let sourceView = J.object(["id": .string("carddav"), "requires": .array([.string("connector:carddav")])])
                return item.updating("manifest", .object(["id": .string("contacts"), "views": .array([sourceView])]))
                    .updating("connectors", .object(["carddav": connector]))
            }
            let accountRow = J.object([
                "id": .string(account), "entry": .string("carddav"), "installation": source["installation"] ?? .null,
                "name": .string("Synthetic"), "declaration": .string("carddav"), "origin": connection["origin"] ?? .null,
                "method": .string("appPassword"), "serviceOperations": .array([.string("emails")]),
                "scopes": .array([.string("card.read"), .string("card.email")])
            ])
            let accounts = base.catalog.items("connections") + [accountRow]
            let active = J.object(["status": .string("active")])
            let access = Dictionary(uniqueKeysWithValues: accounts.map { ($0.fieldID, active) })
            base.catalog = base.catalog.updating("bindings", .array(bindings)).updating("installations", .array(installs))
                .updating("connections", .array(accounts)).updating("accountAccess", .object(access))
                .updating("unavailablePages", .array([]))
            base.intercept = { [unowned self] request in
                if let claim = request["contactInvitation"] {
                    return invitation?(claim) ?? .object(["contactInvitation": claim, "milliseconds": .number(5000)])
                }
                guard request["binding"] == source["id"] else { return nil }
                if request.text("action") == "invoke", request.text("operation") == "emails" {
                    return .object(["status": .string("waiting"), "approval": request["requestID"] ?? .null,
                                    "summary": .string("Confirm"), "review": .object(["operation": .string("emails")]),
                                    "pickup": .bool(true)])
                }
                guard request.text("action") == "approve", request["allow"] != .bool(false) else { return nil }
                return recheck ?? result
            }
            await client.refresh(force: true)
            var initial = try #require(newRead())
            let accepted = initial.accept(proof, approval: .string(first.uuidString))
            try #require(accepted)
            read = initial
        }

        func delivery(calendar: Bool = false) throws -> ContactDelivery {
            let target = try #require(client.contactDestinations(from: source).first { ($0.calendar != nil) == calendar })
            let pin = try #require(CardDAVSelection(read, address: read.addresses[1]))
            return ContactDelivery(client: client, destination: target, recipient: .card(pin),
                                   online: { [unowned self] in base.online }, discover: { [unowned self] in
                discoveries += 1
                if delayPreview, discoveries >= 3 { try await Task.sleep(for: .milliseconds(15)) }
                return [AppleDeviceStatus(device: base.target, capabilities: .init(os: "test", version: "0.8.1",
                    session: discoveries > lockAfter ? .locked : .interactive,
                    services: [AppleServiceStatus(profile: "apple.calendar", access: .authorized, operations: ["create"])]))]
            })
        }

        func changeLink(_ update: (J) -> J) {
            base.catalog = base.catalog.updating("bindings", .array(base.catalog.items("bindings").map {
                $0["id"] == source["connector"] ? update($0) : $0
            }))
        }
    }

    @Test func draftRequiresRecheckThenNewDraftApproval() async throws {
        for remote in [false, true] {
            let r = Replay()
            try await r.setup()
            let delivery = try r.delivery()
            #expect(!r.client.selectionMayRetain(from: r.source))
            await delivery.confirm(subject: "Topic", body: "Content")
            let first = try #require(delivery.waiting)
            let source = try #require(r.calls.first { $0["contactHandoff"] != nil })
            let claim = try #require(source["contactHandoff"])
            #expect(source["input"] == r.input && source["binding"] == r.source["id"])
            #expect(claim["approval"] == .string(r.first.uuidString) && claim["index"] == .number(2))
            #expect(claim.text("value") == "chosen@example.test" && claim.text("purpose") == "draft")
            #expect(claim.text("target") == delivery.destination.id && claim.text("request") == delivery.id.uuidString)
            #expect(source["requestID"] != claim["approval"] && source["requestID"] != claim["request"])
            #expect(!r.calls.contains { $0.text("operation") == "localdraft" })
            if remote { await delivery.pickup(first, interval: .milliseconds(1)) }
            else { await delivery.decide(first, allow: true) }
            let second = try #require(delivery.waiting)
            #expect(second["approval"] == claim["request"] && !delivery.checkingCard)
            await delivery.decide(first, allow: true)
            if remote { await delivery.pickup(second, interval: .milliseconds(1)) }
            else { await delivery.decide(second, allow: true) }
            await delivery.decide(second, allow: true)
            #expect(delivery.outcome == .saved)
            let draft = try #require(r.calls.first { $0.text("operation") == "localdraft" })
            #expect(draft["selectionSource"]?["cardApproval"] == source["requestID"])
            #expect(draft["requestID"] == claim["request"] && draft["input"]?.text("to") == "chosen@example.test")
            #expect(draft["input"]?.text("subject") == "Topic" && draft["input"]?.text("body") == "Content")
            #expect(draft["input"]?.objectValue?.filter { !["to","subject","body"].contains($0.key) }
                .values.allSatisfy { $0 == .string("") } == true)
            #expect(!draft.prettyJSON.contains("private@") && !draft.prettyJSON.contains("opaque-card"))
            #expect(r.calls.filter { $0.text("action") == "approve" }.map { $0["binding"] } == [r.source["id"], draft["binding"]])
        }
    }

    @Test func supersededOrDeniedAddressNeverLeavesContacts() async throws {
        for index in 0..<7 {
            let r = Replay()
            try await r.setup()
            let delivery = try r.delivery()
            await delivery.confirm(subject: "", body: "")
            let pending = try #require(delivery.waiting)
            var row = r.rows[1]
            switch index {
            case 0: row = row.updating("label", .string("Cafe\u{301}"))
            case 1: row = row.updating("index", .number(1))
            case 2: row = row.updating("value", .string("other@example.test"))
            case 3: row = row.updating("value", .string("chosen@example.test,copy@example.test"))
            case 4: r.changeLink { $0.updating("version", .number(88)) }
            case 5: r.base.online = false
            default: break
            }
            r.recheck = r.result.updating("data", .object(["items": .array([r.rows[0], row])]))
            await delivery.decide(pending, allow: index != 6)
            #expect(!r.calls.contains { $0.text("operation") == "localdraft" || $0["contactInvitation"] != nil })
            #expect(delivery.outcome != .saved)
        }
    }

    @Test func sourceAndBookGrantsAreNarrow() async throws {
        let r = Replay()
        try await r.setup()
        var read = try #require(r.newRead())
        let unversioned = read.accept(r.result, approval: .string(r.first.uuidString))
        let wrongApproval = read.accept(r.proof, approval: .string(UUID().uuidString))
        #expect(!unversioned && !wrongApproval)
        #expect(r.newRead(input: r.input.updating("resource", .string("another-book"))) == nil)
        #expect(r.newRead(input: r.input.updating("id", .string("another-card"))) == nil)
        #expect(r.newRead(input: r.input.updating("resource", nil)) != nil)
        let original = r.base.catalog
        for index in 0..<5 {
            r.base.catalog = original
            switch index {
            case 0: r.changeLink { $0.updating("resourcePurposes", .object(["book-a": .array([.string("display")])])) }
            case 1: r.changeLink { $0.updating("dataPurposes", .array([])) }
            case 2: r.changeLink { $0.updating("resources", .array([.string("book-a"), .string("book-b")])) }
            case 3: r.base.catalog = original.updating("accountAccess", .object([:]))
            default: r.base.catalog = original.updating("connections", .array(original.items("connections").map {
                $0.fieldID == r.account ? $0.updating("scopes", .array([.string("card.read")])) : $0
            }))
            }
            await r.client.refresh(force: true)
            let choices = r.client.contactDestinations(from: r.source)
            #expect(choices.count == (index == 0 ? 1 : 0))
            #expect(!choices.contains { $0.calendar == nil })
            #expect(!r.read.current(r.client))
        }
    }

    @Test func draftReviewCannotSurviveRevocationOrCancellation() async throws {
        for index in 0..<4 {
            let r = Replay()
            try await r.setup()
            let delivery = try r.delivery()
            await delivery.confirm(subject: "Do not save", body: "")
            let first = try #require(delivery.waiting)
            await delivery.decide(first, allow: true)
            let second = try #require(delivery.waiting)
            switch index {
            case 0:
                r.changeLink { $0.updating("dataPurposes", .array([.string("display")])) }
                await r.client.refresh(force: true)
            case 1:
                let bindings = r.base.catalog.items("bindings").filter { $0 != delivery.destination.link }
                r.base.catalog = r.base.catalog.updating("bindings", .array(bindings))
                await r.client.refresh(force: true)
            case 2: delivery.close()
            default: break
            }
            await delivery.decide(second, allow: index != 3)
            #expect(!r.calls.contains { $0.text("action") == "approve" && $0["allow"] == .bool(true) &&
                $0["binding"] == delivery.destination.view["id"] })
            if index == 3 { #expect(delivery.outcome == .denied) }
            else { #expect(!delivery.current) }
        }
    }

    @Test func invitationIsLocalAndChecksTheDeviceAndFreshClaim() async throws {
        for index in 0..<7 {
            let r = Replay()
            try await r.setup()
            let delivery = try r.delivery(calendar: true)
            switch index {
            case 1: r.lockAfter = 1
            case 2: r.lockAfter = 2
            case 3: r.invitation = { _ in .object(["contactInvitation": .null, "milliseconds": .number(100)]) }
            case 4: r.invitation = { .object(["contactInvitation": $0, "milliseconds": .number(5001)]) }
            case 5: r.invitation = { .object(["contactInvitation": $0, "milliseconds": .number(0)]) }
            case 6:
                r.delayPreview = true
                r.invitation = { .object(["contactInvitation": $0, "milliseconds": .number(1)]) }
            default: break
            }
            await delivery.confirm(subject: "Private title", body: "Never transfer")
            let pending = try #require(delivery.waiting)
            await delivery.pickup(pending, interval: .milliseconds(1))
            #expect((delivery.outcome == .preview("chosen@example.test")) == (index == 0))
            #expect(r.calls.filter { $0["contactInvitation"] != nil }.count == (index == 1 ? 0 : 1))
            #expect(!r.calls.contains { $0.text("operation") == "create" || $0.text("operation") == "localdraft" })
            #expect(!r.calls.contains { $0.prettyJSON.contains("Private title") || $0.prettyJSON.contains("Never transfer") })
            #expect(!r.calls.contains { $0["binding"] != r.source["id"] && $0.prettyJSON.contains("@example.test") })
        }
    }
}
