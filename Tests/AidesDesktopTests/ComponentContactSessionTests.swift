import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentContactSessionTests {
    typealias JSON = ComponentJSON
    typealias Action = ComponentContactAction

    @MainActor
    final class Fixture {
        let area = UUID()
        let target = PairedDevice(name: "Test Mac")
        var device: JSON { .string(target.id.uuidString) }
        var enabled = ["search", "get", "duplicates", "create", "update"]
        var connected = true
        var pageReads = 0
        var requests = [ComponentClient.Payload]()
        var next: JSON = .null
        var version = 1
        var spoof = false
        var page: ComponentPage
        var connector: JSON
        var binding: JSON {
            .object(["id": .string("view"), "kind": .string("view"), "area": .string(area.uuidString),
                     "installation": .string("other"), "entry": .string("people"), "enabled": .bool(true),
                     "version": .number(2), "connector": .string("grant"), "connectorVersion": .number(1)])
        }

        init() throws {
            let actions = Action.allCases.map { action in
                JSON.object(["id": .string(action.rawValue), "operation": .string(action.operation),
                             "input": .object(action.inputs)])
            }
            page = try ComponentPage(.object(["title": .string("People"), "actions": .array(actions),
                "layout": .array([.object(["type": .string("text")])])]))
            connector = .object(["operations": .array(enabled.map { op in
                let route = AppleRoute.resolve(profile: "apple.contacts", operation: op)!
                let names = Set(Action.allCases.filter { $0.operation == op }.flatMap { $0.inputs.keys })
                let schema = JSON.object(Dictionary(uniqueKeysWithValues: names.map { ($0, JSON.object(["type": .string("string")])) }))
                return JSON.object([
                    "id": .string(op), "resources": .array([.string("apple")]),
                    "effects": .array(route.effects.map(JSON.string)), "availability": .array([.string("view")]),
                    "input": .object(["type": .string("object"), "properties": schema, "additionalProperties": .bool(false)]),
                    "output": .object(["type": .string("object")]),
                    "execution": .object(["version": .number(1), "profile": .object(["id": .string(route.profile)]),
                        "action": .string(route.action), "capability": .string("apple"), "adapter": .string("host")])
                ])
            })])
        }

        lazy var client = ComponentClient(area: area) { [unowned self] body in
            if body["action"] == .string("catalog") {
                let grant = JSON.object(["id": .string("grant"), "entry": .string("sample"),
                    "kind": .string("connector"), "enabled": .bool(true), "installation": .string("other"),
                    "area": .string(area.uuidString), "version": .number(1),
                    "resources": .array([.string("apple")]), "operations": .array(enabled.map(JSON.string)),
                    "apple": .object(["profile": .string("apple.contacts"), "label": .string("Test"),
                        "actions": .array(enabled.map(JSON.string)), "device": device, "revision": .number(Double(version))])])
                let item = JSON.object(["id": .string("other"), "connectors": .object(["sample": connector]),
                    "locales": .object(page.copy.tables), "presentations": .object(["view.people": .number(4)])])
                return .object(["revision": .number(1), "installations": .array([item]), "bindings": .array([binding, grant])])
            }
            if body["action"] == .string("page") {
                pageReads += 1
                return .object(["page": page.content])
            }
            requests.append(body)
            if let op = body["operation"], ["update", "create"].contains(op.stringValue) {
                return .object(["status": .string("waiting"), "summary": .string("Review"),
                    "review": .object(["operation": op]), "executionDevice": device,
                    "approval": spoof ? .string(UUID().uuidString) : body["requestID"]!, "pickup": .bool(true)])
            }
            if body["allow"] == .bool(false) { return .object(["status": .string("denied")]) }
            return next
        }
        func open() async throws -> ComponentContactSession {
            await client.refresh(force: true)
            return try ComponentContactSession(client: client, binding: binding, page: page, connected: { self.connected })
        }
        func reply(_ data: JSON) {
            next = .object(["status": .string("ok"), "data": data])
        }
        func list(_ items: [JSON], extra: [String: JSON] = [:]) {
            reply(.object(["items": .array(items), "hasMore": .bool(false), "next": .number(Double(items.count))]
                .merging(extra) { _, value in value }))
        }
        let person = JSON.object(["id": .string("B"), "name": .string("Alex"), "organization": .string("Lab"),
                                  "givenName": .string("Alex"), "familyName": .string("")])
        let one = JSON.object(["id": .string("one"), "value": .string("first@example.test"), "label": .string("Home")])
        let two = JSON.object(["id": .string("two"), "value": .string("second@example.test"), "label": .string("Work")])
        func search(_ session: ComponentContactSession) async throws {
            list([person.updating("id", .string("A")), person])
            session.type("query", "Alex")
            session.readPage()
            try await idle(session)
        }
        func get(_ session: ComponentContactSession, _ field: ContactField = .email) async throws {
            list(field == .name ? [] : [one, two], extra: [
                "field": .string(field.rawValue), "revision": .string("v"), "contact": person])
            session.read(field)
            try await idle(session)
        }
        func idle(_ session: ComponentContactSession) async throws {
            for _ in 0..<200 where session.busy { try await Task.sleep(for: .milliseconds(5)) }
            try #require(!session.busy)
        }
    }

    @Test func explicitlyChooseOneRecordAndAddressThenRereadAfterConflict() async throws {
        let f = try Fixture()
        let s = try await f.open()
        #expect(f.requests.isEmpty)
        try await f.search(s)
        #expect(s.contact == nil && s.rows.count == 2)
        s.choose(f.person.updating("id", .string("other")))
        #expect(s.contact == nil)
        s.choose(f.person)
        #expect(f.requests.count == 1 && s.position == 2)
        s.back()
        #expect(s.contact == nil && s.rows.count == 2 && s.position == nil && s.query == "Alex")
        s.choose(f.person)
        try await f.get(s)
        #expect(f.requests.last?["input"] == .object(["id": .string("B"), "field": .string("email"), "offset": .number(0)]))
        #expect(s.address == nil)
        s.choose(f.two)
        #expect(s.address?.expected == "second@example.test")
        s.edit(.replace)
        #expect(s.update == nil && s.address == nil)
        s.type("value", "review@example.test")
        s.save()
        s.save()
        try await f.idle(s)
        let pending = try #require(s.waiting)
        #expect(f.requests.count == 3)
        #expect(f.requests.last?["input"] == .object(["id": .string("B"), "selectedName": .string("Alex"),
            "field": .string("email"), "revision": .string("v"), "entry": .string("two"),
            "previous": .string("second@example.test"), "value": .string("review@example.test")]))
        f.next = .object(["status": .string("failed"), "appleFailure": .string("conflict")])
        s.decide(pending, allow: true)
        try await f.idle(s)
        #expect(s.message != nil && s.selected == nil && s.result == nil && s.contact == f.person)
        s.save()
        #expect(f.requests.count == 4)
        try await f.get(s)
        s.edit(.append)
        s.type("value", "other@example.test")
        #expect(s.update != nil && s.update?["previous"] == nil && s.update?["entry"] == nil)
        s.save()
        try await f.idle(s)
        let second = try #require(s.waiting)
        f.reply(.object(["contact": f.person, "verified": .bool(true)]))
        await s.pickup(second, interval: .milliseconds(1))
        try await f.idle(s)
        #expect(s.verified && s.contact == nil && s.draft.isEmpty)
        #expect(f.requests.last?["pickup"] == .bool(true) && f.requests.last?["allow"] == nil)
    }

    @Test func noCreationWithoutFreshReviewAndExplicitSeparation() async throws {
        let f = try Fixture()
        f.enabled = ["duplicates", "create"]
        let s = try await f.open()
        #expect(s.creating && !s.permits(.search))
        s.type("givenName", "Alex")
        f.list([f.person], extra: ["review": .string("old"), "hasDuplicates": .bool(true)])
        s.readPage()
        try await f.idle(s)
        #expect(s.creation == .separate)
        s.create(.create)
        s.type("organization", "Lab")
        s.create(.separate)
        #expect(f.requests.count == 1 && s.result == nil)
        f.list([f.person], extra: ["review": .string("new"), "hasDuplicates": .bool(true)])
        s.readPage()
        try await f.idle(s)
        s.create(.separate)
        try await f.idle(s)
        let pending = try #require(s.waiting)
        #expect(f.requests.last?["input"]?["separate"] == .bool(true))
        #expect(f.requests.last?["input"]?["review"] == .string("new"))
        s.decide(pending, allow: false)
        try await f.idle(s)
        #expect(!s.verified && s.creation == nil && s.draft["givenName"] == "Alex")
        f.list([], extra: ["review": .string("third"), "hasDuplicates": .bool(false)])
        s.readPage()
        try await f.idle(s)
        s.create(.create)
        try await f.idle(s)
        #expect(f.requests.last?["input"]?["separate"] == .bool(false))
        s.decide(try #require(s.waiting), allow: true)
        f.next = .object(["status": .string("unknown")])
        try await f.idle(s)
        let count = f.requests.count
        s.readPage()
        #expect(s.uncertain && f.requests.count == count)
    }

    @Test func rejectChangedGrantSpoofedReviewOrUnexpectedField() async throws {
        let f = try Fixture()
        f.version = 2
        await #expect(throws: ComponentPagePresentation.ReviewRequired.self) { _ = try await f.open() }
        f.version = 1
        let s = try await f.open()
        try await f.search(s)
        s.choose(f.person)
        f.list([f.one], extra: ["contact": f.person, "field": .string("email"), "revision": .string("v")])
        s.read(.phone)
        try await f.idle(s)
        #expect(s.rows.isEmpty && s.result == nil)
        try await f.get(s, .name)
        s.edit(.rename)
        s.type("organization", "")
        #expect(s.update == nil)
        s.type("organization", "Research")
        #expect(s.update?["givenName"] == .string("") && s.update?["organization"] == .string("Research"))
        f.spoof = true
        s.save()
        try await f.idle(s)
        #expect(s.waiting == nil && s.uncertain && !s.verified)
        f.client.invalidate()
        s.close()
        #expect(!s.current && s.contact == nil && s.result == nil)
    }

    @Test func paginatedCheckDoesNotReuseAChangedReviewOrSaveEarly() async throws {
        let f = try Fixture()
        let s = try await f.open()
        s.reset(creating: true)
        s.type("organization", "Lab")
        let items = (0..<20).map { f.person.updating("id", .string("id-\($0)")) }
        f.reply(.object(["items": .array(items), "next": .number(20), "hasMore": .bool(true),
                         "hasDuplicates": .bool(true), "review": .string("one")]))
        s.readPage()
        try await f.idle(s)
        #expect(s.creation == nil && s.next == 20)
        s.readPage(60)
        s.create(.separate)
        #expect(f.requests.count == 1)
        f.list([f.person], extra: ["next": .number(21), "hasDuplicates": .bool(true), "review": .string("two")])
        s.readPage(20)
        try await f.idle(s)
        #expect(f.requests.last?["input"]?["offset"] == .number(20))
        #expect(s.result == nil && s.creation == nil && s.message != nil)
        #expect(s.draft["organization"] == "Lab")
    }

    @Test func singlePhoneReplacementAndRevocationEraseCachedMatches() async throws {
        let f = try Fixture()
        let s = try await f.open()
        try await f.search(s)
        s.choose(f.person)
        let first = f.one.updating("value", .string("+1 202 555 0100"))
        let second = f.two.updating("value", .string("+1 202 555 0199"))
        f.list([first, second], extra: ["contact": f.person, "field": .string("phone"), "revision": .string("v")])
        s.read(.phone)
        try await f.idle(s)
        s.edit(.replace)
        #expect(s.editing == nil)
        s.choose(first)
        #expect(s.address == nil)
        s.edit(.replace)
        s.type("value", "+1 202 555 0123")
        #expect(s.update?["entry"] == first["id"] && s.update?["previous"] == first["value"])
        s.edit(nil)
        f.next = .object(["status": .string("failed"), "appleFailure": .string("revoked")])
        s.read(.phone)
        try await f.idle(s)
        s.back()
        #expect(s.contact == nil && s.selected == nil && s.query.isEmpty && s.rows.isEmpty && s.position == nil)
        #expect(s.message != nil && f.requests.count == 3)
    }
}
