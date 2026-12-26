#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Uses the real CardDAV client over isolated TLS. The Calendar peer only
/// advertises availability and the mail provider is never contacted.
struct CardEmailHandoffTests {
    @Test func pairedRecheckAndOneShotDelivery() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let process = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/nextcloud_contacts.py")
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-I", script.path]
        process.currentDirectoryURL = root
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { stopLoopbackServer(process) }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor: anchor, port: port)
        try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport: transport)) {
            let f = try await AccountFixture(root.appending(path: "workspace"))
            let pages = try await setup(f)
            try await handoff(f, pages, transport, root: root)
        }
    }

    private func install(_ name: String, entry: String, page: String, op: String, in f: AccountFixture) async throws -> UUID {
        let calendar = name == "calendar", source = name == "contacts"
        let manifest = """
        {"id":"\(name)","name":"Fixture","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.2.0",
         "connectors":[{"id":"\(entry)","name":"Link","entry":"connector/link.json"}],
         "views":[{"id":"\(page)","name":"View","entry":"views/page.json","requires":["connector:\(entry)"]}]}
        """
        let operations = source ? ["search", op] : [op]
        let list = operations.map { operation in
            let resource = calendar ? "apple" : "book"
            let resources = calendar || source ? #""resources":["\#(resource)"],"# : ""
            let connection = calendar ? "" : #""connection":"\#(entry)","#
            let action = source ? "read" : "create"
            let capability = calendar ? "apple" : "service"
            let profile = calendar ? "apple.calendar" : entry
            return """
            {"id":"\(operation)","name":"Test","effects":["\(action)","outbound"],"availability":["view"],
             \(resources)\(connection)"input":{"type":"object","additionalProperties":\(!calendar)},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"\(capability)","action":"\(action)","version":1,
             "profile":{"id":"\(profile)"}}}
            """
        }
        let connection = calendar ? "" : #""connections":[{"id":"\#(entry)","origin":"https://\#(entry).invalid"}],"#
        let resources = source || calendar ? #""resources":[{"id":"\#(source ? "book" : "apple")","type":"resource"}],"# : ""
        let connector = "{\(connection)\(resources)\"operations\":[\(list.joined(separator: ","))]}"
        let search = source ? """
        "configuration":{"type":"object","properties":{"resource":{"type":"string","format":"resource"}},
        "required":["resource"],"additionalProperties":false},
        "dataSources":[{"id":"search","operation":"search"}],
        """ : ""
        let view = """
        {"title":"Page",\(search)"actions":[{"id":"\(op)","operation":"\(op)"}],
         "layout":[{"type":"button","action":"\(op)"}]}
        """
        let archive: LocalImport
        if let folder = ProcessInfo.processInfo.environment["AIDES_HANDOFF_ARCHIVES"] {
            let path = URL(filePath: folder).appending(path: name + ".zip")
            archive = try ComponentArchive.unpack(Data(contentsOf: path))
        } else {
            archive = LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
                "connector/link.json": Data(connector.utf8), "views/page.json": Data(view.utf8)])
        }
        let token = UUID()
        try archive.stage(in: f.service.host.directory, id: token)
        let registry = ComponentRegistry(workspace: f.service.host.directory, testImports: true)
        let before = await f.service.store.snapshot()
        let result = try await OperationGateway(registry: registry).manage(.object(["action": .string("install"),
            "token": .id(token), "revision": .int(before.contextRevision ?? 0),
            "hostCapabilities": HostCapability.advertisement]), device: f.owner.id, service: f.service)
        return try result.identifier("installation")
    }

    private struct Pages: Sendable {
        let contacts, email, calendar: ComponentBinding
    }

    private func setup(_ f: AccountFixture) async throws -> Pages {
        let cards = try await install("contacts", entry: "carddav", page: "carddav", op: "emails", in: f)
        let mail = try await install("email", entry: "imap", page: "imap", op: "localdraft", in: f)
        let calendar = try await install("calendar", entry: "applecalendar", page: "addevent", op: "create", in: f)
        let workspace = try await f.service.store.update { state in
            state.components.areaMembers = [f.area.id: [cards, mail, calendar].map(\.uuidString)]
            return try #require(state.workspaceID)
        }
        let start = try await f.manage("nextcloudBegin", ["workspaceID": .id(workspace), "entry": .string("carddav"),
            "installation": .id(cards), "name": .string("Work"), "endpoint": .string("https://origin.test:8443/cloud"),
            "privateNetwork": .bool(false), "confirmed": .bool(true),
            "scopes": .array([.string("card.read"), .string("card.email")])])
        let poll = ["workspaceID": CJ.id(workspace), "flow": try #require(start["flow"])]
        _ = try await f.manage("nextcloudPoll", poll)
        let card = try await f.manage("nextcloudPoll", poll).identifier("connection")
        let email = try await f.manage("connect", ["installation": .id(mail), "entry": .string("imap"),
            "origin": .string("https://imap.invalid"), "declaration": .string("imap"), "name": .string("Synthetic"),
            "method": .string("appPassword"), "secret": .string("fixture"), "subject": .string("user"),
            "endpoint": .string("imaps://origin.test:993"), "scopes": .array([.string("mail.draft"), .string("mail.list")])])
            .identifier("connection")
        let registry = ComponentRegistry(workspace: f.service.host.directory, testImports: true)
        return try await f.service.store.update { state in
            func page(_ id: UUID, _ name: String) throws -> ComponentBinding {
                let link = try #require(state.bindings?.last)
                var fields: [String:CJ] = ["installation": .id(id), "area": .id(f.area.id), "kind": .string("view"),
                    "entry": .string(name), "connector": .id(link.id)]
                if name == "carddav" {
                    // The real page requires its own book selection. A connector
                    // with a single authorized book does not configure the page.
                    var missing = state
                    let unconfigured = CJ.object(fields)
                    #expect(throws: StorageError.self) {
                        try missing.saveBinding(unconfigured, registry: registry, device: f.owner.id)
                    }
                    let books = try #require(state.components.settings[link.id]?["resources"]?.arrayValue)
                    try #require(books.count == 1)
                    fields["configuration"] = .object(["resource": books[0]])
                }
                try state.saveBinding(.object(fields), registry: registry, device: f.owner.id)
                return try #require(state.bindings?.last)
            }
            try state.saveBinding(.object(["installation": .id(cards), "area": .id(f.area.id), "kind": .string("connector"),
                "entry": .string("carddav"), "resources": .array([.string("contacts")]), "connection": .id(card),
                "dataPurposes": .array([.string("display"), .string("storage")]),
                "operations": .array([.string("search"), .string("emails")])]), registry: registry, device: f.owner.id)
            let source = try page(cards, "carddav")
            try state.saveBinding(.object(["installation": .id(mail), "area": .id(f.area.id), "kind": .string("connector"),
                "entry": .string("imap"), "connection": .id(email), "operations": .array([.string("localdraft")])]),
                registry: registry, device: f.owner.id)
            let target = try page(mail, "imap")
            try state.bind(ComponentBinding(area: f.area.id, component: calendar.uuidString, kind: .connector, entry: "applecalendar"))
            let link = try #require(state.bindings?.last)
            let actions = CJ.array([.string("create")])
            state.components.settings[link.id] = .object(["operations": actions, "resources": .array([.string("apple")]),
                "apple": .object(["profile": .string("apple.calendar"), "actions": actions, "device": .id(f.owner.id),
                    "grant": .id(UUID()), "resource": .string("test"), "label": .string("Selected"),
                    "revision": .int(link.version), "cloud": .bool(false)])])
            return try Pages(contacts: source, email: target, calendar: page(calendar, "addevent"))
        }
    }

    private func handoff(_ f: AccountFixture, _ pages: Pages, _ transport: ServiceTransport, root: URL) async throws {
        let service = f.service, origin = f.remote.id, actor = f.owner.id
        let delivery = ComponentDelivery(testHostHandler: { try await ServiceHost.execute($0, transport: transport) })
        let state = await service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        func fields(_ page: ComponentBinding, _ extra: [String:CJ]) -> CJ {
            .object(["workspaceID": CJ.id(workspace), "area": .id(page.area), "binding": .id(page.id),
                     "version": .int(page.version), "hostCapabilities": HostCapability.advertisement,
                     "presentationVersion": .int(4)].merging(extra) { $1 })
        }
        func read(_ op: String, _ input: CJ, key: UUID, claim: CJ? = nil) -> CJ {
            var options: [String:CJ] = ["action": .string("invoke"), "source": .string(op), "operation": .string(op),
                "input": input, "requestID": .id(key), "readOnly": .bool(op == "search")]
            options["contactHandoff"] = claim
            return fields(pages.contacts, options)
        }
        func decide(_ page: ComponentBinding, _ key: UUID, paired: Bool) async throws -> CJ {
            let actorID = paired ? actor : origin
            let request = ["action": CJ.string("approve"), "approval": .id(key)]
            let review = try await service.invokePage(fields(page, request.merging(["inspect": .bool(true)]) { $1 }),
                device: actorID)
            let allowed = fields(page, request.merging(["allow": .bool(true), "reviewDigest": try #require(review["reviewDigest"])]) { $1 })
            let result = try await service.invokePage(allowed, device: actorID, delivery: delivery)
            if !paired { return result }
            #expect(result == .object(["status": .string("ok")]))
            let pickup = fields(page, request.merging(["pickup": .bool(true)]) { $1 })
            await #expect(throws: (any Error).self) { try await service.invokePage(pickup, device: actor) }
            let first = try await service.invokePage(pickup, device: origin)
            #expect(try await service.invokePage(pickup, device: origin)["data"] == nil)
            return first
        }

        let book = try #require(state.components.settings[pages.contacts.id]?["configuration"]?["resource"])
        try #require(book == .string("contacts"))
        let search = read("search", .object(["resource": book, "query": .string("Alex"), "offset": .int(0)]), key: UUID())
        let rows = try await service.invokePage(search, device: origin, delivery: delivery)
        let id = try #require(rows["data"]?["items"]?.list.first?["id"])
        let input = CJ.object(["resource": book, "id": id])
        let first = UUID()
        let begin = try await service.invokePage(read("emails", input, key: first), device: origin, delivery: delivery)
        #expect(begin["approval"] == .id(first))
        let response = try await decide(pages.contacts, first, paired: true)
        try #require(response["cardHandoff"] == .bool(true))
        let chosen = try #require(response["data"]?["items"]?.list.last)
        #expect(chosen["index"] == .int(2) && chosen["label"] == .string("work"))
        #expect(chosen["value"] == .string("second@example.test"))

        func proof(_ page: ComponentBinding) throws -> [String:CJ] {
            let link = try state.pageConnector(page)
            guard let generation = state.installed?[page.component]?.generation else {
                throw StorageError("Missing installation generation for the handoff page.")
            }
            return ["version": .int(page.version), "connector": .id(link.id),
                    "connectorVersion": .int(link.version), "generation": .id(generation)]
        }
        func recheck(_ page: ComponentBinding, key: UUID, request: UUID, stale: Bool = false) async throws {
            var claim = try proof(page)
            claim["approval"] = .id(first)
            claim["target"] = .id(page.id)
            claim["purpose"] = .string(page.id == pages.email.id ? "draft" : "invitation")
            claim["request"] = .id(request)
            claim.merge(try #require(chosen.objectValue)) { $1 }
            let otherBook = CJ.object(["resource": .string("other"), "id": id])
            let redirected = read("emails", otherBook, key: UUID(), claim: .object(claim))
            await #expect(throws: (any Error).self) { try await service.invokePage(redirected, device: origin, delivery: delivery) }
            let exact = read("emails", input, key: key, claim: .object(claim))
            await #expect(throws: (any Error).self) { try await service.invokePage(exact, device: actor, delivery: delivery) }
            for (key, value) in ["index": CJ.int(1), "label": .string("home"), "value": .string("other@example.test"),
                                 "generation": .id(UUID()), "connectorVersion": .int(-1)] {
                let changed = claim.merging([key: value]) { $1 }
                let invalid = read("emails", input, key: UUID(), claim: .object(changed))
                await #expect(throws: (any Error).self) { try await service.invokePage(invalid, device: origin, delivery: delivery) }
            }
            let review = try await service.invokePage(exact, device: origin, delivery: delivery)
            #expect(review["summary"]?.text.contains("second@example.test") == true)
            let inspect = fields(pages.contacts, ["action": .string("approve"), "approval": .id(key), "inspect": .bool(true)])
            var withdrawn = await service.store.snapshot()
            let link = try withdrawn.pageConnector(page)
            var settings = try #require(withdrawn.components.settings[link.id]?.objectValue)
            settings["operations"] = .array([])
            withdrawn.components.settings[link.id] = .object(settings)
            withdrawn.revise()
            #expect(withdrawn.context.appleReviews[key] == nil)
            #expect(throws: (any Error).self) { try withdrawn.reviewPage(key, payload: inspect, device: actor) }

            if stale {
                let marker = root.appending(path: "contact-changed")
                try Data().write(to: marker, options: .withoutOverwriting)
                defer { try? FileManager.default.removeItem(at: marker) }
                await #expect(throws: (any Error).self) { try await decide(pages.contacts, key, paired: false) }
                let current = await service.store.snapshot()
                #expect(current.context.contactOffers[key] == nil && current.context.pageResults[key] == nil)
                return
            }
            let result = try await decide(pages.contacts, key, paired: page.id == pages.email.id)
            #expect(result["data"]?["items"]?.list.last == chosen)
            #expect(result["cardHandoff"] == nil)
        }
        try await recheck(pages.calendar, key: UUID(), request: UUID(), stale: true)
        let preview = UUID(), previewRequest = UUID()
        try await recheck(pages.calendar, key: preview, request: previewRequest)
        let claim = CJ.object(["approval": .id(preview), "request": .id(previewRequest)])
        let invite = fields(pages.calendar, ["contactInvitation": claim, "action": .string("page")])
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
        func authorize(_ device: UUID) async throws -> CJ {
            try await gateway.manage(invite, device: device, service: service)
        }
        await #expect(throws: (any Error).self) { try await authorize(origin) }
        let session = UUID()
        let available = AppleServiceStatus(profile: "apple.calendar", access: .writeOnly, operations: ["create"])
        let capabilities = AppleCapabilities(os: "test", version: "0.8.3", session: .interactive, services: [available])
        _ = try await AppleBroker.shared.receive(AppleBridgeCall(.register, workspace: workspace, session: session,
            capabilities: capabilities), from: actor, in: service.store)
        await #expect(throws: (any Error).self) { try await authorize(actor) }
        let permitted = try await authorize(origin)
        #expect(permitted["contactInvitation"] == claim)
        await #expect(throws: (any Error).self) { try await authorize(origin) }
        let poll = AppleBridgeCall(.poll, workspace: workspace, session: session)
        #expect(try await AppleBroker.shared.receive(poll, from: actor, in: service.store).ticket == nil)

        for revoke in [false, true] {
            let approval = UUID(), request = UUID()
            try await recheck(pages.email, key: approval, request: request)
            var source = try proof(pages.contacts)
            source["page"] = .id(pages.contacts.id)
            source["workspace"] = .id(workspace)
            source["cardApproval"] = .id(approval)
            var draft = Dictionary(uniqueKeysWithValues: MailCompose.keys.union(["local", "revision"]).map { ($0, CJ.string("")) })
            draft["to"] = chosen["value"]
            let save = fields(pages.email, ["action": .string("invoke"), "requestID": .id(request),
                "operation": .string("localdraft"), "source": .string("localdraft"), "selectionSource": .object(source),
                "readOnly": .bool(false), "input": .object(draft)])
            await #expect(throws: (any Error).self) { try await service.invokePage(save, device: actor) }
            let waiting = try await service.invokePage(save, device: origin)
            var rotated = await service.store.snapshot()
            let sourceLink = try rotated.pageConnector(pages.contacts)
            let account = try #require(rotated.components.settings[sourceLink.id]?["connection"]?.uuid)
            var connection = try #require(rotated.components.connections[account]?.objectValue)
            connection["generation"] = .id(UUID())
            rotated.components.connections[account] = .object(connection)
            rotated.revise()
            #expect(rotated.context.contactOffers[approval] == nil && rotated.context.appleReviews[request] == nil)
            #expect(waiting["status"] == .string("waiting"))
            if revoke {
                let link = try state.pageConnector(pages.contacts)
                try await service.store.update { current in
                    var config = try #require(current.components.settings[link.id]?.objectValue)
                    config["dataPurposes"] = .array([.string("display")])
                    current.components.settings[link.id] = .object(config)
                    current.revise()
                }
                await #expect(throws: (any Error).self) { try await decide(pages.email, request, paired: true) }
            } else {
                let receipt = try await decide(pages.email, request, paired: true)
                #expect(receipt["data"]?["status"] == .string("verified"))
                #expect(try await service.invokePage(save, device: origin)["data"] == nil)
            }
            let current = await service.store.snapshot()
            #expect(current.components.mail?.drafts.count == 1)
            #expect(current.components.mail?.drafts.first?.value.fields["to"] == "second@example.test")
            #expect(current.components.mail?.submissions.isEmpty == true)
            let journal = String(decoding: try JSONEncoder().encode(current.components.receipts), as: UTF8.self)
            #expect(!journal.contains("example.test"))
        }
        // Only the first read and the four explicitly approved rechecks
        // reached the provider. Replays and tampered claims issued no GET.
        let reads = try String(contentsOf: root.appending(path: "contact-reads"), encoding: .utf8)
        #expect(reads == String(repeating: "GET\n", count: 5))
    }
}
#endif
