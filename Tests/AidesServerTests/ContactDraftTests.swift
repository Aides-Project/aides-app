#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Real gateway and isolated packages. No mailbox connection, sender or
/// system contact store is opened by this test.
struct ContactDraftTests {
    static let contacts = ProcessInfo.processInfo.environment["AIDES_CONTACTS_ZIP"]

    @Test(.enabled(if: Self.contacts != nil && MailStatisticsTests.path != nil))
    func sourceGrantMustSurviveAnIndependentDecision() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let registry = ComponentRegistry(workspace: service.host.directory, testImports: true)
        let area = try #require(f.chat.areaID)
        let archives = try [#require(Self.contacts), #require(MailStatisticsTests.path)].map { path in
            try ComponentArchive.unpack(Data(contentsOf: URL(filePath: path)))
        }
        try await service.store.update { state in
            var board = DeviceBoard()
            board.host = f.owner
            board.profiles = [f.owner, f.peer].map { id in
                var profile = DeviceProfile(id, alias: "Mac", enabled: false)
                profile.verifiedHost = id == f.owner
                return profile
            }
            state.devices = board
        }
        for archive in archives { try await service.installFixtureArchive(archive, as: f.owner) }
        let (installation, source, proof) = try await service.store.update { state in
            let items = try #require(state.installed)
            state.components.areaMembers = [area: Array(items.keys)]
            let contacts = try #require(items.values.first(where: { $0.manifest.id == "contacts" }))
            let installation = try #require(items.values.first(where: { $0.manifest.id == "email" })?.installation)
            try state.bind(ComponentBinding(area: area, component: contacts.storageKey, kind: .connector, entry: "contacts"))
            let connector = try #require(state.bindings?.last)
            let actions = CJ.array([.string("get")])
            state.components.settings[connector.id] = .object([
                "operations": actions, "resources": .array([.string("apple")]),
                "apple": .object(["profile": .string("apple.contacts"), "actions": actions, "device": .id(f.owner),
                    "grant": .id(UUID()), "resource": .string("test"), "label": .string("Selected"),
                    "revision": .int(connector.version), "cloud": .bool(false)])])
            try state.saveBinding(.object(["installation": .string(contacts.storageKey), "area": .id(area),
                "kind": .string("view"), "entry": .string("contacts"), "connector": .id(connector.id)]), registry: registry)
            let page = try #require(state.bindings?.last)
            let proof = try CJ.object(["workspace": .id(#require(state.workspaceID)),
                "generation": .id(#require(contacts.generation)), "page": .id(page.id), "version": .int(page.version),
                "connector": .id(connector.id), "connectorVersion": .int(connector.version)])
            return (installation, connector, proof)
        }
        let initial = await service.store.snapshot()
        let linked = try await OperationGateway(registry: registry).manage(.object([
            "action": .string("connect"), "revision": .int(initial.contextRevision ?? 0),
            "hostCapabilities": HostCapability.advertisement, "installation": .id(installation),
            "entry": .string("imap"), "origin": .string("https://imap.invalid"), "declaration": .string("imap"),
            "name": .string("Synthetic"), "method": .string("appPassword"), "secret": .string("fixture"),
            "subject": .string("user"), "endpoint": .string("imaps://origin.test:993"),
            "scopes": .array([.string("mail.draft"), .string("mail.list")])]), device: f.owner, service: service)
        let connection = try linked.identifier("connection")
        let page = try await service.store.update { state in
            try state.saveBinding(.object(["installation": .id(installation), "area": .id(area),
                "kind": .string("connector"), "entry": .string("imap"), "connection": .id(connection),
                "operations": .array([.string("localdraft")])]), registry: registry)
            let binding = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation": .id(installation), "area": .id(area),
                "kind": .string("view"), "entry": .string("imap"), "connector": .id(binding.id)]), registry: registry)
            return try #require(state.bindings?.last)
        }
        let common: [String:CJ] = ["area": .id(area), "binding": .id(page.id), "version": .int(page.version),
            "hostCapabilities": HostCapability.advertisement, "presentationVersion": .int(4)]
        func invoke(_ key: UUID, _ edits: [String:CJ] = [:]) -> CJ {
            var input = Dictionary(uniqueKeysWithValues: MailCompose.keys.union(["local","revision"]).map { ($0, CJ.string("")) })
            input["to"] = .string("selected@example.test")
            input.merge(edits) { $1 }
            return .object(common.merging(["action": .string("invoke"), "requestID": .id(key), "selectionSource": proof,
                "operation": .string("localdraft"), "source": .string("localdraft"), "readOnly": .bool(false),
                "input": .object(input)]) { $1 })
        }
        func decide(_ key: UUID, _ extra: [String:CJ]) -> CJ {
            .object(common.merging(["action": .string("approve"), "approval": .id(key)]) { $1 }.merging(extra) { $1 })
        }
        let ready = await service.store.snapshot()
        for key in ["from","cc","bcc","replyTo","source","sourceTitle","attachments","local","revision","rawContact"] {
            #expect(throws: (any Error).self) {
                try SelectionSourceGrant.seal(invoke(UUID(), [key: .string("other@example.test")]), in: ready)
            }
        }
        for to in ["", "one@example.test,two@example.test", "one@example.test\nBcc:other@example.test"] {
            #expect(throws: (any Error).self) {
                try SelectionSourceGrant.seal(invoke(UUID(), ["to": .string(to)]), in: ready)
            }
        }
        for revoke in [false,true] {
            let key = UUID()
            let pending = try await service.invokePage(invoke(key), device: f.peer)
            try #require(pending["status"] == .string("waiting"))
            let review = try await service.invokePage(decide(key, ["inspect": .bool(true)]), device: f.owner)
            let digest = try #require(review["reviewDigest"])
            let approve = decide(key, ["allow": .bool(true), "reviewDigest": digest])
            if revoke {
                try await service.store.update { state in
                    var disabled = source
                    disabled.enabled = false
                    try state.bind(disabled)
                    state.revise()
                }
                await #expect(throws: (any Error).self) { try await service.invokePage(approve, device: f.owner) }
                let stopped = await service.store.snapshot()
                #expect(stopped.context.appleReviews[key] == nil)
                #expect(stopped.components.receipts[key]?["status"] == .string("denied"))
            } else {
                let result = try await service.invokePage(approve, device: f.owner)
                #expect(result == .object(["status": .string("ok")]))
                let pickup = decide(key, ["pickup": .bool(true)])
                let saved = try await service.invokePage(pickup, device: f.peer)
                #expect(saved["data"]?["status"] == .string("verified"))
                #expect(try await service.invokePage(pickup, device: f.peer)["data"] == nil)
            }
            let final = await service.store.snapshot()
            #expect(final.components.mail?.drafts.count == 1)
            #expect(final.components.mail?.drafts.first?.value.fields["to"] == "selected@example.test")
            #expect(final.components.mail?.submissions.isEmpty == true)
            let journal = String(decoding: try JSONEncoder().encode(final.components.receipts), as: UTF8.self)
            #expect(!journal.contains("selected@example.test"))
        }
    }
}
#endif
