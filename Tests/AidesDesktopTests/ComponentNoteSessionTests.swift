import AidesCore
import CryptoKit
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentNoteSessionTests {
    typealias JSON = ComponentJSON
    typealias Action = ComponentNoteAction

    @MainActor
    final class Fixture {
        let area = UUID(), workspaceID = UUID(), installation = UUID()
        var generation = UUID()
        let target = PairedDevice(name: "Test Mac")
        var device: JSON { .string(target.id.uuidString) }
        var enabled = Action.allCases.map(\.rawValue)
        var selectedDevice: JSON?
        var blocked = false
        var official = true
        var online = true
        var requests = [ComponentClient.Payload]()
        var pages = 0
        var response = JSON.object(["status": .string("failed")])
        var spoof = false
        var page: ComponentPage
        var definition: JSON
        var binding: JSON {
            .object(["id": .string("view"), "kind": .string("view"), "area": .string(area.uuidString),
                "installation": .string(installation.uuidString), "entry": .string("apple-notes"), "enabled": .bool(true),
                "version": .number(2), "connector": .string("grant"), "connectorVersion": .number(1)])
        }
        init() throws {
            let actions = Action.allCases.map { action in
                JSON.object(["id": .string(action.rawValue), "operation": .string(action.rawValue), "input": action.template])
            }
            page = try ComponentPage(.object(["title": .string("Notes"), "actions": .array(actions),
                "layout": .array([.object(["type": .string("text")])])]))
            definition = .object(["operations": .array(Action.allCases.map { action in
                let route = AppleRoute.resolve(profile: "apple.notes", operation: action.rawValue)!
                let schema = JSON.object(action.template.objectValue!.mapValues { _ in .object(["type": .string("string")]) })
                return JSON.object([
                    "id": .string(action.rawValue), "resources": .array([.string("apple")]),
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
                let grant = JSON.object(["id": .string("grant"), "entry": .string("apple-notes"),
                    "kind": .string("connector"), "enabled": .bool(true), "installation": .string(installation.uuidString),
                    "area": .string(area.uuidString), "version": .number(1),
                    "resources": .array([.string("apple")]), "operations": .array(enabled.map(JSON.string)),
                    "selectionRestricted": .bool(blocked),
                    "apple": .object(["profile": .string("apple.notes"), "label": .string("Test · Inbox"),
                        "actions": .array(enabled.map(JSON.string)), "device": selectedDevice ?? device,
                        "cloud": .bool(false), "revision": .number(1)])])
                let item = JSON.object(["id": .string(installation.uuidString), "connectors": .object(["apple-notes": definition]),
                    "manifest": .object(["id": .string("notes")]), "hostRequirements": .object(["apple": .number(1)]),
                    "official": .bool(official), "ownerID": .number(368857922), "repositoryID": .number(1),
                    "source": .string("github"), "generation": .string(generation.uuidString),
                    "memberAreas": .array([.string(area.uuidString)]),
                    "locales": .object(page.copy.tables), "presentations": .object(["view.apple-notes": .number(4)])])
                return .object(["revision": .number(1), "memberships": .bool(true), "selectionHandoffs": .bool(true),
                    "workspaceID": .string(workspaceID.uuidString), "hostCapabilities": HostCapability.advertisement,
                    "areaEnabled": .bool(true), "installations": .array([item]), "bindings": .array([binding, grant])])
            }
            if body["action"] == .string("page") { pages += 1; return .object(["page": page.content]) }
            requests.append(body)
            if let operation = body["operation"]?.stringValue, let action = Action(rawValue: operation), action.review {
                return try preview(body, action)
            }
            return response
        }

        func preview(_ body: ComponentClient.Payload, _ action: Action) throws -> JSON {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let bytes = try encoder.encode(body["input"])
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let arguments = String(decoding: bytes, as: UTF8.self) + "\nSHA-256 " + hash
            let effects = try #require(AppleRoute.resolve(profile: "apple.notes", operation: action.rawValue)).effects.sorted()
            let summary = [action.rawValue, effects.joined(separator: ", "), "Mac", "", "Test · Inbox", arguments].joined(separator: "\n")
            let detail = JSON.object(["operation": .string(action.rawValue), "effects": .array(effects.map(JSON.string)),
                "resources": .array([.string("Test · Inbox")]), "arguments": .string(arguments), "target": .string("Mac")])
            return .object(["status": .string("waiting"), "summary": .string(summary), "review": detail,
                "executionDevice": spoof ? .string(UUID().uuidString) : device,
                "approval": body["requestID"]!, "pickup": .bool(true)])
        }

        func open() async throws -> ComponentNoteSession {
            await client.refresh(force: true)
            return try ComponentNoteSession(client: client, binding: binding, page: page, connected: { self.online })
        }

        func reply(_ data: JSON) { response = .object(["status": .string("ok"), "data": data]) }
        func verify() { reply(.object(["status": .string("verified"), "readBack": .bool(true)])) }
        func idle(_ session: ComponentNoteSession) async throws {
            for _ in 0..<200 where session.busy { try await Task.sleep(for: .milliseconds(5)) }
            try #require(!session.busy)
        }

        let row = JSON.object(["id": .string("opaque-b"), "title": .string("Travel"),
                              "modified": .string("2026-12-15T12:20:10Z")])
        let revision = String(repeating: "a", count: 64)
        func list(_ session: ComponentNoteSession) async throws {
            let twin = row.updating("id", .string("opaque-a"))
            reply(.object(["items": .array([twin, row])]))
            session.browse(.list)
            try await idle(session)
        }
        func get(_ session: ComponentNoteSession, text: String = "Travel\nTake a train",
                 writable: Bool = true, truncated: Bool = false) async throws {
            let selected = try #require(session.selected ?? session.rows.last)
            let value = row.updating("revision", .string(revision)).updating("text", .string(text))
                .updating("writable", .bool(writable)).updating("truncated", .bool(truncated))
                .updating("title", .string("Travel II"))
            reply(value)
            session.read(selected)
            try await idle(session)
        }
    }

    @Test func noImplicitReadsAndSkippedLockedRowsStillAllowPaging() async throws {
        let f = try Fixture()
        let s = try await f.open()
        s.changeQuery(String(repeating: "中", count: 86))
        s.browse(.search)
        s.changeQuery("Travel")
        #expect(f.requests.isEmpty)
        f.reply(.object(["items": .array([]), "next": .number(10)]))
        s.browse(.search)
        try await f.idle(s)
        #expect(s.listing == .search && s.rows.isEmpty && s.next == 10)
        s.browse(.search, start: 42)
        f.reply(.object(["items": .array([f.row])]))
        s.browse(.search, start: 10)
        try await f.idle(s)
        #expect(f.requests.count == 2)
        #expect(f.requests.last?["input"] == .object(["query": .string("Travel"), "offset": .number(10), "limit": .number(10)]))
        let stale = try #require(s.rows.first)
        s.changeQuery("Other")
        s.read(stale)
        #expect(s.rows.isEmpty && f.requests.count == 2)
    }

    @Test func latestRevisionOnlyAndConflictRequiresComparisonBeforeAnotherEdit() async throws {
        let f = try Fixture()
        let s = try await f.open()
        try await f.list(s)
        try await f.get(s)
        #expect(f.requests.last?["input"] == .object(["id": .string("opaque-b")]))
        s.edit(.update)
        #expect(s.change == nil)
        s.type("Draft\nNew text")
        s.save()
        s.save()
        try await f.idle(s)
        let preview = try #require(s.waiting)
        #expect(f.requests.count == 3)
        #expect(f.requests.last?["input"] == .object(["text": .string("Draft\nNew text"), "revision": .string(f.revision),
            "id": .string("opaque-b"), "currentTitle": .string("Travel II")]))
        f.response = .object(["status": .string("failed"), "appleFailure": .string("conflict")])
        s.decide(preview, allow: true)
        try await f.idle(s)
        #expect(s.comparison == "Draft\nNew text" && s.note == nil && s.change == nil)
        try await f.get(s, text: "Travel II\nNewer")
        s.save()
        s.edit(.append)
        #expect(s.change == nil && s.editing == nil && f.requests.count == 5)
        s.discard()
        s.edit(.append)
        s.type("New paragraph")
        s.save()
        try await f.idle(s)
        let second = try #require(s.waiting)
        #expect(f.requests.last?["input"]?["text"] == .string("New paragraph"))
        #expect(f.requests.last?["input"]?["revision"] == .string(f.revision))
        f.verify()
        await s.pickup(second, interval: .milliseconds(1))
        try await f.idle(s)
        #expect(s.verified && s.comparison == nil && s.rows.isEmpty && s.draft.isEmpty && s.note == nil)
        #expect(f.requests.last?["pickup"] == .bool(true) && f.requests.last?["allow"] == nil)
    }

    @Test func rejectNonPlainTruncatedLockedOrOtherNoteAndStaleApproval() async throws {
        let f = try Fixture()
        let s = try await f.open()
        try await f.list(s)
        try await f.get(s, text: "<script>not markup</script>", writable: false)
        s.edit(.update)
        #expect(s.editing == nil && s.note?.text == "<script>not markup</script>")
        try await f.get(s, truncated: true)
        s.edit(.append)
        #expect(s.editing == nil && s.note?.writable == false)
        f.response = .object(["status": .string("failed"), "appleFailure": .string("unauthorized")])
        s.read(try #require(s.selected))
        try await f.idle(s)
        #expect(s.note == nil && s.rows.isEmpty && s.message != nil)
        try await f.list(s)
        let wrong = f.row.updating("id", .string("other")).updating("text", .string("secret"))
            .updating("revision", .string(f.revision)).updating("truncated", .bool(false)).updating("writable", .bool(true))
        f.reply(wrong)
        s.read(try #require(s.rows.last))
        try await f.idle(s)
        #expect(s.note == nil && s.rows.isEmpty)
        try await f.list(s)
        s.open(try #require(s.rows.last))
        try await f.idle(s)
        let waiting = try #require(s.waiting)
        #expect(f.requests.last?["input"] == .object(["id": .string("opaque-b"), "currentTitle": .string("Travel")]))
        f.selectedDevice = .string(UUID().uuidString)
        await f.client.refresh(force: true)
        let count = f.requests.count
        s.decide(waiting, allow: true)
        #expect(!s.current && f.requests.count == count)
        s.close()
        #expect(s.waiting == nil && s.rows.isEmpty)
    }

    @Test func changedInstallationInvalidatesEvenWhenBindingIDIsReused() async throws {
        let f = try Fixture()
        let s = try await f.open()
        try await f.list(s)
        try await f.get(s)
        s.edit(.update)
        s.type("Replacement")
        f.generation = UUID()
        await f.client.refresh(force: true)
        s.save()
        #expect(!s.current && f.requests.count == 2)
        s.close()
        #expect(s.note == nil && s.draft.isEmpty)
    }

    @Test func createOnlyAndAmbiguousDeliveryNeverReplays() async throws {
        for spoof in [true, false] {
            let f = try Fixture()
            f.spoof = spoof
            f.enabled = ["create"]
            let s = try await f.open()
            s.browse(.list)
            s.edit(.create)
            s.type("Title\nBody")
            s.save()
            try await f.idle(s)
            #expect(f.requests.count == 1)
            if !spoof {
                let request = try #require(s.waiting)
                f.reply(.object(["status": .string("verified"), "readBack": .bool(false)]))
                s.decide(request, allow: true)
                try await f.idle(s)
            }
            #expect(s.uncertain && s.waiting == nil && !s.verified)
            let count = f.requests.count
            s.edit(.create)
            s.save()
            #expect(f.requests.count == count && s.draft.isEmpty)
        }
    }

    @Test func excerptOnlyAfterTwoChecksAndNoCrossingRevokedOrUntrustedSource() async throws {
        let f = try Fixture()
        let main = try await f.open()
        let target = try #require(f.client.selectionTargets(.notes).first)
        let excerpt = try #require(SelectionExcerpt("private body private", range: NSRange(location: 8, length: 4)))
        let lease = SelectionHandoff(client: f.client, source: main.binding, target: target, connected: { f.online })
        let copy = try ComponentNoteSession(client: f.client, binding: f.binding, page: f.page, copy: (lease, excerpt),
                                            connected: { f.online })
        #expect(f.requests.isEmpty)
        copy.type("other")
        copy.save()
        try await f.idle(copy)
        let pending = try #require(copy.waiting)
        #expect(f.requests.count == 1 && f.pages == 2)
        #expect(f.requests.last?["operation"] == .string("create"))
        #expect(f.requests.last?["selectionSource"]?["page"] == f.binding["id"])
        #expect(f.requests.last?["input"] == .object(["text": .string("body")]))
        f.blocked = true
        await f.client.refresh(force: true)
        copy.decide(pending, allow: true)
        #expect(!copy.current && f.requests.count == 1)
        f.official = false
        await f.client.refresh(force: true)
        #expect(f.client.selectionTargets(.notes).isEmpty)
    }
}
