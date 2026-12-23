import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentPhotoSessionTests {
    typealias JSON = ComponentJSON
    typealias Action = ComponentPhotoAction

    @MainActor
    final class Fixture {
        let area = UUID()
        let target = PairedDevice(name: "Target Mac")
        var device: JSON { .string(target.id.uuidString) }
        var enabled = Set(Action.allCases.map(\.operation)).sorted()
        var connected = true
        var pageReads = 0
        var requests = [ComponentClient.Payload]()
        var next: JSON = .null
        var revision = 1
        var wrongTarget = false
        var wrongArguments = false
        var page: ComponentPage
        var connector: JSON
        var binding: JSON {
            .object(["id": .string("view"), "kind": .string("view"), "area": .string(area.uuidString),
                     "installation": .string("fixture"), "entry": .string("photos"), "enabled": .bool(true),
                     "version": .number(2), "connector": .string("grant"), "connectorVersion": .number(1)])
        }

        init() throws {
            let actions = Action.allCases.map { action in
                JSON.object(["id": .string(action.rawValue), "operation": .string(action.operation),
                             "input": .object(action.inputs)])
            }
            page = try ComponentPage(.object(["title": .string("Photos"), "actions": .array(actions),
                "layout": .array([.object(["type": .string("text")])])]))
            connector = .object(["operations": .array(enabled.map { op in
                let route = AppleRoute.resolve(profile: Action.profile, operation: op)!
                let keys = Action.allCases.first { $0.operation == op }!.inputs
                let schema = JSON.object(keys.mapValues { _ in JSON.object(["type": .string("string")]) })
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
                let grant = JSON.object(["id": .string("grant"), "entry": .string("photos"),
                    "kind": .string("connector"), "enabled": .bool(true), "installation": .string("fixture"),
                    "area": .string(area.uuidString), "version": .number(1),
                    "resources": .array([.string("apple")]), "operations": .array(enabled.map(JSON.string)),
                    "apple": .object(["profile": .string(Action.profile), "label": .string("Test"),
                        "actions": .array(enabled.map(JSON.string)), "device": device, "revision": .number(Double(revision))])])
                let item = JSON.object(["id": .string("fixture"), "connectors": .object(["photos": connector]),
                    "locales": .object(page.copy.tables), "presentations": .object(["view.photos": .number(4)])])
                return .object(["revision": .number(1), "installations": .array([item]), "bindings": .array([binding, grant])])
            }
            if body["action"] == .string("page") {
                pageReads += 1
                return .object(["page": page.content])
            }
            requests.append(body)
            if let op = body["operation"], !["get", "list"].contains(op.stringValue) {
                let arguments = String(decoding: try JSONEncoder().encode(wrongArguments ? .null : body["input"]!), as: UTF8.self)
                let summary = [op.stringValue!, "execute", "Mac", "", "Test", arguments].joined(separator: "\n")
                let review = JSON.object(["operation": op, "arguments": .string(arguments),
                    "effects": .array([.string("execute")]), "target": .string("Mac"), "resources": .array([.string("Test")])])
                return .object(["status": .string("waiting"), "summary": .string(summary),
                    "review": review, "executionDevice": wrongTarget ? .string(UUID().uuidString) : device,
                    "approval": body["requestID"]!, "pickup": .bool(true)])
            }
            if body["allow"] == .bool(false) { return .object(["status": .string("denied")]) }
            return next
        }

        func open() async throws -> ComponentPhotoSession {
            await client.refresh(force: true)
            #expect(client.usesApplePhotos(binding))
            return try ComponentPhotoSession(client: client, binding: binding, page: page, connected: { self.connected })
        }

        func item(_ source: String = "album", vision: Bool = false) -> JSON {
            let album = source == "album"
            return JSON.object(["id": .string(UUID().uuidString), "version": .string(UUID().uuidString),
                "source": .string(source), "status": .string(album ? "unknown" : "local"), "vision": .bool(vision),
                "width": .number(64), "height": .number(32)]).updating("date", album ? .string(Date.now.ISO8601Format()) : nil)
        }

        func reply(_ data: JSON) {
            next = .object(["status": .string("ok"), "data": data])
        }

        func list(_ items: [JSON], start: Int = 0, more: Bool = false) {
            reply(.object(["items": .array(items), "more": .bool(more), "offset": .number(Double(start + items.count))]))
        }

        func idle(_ session: ComponentPhotoSession) async throws {
            for _ in 0..<200 where session.busy { try await Task.sleep(for: .milliseconds(5)) }
            try #require(!session.busy)
        }

        func approve(_ session: ComponentPhotoSession, _ action: Action, remote: Bool = false) async throws {
            session.perform(action)
            try await idle(session)
            let pending = try #require(session.waiting)
            if remote { await session.pickup(pending, interval: .milliseconds(1)) }
            else { session.decide(pending, allow: true) }
            try await idle(session)
        }

        func project(_ session: ComponentPhotoSession, _ item: JSON) async throws {
            let local = item.updating("status", .string("local"))
            reply(local.updating("preview", try ComponentPhotoTests.image()))
            session.perform(.preview)
            try await idle(session)
            #expect(session.thumbnail?.width == 64)
            #expect(requests.last?["input"] == .object(["id": item["id"]!, "version": item["version"]!, "mode": .string("preview")]))
            reply(local.updating("labels", .array([.object(["label": .string("Gradient"), "confidence": .number(0.7)])])))
            session.perform(.classify)
            try await idle(session)
            #expect(session.classifications?.first?.label == "Gradient")
        }
    }

    @Test func noImplicitReadSelectionOrReusedPreview() async throws {
        let f = try Fixture()
        let s = try await f.open()
        let first = f.item(vision: true), second = f.item()
        #expect(f.requests.isEmpty && s.selection == nil)
        f.list([first, second])
        s.perform(.list)
        try await f.idle(s)
        #expect(f.requests.first?["input"] == s.dates.fields(offset: 0))
        s.choose(try ComponentPhoto(f.item()))
        #expect(s.selection == nil)
        s.choose(try ComponentPhoto(first))
        #expect(f.requests.count == 1 && s.permits(.addtoalbum) && !s.permits(.import))
        try await f.project(s, first)
        s.choose(try ComponentPhoto(second))
        s.perform(.classify)
        #expect(f.requests.count == 3 && s.thumbnail == nil && s.classifications == nil && !s.permits(.classify))
        f.reply(second.updating("status", .string("cloudOnly")))
        s.perform(.preview)
        try await f.idle(s)
        #expect(s.selection?.status == .cloudOnly && !s.permits(.export) && !s.permits(.preview))
        s.changeDate(\.from, to: s.dates.to)
        #expect(f.requests.count == 4 && s.selection == nil && s.rows.isEmpty)
    }

    @Test func paginatedAndMalformedRows() async throws {
        let f = try Fixture()
        let s = try await f.open()
        f.list((1...20).map { _ in f.item() }, more: true)
        s.perform(.list)
        try await f.idle(s)
        #expect(s.rows.count == 20 && s.more)
        s.perform(.list, start: 40)
        #expect(f.requests.count == 1)
        f.list([f.item()], start: 20)
        s.perform(.list, start: 20)
        try await f.idle(s)
        #expect(s.rows.count == 1 && !s.more && s.offset == 20)
        let one = f.item()
        f.list([one, one])
        s.perform(.list, start: 0)
        try await f.idle(s)
        #expect(s.rows.isEmpty && s.message != nil)
        f.list([one])
        s.perform(.list)
        try await f.idle(s)
        s.choose(try ComponentPhoto(one))
        f.reply(f.item().updating("status", .string("local")).updating("preview", try ComponentPhotoTests.image()))
        s.perform(.preview)
        try await f.idle(s)
        #expect(s.selection == nil && s.thumbnail == nil && s.message != nil)
    }

    @Test func pickThenImportAndExportWithSeparateDecisions() async throws {
        let f = try Fixture()
        let s = try await f.open()
        let photo = f.item("photos", vision: true)
        f.reply(photo)
        try await f.approve(s, .pick, remote: true)
        #expect(f.requests.last?["pickup"] == .bool(true) && f.requests.last?["allow"] == nil)
        #expect(s.selection?.source == .photos && !s.permits(.removefromalbum) && s.permits(.import))
        f.reply(.object(["status": .string("submitted")]))
        try await f.approve(s, .import)
        #expect(s.receipt == "submitted" && s.selection == nil && f.requests.count == 4)
        f.reply(f.item("file"))
        try await f.approve(s, .file)
        s.edit(.export, name: "../unsafe.jpg")
        s.perform(.export)
        #expect(f.requests.count == 6)
        s.edit(.export, name: "Test.jpg")
        f.reply(.object(["status": .string("verified"), "name": .string("Test.jpg")]))
        try await f.approve(s, .export)
        #expect(f.requests[6]["input"]?["name"] == .string("Test.jpg") && s.receipt == "verified")
        #expect(s.selection == nil && s.filename.isEmpty && f.requests.count == 8)
    }

    @Test func expiryCancelRevocationAndUncertainReceipt() async throws {
        let f = try Fixture()
        let s = try await f.open()
        let item = f.item(vision: true)
        f.list([item])
        s.perform(.list)
        try await f.idle(s)
        s.choose(try ComponentPhoto(item))
        try await f.project(s, item)
        s.expire()
        #expect(s.rows.isEmpty && s.thumbnail == nil && s.classifications == nil && s.selection == nil)
        s.perform(.pick)
        try await f.idle(s)
        s.decide(try #require(s.waiting), allow: false)
        try await f.idle(s)
        #expect(s.waiting == nil && s.selection == nil && s.message != nil)
        s.edit(.createalbum, name: "New")
        f.next = .object(["status": .string("unknown"), "appleFailure": .string("partial")])
        try await f.approve(s, .createalbum)
        let count = f.requests.count
        s.perform(.createalbum)
        #expect(s.uncertain && s.locked && f.requests.count == count)
        f.client.invalidate()
        #expect(!s.current)
        f.revision = 2
        await #expect(throws: ComponentPagePresentation.ReviewRequired.self) { try await f.open() }
    }

    @Test func albumChangesRequireFreshSelectionAndMatchingReview() async throws {
        let f = try Fixture()
        let s = try await f.open()
        for action in [Action.addtoalbum, .removefromalbum] {
            let item = f.item()
            f.list([item])
            s.perform(.list)
            try await f.idle(s)
            s.choose(try ComponentPhoto(item))
            f.reply(.object(["status": .string("verified")]))
            try await f.approve(s, action)
            #expect(s.receipt == "verified" && s.rows.isEmpty && s.selection == nil)
        }
        s.edit(.createalbum, name: "Sample")
        f.reply(.object(["status": .string("verified"), "name": .string("Sample")]))
        try await f.approve(s, .createalbum)
        #expect(s.receipt == "verified")
        f.wrongArguments = true
        s.perform(.file)
        try await f.idle(s)
        #expect(s.waiting == nil && s.message != nil)
    }

    @Test func noUnapprovedActionOrTargetSwap() async throws {
        let f = try Fixture()
        f.enabled = ["pick"]
        f.wrongTarget = true
        let s = try await f.open()
        s.perform(.list)
        #expect(f.requests.isEmpty)
        s.perform(.file)
        try await f.idle(s)
        #expect(s.waiting == nil && s.selection == nil && s.message != nil && f.requests.count == 1)
        f.connected = false
        #expect(!s.current)
    }
}
