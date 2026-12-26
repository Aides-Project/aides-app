#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Real ZIP imports in a disposable host. The only credential is a fresh
/// random history fixture. Neither connector is ever invoked over a network.
struct GroupX02aInstallTests {
    private typealias Fields = [String: CJ]

    private func archive(_ version: String) throws -> Data {
        let folder = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_HA_PACKS"])
        let path = URL(filePath: folder).appending(path: "home-assistant-\(version).zip")
        let bytes = try Data(contentsOf: path)
        let checksum = try String(contentsOf: path.appendingPathExtension("sha256"), encoding: .utf8)
        try #require(checksum.split(separator: " ").first.map(String.init) == LocalImport.digest(bytes))
        return bytes
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_HA_PACKS"] != nil))
    func historyAndDeviceGrantsStayIndependentAcrossReplacement() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let registry = ComponentRegistry(workspace: f.service.host.directory, testImports: true)
        let gateway = OperationGateway(registry: registry)
        let area = try #require(f.project.areaID)
        let workspace = try #require(await store.snapshot().workspaceID)
        @discardableResult
        func manage(_ action: String, _ fields: Fields, host: Bool = false) async throws -> CJ {
            var body = fields
            body["action"] = .string(action)
            body["revision"] = .int(await store.snapshot().contextRevision ?? 0)
            if ["install", "bind", "page", "connect", "disconnect"].contains(action) {
                body["hostCapabilities"] = HostCapability.advertisement
            }
            return try await gateway.manage(.object(body), device: host ? f.owner : f.peer, service: f.service)
        }

        let old = try archive("1.0.0"), new = try archive("1.1.0")
        let install = try await manage("install", ["zip": .string(old.base64EncodedString())])
        let id = try install.identifier("installation")
        let scope: Fields = ["installation": .id(id), "area": .id(area)]
        try await manage("join", ["workspaceID": .id(workspace), "installation": .id(id),
                                  "area": .id(area), "generation": .id(try install.identifier("generation"))])
        func credentials(_ source: String) -> Fields {
            ["workspaceID": .id(workspace), "installation": .id(id), "entry": .string(source),
             "declaration": .string(source), "method": .string("token"), "subject": .id(UUID()),
             "name": .string("Synthetic"), "secret": .id(UUID()), "origin": .string("https://\(source).invalid"),
             "endpoint": .string("https://home.example.test"),
             "scopes": .array([.string(source == "homehistory" ? "history.read" : "assist.read")])]
        }
        await #expect(throws: ComponentAdapterError.denied) { try await manage("connect", credentials("homeassistant")) }
        let history = try await manage("connect", credentials("homehistory")).identifier("connection")
        let fields = scope.merging(["entry": .string("homehistory"), "kind": .string("connector"),
                                     "connection": .id(history), "resources": .array([.string("sensor.study")]),
                                     "operations": .array([.string("history")])]) { _, new in new }
        try await manage("bind", ["binding": .object(fields)])
        let connector = try #require(await store.snapshot().bindings?.first { $0.entry == "homehistory" })
        let view = scope.merging(["entry": .string("history"), "kind": .string("view"),
                                   "connector": .id(connector.id)]) { _, new in new }
        try await manage("bind", ["binding": .object(view)])
        let baseline = await store.snapshot()
        let pageID = try #require(baseline.bindings?.first { $0.entry == "history" }?.id)
        let key = id.uuidString
        let original = try #require(baseline.installed?[key])
        try registry.verifyContents(original)
        #expect(original.manifest.version == "1.0.0")
        let grant = try #require(baseline.components.connections[history])
        let choices = try #require(baseline.components.settings[connector.id])
        #expect(choices["connection"] == .id(history))
        #expect(choices["resources"] == .array([.string("sensor.study")]))
        #expect(choices["operations"] == .array([.string("history")]))
        func page(_ version: Int) async throws -> CJ {
            try await manage("page", ["binding": .id(pageID), "area": .id(area),
                                       "version": .int(version), "presentationVersion": .int(4)])
        }
        let initial = try baseline.activeBinding(pageID)
        #expect(try await page(initial.version)["page"] == original.definition(initial))

        // A damaged upgrade must leave the prior grant and working page intact.
        await #expect(throws: (any Error).self) {
            try await manage("install", ["installation": .id(id), "zip": .string(new.dropLast().base64EncodedString())])
        }
        let intact = await store.snapshot()
        #expect(intact.installed?[key]?.generation == original.generation)
        #expect(intact.components.connections[history] == grant)
        _ = try intact.activeBinding(pageID)
        try registry.verifyContents(original)

        for (bytes, version) in [(new, "1.1.0"), (old, "1.0.0")] {
            let before = await store.snapshot()
            let active = try before.activeBinding(pageID)
            let replacement = try await manage("install", ["installation": .id(id),
                "zip": .string(bytes.base64EncodedString())], host: version == "1.1.0")
            #expect(replacement["installation"] == .id(id))
            let state = await store.snapshot()
            let package = try #require(state.installed?[key])
            try registry.verifyContents(package)
            #expect(package.manifest.id == "home-assistant" && package.manifest.version == version)
            #expect(package.generation != before.installed?[key]?.generation)
            #expect(state.componentMembership == baseline.componentMembership)
            #expect(state.components.connections.count == 1)
            #expect(state.components.connections[history] == grant)
            #expect(state.bindings?.contains { $0.entry == "homeassistant" } != true)
            for name in ["connection", "resources", "operations"] {
                #expect(state.components.settings[connector.id]?[name] == choices[name])
            }
            await #expect(throws: (any Error).self) { try await page(active.version) }
            await #expect(throws: ComponentAdapterError.denied) { try await manage("connect", credentials("homeassistant")) }
            // A history token cannot authorize Device control.
            var mixed = fields
            mixed["entry"] = .string("homeassistant")
            mixed["operations"] = .array([.string("devices")])
            mixed["resources"] = .array([.string("Study|light.desk=Desk")])
            let forbidden = CJ.object(mixed)
            await #expect(throws: (any Error).self) { try await manage("bind", ["binding": forbidden]) }
            for (binding, selection) in [(connector.id, fields), (pageID, view)] {
                let stale = try #require(state.bindings?.first { $0.id == binding })
                #expect(!stale.enabled && !stale.eligible)
                #expect(throws: (any Error).self) { try state.activeBinding(binding) }
                var confirmed = selection
                confirmed["id"] = .id(binding)
                confirmed["version"] = .int(stale.version)
                try await manage("bind", ["binding": .object(confirmed)])
            }
            let resumed = await store.snapshot()
            let current = try resumed.activeBinding(pageID)
            #expect(try resumed.pageConnector(current).id == connector.id)
            #expect(try await page(current.version)["page"] == package.definition(current))
            print("Home Assistant \(version) verified. Explicit history reconfirmation, stale pages denied, device login closed.")
        }
        let reopened = try await AidesService(host: f.service.host)
        let restored = await reopened.store.snapshot()
        let last = try restored.activeBinding(pageID)
        #expect(restored.installed?[key]?.manifest.version == "1.0.0")
        let result = try await manage("disconnect", ["workspaceID": .id(workspace), "connection": .id(history)], host: true)
        #expect(result["local"] == .string("disconnected"))
        await #expect(throws: (any Error).self) { try await page(last.version) }
        try await manage("uninstall", ["installation": .id(id)])
        let final = await store.snapshot()
        #expect(final.installed?[key] == nil && final.components.connections[history] == nil)
        #expect(final.bindings?.contains { $0.component == key } != true)
    }
}
#endif
