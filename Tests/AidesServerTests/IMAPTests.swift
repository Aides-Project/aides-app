#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct IMAPTests {
    private struct Peer {
        let root: URL
        let transport: ServiceTransport
        func mode(_ value: String) throws {
            try Data(value.utf8).write(to: root.appending(path: "scenario"))
        }
        var calls: [String] {
            let text = try? String(contentsOf: root.appending(path: "calls"), encoding: .utf8)
            return text?.split(separator: "\n").map(String.init) ?? []
        }

        func client(_ operation: String = "folders", action: String = "read", scopes: Set<String> = ["mail.list"],
                    profile: String = "imap", endpoint: String? = "imaps://origin.test:993",
                    wrongDevice: Bool = false, subject: String = "user", password: String = "fixture") async throws -> IMAPClient {
            let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: UUID().uuidString).path])
            let store = try await AidesService(host: host).store
            let registry = ComponentRegistry(workspace: host.directory)
            let owner = PairedDevice(name: "Host")
            let area = Area(name: "Fixture", icon: .book, sortOrder: 0)
            let origin = profile == "icloud" ? "https://imap.mail.me.com" : "https://imap.invalid"
            let manifest = #"""
            {"id":"demo","name":"Test","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
             "connectors":[{"id":"\#(profile)","name":"Mail","entry":"connector/mail.json"}]}
            """#
            let definition = #"""
            {"connections":[{"id":"\#(profile)","origin":"\#(origin)"}],
             "operations":[{"id":"folders","name":"List","effects":["read","outbound"],"availability":["view"],
             "connection":"\#(profile)","input":{"type":"object"},"output":{"type":"object"},
             "execution":{"adapter":"host","capability":"service","action":"read","version":1,"profile":{"id":"\#(profile)"}}}]}
            """#
            let archive = LocalImport(source: "test", files: ["component.json":Data(manifest.utf8),
                "connector/mail.json":Data(definition.utf8)])
            let settings: CJ = .object(["connection":.id(UUID())])
            let (binding, account) = try await store.update { state in
                state.app.devices.append(owner)
                var device = DeviceProfile(owner.id, alias: "Host", enabled: false)
                device.verifiedHost = true
                state.devices = DeviceBoard()
                state.devices?.host = owner.id
                state.devices?.profiles = [device]
                state.app.areas.append(area)
                try registry.install(archive, state: &state)
                let installation = try #require(state.installed?.values.first?.installation)
                state.components.areaMembers = [area.id:[installation.uuidString]]
                var binding = ComponentBinding(area: area.id, component: installation.uuidString, kind: .connector, entry: profile)
                binding.generation = UUID()
                state.bindings = [binding]
                state.components.settings[binding.id] = settings
                let id = try settings.identifier("connection")
                let account = try HostAccount.decode(.object([
                    "id":.id(id), "generation":.id(UUID()), "workspace":.id(try #require(state.workspaceID)),
                    "owner":.id(owner.id), "installation":.id(installation), "entry":.string(profile),
                    "declaration":.string(profile), "origin":.string(origin), "name":.string("Test"),
                    "subject":.string(subject), "method":.string("appPassword"),
                    "endpoint":endpoint.map(CJ.string) ?? .null, "privateNetwork":.bool(false),
                    "permissions":.array(scopes.map(CJ.string))]))
                state.components.connections[id] = try CJ.encoding(account)
                return (binding, account)
            }
            try HostAccountVault(host: host).stage(HostAccountSecret(access: password), for: account)
            let request = HostRequest(input: .object([:]), operation: .object(["connection":.string(profile),"id":.string(operation)]),
                execution: .null, settings: settings, action: action, capability: "service", caller: "view",
                profile: profile, binding: binding, device: UUID(), id: UUID(), target: wrongDevice ? UUID() : owner.id,
                directory: nil, host: host, store: store, selector: nil, localModel: nil, conditional: nil,
                check: {}, credential: { nil })
            let route = ServiceRoute(profile: profile, operation: operation, action: action, origin: origin,
                endpoint: .specialized, methods: ["appPassword"], scopes: scopes, callers: ["view"], inputs: [],
                requiresResource: false)
            return try IMAPClient(ServiceSession(request, route: route, transport: transport, account: account, endpoint: nil))
        }
    }

    private func loopback(_ work: (Peer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/imap.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let peer = Peer(root: root, transport: ServiceTransport(loopbackTestAnchor: anchor, port: port))
        try peer.mode("normal")
        try await work(peer)
    }

    @Test func bindingAndTLS() async throws {
        try await loopback { peer in
            for endpoint in ["https://origin.test", "smtps://origin.test:465", "imaps://imap.gmail.com:993"] {
                await #expect(throws: ComponentAdapterError.denied) { try await peer.client(endpoint: endpoint) }
            }
            await #expect(throws: ComponentAdapterError.denied) { try await peer.client(profile: "icloud") }
            await #expect(throws: ComponentAdapterError.denied) { try await peer.client(wrongDevice: true) }
            await #expect(throws: ComponentAdapterError.denied) { try await peer.client(subject: "test@gmail.com") }
            await #expect(throws: ComponentAdapterError.denied) { try await peer.client(subject: "test@icloud.com") }
            await #expect(throws: ServiceTransportError.connection) {
                try await peer.client(endpoint: "imaps://wrong.test:993").folders()
            }
            #expect(peer.calls.isEmpty)
            let client = try await peer.client()
            let icloud = try await peer.client(profile: "icloud", endpoint: nil)
            for account in [client, icloud] {
                let boxes = try await account.folders()
                #expect(boxes.compactMap(\.role) == ["inbox","trash","archive","drafts"])
                #expect(boxes.last?.displayName == "中文")
            }
            try await client.session.request.store.update { $0.components.connections = [:] }
            await #expect(throws: ComponentAdapterError.denied) { try await client.folders() }
            #expect(try await icloud.folders().count == 5)
        }
    }

    @Test func noAuthenticationDowngrade() async throws {
        try await loopback { peer in
            try peer.mode("preauth")
            await #expect(throws: ComponentAdapterError.denied) { try await peer.client().folders() }
            try peer.mode("disabled")
            await #expect(throws: ComponentAdapterError.unavailable) { try await peer.client().folders() }
            try peer.mode("google")
            await #expect(throws: ComponentAdapterError.denied) { try await peer.client().folders() }
            #expect(peer.calls == ["CAPABILITY","CAPABILITY"])
            try peer.mode("normal")
            await #expect(throws: IMAPError.rejected) { try await peer.client(password: "wrong").folders() }
            #expect(!peer.calls.contains("LIST"))
            try peer.mode("login")
            #expect(try await peer.client().folders().count == 5)
            #expect(peer.calls.filter { $0 == "LOGIN" }.count == 1)
        }
    }

    @Test func nonMutatingReadAndPaging() async throws {
        try await loopback { peer in
            let client = try await peer.client("inbox", scopes: ["mail.list","mail.body"])
            let page = try await client.page(folder: "INBOX", limit: 2)
            #expect(page.messages.map(\.ref.uid) == [44,42])
            #expect(page.validity == 17 && page.next == 42)
            #expect(page.messages.first?.seen == true && page.messages.last?.seen == false)
            let second = try await client.page(folder: "INBOX", validity: page.validity, beforeUID: page.next)
            #expect(second.next == nil && second.messages.map(\.ref.uid) == [40])
            let dates = try await client.page(folder: "INBOX", unread: true, sender: "example", keyword: "测试",
                                              after: "2026-12-21", before: "2026-12-22")
            #expect(dates.messages.map(\.ref.uid) == [42,40])
            #expect(try await client.page(folder: "INBOX", sender: "测试", keyword: "测试").messages.count == 3)
            #expect(try await client.page(folder: "INBOX", after: "2026-12-22").messages.isEmpty)
            #expect(try await client.unread(folder: "INBOX") == 2)
            let item = try #require(page.messages.last)
            let body = try await client.content(item.ref, version: item.version)
            #expect(body.starts(with: item.headers))
            #expect(try await client.thread(item.ref, version: item.version).map(\.ref.uid) == [42])
            let other = try await peer.client("open", scopes: ["mail.body"])
            await #expect(throws: ComponentAdapterError.conflict) { try await other.content(item.ref, version: item.version) }
            await #expect(throws: ComponentAdapterError.denied) { try await other.page(folder: "INBOX") }
            await #expect(throws: ComponentAdapterError.denied) {
                try await peer.client().content(item.ref, version: item.version)
            }
            try peer.mode("extended")
            #expect(try await client.page(folder: "INBOX").messages.map(\.ref.uid) == [43,42,41])
            #expect(!peer.calls.contains("SELECT"))
        }
    }

    @Test func rejectsInjectionAndStaleUIDs() async throws {
        try await loopback { peer in
            let client = try await peer.client()
            for value in ["evil\r\nA2 EXPUNGE", "bad\0", "bad\nUID STORE 1"] {
                await #expect(throws: ComponentAdapterError.invalid) { try await client.page(folder: value) }
                await #expect(throws: ComponentAdapterError.invalid) { try await client.page(folder: "INBOX", keyword: value) }
            }
            await #expect(throws: ComponentAdapterError.invalid) {
                try await client.page(folder: "INBOX", beforeUID: 0)
            }
            await #expect(throws: ComponentAdapterError.invalid) {
                try await client.page(folder: "INBOX", after: "2026-02-29")
            }
            let ref = IMAPReference(folder: "INBOX", validity: 17, uid: 42)
            for mode in ["reset", "vanished", "deleted", "midreset"] {
                try peer.mode(mode)
                await #expect(throws: ComponentAdapterError.conflict) { try await client.message(ref) }
            }
            for mode in ["wrong", "badid"] {
                try peer.mode(mode)
                await #expect(throws: ComponentAdapterError.invalid) { try await client.page(folder: "INBOX") }
            }
            try peer.mode("oversize")
            await #expect(throws: ComponentAdapterError.limit) { try await client.message(ref) }
            #expect(!peer.calls.contains("EXPUNGE"))
        }
    }

    @Test func flagsReconcileWithoutReplay() async throws {
        try await loopback { peer in
            let ref = IMAPReference(folder: "INBOX", validity: 17, uid: 42)
            for mode in ["reject","lost","drop","normal"] {
                try peer.mode(mode)
                let client = try await peer.client("change", action: "update", scopes: ["mail.organize"])
                let item = try await client.message(ref)
                let before = peer.calls.filter { $0 == "STORE" }.count
                let flag: IMAPFlag = mode == "normal" ? .starred : .seen
                do {
                    let result = try await client.setFlag(ref, version: item.version, flag: flag, enabled: true)
                    #expect(mode == "drop" || mode == "normal")
                    #expect(flag.value(in: result) && client.session.possibleMutation)
                    await #expect(throws: ComponentAdapterError.denied) {
                        try await client.setFlag(ref, version: result.version, flag: flag, enabled: false)
                    }
                } catch IMAPError.rejected {
                    #expect(mode == "reject" && !client.session.possibleMutation)
                } catch ComponentAdapterError.unknown {
                    #expect(mode == "lost" && client.session.possibleMutation)
                }
                #expect(peer.calls.filter { $0 == "STORE" }.count == before + 1)
            }
            let stale = try await peer.client("change", action: "update", scopes: ["mail.organize"])
            await #expect(throws: ComponentAdapterError.conflict) {
                try await stale.setFlag(ref, version: "old", flag: .starred, enabled: false)
            }
            #expect(!stale.session.possibleMutation)
        }
    }

    @Test func verifyMoveAndTrashScope() async throws {
        try await loopback { peer in
            let ref = IMAPReference(folder: "INBOX", validity: 17, uid: 42)
            let client = try await peer.client("change", action: "update", scopes: ["mail.organize"])
            let item = try await client.message(ref)
            await #expect(throws: ComponentAdapterError.denied) {
                try await client.move(ref, version: item.version, destination: "Trash")
            }
            try peer.mode("nomove")
            await #expect(throws: ComponentAdapterError.unavailable) {
                try await client.move(ref, version: item.version, destination: "Archive")
            }
            #expect(!client.session.possibleMutation)
            try peer.mode("normal")
            let moved = try await client.move(ref, version: item.version, destination: "Archive")
            #expect(moved.ref == IMAPReference(folder: "Archive", validity: 21, uid: 99))
            try FileManager.default.removeItem(at: peer.root.appending(path: "moved"))
            let trash = try await peer.client("trash", action: "update", scopes: ["mail.trash"])
            let original = try await trash.message(ref)
            await #expect(throws: ComponentAdapterError.denied) {
                try await trash.move(ref, version: original.version, destination: "Archive")
            }
            try peer.mode("wrongmap")
            await #expect(throws: ComponentAdapterError.unknown) {
                try await trash.move(ref, version: original.version, destination: "Trash")
            }
            try FileManager.default.removeItem(at: peer.root.appending(path: "moved"))
            let retry = try await peer.client("trash", action: "update", scopes: ["mail.trash"])
            let source = try await retry.message(ref)
            try peer.mode("retained")
            await #expect(throws: ComponentAdapterError.unknown) {
                try await retry.move(ref, version: source.version, destination: "Trash")
            }
            #expect(peer.calls.filter { $0 == "MOVE" }.count == 3)
            #expect(Set(peer.calls).isDisjoint(with: ["EXPUNGE","COPY","DELETE","CLOSE","STORE"]))
        }
    }

    private let draft = Data("Message-ID: <operation@test.invalid>\r\nSubject: Fixture\r\n\r\nA4 EXPUNGE\r\n".utf8)

    @Test func appendAndReconcile() async throws {
        try await loopback { peer in
            for mode in ["reject","lost","drop","normal","ambiguous"] {
                try peer.mode(mode)
                let client = try await peer.client("draft", action: "create", scopes: ["mail.draft"])
                let before = peer.calls.filter { $0 == "APPEND" }.count
                do {
                    let item = try await client.appendDraft(folder: "Drafts", mime: draft)
                    #expect(mode == "drop" || mode == "normal")
                    #expect(item.draft && item.ref == IMAPReference(folder: "Drafts", validity: 21, uid: 80))
                    #expect(try await client.content(item.ref, version: item.version) == draft)
                    let reopened = try IMAPClient(client.session)
                    #expect(try await reopened.reconcileDraft(folder: "Drafts", mime: draft)?.version == item.version)
                    let changed = draft + Data("updated\r\n".utf8)
                    #expect(try await reopened.reconcileDraft(folder: "Drafts", mime: changed) == nil)
                    let duplicate = try await peer.client("draft", action: "create", scopes: ["mail.draft"])
                    await #expect(throws: ComponentAdapterError.conflict) {
                        try await duplicate.appendDraft(folder: "Drafts", mime: draft)
                    }
                } catch IMAPError.rejected {
                    #expect(mode == "reject" && !client.session.possibleMutation)
                } catch ComponentAdapterError.unknown {
                    #expect(["lost", "ambiguous"].contains(mode) && client.session.possibleMutation)
                }
                #expect(peer.calls.filter { $0 == "APPEND" }.count == before + 1)
                #expect(!peer.calls.contains("EXPUNGE"))
                try? FileManager.default.removeItem(at: peer.root.appending(path: "draft"))
            }
        }
    }

    @Test func refuseUnscopedAndMalformedDrafts() async throws {
        try await loopback { peer in
            let client = try await peer.client("draft", action: "create", scopes: ["mail.draft"])
            for mime in ["bad\r\n", "Message-ID: <a@test.invalid>\r\nMessage-ID: <b@test.invalid>\r\n\r\n",
                         "Message-ID: <a@test.invalid>\r\n\r\nbad\n\r\n"] {
                await #expect(throws: ComponentAdapterError.invalid) {
                    try await client.appendDraft(folder: "Drafts", mime: Data(mime.utf8))
                }
            }
            await #expect(throws: ComponentAdapterError.denied) { try await client.appendDraft(folder: "INBOX", mime: draft) }
            await #expect(throws: ComponentAdapterError.denied) {
                try await peer.client("reopen", scopes: ["mail.draft"]).appendDraft(folder: "Drafts", mime: draft)
            }
            await #expect(throws: ComponentAdapterError.denied) {
                try await peer.client("draft", action: "create", scopes: ["mail.send"]).appendDraft(folder: "Drafts", mime: draft)
            }
            #expect(!client.session.possibleMutation && !peer.calls.contains("APPEND"))
        }
    }
}
#endif
