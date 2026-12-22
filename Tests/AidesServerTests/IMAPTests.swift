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
                    wrongDevice: Bool = false, password: String = "fixture") async throws -> IMAPClient {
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
                    "subject":.string("user"), "method":.string("appPassword"),
                    "endpoint":endpoint.map(CJ.string) ?? .null, "privateNetwork":.bool(false),
                    "permissions":.array(scopes.map(CJ.string))]))
                state.components.connections[id] = try CJ.encoding(account)
                return (binding, account)
            }
            try HostAccountVault(host: host).stage(HostAccountSecret(access: password), for: account)
            let request = HostRequest(input: .object([:]), operation: .object(["connection":.string(profile)]),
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
            #expect(peer.calls == ["CAPABILITY"])
            try peer.mode("normal")
            await #expect(throws: IMAPError.rejected) { try await peer.client(password: "wrong").folders() }
            #expect(!peer.calls.contains("LIST"))
        }
    }
}
#endif
